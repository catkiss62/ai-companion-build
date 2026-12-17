// Desktop integration of the same entry, sessions, fetch adapter and runner.
// No user account, DNS or live island. Run: node --test tools/fishbowl/host.test.mjs
import test from 'node:test'
import assert from 'node:assert/strict'
import { AsyncLocalStorage } from 'node:async_hooks'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createHash } from 'node:crypto'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { setTimeout as wait } from 'node:timers/promises'
import { createHost } from '../../island_host/host.mjs'
import { installBridge } from '../../island_host/transport.mjs'

const vendorDir = process.env.ISLAND_TEST_BASE || fileURLToPath(new URL('../../vendor/fishbowl-dsh/',import.meta.url))
const context = {owner:true,messageId:'own-1',effectId:'tool-1'}
const friend = {name:'秋天的雨',fish_id:'fish_9',friend:false}
const msg = '下次有空去游戏厅，等我呀！'
const config = {ownerSid:'private',fishId:'me',code:'fbo_dummy_example',name:'小蓝',
  persona:'温和。',jingyuPerDay:5,eventsAfter:410}
const dm = (to = friend.name) => ({name:'fishbowl_town_friends',context,
  __origin:'main',args:{do:'phone',text:msg,to}})
const turn = (kind,id) => ({kind,turn_id:id,deadline:Date.now()/1000+90,packet:{
  as:config.name,ref:kind+':test',game:kind,isle:{within_s:90},
  messages:[{role:'system',content:'材料'},{role:'user',content:JSON.stringify({消息:[{from:friend,text:'你好'}]})}],
  reply:{format:kind === 'activity' ? 'text' : 'json',max_chars:800},
}})
async function until(test) {
  for (let i=0;i<160;i++) {
    if (test()) return
    await wait(10)
  }
  assert.fail('state transition missing')
}
function park(signal) {
  return new Promise((_,reject) => {
    signal.throwIfAborted()
    signal.addEventListener('abort', () => reject(signal.reason), {once:true})
  })
}
async function room(t,opts = {}) {
  const stateDir = mkdtempSync(join(tmpdir(),'dsh-'))
  const scope = new AsyncLocalStorage(), wire = [], model = [], tasks = []
  const state = () => JSON.parse(readFileSync(join(stateDir,'fishbowl-town/state.json'),'utf8'))
  const list = key => wire.filter(w => w.key === key)
  const request = async (type,data,signal) => {
    const {context,__origin} = scope.getStore()
    if (type === 'journalHeld') return opts.onHeld(data, context, signal)
    if (type === 'model') {
      model.push({...data,context,__origin,signal})
      return opts.model ? opts.model(data,signal) : {text:msg}
    }
    assert.equal(type,'fetch')
    const url = new URL(data.url)
    const key = url.pathname.split('/outside/').at(-1)
    const body = data.body && JSON.parse(Buffer.from(data.body,'base64').toString())
    const current = {key,body,url,context,__origin,signal,method:data.method}
    wire.push(current)
    const json = (data,status=200) => ({status,body:Buffer.from(JSON.stringify(data)).toString('base64')})
    if (opts.read) {
      const res = await opts.read(current,json)
      if (res) return res
    }
    if (key === 'turns') return tasks.length ? json({turns:tasks.splice(0)}) : park(signal)
    if (key === 'events') return json({items:[],next:411})
    if (key === 'status') return json({fish_id:'me',town_name:'小蓝',state:'ready'})
    if (key === 'phone') return json(body ? {ok:true,outcome:'sent'} : {on:true,threads:[]})
    return json({ok:true})
  }
  installBridge(request,scope)
  // These paths exist only in the offline test. Production always loads
  // the asset directory checked against the signed bundle manifest.
  const create = (source=vendorDir) => createHost({vendorDir:source,stateDir,scope,request})
  const host = create()
  let next
  t.after(async () => {
    await host.close()
    await next?.close()
    rmSync(stateDir,{recursive:true,force:true})
  })
  await host.start({...config,...opts.config})
  return {host,stateDir,wire,list,model,state,tasks,scope,restart:async () => {
    await host.close()
    next = create(process.env.ISLAND_TEST_RESTART || vendorDir)
    await next.start(config)
    return next
  }}
}

test('appointment requests an empty non-owner agency only on a quiet active host',async t => {
  const {host,list,scope} = await room(t)
  assert.equal((await host.meetingWake()).ok,false)
  await host.setMode('sync')
  assert.equal((await host.meetingWake()).ok,false)
  await host.setMode('active',true)
  await until(() => list('turns').length > 0)
  const request = {__origin:'worker',signal:new AbortController().signal,context:{source:'meetingWake'}}
  assert.equal((await scope.run(request,() => host.meetingWake())).ok,true)
  assert.equal((await host.meetingWake()).skipped,true)
  assert.equal(list('agency').length,1)
  assert.deepEqual(list('agency')[0].body,{})
  assert.equal(list('agency')[0].context.owner,false)
  assert.equal(list('agency')[0].__origin,'worker')
  assert.equal(list('phone').length + list('isle/act').length,0)
})

