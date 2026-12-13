import { randomUUID } from 'node:crypto'
import { join } from 'node:path'
import { readState, writeState } from './storage.mjs'

// Sessions rooted in a single plugin workspace. The Android owner chat is
// represented by its identity only. It has no message store, model or fork.
export function sessions({dir, ownerSid, state, scope, request, lifetime}) {
  const listeners = new Map(), presets = new Map(), variables = new Map()
  const records = new Map(), tools = new Map(), commands = new Map()
  const disposers = [], active = new Set()
  const archive = new Set()
  const owner = Object.freeze({id:ownerSid, session:Object.freeze({id:ownerSid}), status:'idle'})
  const workspace = {
    id:'town', path:join(dir,'room'), title:'',
    get sessionIds() { return [...records.keys()] },
    setTitle(title) { this.title = title },
  }
  const file = join(dir, 'sessions.json')
  function save() {
    writeState(file, [...records.values()].filter(r => r.history.length).map(({id,preset,title,history,updatedAt}) =>
      ({id,preset,title,history,updatedAt})))
  }
  function put(table, id, value) {
    if (!id || table.has(id)) throw Error('DSH_DUPLICATE')
    table.set(id, value)
    return () => table.delete(id)
  }
  function emit(name, ...data) {
    for (const fn of listeners.get(name) ?? []) fn(...data)
  }
  const text = msg => msg.content.filter(p => p.type === 'text').map(p => p.text).join('')
  const asMessage = ({type,data}) => {
    const m = type === 'user/message' ? data : data.message
    return {role:m.role, content:text(m)}
  }
  function system(preset) {
    const config = presets.get(preset)?.plugins?.find(p => p.id === 'persona')?.config
    if (!config?.complete) throw Error('DSH_PRESET')
    return config.prefix.replace(/\{\{(\w+)\}\}/g, (_, key) => variables.get(key)?.({}) ?? '')
  }
  function attach(record) {
    const {id, preset, history} = record
    const session = {
      id, header:{id,cwd:workspace.path,agentPreset:preset},
      get seq() { return history.length },
      eventAt: i => history[i],
    }
    const event = (type,data) => emit('session/event',session,{type,data})
    const agent = {
      id, session, status:'idle',
      // Island agents have no tools by construction. An owner tool registry
      // cannot be reached through an agent, including after late registration.
      ctx:{ tools:{ restrict({allow = []}) {
        if (allow.length) throw Error('DSH_NO_TOWN_TOOLS')
        return () => {}
      } } },
      followup(message) {
        lifetime.throwIfAborted()
        if (!records.has(id) || agent.status !== 'idle') throw Error('DSH_SESSION_BUSY')
        if (message.role !== 'user' || !Array.isArray(message.content) ||
            (message.source?.kind !== 'fishbowl-town' && message.source?.plugin !== 'fishbowl-town')) {
          throw Error('DSH_NOT_TOWN_MESSAGE')
        }
        agent.status = 'running'
        const ctl = record.current = new AbortController()
        const call = scope.getStore()
        const signal = AbortSignal.any([lifetime, ctl.signal, call.signal])
        const task = run(message, call.context, signal)
        active.add(task)
        task.then(() => active.delete(task), () => active.delete(task))
      },
    }

    async function run(message, context, signal) {
      let reason = {kind:'error',message:'MODEL_UNAVAILABLE'}
      const turn = history.length / 2 + 1
      try {
        signal.throwIfAborted()
        const user = {...message, turn}
        event('user/message',user)
        event('turn/start',{turn})
        if (context?.mode !== 'active') throw Error('DSH_MODEL_OFF')
        const messages = [{role:'system',content:system(preset)}, ...history.map(asMessage),
          {role:'user',content:text(user)}]
        const {slot = 'news', turnId = '', kind = slot, format = 'text'} = context ?? {}
        const result = await request('model', {slot,turnId,kind,format,sessionId:id,messages},signal)
        signal.throwIfAborted()
        if (result?.blocked === true) {
          reason = {kind:'error',message:'MODEL_POLICY'}
          return
        }
        if (typeof result?.text !== 'string') throw Error('DSH_BAD_MODEL_RESPONSE')
        const data = {turn, message:{role:'assistant',content:[{type:'text',text:result.text}]}}
        if (result.usage) data.usage = result.usage
        if (result.model) data.model = result.model
        history.push({type:'user/message',data:user},{type:'assistant/message',data})
        record.updatedAt = Date.now()
        save()
        event('assistant/message',data)
        reason = {kind:'completed'}
      } catch {
        if (signal.aborted) reason = {kind:'cancelled'}
      } finally {
        agent.status = 'idle'
        record.current = null
        event('turn/end',{turn,reason})
      }
    }
    record.agent = agent
    records.set(id,record)
  }

  // Restore only complete town turns still held by the plugin. A missing
  // session is rotated through dsh-brain's regular recovery path.
  const liveIds = new Set(Object.values(state.sessions ?? {}).map(r => r?.sid))
  const previous = readState(file,true)
  if (Array.isArray(previous)) for (const r of previous) {
    if (!liveIds.has(r?.id) || r.id === ownerSid || !r.id.startsWith('town-') ||
        !Array.isArray(r.history) || r.history.length % 2 ||
        !r.history.every((e,i) => i%2 ? e.type === 'assistant/message' :
          e.type === 'user/message' && e.data?.source?.kind === 'fishbowl-town')) continue
    attach(r)
  }
  function get(sid) { return sid === ownerSid ? owner : records.get(sid)?.agent }
  const ctx = {
    get: name => ctx[name],
    on(name,fn) {
      if (!listeners.has(name)) listeners.set(name,new Set())
      listeners.get(name).add(fn)
      return () => listeners.get(name)?.delete(fn)
    },
    effect(fn) {
      const off = fn()
      if (typeof off === 'function') disposers.push(off)
    },
    systemPrompt:{variable:(name,fn) => put(variables,name,fn)},
    agentPresets:{register:preset => put(presets,preset.id,preset)},
    tools:{register(def) {
      if (typeof def.execute !== 'function' || typeof def.output?.render !== 'function' || !def.parameters)
        throw Error('DSH_TOOL_CONTRACT')
      return put(tools,def.name,def)
    }},
    commands:{register:def => put(commands,def.name,def)},
    agents:{get},
    workspaceRegistry:{
      list:() => [workspace],
      get archivedSessionIds() { return [...archive] },
      async archiveSession(sid) {
        if (sid === ownerSid || !records.has(sid)) return
        records.get(sid).current?.abort()
        records.delete(sid)
        archive.add(sid)
        save()
      },
    },
    sessionController:{
      async create({workspaceId,agentPreset}) {
        if (workspaceId !== workspace.id || !presets.has(agentPreset)) throw Error('DSH_ROOM')
        const id = 'town-' + randomUUID()
        attach({id,preset:agentPreset,title:'',history:[],updatedAt:Date.now()})
        return {sessionId:id,agentPreset}
      },
      async list() {
        return { items:[...records.values()].map(({id,updatedAt,history,agent,title}) => ({
          sessionId:id,updatedAt,blank:!history.length,running:agent.status === 'running',
          agentAvailable:true, projections:{kind:'cached',asOfSeq:history.length,values:{title}},
        })) }
      },
      async rename({sessionId,title}) {
        const r = records.get(sessionId)
        if (!r) throw Error('DSH_SESSION')
        r.title = title
        return {title,seq:r.history.length}
      },
      async resolveAgent(sid) { return get(sid) ? {agent:get(sid)} : {error:{message:'DSH_SESSION'}} },
      cancel({sessionId}) {
        const ctl = records.get(sessionId)?.current
        ctl?.abort()
        return {accepted:!!ctl}
      },
    },
  }
  async function close() {
    for (const fn of disposers.reverse()) await fn()
    await Promise.allSettled([...active])
    emit('dispose')
    listeners.clear()
  }
  return {ctx,owner,tools,close}
}
