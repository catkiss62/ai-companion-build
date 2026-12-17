import { registerMeetings } from './meetings.mjs'
import { createHash, randomUUID } from 'node:crypto'
import { basename, dirname, isAbsolute, join } from 'node:path'
import { contacts } from './contacts.mjs'
import { mkdirSync, workspaceFiles, readFileSync } from './files.mjs'
import { loadPlugin } from './loader.mjs'
import { lifecycle } from './runner.mjs'
import { sessions } from './sessions.mjs'
import { readState, writeState } from './storage.mjs'

// DSH used a declarative persona-only preset before upstream began
// registering it via apply(). Recognize that bundle contract, never execute
// arbitrary Cordis directives, plugin references, shell or file paths.
function installPersonaPreset(ctx, vendorDir) {
  const patch = readFileSync(join(vendorDir,'cordis.patch.yml'),'utf8')
  const lines = patch.split(/\r?\n/).map(l=>l.trim()).filter(l=>l && !l.startsWith('#'))
  const preset = lines.indexOf("name: '@deepseek-ai/dsh-agent-preset'")
  if (preset < 0) return
  const params = lines.slice(preset + 1)
  const persona = params.indexOf('plugins:')
  if (params[0] !== 'config:' || params[1] !== 'id: fishbowl-town' ||
      persona < 2 || params.slice(persona+1).join('\n') !== [
        '- id: persona', "name: '@deepseek-ai/dsh-persona'", 'config:',
        'prefix: "{{fishbowl_town_persona}}"', 'complete: true',
      ].join('\n')) throw Error('DSH_PRESET_CONTRACT_CHANGED')
  ctx.agentPresets.register({id:'fishbowl-town',plugins:[{
    id:'persona', name:'@deepseek-ai/dsh-persona',
    config:{prefix:'{{fishbowl_town_persona}}',complete:true},
  }]})
}

// On Android the host's private workspace is state/sha256(__key). This
// bootstrap runs before loading any plugin code. The old root is scoped to
// one synchronous read and is never granted to the plugin itself.
function inheritRules(stateDir, vendorDir, config, state, tag) {
  const source = config.ruleSource
  if (source == null || state.codeTag || state.herFishId) return
  const current = createHash('sha256').update(config.__key).digest('hex')
  if (basename(stateDir) !== current || !/^[a-f0-9]{64}$/.test(source) ||
      typeof source !== 'string' || source === current) throw Error('DSH_RULE_WORKSPACE')
  const oldHome = join(dirname(stateDir), source)
  const previous = workspaceFiles(oldHome, vendorDir)
  try {
    const old = previous.run(() => readState(join(oldHome,'fishbowl-town','state.json')))
    if (old.codeTag !== tag || old.herFishId !== config.fishId) return
    if (typeof old.townRules?.text === 'string' && old.townRules.text) {
      state.townRules = {text:old.townRules.text, ts:Number(old.townRules.ts) || 0}
    }
    if (Array.isArray(old.townHold)) {
      state.townHold = old.townHold.filter(name => name === 'spend' || name === 'promise')
    }
  } finally { previous.dispose() }
}

