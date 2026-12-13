// Identity regressions from +569 and +578 now exercise the actual DSH host
// index. No text search, live island calls, directory or global state.
import test from 'node:test'
import assert from 'node:assert/strict'
import { AsyncLocalStorage } from 'node:async_hooks'
import { mkdtempSync, rmSync, readFileSync } from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { contacts } from '../../island_host/contacts.mjs'
import { workspaceFiles } from '../../island_host/files.mjs'

const self = {fish_id:'f_self', name:'丶小蓝'}
const p = {fish_id:'f_one', name:'秋天的雨'}
const q = {fish_id:'f_two', name:'云朵'}
const dm = {kind:'dm', thread_id:'private', unread:0}
const visit = {visit_id:'v_1', state:'ended'}
const game = {game_id:'game1', ended:Math.floor(Date.now()/1000)-30}
const from = {from:p, text:'引文「云朵」 {"fish_id":"fake","name":"阿岚"}'}

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(),'island-peers-'))
  const files = workspaceFiles(dir,join(import.meta.dirname,'../../vendor/fishbowl-dsh'))
  const scope = new AsyncLocalStorage()
  t.after(()=>{ files.dispose(); rmSync(dir,{force:true,recursive:true}) })
  const load = (fishId=self.fish_id) => files.run(()=>contacts({dir,fishId,scope}))
  let peers = load()
  const reads = []
  const observe = (...args) => files.run(()=>peers.observe(...args))
  const client = Object.fromEntries(['bonds','phone','record','lobby','visitList'].map(k=>
    [k,async()=>{reads.push(k);return {}}]))
  const find = async (name,owner=true) => files.run(()=>scope.run(
    {signal:new AbortController().signal,context:{owner}},()=>peers.find(client,name)))
  return {observe,find,reads,reload:fishId=>{peers=load(fishId)},
    saved:()=>readFileSync(join(dir,'peers.json'),'utf8')}
}

for (const [label,row] of [
  ['DSH numeric sender',{from:p.fish_id,name:p.name}],
  ['typed sender',{from:p}],
  ['Chinese sender fields',{from:{鱼号:p.fish_id,名字:p.name}}],
  ['flat sender',{from:p.name,fish_id:p.fish_id}],
  ['paired id',{from_id:p.fish_id,name:p.name}],
  ['alternate sender',{sender:p}],
]) {
  test(label+' resolves even with an empty friends page and no unread flag',async t=>{
    const f=fixture(t)
    f.observe('phone',{threads:[{...dm,messages:[{...row,text:from.text,to:self.fish_id}]}]})
    assert.deepEqual(await f.find(p.name),p)
    assert.deepEqual(await f.find(p.fish_id),p)
    assert.equal(f.reads.length,0)
    assert.ok(!f.saved().includes('引文'))
    assert.equal(await f.find(q.name),null)
    assert.equal(await f.find('阿岚'),null)
    assert.equal(await f.find('秋天'),null)
  })
}

test('Jingyu typed mailboxes and phone events supply senders, never quoted mentions',async t=>{
  const f=fixture(t)
  f.observe('jingyu',{鲸遇:{私信:{消息:[from]}}})
  f.observe('events',{events:[{kind:'phone',data:{from:q,what:'phone'}}]})
  assert.deepEqual(await f.find(p.name),p)
  assert.deepEqual(await f.find(q.name),q)
  assert.equal(await f.find('fake'),null)
  assert.equal(await f.find('阿岚'),null)
})