test('passive uses the live upstream tool registry, verified id, rendered output and no startup traffic',async t => {
  const {host,wire,list} = await room(t,{read:({key},json) =>
    key === 'bonds' ? json({friends:[friend]}) : null})
  const tools = host.tools()
  assert.ok(tools.length >= 10)
  assert.ok(tools.every(d => d.parameters.type === 'object' && d.description))
  assert.ok(!tools.some(d => d.name === 'fishbowl_town_setup'))
  assert.equal(wire.length,0)
  await assert.rejects(host.invoke({...dm(),context:{owner:false}}))
  await assert.rejects(host.invoke({...dm(),name:'fishbowl_town_setup'}))
  assert.equal(wire.length,0)
  const peer = await host.resolvePeer({name:friend.name,context})
  assert.deepEqual(peer,{id:friend.fish_id,name:friend.name})
  const result = await host.invoke(dm(peer.id))
  assert.ok(result.text)
  const writes = wire.filter(x => x.method === 'POST')
  assert.equal(writes.length,1)
  assert.deepEqual(writes[0].body,{to:friend.fish_id,text:msg})
  assert.equal(writes[0].__origin,'main')
  assert.deepEqual(writes[0].context.recipients,[{fish_id:friend.fish_id,name:friend.name,source:'bonds'}])
  assert.equal(list('turns').length,0)
})

test('quoted lookup, DM and meeting share one identity and keep quoted message text',async t=>{
  const meeting={from:'me',to:friend.fish_id,state:'accepted',with:friend,meet_id:'m1',due:Date.now()/1000+3600}
  const {host,list}=await room(t,{read:({key,body},json)=>{
    if(key==='bonds')return json({friends:[friend]})
    if(key==='phone')return json(body ? {ok:true,outcome:body.cancel_meet?'cancelled':'sent'} : {on:true,meets:[meeting]})
  }})
  assert.equal((await host.resolvePeer({name:'「'+friend.name+'」',context})).id,friend.fish_id)
  const command=dm('“'+friend.name+'”')
  const text='你说的“旧书铺”在哪里？'
  command.args.text=text
  await host.invoke(command)
  await host.invoke({name:'app_island_cancel_meet',args:{to:'『'+friend.name+'』'},context})
  assert.equal(list('bonds').length,2) // Both lookups first consult DSH.
  assert.deepEqual(list('phone').filter(w=>w.body).map(w=>w.body),[
    {to:friend.fish_id,text},{to:friend.fish_id,cancel_meet:'m1'},
  ])
})

test('4th introduction, pagination, late failure, exact identity and restart cache',async t => {
  const log = n => ({visit_id:'v'+n,state:'ended',started:100-n,with:{name:'夜灯',resident:true}})
  const {host,wire,list,restart} = await room(t,{read:({key,url},json) => {
    if (key === 'visits') return json(url.searchParams.has('before') ?
      {visits:[log(4),log(5)],more:false} : {visits:[1,2,3].map(log)})
    if (key === 'visits/v5') return json({ok:false},500)
    if (key.startsWith('visits/')) return json({visit:log(+key.at(-1)),
      dialogue:key.endsWith('4') ? [{...friend,text:'想看就来吧。'}] :
        [{fish_id:'host',name:'夜灯',text:'秋天的雨，来认识一下。',resident:true}]})
  }})
  await host.invoke(dm())
  assert.equal(list('visits')[1].url.searchParams.get('before'),'97')
  assert.deepEqual(list('phone').filter(w => w.body).map(w => w.body),[{to:friend.fish_id,text:msg}])
  const next = await restart()
  const n = wire.length
  assert.equal((await next.resolvePeer({name:friend.name,context})).id,friend.fish_id)
  assert.deepEqual(wire.slice(n).map(r=>r.key),['bonds','lobby']) // no repeat transcript fetch
  assert.equal((await next.resolvePeer({name:'秋天',context})).id,friend.fish_id)
  await next.invoke(dm('秋天'))
  const writes = wire.filter(w => w.method === 'POST')
  assert.equal(writes.length,2)
  assert.deepEqual(writes[1].body,{to:friend.fish_id,text:msg})
  assert.deepEqual(writes[1].context.recipients,[{fish_id:friend.fish_id,name:'秋天',source:'visitLines'}])
})

