import { Socket } from 'node:net'
import { fileURLToPath } from 'node:url'
import { isAbsolute } from 'node:path'
import { attach } from './transport.mjs'

const fd = Number(process.argv[2])
const stateDir = process.argv[3]
if (!Number.isInteger(fd) || fd < 3 || !isAbsolute(stateDir)) throw new Error('fishbowl_boot')
const socket = new Socket({fd, readable:true, writable:true})
const vendorDir = fileURLToPath(new URL('../vendor/fishbowl-dsh/',import.meta.url))
attach(socket, socket, {vendorDir, stateDir, onEnd:() => process.exit(0)})
