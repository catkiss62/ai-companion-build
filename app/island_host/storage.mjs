import { readFileSync, renameSync, writeFileSync } from './files.mjs'

export function readState(file, optional = false) {
  try { return JSON.parse(readFileSync(file, 'utf8')) ?? {} }
  catch (e) {
    if (e.code === 'ENOENT' || optional && e instanceof SyntaxError) return {}
    throw new Error('DSH_STATE_INVALID')
  }
}

export function writeState(file, data) {
  writeFileSync(file + '.next', JSON.stringify(data), {mode:0o600})
  renameSync(file + '.next', file)
}