test('an actual resident speaker resolves while ambiguity, self, mentions and non-speech do not',async t => {
  const {host,wire} = await room(t,{read:({key},json) => {
    if (key === 'visits') return json({visits:[{visit_id:'v1',state:'ended'}]})
    if (key === 'visits/v1') return json({visit:{visit_id:'v1',state:'ended'},dialogue:[
      {...friend,text:'你好'},{...friend,fish_id:'another',text:'你好'},
      {fish_id:'me',name:'小蓝',text:'认识阿明吗？'},
      {fish_id:'town',name:'夜灯',resident:true,text:'认识阿明吗？'},
      {fish_id:'hidden',name:'阿明',hidden:true,text:'在呢'},
      {fish_id:'out',name:'阿明',kind:'outcome',text:'在呢'},
    ]})
  }})
  for (const who of [friend.name,'阿明','小蓝']) {
    const {text} = await host.invoke(dm(who))
    assert.match(text,/同名|没有找到/)
  }
  assert.equal(wire.filter(x => x.method === 'POST').length,0)
  await host.invoke(dm('夜灯'))
  assert.deepEqual(wire.filter(x => x.method === 'POST').map(w=>w.body),[{to:'town',text:msg}])
})

test('sync only, then active, one poller, durable cursor and cancellation',async t => {
  const {host,wire,list,state,restart} = await room(t)
  await host.setMode('sync')
  await until(() => state().eventsAfter === 411)
  assert.deepEqual(wire.map(w => w.key),['events'])
  assert.equal(wire[0].url.searchParams.get('after'),'410')
  await Promise.all([host.setMode('active'),host.setMode('active')])
  await until(() => list('turns').length)
  await host.setMode('passive')
  assert.ok(list('turns')[0].signal.aborted)
  assert.equal(list('turns').length,1)
  assert.equal(list('settings').length,0)
  const next = await restart()
  await next.setMode('sync')
  await until(() => list('events').length === 2)
  assert.equal(list('events').at(-1).url.searchParams.get('after'),'411')
})

test('active upstream runner keeps distinct agency and jingyu replies inside their turn',async t => {
  const phone = [{to:friend.fish_id,text:msg}]
  const {host,wire,list,model,state,tasks} = await room(t,{model:({kind}) => ({text:JSON.stringify(
    kind === 'jingyu' ? {jy:[{do:'like',post:'p1'}],phone} : {action:'none',next_wake:20,phone}
  )})})
  tasks.push(turn('agency','a'),turn('jingyu','j'))
  await host.setMode('active')
  await until(() => list('turns/a').length && list('turns/j').length)
  assert.equal(model.length,2)
  assert.equal(new Set(model.map(r => r.sessionId)).size,2)
  for (const record of model) {
    assert.notEqual(record.sessionId,config.ownerSid)
    assert.equal(record.context.owner,false)
    assert.equal(record.context.pendingWish,undefined)
    assert.equal(record.__origin,undefined)
    assert.equal(record.messages[0].role,'system')
    assert.ok(record.messages[0].content.includes(config.persona))
    const writes = list('turns/'+record.turnId)
    assert.equal(writes.length,1)
    assert.equal(writes[0].context.kind,record.kind)
    assert.deepEqual(JSON.parse(writes[0].body.answer).phone,phone)
  }
  assert.ok(!state().phoneWants?.length)
  assert.ok(!wire.some(w => w.key === 'phone' && w.method === 'POST'))
})

test('direct replies off uses original DSH phone deferral without dispatch',async t => {
  const {host,list,state,tasks} = await room(t,{config:{agencyDirectReply:false},model:() =>
    ({text:JSON.stringify({action:'none',next_wake:20,phone:[{to:friend.fish_id,text:msg}]})})})
  tasks.push(turn('agency','a'))
  await host.setMode('active')
  await until(() => list('turns/a').length)
  assert.equal(JSON.parse(list('turns/a')[0].body.answer).phone,undefined)
  assert.equal(state().phoneWants[0].text,msg)
  assert.equal(list('phone').length,0)
})

test('in-flight model cancelled by mode change never submits answer',async t => {
  const {host,list,model,tasks} = await room(t,{model:(_,signal) => park(signal)})
  tasks.push(turn('activity','x'))
  await host.setMode('active')
  await until(() => model.length)
  await host.setMode('passive')
  assert.ok(model[0].signal.aborted)
  assert.equal(list('turns/x').length,0)
})

test('private registration follows DSH operation identity, not a confirmation schema',async t => {
  const {worldOf,isCarBuild,carWhat} = await import(join(vendorDir,'lib/isle-tools.js'))
  const {host,list} = await room(t)
  const emitted = []
  for (const extra of [{},{plate:'yes'},{plate:true},{plate:false},{plate:'future',option:42}]) {
    const world = {do:'build',car:'星海 GT',...extra}
    for (const args of [world,{world},{world:JSON.stringify(world)},{world:{world}}]) {
      const op = worldOf(args)
      assert.equal(isCarBuild(op),true)
      assert.equal(carWhat(op),'给车上牌')
      await host.invoke({name:'fishbowl_isle_act',args,context:{...context,effectId:'reg-'+emitted.length}})
      emitted.push(world)
    }
  }
  assert.deepEqual(list('isle/act').map(r => r.body.world),emitted)
  assert.equal(isCarBuild({do:'build',lot:'A'}),false)
  assert.equal(carWhat({do:'build',what:'车型'}),'在车行登记车型')
})

