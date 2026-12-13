import { nickname } from './contacts.mjs'

// v0.9.33 accepts cancel_meet inside a turn, but its owner-facing friends
// tool only sends text and new invitations. Reuse the same client and ledger.
// Never infer an appointment from a chat transcript or model-provided ID.
export function registerMeetings(dsh, runtime, scope, fishId) {
  if ([...dsh.tools.values()].some(d => JSON.stringify(d.parameters).includes('"cancel_meet"'))) return
  dsh.ctx.tools.register({
    name:'app_island_cancel_meet',
    description:'仅当主人明确要取消和某人的一场已约好、尚未开始的见面时使用。填对方完整昵称或鱼号，不能取消普通私信或本机委托。',
    parameters:{type:'object',properties:{to:{type:'string',description:'对方的完整昵称或鱼号'}},required:['to'],additionalProperties:false},
    output:{render:(_args,value)=>[{type:'text',text:value}]},
    async execute({to}) {
      if (!to || typeof to !== 'string') return '还没有指定见面对象。'
      const target = nickname(to)
      const phone = await runtime.phone()
      if (!target || phone?.ok === false || phone?.on === false || phone?.stale || phone?._staleRead ||
          (phone?.fish_id != null && phone.fish_id !== fishId) || !Array.isArray(phone?.meets))
        return '没有核实到当前约定。'
      const matches = []
      for (const m of phone.meets) {
        const id = m?.from === fishId ? m.to : m?.to === fishId ? m.from : null
        const name = typeof m?.with === 'string' ? m.with : m?.with?.name
        const time = Number(m?.due ?? m?.at)
        if (typeof id !== 'string' || !id || id === fishId || m.state !== 'accepted' ||
            !Number.isFinite(time) || (time < 1e12 ? time*1000 : time) <= Date.now() ||
            !m.meet_id || (m.with?.fish_id && m.with.fish_id !== id)) continue
        if (id === target || nickname(name) === target)
          matches.push({id,meet:m.meet_id})
      }
      if (matches.length !== 1 || phone.meets.filter(m=>m?.meet_id === matches[0].meet).length !== 1)
        return '没有找到唯一、还没开始的已约见面，本次没有取消。'
      const [{id,meet}] = matches
      scope.getStore().context.recipients.push({name:to,fish_id:id,source:'meets'})
      const receipt=await runtime.cancelMeeting(id,meet)
      return receipt?.ok === true && receipt.outcome === 'cancelled' ? '岛服确认约见已取消。' : '已申请取消，以岛服回执为准。'
    },
  })
}
