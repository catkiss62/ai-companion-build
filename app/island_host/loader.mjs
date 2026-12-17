// The vendor directory is immutable. Resolve only named, imported interfaces,
// never load rewritten vendor source. Each apply receives its own closures.
import { registerHooks } from 'node:module'
import { realpathSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { randomUUID } from 'node:crypto'
import { join } from 'node:path'

const installing = new Map()
export function install(token, name, factory) {
  const adapt = installing.get(token)?.[name]
  if (typeof adapt !== 'function' || typeof factory !== 'function') throw Error('DSH_INTERFACE_CHANGED')
  return adapt(factory)
}

const js = source => ({url:'data:text/javascript,' + encodeURIComponent(source), shortCircuit:true})
export async function loadPlugin(vendorDir, hooks) {
  const token = randomUUID()
  const lib = pathToFileURL(join(realpathSync(vendorDir),'lib') + '/').href
  const index = new URL('index.js?host=' + token, lib).href
  const runner = new URL('runner.js?host=' + token, lib).href
  const wrapped = new Set()
  const facade = (url, ...names) => {
    const ref = JSON.stringify(url)
    return js(`export * from ${ref}; import * as upstream from ${ref};
       import { install } from ${JSON.stringify(import.meta.url)};
       ${names.map(name => {
         wrapped.add(name)
         return `export const ${name}=install('${token}','${name}',upstream.${name});`
       }).join('\n')}`)
  }
  installing.set(token,hooks)
  const registration = registerHooks({
    resolve(spec, context, next) {
      const from = context.parentURL ?? ''
      if (from.startsWith(lib)) {
        // Android has no Blender and no process or native network capability
        // for the plugin. Outgoing traffic must use the transport fetch bridge.
        if (spec === 'node:child_process') return js("export function spawn(){throw Error('NO_CHILD_PROCESS')}")
        if (spec === 'node:fs') return {url:new URL('./files.mjs',import.meta.url).href,shortCircuit:true}
        if (['node:crypto','node:path','node:url','node:os'].includes(spec)) return next(spec,context)
        // Includes optional desktop @deepseek-ai/schemastery. Any future
        // transport, execution or native dependency requires a bundle review.
        if (!spec.startsWith('./') || !new URL(spec,from).href.startsWith(lib)) throw Error('DSH_MODULE_NOT_AVAILABLE')
      }
      if (from === index) {
        switch (spec) {
          case './runner.js': return facade(runner,'createRunner')
          case './extras.js': return facade(new URL(spec,lib).href,'createExtras')
          case './dsh-brain.js': return facade(new URL(spec,lib).href,'createDshBrain')
          case './cobuild.js': return facade(new URL(spec,lib).href,'createCobuild')
          case './town-client.js': return facade(new URL(spec,lib).href,'createTownClient')
          case './redact.js': return facade(new URL(spec,lib).href,'createLogger')
        }
      }
      if (from === runner && spec === './prompt.js' && hooks.takePhone)
        return facade(new URL(spec,lib).href,'takePhone','buildTurnPrompt')
      return next(spec,context)
    },
  })
  try {
    const [plugin, isle, cobuild, journal, decide] = await Promise.all([
      import(index), import(new URL('isle-tools.js',lib)), import(new URL('cobuild.js',lib)),
      import(new URL('journal.js',lib)), import(new URL('chat-decide.js',lib)),
    ])
    if (Object.keys(hooks).some(name => !wrapped.has(name))) throw Error('DSH_HOST_HOOK_MISSING')
    return { plugin, isle, cobuild, rulesMax:journal.RULES_MAX, isServiceTurn:decide.isServiceTurn,
      release:() => registration.deregister() }
  } catch (e) {
    registration.deregister()
    throw e
  } finally { installing.delete(token) }
}