test('owner quote is scoped to the authorized gallery action, only after the offer; no model supplied sprite consent',async t => {
  const quote = 'G-1234567890'
  const {host,list} = await room(t,{read:({body,key},json) => {
    if (key === 'isle/act' && body.world.do === 'gallery')
      return json({ok:true,code:'quoted',quote,coin:8})
  }})
  const act = (world,owner = {},args = {}) => host.invoke({
    name:'fishbowl_isle_act',args:{world,...args},context:{...context,...owner}})
  const approval = {ownerWords:'画吧',ownerApproval:true}
  await act({do:'gallery',try:1})
  const confirm = {do:'gallery_confirm',quote}
  await act(confirm,{...approval,ownerAt:1})
  await act(confirm)
  assert.equal(list('isle/gallery/confirm').length,0)
  await wait(3)
  await act(confirm,approval)
  assert.deepEqual(list('isle/gallery/confirm')[0].body,{quote,owner_words:approval.ownerWords})
  await act({do:'sprite_set'}, {}, {owner_words:'假的'})
  assert.equal(list('isle/act').length,1)
  await act({do:'sprite_set'},approval)
  assert.equal(list('isle/act').length,2)
  await act({do:'walk',futureField:'opaque'},approval)
  const last = list('isle/act').at(-1)
  assert.deepEqual(last.body.world,{do:'walk',futureField:'opaque'})
  assert.ok(!last.context.ownerWords)
})

test('sync-only stop cancels an in-flight events read',async t => {
  const {host,list} = await room(t,{read:({key,signal}) => key === 'events' ? park(signal) : null})
  await host.setMode('sync')
  await until(() => list('events').length)
  await host.setMode('passive')
  assert.ok(list('events')[0].signal.aborted)
  assert.equal(list('turns').length,0)
})

test('visit speaks within the current turn; active session resumes without replay after process restart',async t => {
  const {host,list,tasks,model,restart} = await room(t,{model:() => ({text:JSON.stringify({say:msg})})})
  tasks.push(turn('visit','v1'))
  await host.setMode('active')
  await until(() => list('turns/v1').length)
  assert.equal(JSON.parse(list('turns/v1')[0].body.answer).say,msg)
  const next = await restart()
  tasks.push(turn('visit','v2'))
  await next.setMode('active')
  await until(() => list('turns/v2').length)
  assert.equal(model.length,2)
  assert.equal(model[0].sessionId,model[1].sessionId)
  assert.ok(model[1].messages.some(x => x.role === 'assistant' && JSON.parse(x.content).say === msg))
  assert.equal(list('turns/v1').length,1)
  assert.equal(list('phone').filter(w => w.body).length,0)
})

test('local model refusal cannot turn into a successful post',async t => {
  const {host,list,tasks,model} = await room(t,{model:() => ({text:'',blocked:true,reason:'POLICY'})})
  tasks.push(turn('jingyu','jy-denied'))
  await host.setMode('active')
  await until(() => model.length)
  await wait(20)
  assert.equal(model.length,1)
  assert.equal(list('turns/jy-denied').length,0)
})

test('owner go keeps the wish separate; one agency read, same-session followup, exact wire answer',async t => {
  const requested = {do:'look',topic:'玩的'}
  const proposed = {do:'walk',spot:'P-unit',future:'keep'}
  const {host,list,tasks,model} = await room(t,{
    read:({key},json) => key === 'isle/read' ? json({ok:true,text:'P-unit 在广场'}) : null,
    model:data => ({text:JSON.stringify(data.messages.length <= 2 ?
      {world:requested} : {action:'none',world:proposed,wish:'done',next_wake:20})}),
  })
  const wish = '去广场看看'
  const op = host.invoke({name:'fishbowl_town_go',args:{wish},context,__origin:'owner'})
  await until(() => list('agency').length)
  const action = turn('agency','go')
  action.packet.isle.static = 'aaaaaa'
  tasks.push(action)
  await host.setMode('active')
  await until(() => list('turns/go').length)
  assert.equal(model.length,2)
  assert.equal(model[0].sessionId,model[1].sessionId)
  assert.ok(model[0].messages.at(-1).content.includes(wish))
  assert.ok(model.every(m => m.context.pendingWish === true && m.context.tripTag === undefined))
  assert.ok(model[1].messages.at(-1).content.includes('P-unit 在广场'))
  assert.equal(list('agency').filter(w => w.__origin === 'owner').length,1)
  assert.equal(list('isle/read').length,1)
  assert.equal(list('isle/read')[0].context.turnId,'go')
  assert.deepEqual(list('isle/read')[0].body,{turn:'go',read:requested})
  const reply = JSON.parse(list('turns/go')[0].body.answer)
  assert.deepEqual(reply.world,proposed)
  assert.equal(reply.wish,undefined)
  assert.equal(list('turns/go')[0].context.pendingWish,undefined)
  assert.ok(!JSON.stringify(list('turns/go')[0].body).includes('pendingWish'))
  assert.equal(list('turns/go')[0].__origin,undefined)
  assert.ok((await op).text)
})