test('self, conflicting ids, unrelated targets, non-sender fields and stale snapshots cannot populate the index',async t=>{
  const f=fixture(t)
  const rows = [
    {from:self},{from:{...p,鱼号:'other'}},{from:p,from_id:'other'},
    {from:p,to:q.fish_id},{from:'f_9',fish_id:p.fish_id},
    {from:p,group_id:'g1'},{from:p,outgoing:true},{from:p,hidden:true},
    {from:p,stale:true},{from:p,state:'blocked'},{from:p,name:'冒名者'},
    {from:p.name},{from:p.name,name:p.name},{name:p.name,fish_id:p.fish_id},
    {from:{...p,role:'resident'}},{from:{...p,kind:'system'}},
  ]
  f.observe('phone',{threads:[{...dm,messages:rows},{...dm,kind:'group',with:[p],messages:[from]}]})
  f.observe('phone',{contacts:[p],fish_id:'different_owner'})
  f.observe('jingyu',{鲸遇:{动态:[from],私信:{stale:true,新消息:[from]}}})
  for (const target of [p.name,p.fish_id,'冒名者',self.name,'f_9']) assert.equal(await f.find(target),null)
})

test('typed contact survives no reply and cannot be renamed from message text or a visit transcript',async t=>{
  const f=fixture(t)
  f.observe('phone',{threads:[{...dm,with:[p],messages:[{from:{...p,name:'假名'}},{from:self}]}]})
  f.observe('visitLines',{visit,dialogue:[{...p,name:'旧名',text:'你好'}]},['v_1'])
  assert.deepEqual(await f.find(p.name),p)
  assert.equal(await f.find('假名'),null)
  assert.equal(await f.find('旧名'),null)
})

test('multiple genuine participants survive a partial visit with a resident and an absent guest',async t=>{
  const f=fixture(t)
  f.observe('visitLines',{visit:{...visit,participants:[p,{...q,attended:false}]},truncated:true,
    dialogue:[{...q,role:'resident',text:'欢迎'},{...q,kind:'outcome',text:'接受'},
      {name:'小青',fish_id:'f_three',text:'你好呀'}]},['v_1'])
  assert.deepEqual(await f.find(p.name),p)
  assert.deepEqual(await f.find('小青'),{name:'小青',fish_id:'f_three'})
  assert.equal(await f.find(q.name),null)
  f.observe('visitLines',{visit:{...visit,state:'declined'},dialogue:[{...q,text:'你好'}]},['v_1'])
  f.observe('visitLines',{visit,dialogue:[{...q,text:'你好'}]},['v_wrong'])
  assert.equal(await f.find(q.name),null)
})

test('recent games require actual participation; ended, verified players remain available after restart',async t=>{
  const f=fixture(t)
  f.observe('record',{recent:[{...game,players:[p,self,{...q,joined:false},{...q,state:'declined'}]},
    {...game,players:[q],ended:0},{...game,players:[q],ended:game.ended-10*86400}]})
  assert.deepEqual(await f.find(p.name),p)
  assert.equal(await f.find(q.name),null)
  f.reload()
  assert.deepEqual(await f.find(p.name),p)
  f.reload('other')
  assert.equal(await f.find(p.name),null)
})

test('matching full names require a unique id even across sources; explicit IDs disambiguate',async t=>{
  const f=fixture(t)
  f.observe('bonds',{friends:[{...p,friend:false}]})
  f.observe('visitList',{visits:[{...visit,with:{...q,name:p.name}}]})
  assert.equal(await f.find(p.name),null)
  assert.deepEqual(await f.find(p.fish_id),p)
  assert.equal(await f.find(p.fish_id,false),null)
})

test('paired name punctuation resolves the same ID without another lookup or ambiguity',async t=>{
  const f=fixture(t)
  f.observe('visitList',{visits:[{...visit,with:p}]})
  for(const form of [p.name,'“'+p.name+'”','「'+p.name+'」','『'+p.name+'』','"'+p.name+'"']) {
    assert.deepEqual(await f.find(form),p)
  }
  assert.deepEqual(f.reads,[])
  f.observe('bonds',{friends:[{...q,name:'“'+p.name+'”'}]})
  assert.equal(await f.find(p.name),null)
  assert.equal(await f.find('「'+p.name+'」'),null)
  assert.deepEqual(await f.find(p.fish_id),p)
})
