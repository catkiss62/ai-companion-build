import { createHash } from 'node:crypto'

// /agency may only acknowledge a wake-up, without giving us the turn id.
// Follow the very same journal entry the official runner takes into a turn.
// This local correlation tag never goes into a model prompt or HTTP payload.
function tripTag(state) {
  const w = state?.ownerWish
  if (!w?.ts || !w.text || w.st === 'blocked' || Date.now() - w.ts > 6 * 3600000) return
  return createHash('sha256').update(JSON.stringify([w.ts,w.text,w.own,w.owner])).digest('hex')
}

// Keep the real runner's scheduling, polling, prompts, retries and answers.
// Each new run gets a fresh AbortController because upstream stop is terminal.
export function lifecycle({scope, lifetime, peers, config, request, isServiceTurn}) {
  let mode = 'passive', runner, build, current, syncTimer, syncing, live, findPeer
  const turns = new Map()
  let journalState, journal
  const calls = new Set()
  // An owner go writes the journal before asking for an agency turn. The
  // upstream runner also asks once on first connection. Only that optional
  // startup pull can yield here; never fabricate a receipt, merge two owner
  // actions, or swallow the plugin's separate wish/reconnect retries.
  const ownerGoes = new Set()
  let ownerWakeUntil = 0
  let lastAgency = 0
  async function ownerGo(execute) {
    const work = execute()
    ownerGoes.add(work)
    try { return await work } finally { ownerGoes.delete(work) }
  }
  function runnerClient(client, pending, signal) {
    if (typeof client.agency !== 'function') return client
    return Object.create(client, {agency:{value: async () => {
      if (pending || Date.now() < ownerWakeUntil) return
      // A status lookup may still be running before journal.wish(). Let
      // owner dispatch finish first. Failed/disconnected calls leave the
      // first-connect request available, including the official retry.
      while (ownerGoes.size) await Promise.allSettled([...ownerGoes])
      if (signal.aborted || Date.now() < ownerWakeUntil) return
      return client.agency()
    }}})
  }
  // The runner advances its own cursor before processing individual events.
  // Acknowledge the device page only after the final synchronous journal pass.
  const lastEvent = new WeakMap()
  let change = Promise.resolve()
  const background = () => ({signal:current.signal,context:{source:'runner',owner:false,mode}})
  function track(task) {
    calls.add(task)
    const done = () => calls.delete(task)
    task.then(done,done)
    return task
  }
  function notify(method,data,signal) {
    queueMicrotask(() => {
      if (!signal.aborted) track(request(method,data,signal).catch(()=>{}))
    })
  }
  function observedJournal(original, signal) {
    if (typeof original?.held !== 'function') return original
    // Only the official runner decides whether a hold was applied. Keep
    // its own journal and notification text private to the plugin.
    return Object.create(original, {
      held:{value(...args) {
        const result = original.held(...args)
        notify('journalHeld',{},signal)
        return result
      }},
    })
  }
  function callForTurn(turnId,slot) {
    const prev = scope.getStore()
    prev?.signal?.throwIfAborted()
    if (mode !== 'active' || !current || prev?.context?.owner) throw Error('DSH_RUNNER_STOPPED')
    const info = turns.get(turnId)
    return {signal:current.signal,context:{source:'turn',owner:false,mode,turnId,slot,
      // Local model context only. Don't pass owner text, or a correlation tag, to this call.
      ...(slot === 'agency' && info?.tripTag ? {pendingWish:true} : {}),
      ...(info?.service ? {serviceTurn:true} : {}),
      ...(!slot && info?.asked && !info.service && info.tripTag ? {tripTag: info.tripTag} : {}),
      kind:info?.kind ?? slot,format:info?.format ?? 'text'}}
  }
  const hooks = {
    // Upstream logging includes journal excerpts, even when credentials are
    // masked. Production diagnostics are produced by the typed Dart bridge.
    createLogger: make => () => make({log(){}}),
    // Only the authorized quote for this invocation is visible to the original
    // consent implementation. No previous owner speech is replayed.
    createCobuild: make => options => make({
      ...options, ownerWords:{
        observe(sid,text) { scope.getStore()?.approval?.observe(sid,text) },
        latest(sid) { return scope.getStore()?.approval?.latest(sid) },
      },
    }),
    createTownClient: make => options => {
      const client = make(options)
      for (const [method,fn] of Object.entries(client)) {
        if (typeof fn !== 'function' || method === 'currentBase' || method === 'islePicUrl') continue
        client[method] = async (...args) => {
          lifetime.throwIfAborted()
          const caller = scope.getStore()
          caller?.signal?.throwIfAborted()
          const owner = caller?.context?.owner === true
          const isEvent = mode === 'sync' && method === 'events'
          // No startup settings sync. The user controls rest & wake on Android.
          if (!owner && (method === 'settings' || (mode !== 'active' && !isEvent))) {
            throw Object.assign(Error('DSH_NOT_RUNNING'), {code:'ABORTED'})
          }
          // An appointment check is an optional, cancellable request from
          // the background lease. It has no owner privileges or trip tag.
          const meeting = method === 'agency' && caller?.context?.source === 'meetingWake'
          const job = owner ? caller : meeting ? {...background(),__origin:caller.__origin,
            signal:AbortSignal.any([current.signal,caller.signal])} :
            (method === 'answer' || method === 'isleRead') ? callForTurn(args[0]) : background()
          if (method === 'agency') lastAgency = Date.now()
          if (owner && method === 'agency') job.context.tripTag = tripTag(journalState)
          const operation = scope.run(job, async () => {
            const response = await fn(...args)
            job.signal.throwIfAborted()
            if (method === 'events' && Array.isArray(response?.items) && response.next != null) {
              const last = response.items.at(-1)
              if (last && typeof last === 'object') lastEvent.set(last,response.next)
            }
            peers.observe(method,response,args)
            return response
          })
          if (owner && method === 'agency') {
            // Town accepts at most one wake per minute. Respect an explicit
            // retry-after instead when the owner's request was rate limited.
            try {
              const response = await operation
              if (response?.ok) ownerWakeUntil = Date.now() + 60_000
              return response
            } catch (error) {
              if (error?.code === 'TOWN_RATE_LIMITED')
                ownerWakeUntil = Date.now() + (Number(error.retryAfter) || 60) * 1000
              throw error
            }
          }
          return owner ? operation : track(operation)
        }
      }
      return client
    },
    createExtras: make => options => {
      const extras = make(options)
      live = options.live
      // The plugin's resolver remains authoritative. Record its result for
      // the owner dispatch, then consult local visit/inbox evidence on a miss.
      const original = extras.fishByName.bind(extras)
      findPeer = name => peers.find(options.live()?.client, name, original, config.extendContacts !== false)
      extras.fishByName = findPeer
      return extras
    },
    createDshBrain: make => options => {
      const brain = make(options)
      const ask = brain.ask
      brain.ask = async (slot,text,opts) => {
        const data = callForTurn(opts?.turnId,slot)
        if (slot === 'agency' && turns.has(opts?.turnId)) turns.get(opts.turnId).asked = true
        return track(scope.run(data, () => ask(slot,text,opts)))
      }
      return brain
    },
    createRunner: make => options => {
      journalState = options.state
      journal = options.journal
      build = pending => make({
        ...options,
        client:runnerClient(options.client, pending, current.signal),
        journal:observedJournal(journal,current.signal),
        // Android stages the picture manifest with the event cursor and
        // imports via client.paintFile. Do not also write a desktop copy.
        savePicture: null,
        onEvent(item) {
          options.onEvent?.(item)
          if (lastEvent.has(item)) {
            const cursor = lastEvent.get(item)
            lastEvent.delete(item)
            notify('eventsCommitted',{cursor},current.signal)
          }
        },
        onTurn(t) {
          // Match the upstream journal. A service turn preserves the pending
          // wish, so its receipt cannot claim the owner's local trip either.
          turns.set(t.turn_id,{kind:t.kind,format:t.packet?.reply?.format === 'text' ? 'text' : 'json',
            service:isServiceTurn(t),
            tripTag:t.kind === 'agency' ? tripTag(journalState) : undefined})
          if (turns.size > 512) turns.delete(turns.keys().next().value)
          options.onTurn?.(t)
        },
      })
      return {
        // apply() requests start immediately. Only the app's elected background
        // owner can put this host into sync or active mode.
        start() {},
        stop: () => setMode('passive'),
        pause: ms => runner?.pause(ms),
        get stats() { return runner?.stats ?? {} },
        get recent() { return runner?.recent ?? [] },
      }
    },
  }
  // Optional compatibility with autonomous phone replies. Upstream normally
  // strips outgoing agency messages and saves them for the main chat. Keeping
  // the original answer avoids a second dispatch and a false phoneWant entry.
  if (config.agencyDirectReply !== false) {
    hooks.takePhone = original => (kind,answer,names) => kind === 'agency'
      ? {clean:answer,wants:[]} : original(kind,answer,names)
    hooks.buildTurnPrompt = original => (turn,opts) => {
      const prompt = original(turn,opts)
      return turn.kind === 'agency' ? prompt +
        '\n【本机私信设置】本回合可直接回复鲸遇私信，覆盖上面留给主聊天回复的默认设置。只在岛服提供了相应对象和字段、且你想回复时按材料填写 phone。只交本回合一次，不重复委托。' : prompt
    }
  }
  function setMode(next, ownerWakePending = false) {
    async function transition() {
      if (!['active','passive','sync'].includes(next)) throw Error('DSH_MODE')
      if (mode === next) return
      mode = 'passive'
      clearTimeout(syncTimer)
      current?.abort()
      await runner?.stop()
      await Promise.allSettled([...calls,syncing])
      turns.clear()
      runner = current = syncing = undefined
      if (next === 'passive') return
      lifetime.throwIfAborted()
      if (!build) throw Error('DSH_RUNNER_UNAVAILABLE')
      mode = next
      current = new AbortController()
      const task = background()
      lifetime.addEventListener('abort', () => current?.abort(), {once:true, signal:current.signal})
      scope.run(task, () => {
        runner = build(ownerWakePending)
        if (next === 'active') runner.start()
        else {
          const sync = async () => {
            try { await runner.eventsOnce() } finally {
              if (!task.signal.aborted)
                syncTimer = setTimeout(run, (config.eventsEverySeconds ?? 60) * 1000)
            }
          }
          function run() { syncing = sync().catch(() => {}) }
          run()
        }
      })
    }
    change = change.catch(() => {}).then(transition)
    return change
  }
  return {
    hooks,setMode,ownerGo,ready:() => !!build,
    async meetingWake() {
      if (mode !== 'active' || !current || current.signal.aborted ||
          ownerGoes.size || Date.now() < Math.max(ownerWakeUntil,lastAgency + 60_000) ||
          journal?.pendingWish()) return {ok:false,skipped:true}
      const response = await live().client.agency()
      return {ok:response?.ok === true}
    },
    // Read the official journal after a local write. No rule text or owner
    // words are copied into the transport diagnostics.
    rulesSnapshot() {
      if (!journal) throw Error('DSH_INCOMPLETE')
      return {text:journal.rules(),hold:journal.holds()}
    },
    rulesSaved(args,rulesMax) {
      if (!journal || !args) return false
      let wrote = false
      const text = typeof args.text === 'string' ? args.text.trim() : ''
      if (args.clear === true || text) {
        const actual = journal.rules?.()
        if (args.clear === true ? actual !== '' :
            !actual || actual !== text.slice(0, rulesMax)) return false
        wrote = true
      }
      if (Array.isArray(args.hold)) {
        if (typeof journal.holds !== 'function') return false
        const actual = new Set(journal.holds())
        if (actual.size !== new Set(args.hold).size ||
            !args.hold.every(kind => actual.has(kind))) return false
        wrote = true
      }
      return wrote
    },
    phone:() => live().client.phone(),
    cancelMeeting:(to,cancel_meet) => live().client.phoneSend({to,cancel_meet}),
    resolvePeer:name => findPeer(name),
    photoRate:({orderId,score}) => live().client.photoRate({orderId,score}),
    paintFile:({orderId,n,part}) => live().client.paintFile(orderId,n,part),
  }
}