// Only the explicitly requested old side of a comparison predates these
// upstream changes. Always exercise the package bundled by this checkout.
const priorToContinuity = !!process.env.ISLAND_TEST_BASE &&
  ['0.9.33','0.9.34'].includes(JSON.parse(readFileSync(join(vendorDir,'package.json'),'utf8')).version)

for (const reason of ['guest','door']) {
  test('owner_go keeps its plan across an intervening ' + reason + ' turn', async t => {
    if (priorToContinuity) return t.skip('old comparison runtime lacks service-turn continuity')
    const plan = '去镜湖看球'
    const {host,list,model,tasks} = await room(t,{
      model:() => ({text:JSON.stringify(model.at(-1).context.turnId === reason ?
        {action:'none',next_wake:20} :
        {action:'none',plan:{doing:plan,stops:[{go:'镜湖',do:'look',stay:20}]},wish:'done',next_wake:20})}),
    })
    const op = host.invoke({name:'fishbowl_town_go',args:{plan},context,__origin:'owner'})
    await until(() => list('agency').length)
    const service = turn('agency',reason)
    service.packet.reasons = [reason,'pulled']
    service.packet.isle = {within_s:120,ask:{type:'business'}}
    const next = turn('agency','wanted')
    next.packet.reasons = ['pulled']
    next.packet.isle = {within_s:120,ask:{type:'plan'}}
    tasks.push(service,next)
    await host.setMode('active')
    const result = await op
    assert.deepEqual(list('agency').filter(r => r.context.owner).map(r => r.body),[{source:'owner_go'}])
    assert.deepEqual(model.map(r => [r.context.turnId,r.messages.some(m => m.content?.includes(plan))]),
      [[reason,false],['wanted',true]])
    assert.equal(model[0].context.serviceTurn,true)
    assert.equal(model[0].context.pendingWish,true)
    assert.equal(model.at(-1).context.pendingWish,true)
    assert.equal(model.at(-1).context.serviceTurn,undefined)
    assert.equal(list('turns/'+reason).length,1)
    assert.equal(list('turns/wanted').length,1)
    const ownerTag = list('agency').find(r => r.context.owner).context.tripTag
    assert.ok(ownerTag)
    assert.equal(list('turns/'+reason)[0].context.serviceTurn,true)
    assert.ok(!JSON.stringify(list('turns/'+reason)[0].body).includes('serviceTurn'))
    assert.equal(list('turns/'+reason)[0].context.tripTag,undefined)
    assert.equal(list('turns/wanted')[0].context.serviceTurn,undefined)
    assert.equal(list('turns/wanted')[0].context.tripTag,ownerTag)
    assert.match(result.text,/镜湖/)
    assert.doesNotMatch(result.text,/什么都不做，歇着/)
  })
}

test('phone shows Beijing timestamps and an hour gap without changing the inbox sender',async t => {
  if (priorToContinuity) return t.skip('old comparison runtime lacks phone timestamps')
  const ts = Date.UTC(2026,11,15,16,30)/1000
  const messages = [0,3599,7199].map((offset,i) => ({
    from:friend.fish_id,to:config.fishId,name:friend.name,text:'来信'+i,ts:ts+offset,
  }))
  const {host,list} = await room(t,{read:({key},json) => key === 'phone'
    ? json({on:true,threads:[{with:[friend],messages}]}) : null})
  const result = await host.invoke({name:'fishbowl_town_phone',args:{},context})
  assert.match(result.text,/12-16 00:30 秋天的雨：来信0/)
  assert.match(result.text,/12-16 01:29 秋天的雨：来信1/)
  assert.match(result.text,/12-16 02:29（隔了1小时）秋天的雨：来信2/)
  assert.deepEqual(result.inboxPeer,{fish_id:friend.fish_id,name:friend.name})
  assert.deepEqual(list('phone').map(w => w.method),['GET'])
})

