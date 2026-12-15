// Extension for the upstream extras.fishByName contract. Only owner tools that
// explicitly call this function perform a lookup. No message parsing or sending.
import { join } from 'node:path'
import { readState, writeState } from './storage.mjs'

const array = a => Array.isArray(a) ? a : []
const rows = a => Array.isArray(a) ? a : [a]
const live = r => r && typeof r === 'object' && r.ok !== false && r.on !== false &&
  !r.stale && !r._staleRead && !r.hidden && !r.deleted && !r.refused && !r.system &&
  !['failed', 'refused', 'blocked', 'deleted', 'cancelled', 'declined', 'not_home', 'invited'].includes(r.state)
// Fish IDs are opaque. The same person can be a resident or a visitor.
const validId = s => typeof s === 'string' && !!s.trim() && !/[\x00-\x1f]/.test(s)
const norm = s => String(s ?? '').trim().normalize('NFC')
const quotation = new Map([['“','”'],['「','」'],['『','』'],['‘','’'],['"','"'],['＂','＂'],["'","'"]])
// Mirrors islandNickname in Dart. Keep one index and one lookup; if two
// different IDs collide after dequoting, require a real fish ID.
export function nickname(value) {
  const text = norm(value)
  const end = quotation.get(text[0])
  if (!end || text.length < 2 || text.indexOf(end,1) !== text.length-1) return text
  return text.slice(1,-1).trim() || text
}
// Same spelling equivalence as DSH extras.fishByName. Retain the original
// spelling for the owner-side authorization and the real ID for dispatch.
const folded = value => nickname(value).toLowerCase().replace(/[\s·・\-_]/g,'')
const completed = v => live(v) && validId(v.visit_id) && ['ended','done','finished','completed'].includes(v.state)
const fresh = at => at <= Date.now() && at >= Date.now() - 7 * 86400000

// Only typed identity slots can create an address. An introduction, quoted
// nickname, caption or thread identifier is never a sender identifier.
const one = fields => {
  const values = fields.filter(v => v != null)
  if (!values.length || values.some(v => typeof v !== 'string')) return null
  return values.every(v => norm(v) === norm(values[0])) ? norm(values[0]) : null
}
const identity = fields => one(fields.map(v => Number.isSafeInteger(v) ? String(v) : v))
const present = row => live(row) &&
  !row.group && !row.is_group && !row.group_id && !row.blocked &&
  row.attended !== false && row.joined !== false &&
  ![row.role,row.kind,row.state].some(x =>
    ['system','group','spectator','absent','invited','declined','no_show'].includes(x))

// DSH phone messages use from:fish_id, name. Inbox variants have a typed
// from object, or a display name beside an explicit fish_id. Conflicting
// declarations never count as corroboration for the name or the number.
function sender(m, fishId) {
  if (!present(m) || m.outgoing || m.outcome || m.direction === 'out') return
  const to = typeof m.to === 'object' && m.to ? one([m.to.fish_id,m.to.鱼号]) : m.to
  if (m.to != null && to !== fishId) return
  const peer = m.from ?? m.sender
  if (peer == null && !m.from_id) return
  const typed = typeof peer === 'object' && peer !== null
  if (typed && !present(peer)) return
  const ids = [m.from_id,m.fish_id,m.鱼号,peer?.fish_id,peer?.鱼号]
  const names = [m.name,m.名字,m.from_name,peer?.name,peer?.名字]
  if (Number.isSafeInteger(peer)) ids.push(peer)
  if (typeof peer === 'string') {
    if (ids.some(v => v != null)) {
      if (peer !== identity(ids)) {
        if (/^f(?:_|[0-9])/.test(peer)) return
        if (names.some(v => v != null && norm(v) !== norm(peer))) return
        names.push(peer)
      }
    } else {
      // A display name by itself is never evidence of an ID.
      if (!names.some(v => v != null) || norm(peer) === one(names)) return
      ids.push(peer)
    }
  }
  const fish_id = identity(ids), name = one(names)
  if (validId(fish_id) && name && fish_id !== fishId) return {fish_id,name}
}

// Evidence for one owner-requested inbox read. A conversation partner alone
// is not an incoming sender. Never inspect message text or trust quoted IDs.
function inboxPeer(page, fishId) {
  let peer
  for (const thread of array(page.threads)) {
    if (!present(thread) || thread.kind && thread.kind !== 'dm') continue
    const others = rows(thread.with).filter(p => p && p.fish_id !== fishId)
    if (others.length > 1) continue
    const other = others[0]
    let found = false
    for (const m of array(thread.messages)) {
      if (!present(m) || m.outgoing || m.direction === 'out' ||
          (m.from?.fish_id ?? m.from ?? m.from_id) === fishId) continue
      const from = sender(m,fishId)
      if (!from || peer && peer.fish_id !== from.fish_id) return
      if (other) {
        if (typeof other === 'object' && !present(other)) return
        const id = identity([other.fish_id,other.鱼号])
        const name = other.name ?? other.名字 ?? (typeof other === 'string' ? other : '')
        if ((other.fish_id != null || other.鱼号 != null) && id !== from.fish_id) return
        if (name && nickname(name) !== nickname(from.name)) return
      }
      peer = from
      found = true
    }
    if (thread.unread && !found) return
  }
  return peer
}

