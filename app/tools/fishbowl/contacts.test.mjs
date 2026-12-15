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
const vendorDir = process.env.ISLAND_TEST_BASE || join(import.meta.dirname,'../../vendor/fishbowl-dsh')

function fixture(t,pages={}) {
  const dir = mkdtempSync(join(tmpdir(),'island-peers-'))
  const files = workspaceFiles(dir,join(import.meta.dirname,'../../vendor/fishbowl-dsh'))
  const scope = new AsyncLocalStorage()
  t.after(()=>{ files.dispose(); rmSync(dir,{force:true,recursive:true}) })
  const load = (fishId=self.fish_id) => files.run(()=>contacts({dir,fishId,scope}))
  let peers = load()
  const reads = []
  const observe = (...args) => files.run(()=>peers.observe(...args))
  const sender = page => {
    const call = {readingInbox:true}
    scope.run(call,()=>observe('phone',page))
    return call.inboxPeer
  }
  const client = Object.fromEntries(['bonds','phone','record','lobby','visitList'].map(k=>
    [k,async()=>{reads.push(k);const page=pages[k] ?? {}; observe(k,page);return page}]))
  const find = async (name,owner=true,context={owner}) => files.run(()=>scope.run(
    {signal:new AbortController().signal,context},()=>peers.find(client,name)))
  return {observe,find,reads,sender,reload:fishId=>{peers=load(fishId)},
    saved:()=>readFileSync(join(dir,'peers.json'),'utf8')}
}

test('single-read inbox proof excludes quoted text, self, groups and conflicting IDs',t=>{
  const f=fixture(t)
  const row={...dm,with:[p],messages:[from,{from:self}]}
  const page={threads:[row]}
  assert.deepEqual(f.sender(page),p)
  assert.equal(f.sender({threads:[]}),undefined)
  assert.equal(f.sender({...page,stale:true}),undefined)
  assert.equal(f.sender({...page,fish_id:'other'}),undefined)
  for (const change of [
    {with:[q]}, {with:[p,q]}, {kind:'group'}, {messages:[{from:self}]},
    {messages:[{...from,to:q.fish_id}]}, {messages:[{...from,stale:true}]},
    {messages:[{name:p.name,text:from.text}]}, {messages:[from,{from:q}]},
  ]) {
    assert.equal(f.sender({threads:[{...row,...change}]}),undefined)
  }
})

for (const [label,row] of [
  ['DSH numeric sender',{from:p.fish_id,name:p.name}],
  ['typed sender',{from:p}],
  ['resident speaker',{from:{...p,role:'resident'}}],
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
    assert.deepEqual(await f.find('秋天'),p)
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
    {from:{...p,kind:'system'}},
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
  assert.deepEqual(await f.find(q.name),q)
  const other = {name:'萤火',fish_id:'f_other',text:'你好'}
  f.observe('visitLines',{visit:{...visit,state:'declined'},dialogue:[other]},['v_1'])
  f.observe('visitLines',{visit,dialogue:[other]},['v_wrong'])
  assert.equal(await f.find(other.name),null)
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

test('DSH full-name spelling variants use a unique verified ID and preserve the requested spelling on the wire',async t=>{
  const peer = {fish_id:'fish_Sea-7', name:'秋天・Blue Rain'}
  const f=fixture(t,{bonds:{friends:[{...peer,friend:false}]}})
  for (const form of ['秋天·blue rain','秋天BlueRain','「秋天_Blue-rain」','FISH-sea_7']) {
    const context={owner:true}
    assert.deepEqual(await f.find(form,true,context),peer)
    assert.deepEqual(context.recipients,[{fish_id:peer.fish_id,name:form,source:'bonds'}])
  }
  assert.deepEqual(await f.find('blue'),peer)
  assert.equal(await f.find('fish_Sea'),null)
  assert.equal(await f.find(' · - ・ _ '),null)
})

test('exact complete names win and folded collisions are never guessed',async t=>{
  const f=fixture(t)
  const a={...p,name:'云朵·A'}
  const b={...q,name:'云朵-a'}
  f.observe('visitList',{visits:[{...visit,with:[a,b]}]})
  assert.deepEqual(await f.find(a.name),a)
  assert.deepEqual(await f.find(b.name),b)
  assert.deepEqual(await f.find('F-ONE'),a)
  assert.equal(await f.find('云朵A'),null)
  assert.equal(await f.find('云朵'),null)
})

test('an exact name from the current directory outranks a near spelling in a past visit',async t=>{
  const current = {...p,name:'荔枝Blue'}
  const f = fixture(t,{lobby:{fish:[current]}})
  f.observe('visitList',{visits:[{...visit,with:{...q,name:'荔枝·Blue'}}]})
  assert.deepEqual(await f.find(current.name),current)
})

test('shorter nicknames work for a single nonfriend but not a stale or ambiguous match',async t=>{
  const f=fixture(t,{bonds:{friends:[{...p,friend:false}]}})
  assert.deepEqual(await f.find('秋天'),p)
  f.observe('visitList',{visits:[{...visit,with:{...q,name:'秋天的云'}}]})
  assert.equal(await f.find('秋天'),null)
  const stale=fixture(t,{bonds:{stale:true,friends:[p]}})
  assert.equal(await stale.find('秋天'),null)
})

test('official DSH lookup and phone dispatch agree on unique aliases for both friends and lobby users',async t=>{
  const [{createExtras},{createSocialServe}] = await Promise.all([
    import(join(vendorDir,'lib/extras.js')),import(join(vendorDir,'lib/social-tools.js')),
  ])
  const friend = {...p,name:'云间·Blue Rain',friend:true}
  const pages = {bonds:{friends:[friend]},lobby:{fish:[{...q,friend:false}]}}
  const f = fixture(t,pages)
  const sent = []
  const client = {
    bonds:async()=>pages.bonds,lobby:async()=>pages.lobby,
    phoneSend:async body=>{sent.push(body);return {ok:true,outcome:'sent'}},
  }
  const live = () => ({client})
  const official = createExtras({live,stateDir:tmpdir()})
  const social = createSocialServe({live,extras:{fishByName:name=>f.find(name)}})
  const text = '周末见'
  for (const to of ['云间-BlueRain','F_ONE','blue rain','朵']) {
    const match = await official.fishByName(to)
    assert.equal(match.fish_id,to==='朵'?q.fish_id:friend.fish_id)
    await social.act({do:'phone',to,text})
    assert.deepEqual(sent.pop(),{to:match.fish_id,text})
  }
  await social.act({do:'phone',to:'云',text})
  assert.deepEqual(sent,[])
})


test('typed residents and new ID formats remain addressable after restart',async t=>{
  const f=fixture(t)
  const typed={fish_id:'npc:岛/08',name:'梅'}
  f.observe('visitList',{visits:[{...visit,with:{...typed,is_resident:true}}]})
  f.observe('phone',{contacts:[{fish_id:413,name:'苏苏',role:'resident'}]})
  f.reload()
  assert.deepEqual(await f.find('梅'),typed)
  assert.deepEqual(await f.find('苏苏'),{fish_id:'413',name:'苏苏'})
  assert.equal(await f.find('不存在'),null)
})