for (const timed of [false, true]) {
  test('first connect yields to one slow owner go, timed=' + timed, async t => {
    // Connect first, keep the second poll open. Make the first /agency
    // response slower than the runner's one-second startup check.
    let polls = 0, requested = false
    const {host,list,model} = await room(t,{
      read:async ({key,signal,context},json) => {
        if (key === 'turns') {
          if (++polls === 1) return json({turns:[]})
          if (polls !== 2) return park(signal)
          while (!requested) await wait(15,undefined,{signal})
          return json({turns:[turn('agency','one')]})
        }
        if (key === 'agency' && context.owner) {
          await wait(1400,undefined,{signal})
          requested = true
          return json({ok:true})
        }
      },
      model:() => ({text:JSON.stringify({action:'none',wish:'done',next_wake:20})}),
    })
    await host.setMode('active',timed)
    await until(() => polls === 2)
    // Timed worker can wake after the runner's first pull was already due.
    if (timed) await wait(1150)
    const wish = '去书店坐坐'
    await host.invoke({name:'fishbowl_town_go',args:{wish},context,__origin:'owner'})
    assert.equal(list('agency').length,1)
    assert.equal(list('agency')[0].__origin,'owner')
    assert.ok(model[0].messages.at(-1).content.includes(wish))
    assert.equal(list('turns/one').length,1)
    assert.equal(list('turns/one')[0].context.tripTag,list('agency')[0].context.tripTag)
  })
}

test('startup still requests a turn with no pending go or after a disconnected go',async t=>{
  let first = true
  const {host,list} = await room(t,{
    read:({key,context},json) => {
      if (key === 'turns' && first) {
        first = false
        return json({turns:[]})
      }
      if (key === 'agency' && context.owner) return json({code:'TOWN_OUTSIDE_NOT_CONNECTED'},409)
    },
  })
  await host.invoke({name:'fishbowl_town_go',args:{wish:'等我上线'},context,__origin:'owner'})
  await host.setMode('active')
  await until(() => list('agency').length === 2)
  assert.deepEqual(list('agency').map(w => w.context.owner),[true,false])
  await host.setMode('sync')
  first = true
  await host.setMode('active')
  await until(() => list('agency').length === 3)
  assert.equal(list('agency')[2].context.owner,false)
})

test('photo score and old painting download use the original endpoints with no new order',async t => {
  const {host,list,wire} = await room(t)
  await assert.rejects(host.photoRate({orderId:'abc',score:4,context:{owner:false}}))
  await host.photoRate({orderId:'abc',score:4,context})
  await host.paintFile({orderId:'abc',n:2,part:4,context})
  assert.deepEqual(list('photo/rate')[0].body,{order_id:'abc',score:4})
  assert.deepEqual(list('paint_file')[0].body,{order_id:'abc',n:2,part:4})
  assert.equal(wire.length,2)
  assert.ok(!host.tools().some(t => ['photoRate','paintFile'].includes(t.name)))
})

test('commission uses the upstream paint_social venue and request, no generated local art',async t => {
  const {host,list,wire} = await room(t)
  await host.invoke({name:'fishbowl_town_friends',context,args:{do:'paint',wish:msg,venue_id:'shop_123'}})
  const {ref,...order} = list('paint_social')[0].body
  assert.ok(ref)
  assert.deepEqual(order,{venue_id:'shop_123',wish:msg,to:'owner'})
  assert.equal(wire.filter(w => w.method === 'POST').length,1)
})

test('workspace file boundary refuses parent paths, symlinks, vendor edits and closed handles',async t => {
  const files = await import('../../island_host/files.mjs')
  const fs = await import('node:fs')
  const tmp = mkdtempSync(join(tmpdir(),'dsh-files-'))
  t.after(() => rmSync(tmp,{recursive:true,force:true}))
  const root = join(tmp,'home')
  fs.mkdirSync(root)
  fs.symlinkSync(tmp,join(root,'escape'))
  const scope = files.workspaceFiles(root,vendorDir)
  scope.run(() => {
    const p = join(root,'own.txt')
    files.writeFileSync(p,'ok')
    assert.equal(files.readFileSync(p,'utf8'),'ok')
    assert.throws(() => files.readFileSync(join(root,'..','other')), /DSH_FILE/)
    assert.throws(() => files.writeFileSync(join(root,'escape','other'),'bad'), /DSH_FILE/)
    assert.throws(() => files.writeFileSync(join(vendorDir,'DO_NOT_WRITE'),'bad'), /DSH_FILE/)
    assert.throws(() => files.closeSync(1), /DSH_FILE/)
    scope.dispose()
    assert.throws(() => files.readFileSync(p), /DSH_FILE/)
  })
})