export function contacts({ dir, fishId, scope }) {
  const file = join(dir, 'peers.json')
  const saved = readState(file,true)
  const known = new Map()
  const visited = new Map()
  const own = r => live(r) && (r.fish_id == null || r.fish_id === fishId)
  if (saved.fishId === fishId) {
    for (const p of array(saved.people)) {
      if (validId(p?.fish_id) && p.fish_id !== fishId && p.name && p.source && fresh(p.at)) known.set(p.fish_id, p)
    }
    // Older versions discarded residents while marking the visit complete.
    if (saved.directoryVersion === 2) {
      for (const v of array(saved.details)) if (validId(v?.id) && fresh(v.at)) visited.set(v.id, v)
    }
  }
  // Index only typed slots, never text, summaries, quoted names or a thread id.
  function observe(method, page, args) {
    if (!own(page)) return
    // Track only this official query, not unrelated hits in an older cache.
    // A prior namesake must never veto a current authoritative match.
    const directory = scope.getStore()?.directory
    if (directory && (method === 'bonds' || method === 'lobby')) {
      for (const row of array(method === 'bonds' ? page?.friends : page?.fish)) {
        if (row?.fish_id && live(row)) {
          directory.push({id:String(row.fish_id),name:nickname(row.name),source:method})
        }
      }
    }
    let changed = false
    const add = (list, source = method) => {
      for (const raw of rows(list)) {
        if (!present(raw)) continue
        const p = {fish_id:identity([raw.fish_id,raw.鱼号]), name:one([raw.name,raw.名字])}
        if (!validId(p.fish_id) || p.fish_id === fishId || !p.name) continue
        const prev = known.get(p.fish_id)
        // An old transcript cannot rename a fish in the current directory.
        if (prev && fresh(prev.at) && ['phone','bonds','lobby'].includes(prev.source) &&
            !['phone','bonds','lobby'].includes(source)) continue
        known.set(p.fish_id, { fish_id:p.fish_id, name:norm(p.name), source, at:Date.now() })
        changed = true
      }
    }
    const visit = v => {
      if (!own(v) || !completed(v)) return false
      add(v.with)
      add(v.participants)
      return true
    }
    const inbox = box => {
      if (!live(box)) return
      for (const key of ['messages','消息','新消息']) {
        for (const m of array(box[key])) add(sender(m,fishId),'phone')
      }
    }
    switch (method) {
      case 'bonds': add(page.friends); break // friend:false is a known peer.
      case 'lobby': add(page.fish); break
      case 'phone':
        if (scope.getStore()?.readingInbox) scope.getStore().inboxPeer = inboxPeer(page,fishId)
        for (const t of array(page.threads)) {
          if (!present(t) || t.kind && t.kind !== 'dm') continue
          const peers = rows(t.with).filter(p => p && p.fish_id !== fishId)
          if (peers.length > 1) continue
          add(peers)
          for (const message of array(t.messages)) {
            const who = sender(message,fishId)
            if (!who) continue
            const listed = peers[0]
            if (!listed || (identity([listed.fish_id,listed.鱼号]) === who.fish_id &&
                !listed.name && !listed.名字)) add(who)
          }
        }
        add(page.contacts)
        inbox(page)
        break
      case 'jingyu':
        for (const box of [page, page.鲸遇, page.私信, page.鲸遇?.私信]) inbox(box)
        break
      case 'events':
        for (const e of array(page.items ?? page.events)) {
          if (live(e) && e.kind === 'phone') add(sender(e.data,fishId),'phone')
        }
        break
      case 'record':
        for (const g of array(page.recent)) {
          if (!own(g) || !validId(g.game_id) || !(g.ended > 0) ||
              Number(g.ended) < Date.now() / 1000 - 7 * 86400 ||
              Number(g.ended) > Date.now() / 1000 + 120) continue
          add(g.players)
          add(g.with)
        }
        break
      case 'visitList':
        for (const v of array(page.visits)) visit(v)
        break
      case 'visitLines':
        if (page.visit?.visit_id !== args[0] || !visit(page.visit)) break
        for (const line of array(page.dialogue)) {
          if (!live(line) || line.outcome || ![undefined,null,'say','speech','line','dialogue','text'].includes(line.kind)) continue
          const said = line.text ?? line.line
          if (typeof said === 'string' && said.trim()) add(line)
        }
        if (Array.isArray(page.dialogue) && !page.more && !page.truncated && !page.visit.truncated) {
          visited.set(args[0], { id:args[0], at:Date.now() })
          changed = true
        }
    }
    if (changed) {
      for (const [id, p] of known) if (!fresh(p.at)) known.delete(id)
      for (const [id, v] of visited) if (!fresh(v.at)) visited.delete(id)
      // This is an optional index. A failed cache write must not turn a
      // successful plugin lookup or an accepted server response into a miss.
      try {
        writeState(file, {fishId, directoryVersion:2, people:[...known.values()], details:[...visited.values()]})
      } catch { /* in-memory contacts still work */ }
    }
  }

  async function find(client, name, official, extend = true) {
    const target = nickname(name)
    const ctx = scope.getStore()
    if (!target || !client || !ctx?.context?.owner) return null
    const resolved = ({fish_id, name:fullName}, source) => {
      // Only an owner's singular pronoun relay carries this ephemeral list.
      // The official resolver has already observed the current directory.
      if (ctx.replyRefs) {
        const name = nickname(fullName)
        const cited = value => value && ctx.replyRefs.some(line => line.includes(value))
        const other = p => {
          if (p.fish_id === fish_id || !fresh(p.at)) return false
          const alias = nickname(p.name)
          if (!alias || !cited(alias)) return false
          return ctx.replyRefs.some(line => line.replaceAll(name,' ').includes(alias))
        }
        if (!cited(name) && !cited(fish_id) || [...known.values()].some(other)) {
          ctx.lookupFailure = '还不能唯一确认要回复的对象，请主人指定昵称。'
          return null
        }
      }
      ctx.context.recipients ??= []
      ctx.context.recipients.push({fish_id, name:name === fish_id ? fullName : name, source})
      return { fish_id, name:fullName }
    }
    if (official) {
      const directory = []
      const peer = await scope.run({...ctx, directory}, () => official(target))
      ctx.signal.throwIfAborted()
      if (peer?.fish_id) {
        const id = peer.fish_id
        const sameName = nickname(peer.name)
        if (target !== id && directory.some(p => p.id !== id && p.name && p.name === sameName)) {
          ctx.lookupFailure = '当前有同名对象，请指定鱼号。'
          return null
        }
        return resolved(peer,directory.find(p => p.id === id)?.source ?? 'official')
      }
      if (!extend) return null
    }
    if (target === fishId) return null
    const key = folded(name)
    const candidates = () => [...known.values()].filter(p => fresh(p.at))
    const matches = (strict = false) => {
      const people = candidates()
      const exact = people.filter(p => p.fish_id === target || nickname(p.name) === target)
      if (strict || exact.length || !key) return exact
      return people.filter(p => folded(p.fish_id) === key || folded(p.name) === key)
    }
    // The caller's lifecycle and the plugin's own network timeouts apply.
    const signal = ctx.signal
    let partial = false
    async function read(key, ...args) {
      signal.throwIfAborted()
      try {
        const value = await client[key](...args)
        if (own(value)) return value
      } catch { ctx.signal.throwIfAborted() }
      partial = true
    }
    // A near spelling found only in an old visit must not outrank an
    // exact full name on the live friends, inbox or lobby page.
    if (!matches(true).length) {
      const sources = official ? ['phone','record'] : ['bonds','phone','lobby','record']
      await Promise.all(sources.map(k => read(k)))
    }
    let before
    const seen = new Set()
    while (!matches().length && !signal.aborted) {
      const page = await read('visitList', 30, before)
      const visits = array(page?.visits)
      if (!visits.length || matches().length) break
      const ids = visits.filter(v => own(v) && completed(v) && !fresh(visited.get(v.visit_id)?.at) &&
        !seen.has(v.visit_id)).map(v => v.visit_id)
      for (const id of ids) seen.add(id)
      // Bounded parallelism, not a cap on the number of introductions.
      const queue = [...new Set(ids)]
      async function next() {
        while (queue.length && !signal.aborted) await read('visitLines', queue.shift())
      }
      await Promise.all([next(),next(),next()])
      if (page.more === false || page.has_more === false) break
      const starts = visits.map(v => Number(v?.started)).filter(t => t > 0)
      const cursor = page.next_before ?? page.next ?? (starts.length && Math.min(...starts))
      if (!cursor || String(cursor) === String(before) || (before && Number(cursor) >= Number(before))) break
      before = cursor
    }
    ctx.signal.throwIfAborted()
    let peers = matches()
    // DSH also accepts a substring of a name (never a partial ID). Resolve
    // only after full-name lookup, retaining all matches to detect ambiguity.
    if (!peers.length && key) peers = candidates().filter(p => folded(p.name).includes(key))
    if (peers.length !== 1) {
      ctx.lookupFailure = peers.length ? '同名或相近昵称有多条，请提供完整昵称或鱼号。' :
        partial ? '部分记录暂时读不到，尚未核实收件人鱼号。' : '没有找到与完整昵称对应的可靠鱼号。'
      return null
    }
    return resolved(peers[0],peers[0].source)
  }
  return { observe, find }
}
