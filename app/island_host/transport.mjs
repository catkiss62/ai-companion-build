// One NDJSON peer per native service generation. No user material is logged.
import { AsyncLocalStorage } from 'node:async_hooks'
import { randomUUID } from 'node:crypto'
import { StringDecoder } from 'node:string_decoder'
import { syncBuiltinESMExports } from 'node:module'
import childProcess from 'node:child_process'

const frameLimit = 16 * 1024 * 1024
const fault = () => new Error('fishbowl_transport')
const abort = () => new DOMException('cancelled', 'AbortError')

export function installBridge(request, scope) {
  // Upstream cobuild imports spawn for desktop Blender. It cannot be used on
  // this host. The bundle audit checks imports on every upstream update.
  for (const op of ['exec','execFile','execFileSync','execSync','fork','spawn','spawnSync']) {
    childProcess[op] = () => { throw new Error('desktop_only') }
  }
  syncBuiltinESMExports()
  globalThis.fetch = async (input, init) => {
    const req = new Request(input, init)
    const parent = scope.getStore()?.signal
    const signal = parent ? AbortSignal.any([parent, req.signal]) : req.signal
    signal.throwIfAborted()
    const headers = {}
    for (const name of ['accept','user-agent','content-type']) {
      if (req.headers.has(name)) headers[name] = req.headers.get(name)
    }
    const wire = {url:req.url, method:req.method, headers,
      credential:req.headers.has('authorization')}
    if (req.body) wire.body = Buffer.from(await req.arrayBuffer()).toString('base64')
    const result = await request('fetch', wire, signal)
    signal.throwIfAborted()
    if (!result || result.abort) throw abort()
    // A local boundary must not look like a gateway/network fault to the
    // upstream client. The Dart caller retains the local rule, never a 403.
    const bytes = [204,205,304].includes(result.status) || req.method === 'HEAD'
      ? null : Buffer.from(result.body ?? '', 'base64')
    const chunks = [bytes]
    let stream = result.stream
    while (stream && bytes) {
      const more = await request('fetchChunk',{stream},signal)
      chunks.push(Buffer.from(more.body, 'base64'))
      stream = more.stream
    }
    return new Response(chunks.length === 1 ? bytes : Buffer.concat(chunks),
      {status:result.status, headers:result.headers})
  }
}

export function attach(reader, writer, {vendorDir, stateDir, factory, onEnd = () => {}}) {
  const scope = new AsyncLocalStorage()
  const outbound = new Map(), active = new Map()
  const prefix = 'n-' + randomUUID() + '-'
  let seq = 0, key, start, host, ended = false, tail = Promise.resolve()
  function send(packet) {
    const line = JSON.stringify(packet) + '\n'
    if (ended || Buffer.byteLength(line) > frameLimit || writer.destroyed) throw fault()
    writer.write(line, 'utf8')
  }
  function request(method, data, signal) {
    const ctx = scope.getStore() ?? {}
    const id = prefix + (++seq)
    return new Promise((resolve,reject) => {
      const stop = () => {
        if (!outbound.delete(id)) return
        try { send({type:'cancel',id}) } catch {}
        reject(abort())
      }
      if (signal?.aborted || ended) return reject(abort())
      const finish = (packet) => {
        signal?.removeEventListener('abort', stop)
        outbound.delete(id)
        if (packet.ok) resolve(packet.data)
        else reject(fault())
      }
      outbound.set(id, finish)
      signal?.addEventListener('abort', stop, {once:true})
      try {
        send({type:'request', id, method, data:{...data, __key:key,
          __origin:ctx.__origin, context:ctx.context ?? data.context ?? {}}})
      } catch { finish({ok:false}) }
    })
  }
  installBridge(request,scope)
  async function boot(data) {
    const createHost = factory ?? (await import('./host.mjs')).createHost
    const instance = await createHost({vendorDir,stateDir,request,scope})
    try {
      await instance.start({...data, mode:'passive'})
      host = instance
    } catch (error) {
      await instance.close().catch(() => {})
      throw error
    }
  }
  async function dispatch(method, data, signal) {
    if (!data.__key || (key && key !== data.__key)) throw fault()
    if (method === 'start') {
      key = data.__key
      start ??= boot(data).catch(error => {start = null; throw error})
      await start
      return {}
    }
    if (!start) throw fault()
    await start
    signal.throwIfAborted()
    switch (method) {
      case 'tools': return {tools:await host.tools()}
      case 'invoke': return await host.invoke(data,signal)
      case 'paintFile': return await host.paintFile(data,signal)
      case 'rulesSnapshot': return await host.rulesSnapshot(data,signal)
      case 'photoRate': return await host.photoRate(data,signal)
      case 'resolvePeer': return await host.resolvePeer(data,signal)
      case 'meetingWake': return await host.meetingWake()
      case 'setMode':
      case 'close': {
        const work = tail.then(() => scope.run({}, async () => {
          signal.throwIfAborted()
          if (method === 'close') await host.close()
          else if (['active','sync','passive'].includes(data.mode)) await host.setMode(data.mode,data.ownerWakePending === true)
          else throw fault()
        }))
        tail = work.catch(() => {})
        await work
        return {}
      }
      default: throw fault()
    }
  }
  function consume(packet) {
    const {type,id,method,data} = packet
    if (typeof id !== 'string' || !id) throw fault()
    if (type === 'response') return outbound.get(id)?.(packet)
    if (type === 'cancel') return active.get(id)?.abort()
    if (type !== 'request' || active.has(id) || !data) throw fault()
    const ac = new AbortController()
    active.set(id,ac)
    const context = ['invoke','resolvePeer','paintFile','photoRate','rulesSnapshot'].includes(method) ? data.context : {source:method}
    const scoped = {context,__origin:data.__origin,signal:ac.signal}
    scope.run(scoped,() => dispatch(method,data,ac.signal))
      .then(result => send({type:'response',id,ok:true,data:result ?? {}}))
      .catch(() => {
        if (!ended) send({type:'response',id,ok:false,error:ac.signal.aborted ? 'fishbowl_cancelled' : 'fishbowl_host'})
      }).finally(() => active.delete(id)).catch(stop)
  }
  function stop() {
    if (ended) return
    ended = true
    for (const item of active.values()) item.abort()
    for (const item of outbound.values()) item({ok:false})
    Promise.resolve().then(() => host?.close()).catch(() => {}).finally(onEnd)
  }
  const decoder = new StringDecoder('utf8')
  let buffer = '', size = 0
  reader.on('data',chunk => {
    try {
      let pos = 0
      while (pos < chunk.length) {
        const end = chunk.indexOf(10,pos)
        const part = chunk.subarray(pos,end < 0 ? chunk.length : end)
        size += part.length
        if (size >= frameLimit) throw fault()
        buffer += decoder.write(part)
        if (end < 0) break
        if (buffer) consume(JSON.parse(buffer))
        buffer = ''
        size = 0
        pos = end+1
      }
    } catch { stop() }
  })
  reader.once('end',stop).once('error',stop).once('close',stop)
  if (writer !== reader) writer.once('error',stop)
  return stop
}