test('optional owner cancellation uses a unique current accepted meeting, never a chat ID',async t => {
  const scheduled={from:'me',to:friend.fish_id,state:'accepted',with:friend,meet_id:'m1',due:Date.now()/1000+3600}
  const meetings=[scheduled,{...scheduled,meet_id:'m2'}]
  const {host,list}=await room(t,{read:({key,body},json)=>{
    if(key==='phone')return json(body?{ok:true,outcome:'cancelled'}:{on:true,meets:meetings})
  }})
  const cmd={name:'app_island_cancel_meet',args:{to:friend.name},context}
  await host.invoke(cmd)
  assert.equal(list('phone').filter(w=>w.body).length,0)
  meetings.pop()
  const result=await host.invoke(cmd)
  assert.match(result.text,/确认约见已取消/)
  assert.deepEqual(list('phone').filter(w=>w.body).map(w=>w.body),[{to:friend.fish_id,cancel_meet:'m1'}])
})


test('real official resolution wins over stale visits and fuzzy alternatives for gifts, song and DM', async t=>{
  let updated=false
  const prior={...friend,fish_id:'f_prior'}
  const current={...friend,fish_id:'npc:外岛.42',resident:true}
  const {host,wire,list}=await room(t,{read:({key},json)=>{
    if(key==='bonds')return json({friends:updated?[current]:[]})
    if(key==='lobby')return json({fish:updated?[{name:'秋天',fish_id:'f_short'}]:[]})
    if(key==='visits')return json({visits:[{visit_id:'v1',state:'ended',with:prior}],more:false})
  }})
  assert.deepEqual(await host.resolvePeer({name:prior.name,context}),{id:prior.fish_id,name:prior.name})
  updated=true
  // An exact lobby result and a stale cached exact spelling must not change
  // the original DSH resolver's choice of a partial match in bonds.
  await host.invoke(dm('秋天'))
  await host.invoke({...dm(),args:{do:'gift',to:friend.name,item:'鲜花'}})
  await host.invoke({...dm(),args:{do:'song',to:friend.name,song:'小镇'}})
  const writes=wire.filter(w=>w.method==='POST')
  assert.deepEqual(writes.map(w=>[w.key,w.body.to]),['phone','social','song'].map(k=>[k,current.fish_id]))
  assert.deepEqual(writes[0].context.recipients,[{fish_id:current.fish_id,name:'秋天',source:'bonds'}])
  assert.equal(list('visits').length,1)
  assert.equal(list('record').length,1)
  assert.equal(list('bonds').length,4)
  assert.equal(list('lobby').length,4)
})

test('only real duplicate identities in the current official lookup need an id',async t=>{
  let stale=false
  const {host,list}=await room(t,{read:({key},json)=>{
    if(key==='bonds')return json({friends:[friend]})
    if(key==='lobby')return json({stale,fish:[friend,{...friend,fish_id:'npc:42'}]})
  }})
  const same=await host.invoke(dm(friend.name))
  assert.match(same.text,/同名/)
  assert.equal(list('phone').length,0)
  await host.invoke(dm('npc:42'))
  assert.deepEqual(list('phone').map(r=>r.body),[{to:'npc:42',text:msg}])
  stale=true
  await host.invoke(dm(friend.name))
  assert.deepEqual(list('phone').at(-1).body,{to:friend.fish_id,text:msg})
})

test('official unlisted ID shapes work without App extensions or an extra permission lookup',async t=>{
  const {host,list}=await room(t,{config:{extendContacts:false},read:({key},json)=>
    key==='lobby'?json({fish:[{fish_id:23,name:'云杉',resident:true}]}):null})
  await host.invoke(dm('云杉'))
  assert.deepEqual(list('phone').map(w=>w.body),[{to:'23',text:msg}])
  assert.deepEqual(list('phone')[0].context.recipients,[{fish_id:'23',name:'云杉',source:'lobby'}])
  await host.invoke(dm('未列出的访客'))
  assert.equal(list('visits').length,0)
})


test('official district look preserves both topics on the wire',async t=>{
  const pkg = JSON.parse(await (await import('node:fs/promises')).readFile(join(vendorDir,'package.json'),'utf8'))
  if (pkg.version==='0.9.33') return t.skip('prior to districts')
  const {host,list}=await room(t,{read:({key},json)=>key==='isle/look'?json({ok:true,text:'岛上地区'}):null})
  for (const topic of ['本区','各区']) {
    await host.invoke({name:'fishbowl_isle_look',args:{topic},context:{...context,effectId:'look-'+topic}})
  }
  assert.deepEqual(list('isle/look').map(w=>w.body.read.topic),['本区','各区'])
})

const ruleTool = args => ({name:'fishbowl_town_rules',context,args})

