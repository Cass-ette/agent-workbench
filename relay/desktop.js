import { randomUUID } from 'node:crypto'
import { request } from 'node:http'
import { read } from './config.js'

// No forwarding raw browser requests or headers. Only the desktop can grant an
// input lease. Each new connection gets a new client ID, including reconnects.
export function rpc(path, payload) {
  const endpoint = read(path)
  if (endpoint.schema !== 1 || !Number.isInteger(endpoint.port) || endpoint.port < 1 ||
      endpoint.port > 65535 || typeof endpoint.token !== 'string' || !/^[a-zA-Z0-9_-]{32,128}$/.test(endpoint.token)) throw Error()
  const body = Buffer.from(JSON.stringify(payload))
  return new Promise((resolve, reject) => {
    const req = request({
      host: '127.0.0.1', port: endpoint.port, path: '/rpc', method: 'POST', agent: false,
      signal: AbortSignal.timeout(8000),
      headers: { Authorization: 'Bearer ' + endpoint.token, 'Content-Type': 'application/json', 'Content-Length': body.length },
    }, res => {
      if (res.statusCode !== 200) { res.resume(); reject(Error()); return }
      const parts = []
      let size = 0
      res.on('error', reject)
      res.on('data', part => {
        if ((size += part.length) > 4 * 1024 * 1024) res.destroy(Error())
        else parts.push(part)
      })
      res.on('end', () => {
        try { resolve(JSON.parse(Buffer.concat(parts).toString())) } catch { reject(Error()) }
      })
    })
    req.on('error', reject)
    req.end(body)
  })
}

export function desktop(call, mode) {
  const client_id = randomUUID()
  let selected
  let closed = false
  let claimed = false
  const send = async body => {
    if (closed) throw Error()
    const response = await call({ ...body, client_id })
    if (!response.ok) throw Error()
    return response.value
  }
  async function release() {
    if (!selected) return
    const { id: session_id, chat } = selected
    selected = undefined
    claimed = false
    await send(chat ? { op: 'chat', action: 'release', session_id } : { op: 'detach', session_id }).catch(() => {})
  }
  async function sessions() {
    const result = await send({ op: 'state' })
    return result.sessions.filter(row => row.running).map(({ id, title, client, chat, phase }) =>
      ({ id, title, client, chat: !!chat, phase }))
  }
  return {
    async close() {
      const pending = release()
      closed = true
      await pending
    },
    async handle(req) {
      if (req.op === 'list') { await release(); return { sessions: await sessions() } }
      if (req.op === 'open') {
        await release()
        selected = (await sessions()).find(row => row.id === req.id)
        if (!selected) throw Error()
      }
      if (!selected || req.id !== selected.id) throw Error()
      const session_id = selected.id
      const chat = (action, extra) => send({ op: 'chat', action, session_id, ...extra })
      const terminal = (op, extra) => send({ op, session_id, ...extra })
      const poll = async () => {
        const snapshot = selected.chat ? await chat('state') : await terminal('output', {
          after: Number.isSafeInteger(req.after) && req.after >= 0 ? req.after : 0,
          read_only: !claimed,
        })
        if (!snapshot.can_write) claimed = false
        return snapshot
      }
      if (['open', 'poll'].includes(req.op)) return poll()
      if (mode !== 'control') throw Error()
      if (req.op === 'claim' || req.op === 'release') {
        claimed = false
        if (selected.chat) {
          const snapshot = await chat(req.op)
          claimed = req.op === 'claim' && snapshot.can_write === true
          return snapshot
        }
        await terminal(req.op === 'claim' ? 'attach' : 'detach')
        claimed = req.op === 'claim'
        return poll()
      }
      if (!claimed) throw Error()
      if (req.op === 'send' && typeof req.text === 'string' && req.text.trim() &&
          Buffer.byteLength(req.text) <= 16384 && /^[a-f0-9-]{36}$/.test(req.input_id)) {
        if (selected.chat) return chat('send', { input_id: req.input_id, text: req.text })
        if (/[\x00-\x1f\x7f]/.test(req.text)) throw Error()
        await terminal('input', { input_id: req.input_id, data: Buffer.from(req.text + '\r').toString('base64') })
        return poll()
      }
      if (selected.chat && req.op === 'decision' && typeof req.request_id === 'string' && typeof req.allow === 'boolean') {
        return chat('decision', { request_id: req.request_id, allow: req.allow })
      }
      if (selected.chat && req.op === 'stop' && typeof req.turn_id === 'string') {
        return chat('stop', { turn_id: req.turn_id })
      }
      throw Error()
    },
  }
}