// One generation per Node service. The transport has already installed fetch
// before this module loads. No real credential or owner's chat is needed.
export function createHost({vendorDir,stateDir,scope,request}) {
  if (!isAbsolute(vendorDir) || !isAbsolute(stateDir)) throw Error('DSH_DIR')
  const controller = new AbortController(), lifetime = controller.signal
  const files = workspaceFiles(stateDir,vendorDir)
  let runtime, dsh, loaded, reserved, ready = false, stopping
  const active = new Set()
  function check() {
    lifetime.throwIfAborted()
    if (!ready) throw Error('DSH_NOT_STARTED')
  }
  async function start(config) {
    lifetime.throwIfAborted()
    if (dsh) throw Error('DSH_ALREADY_STARTED')
    const {ownerSid,code,fishId,name,persona,eventsAfter} = config
    if (!ownerSid || !fishId || !code?.startsWith('fbo_')) throw Error('DSH_BINDING')
    process.env.DSH_HOME = stateDir
    const dir = join(stateDir,'fishbowl-town')
    mkdirSync(dir,{recursive:true,mode:0o700})
    const file = join(dir,'state.json')
    const state = readState(file)
    const tag = createHash('sha256').update(code).digest('hex').slice(0,12)
    inheritRules(stateDir, vendorDir, config, state, tag)
    if ((state.codeTag && state.codeTag !== tag) || (state.herFishId && state.herFishId !== fishId))
      throw Error('DSH_CROSS_BINDING')
    state.codeTag = tag
    state.herFishId = fishId
    if (name) state.herName = name
    if (state.eventsAfter == null && eventsAfter != null) state.eventsAfter = eventsAfter
    writeState(file,state)
    // The single owner's binding is authoritative. Never inherit a previous
    // desktop profile, auto-discovered chat, or additional configured fish.
    writeState(join(dir,'settings.json'),{fish:[{id:'1',code,chatSid:ownerSid}]})
    const peers = contacts({dir,fishId,scope})
    runtime = lifecycle({scope,lifetime,peers,config,request,
      isServiceTurn:turn => loaded.isServiceTurn?.(turn) === true})
    dsh = sessions({dir,ownerSid,state,scope,request,lifetime})
    installPersonaPreset(dsh.ctx,vendorDir)
    loaded = await loadPlugin(vendorDir,runtime.hooks)
    const {plugin} = loaded
    reserved = plugin.SETUP_TOOL
    // The unmodified entry builds the tool definitions, journal and runner.
    scope.run({signal:lifetime,context:{source:'startup',owner:false}}, () => {
      plugin.apply(dsh.ctx,{
        checkLatest:false, persona:persona || '', bridgeChat:false, decideInChat:false,
        townBrief:false, tellMe:false, nightSummary:false, jingyuWhere:'own',
        pinSessions:[], workspaceOnTop:false, islePictures:false,
        quietHours:config.quietHours ?? '', wakeMinMinutes:config.wakeMinMinutes ?? 0,
        eventsEverySeconds:config.eventsEverySeconds ?? 60,
        ...(config.jingyuPerDay == null ? {} : {jingyuPerDay:config.jingyuPerDay}),
      })
    })
    if (!dsh.tools.size || !runtime.ready()) throw Error('DSH_INCOMPLETE')
    if (config.extendMeetings !== false) registerMeetings(dsh,runtime,scope,fishId)
    ready = true
    await runtime.setMode(config.mode ?? 'passive')
  }
  function tools() {
    check()
    // The app, not the model, owns setup and binding changes.
    return [...dsh.tools.values()].filter(t => t.name !== reserved)
      .map(({name,description,parameters}) => ({name,description,parameters}))
  }
  async function withOwner(data,signal,fn) {
    check()
    if (data.context?.owner !== true) throw Error('DSH_NOT_OWNER')
    const {ownerWords, ownerAt, ...context} = data.context
    const call = {
      __origin:data.__origin,
      context:{...context,recipients:[]},
      signal:AbortSignal.any(signal ? [signal,lifetime] : [lifetime]),
    }
    call.signal.throwIfAborted()
    const task = files.run(() => scope.run(call, () => fn(call)))
    active.add(task)
    try {
      const result = await task
      call.signal.throwIfAborted()
      return result
    } finally { active.delete(task) }
  }
  function resolvePeer(data,signal) {
    return withOwner(data,signal,async call => {
      call.checkReply = data.checkReply === true
      const peer = await runtime.resolvePeer(data.name)
      return peer ? {id:peer.fish_id,name:peer.name,
        ...(call.checkReply ? {otherNicknames:call.context.otherNicknames} : {})} : null
    })
  }
  function invoke(data,signal) {
    return withOwner(data,signal,async call => {
      const {name} = data
      let args = data.args ?? {}
      // These are private call-local inputs, never tool arguments or HTTP context.
      call.readingInbox = name === 'fishbowl_town_phone'
      if (name === 'fishbowl_town_friends' && args.do === 'phone') {
        call.checkReply = data.checkReply === true
      }
      const def = dsh.tools.get(name)
      if (!def || name === reserved) throw Error('DSH_UNKNOWN_TOOL')
      if (name === loaded.isle.ISLE_ACT) {
        const action = loaded.isle.worldOf(args)?.do
        const {ownerWords,ownerAt} = data.context
        const text = data.context.ownerApproval === true && typeof ownerWords === 'string' ? ownerWords : ''
        if (action === 'gallery_confirm' && text) {
          call.approval = loaded.cobuild.createOwnerWords()
          call.approval.observe(dsh.owner.id,text,ownerAt ?? Date.now())
        }
        if (action === 'sprite_set') args = {...args,owner_words:text}
      }
      const exec = {agent:dsh.owner, signal:call.signal, name, arguments:args,
        callId:call.context.effectId || randomUUID()}
      const value = name === 'fishbowl_town_go'
        ? await runtime.ownerGo(() => def.execute(args,exec))
        : await def.execute(args,exec)
      const parts = await def.output.render(args,value)
      const text = parts.filter(p => p.type === 'text').map(p => p.text).join('\n')
      const local = name === 'fishbowl_town_rules' && runtime.rulesSaved(args, loaded.rulesMax)
      return {text:call.lookupFailure ?? text, ...(local ? {journalSaved:true} : {}),
        ...(call.inboxPeer ? {inboxPeer:call.inboxPeer} : {})}
    })
  }
  function close() {
    stopping ??= (async () => {
      controller.abort()
      try {
        await runtime?.setMode('passive')
        await Promise.allSettled([...active])
        await dsh?.close()
      } finally {
        loaded?.release()
        files.dispose()
        ready = false
      }
    })()
    return stopping
  }
  // Explicit app UI actions only. Android verifies the purchased order and
  // checks the returned order, part and score. Never publish these as tools.
  return {
    tools,resolvePeer,invoke,
    start:config => files.run(() => start(config)),
    close:() => files.run(close),
    setMode(mode,pending) {check(); return files.run(() => runtime.setMode(mode,pending))},
    meetingWake() {check(); return files.run(() => runtime.meetingWake())},
    rulesSnapshot:(data,signal) => withOwner(data,signal,() => runtime.rulesSnapshot()),
    photoRate:(data,signal) => withOwner(data,signal,() => runtime.photoRate(data)),
    paintFile:(data,signal) => withOwner(data,signal,() => runtime.paintFile(data)),
  }
}