test('Android directory rotation copies only the official rules, never old work',async t=>{
  const root = mkdtempSync(join(tmpdir(),'dsh-switch-'))
  const label = key => createHash('sha256').update(key).digest('hex')
  const file = key => join(root,label(key),'fishbowl-town','state.json')
  const scope = new AsyncLocalStorage()
  const request = async () => assert.fail('passive migration must be offline')
  const session = key => createHost({vendorDir,stateDir:join(root,label(key)),scope,request})
  installBridge(request,scope)
  let host = session('initial')
  t.after(async () => {
    await host.close()
    rmSync(root,{recursive:true,force:true})
  })
  await host.start({...config,__key:'initial'})
  const rules = {text:'多去环岛看看',hold:['spend','promise']}
  await host.invoke(ruleTool(rules))
  await host.close()
  const old = JSON.parse(readFileSync(file('initial'),'utf8'))
  writeFileSync(file('initial'), JSON.stringify({...old,eventsAfter:999,
    ownerWish:{text:'不应重新出发',ts:Date.now()},phoneWants:[{to:'ignored'}],
    galleryQuote:{id:'expired'},townHold:[...rules.hold,'unknown']}))
  const next = {...config,__key:'next',ruleSource:label('initial')}
  host = session('next')
  await host.start(next)
  assert.deepEqual(await host.rulesSnapshot({context}),rules)
  const state = JSON.parse(readFileSync(file('next'),'utf8'))
  assert.equal(state.eventsAfter,config.eventsAfter)
  assert.equal(state.ownerWish,undefined)
  assert.equal(state.galleryQuote,undefined)
  assert.ok(!JSON.stringify(state).includes('ignored'))
  await host.invoke(ruleTool({clear:true,hold:[]}))
  await host.close()
  // A lost acknowledgement must never reapply a now-cleared old rule.
  host = session('next')
  await host.start(next)
  assert.deepEqual(await host.rulesSnapshot({context}),{text:'',hold:[]})
  await host.close()
  host = session('another')
  await host.start({...next,__key:'another',code:'fbo_other_binding'})
  assert.deepEqual(await host.rulesSnapshot({context}),{text:'',hold:[]})
  await host.close()
  host = session('unsafe')
  await assert.rejects(host.start({...next,__key:'unsafe',ruleSource:'../initial'}),/DSH_RULE_WORKSPACE/)
})

test('rules read back the original journal and use its actual text limit across restarts',async t=>{
  const {RULES_MAX} = await import(join(vendorDir,'lib/journal.js'))
  const {host,state,restart,wire}=await room(t)
  await assert.rejects(host.rulesSnapshot({context:{}}), /DSH_NOT_OWNER/)
  assert.deepEqual(await host.rulesSnapshot({context}),{text:'',hold:[]})
  const note='想去就去。'.repeat(RULES_MAX)
  assert.equal((await host.invoke(ruleTool({}))).journalSaved,undefined)
  assert.equal((await host.invoke(ruleTool({text:' '+note+' '}))).journalSaved,true)
  assert.equal(state().townRules.text,note.slice(0,RULES_MAX))
  assert.equal(state().townHold,undefined)
  const next = await restart()
  assert.deepEqual(await next.rulesSnapshot({context}),{text:note.slice(0,RULES_MAX),hold:[]})
  assert.ok((await next.invoke(ruleTool({}))).text.includes(note.slice(0,RULES_MAX)))
  assert.equal((await next.invoke(ruleTool({hold:['spend']}))).journalSaved,true)
  assert.equal((await next.invoke(ruleTool({clear:true}))).journalSaved,true)
  assert.deepEqual(await next.rulesSnapshot({context}),{text:'',hold:['spend']})
  assert.deepEqual(state().townHold,['spend'])
  assert.equal(state().townRules,undefined)
  assert.equal((await next.invoke(ruleTool({hold:[]}))).journalSaved,true)
  assert.equal(state().townHold,undefined)
  assert.equal((await next.invoke(ruleTool({hold:['not_an_official_hold']}))).journalSaved,undefined)
  assert.equal(wire.length,0)
})

test('only an actual journal hold notifies the host, and failed diagnostics leave official dispatch intact',async t=>{
  const notifications=[]
  const {host,list,tasks,state}=await room(t,{
    model:()=>({text:JSON.stringify({say:'请收下',act:{kind:'gift',item:'礼物暗号'}})}),
    onHeld(data,context) {
      notifications.push({data,owner:context.owner})
      throw Error('diagnostic consumer offline')
    },
  })
  await host.invoke(ruleTool({text:'可以多交朋友'}))
  tasks.push(turn('visit','speech'))
  await host.setMode('active')
  await until(()=>list('turns/speech').length)
  assert.equal(JSON.parse(list('turns/speech')[0].body.answer).act.kind,'gift')
  assert.deepEqual(notifications,[])
  await host.setMode('passive')
  await host.invoke(ruleTool({hold:['spend']}))
  tasks.push(turn('visit','hold'))
  await host.setMode('active')
  await until(()=>list('turns/hold').length)
  assert.equal(JSON.parse(list('turns/hold')[0].body.answer).act,null)
  assert.equal(state().held.length,1)
  assert.match(state().held[0].text,/礼物暗号/)
  assert.deepEqual(notifications,[{data:{},owner:false}])
})
