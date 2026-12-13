// Offline process harness. The only peer is a Dart test process with MockClient.
import { attach } from '../../island_host/transport.mjs'
import { fileURLToPath } from 'node:url'
const vendorDir = fileURLToPath(new URL('../../vendor/fishbowl-dsh/',import.meta.url))
process.env.DSH_HOME = process.env.HOME = process.argv[2]
console.log = console.warn = console.error = () => {}
attach(process.stdin,process.stdout,{vendorDir,stateDir:process.argv[2],onEnd:()=>process.exit(0)})
