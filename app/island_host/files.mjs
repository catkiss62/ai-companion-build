// Storage capability for the packaged plugin's named node:fs imports. This
// restricts the signed bundle's existing I/O APIs. It is not a JS sandbox.
import { AsyncLocalStorage } from 'node:async_hooks'
import * as fs from 'node:fs'
import { dirname, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const roots = new AsyncLocalStorage()
const denied = () => { throw Error('DSH_FILE_OUTSIDE_WORKSPACE') }
export function workspaceFiles(stateDir,vendorDir) {
  const root = {home:resolve(stateDir),vendor:fs.realpathSync(vendorDir),handles:new Set(),closed:false}
  return {
    run:fn => roots.run(root,fn),
    dispose() {
      root.closed = true
      for (const fd of root.handles) fs.closeSync(fd)
      root.handles.clear()
    },
  }
}
function active() {
  const root = roots.getStore()
  return !root || root.closed ? denied() : root
}
function path(file,write = false) {
  const {home,vendor} = active()
  const name = resolve(file instanceof URL ? fileURLToPath(file) : file)
  const allowed = [home,...(write ? [] : [vendor])].find(r => name === r || name.startsWith(r+sep))
  if (!allowed || fs.lstatSync(allowed,{throwIfNoEntry:false})?.isSymbolicLink()) denied()
  // The extractor owns both roots. Reject linked descendants, including a
  // dangling symlink or a link under a not-yet-created path.
  for (let p=name;p!==allowed;p=dirname(p)) {
    if (fs.lstatSync(p,{throwIfNoEntry:false})?.isSymbolicLink()) denied()
  }
  return name
}
export const readFileSync = (file,...rest) => fs.readFileSync(path(file),...rest)
export const readdirSync = (file,...rest) => fs.readdirSync(path(file),...rest)
export const statSync = (file,...rest) => fs.statSync(path(file),...rest)
export const existsSync = file => {
  try { return fs.existsSync(path(file)) } catch { return false }
}
export const realpathSync = file => fs.realpathSync.native(path(file))
realpathSync.native = realpathSync
export const writeFileSync = (file,...rest) => fs.writeFileSync(path(file,true),...rest)
export const chmodSync = (file,...rest) => fs.chmodSync(path(file,true),...rest)
export const mkdirSync = (file,...rest) => fs.mkdirSync(path(file,true),...rest)
export const rmSync = (file,...rest) => fs.rmSync(path(file,true),...rest)
export const renameSync = (from,to) => fs.renameSync(path(from,true),path(to,true))
export const copyFileSync = (from,to) => fs.copyFileSync(path(from),path(to,true))
export function openSync(file,flags) {
  if (flags !== 'r') denied()
  const fd = fs.openSync(path(file),'r')
  active().handles.add(fd)
  return fd
}
export function readSync(fd,...args) {
  if (!active().handles.has(fd)) denied()
  return fs.readSync(fd,...args)
}
export function closeSync(fd) {
  if (!active().handles.delete(fd)) denied()
  fs.closeSync(fd)
}
