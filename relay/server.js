import { createServer } from 'node:http'
import { readFileSync, unlinkSync } from 'node:fs'
import { join } from 'node:path'
import { randomUUID } from 'node:crypto'
import { WebSocketServer } from 'ws'
import { origin, matches, read, save, token } from './config.js'
import { options, finish, identityProvider } from './auth.js'
import { pairing } from './pairing.js'

const root = process.env.RELAY_DATA || 'data'
const file = join(root, 'server.json')
const config = read(file)
const site = origin(config.origin)
const provider = identityProvider(process.env)
if (config.qrOnly && (provider || config.oidcOnly)) throw Error('请勿混用扫码专用模式与 OIDC。')
if (config.oidcOnly && !provider) throw Error('此实例只允许 OIDC 登录，请配置身份提供商。')
const files = new Map(Object.entries({
  '/': 'public/index.html', '/app.js': 'public/app.js', '/style.css': 'public/style.css',
  '/channel.js': 'public/channel.js',
  '/passkey.js': 'node_modules/@simplewebauthn/browser/dist/bundle/index.umd.min.js',
  '/terminal.js': 'node_modules/@xterm/xterm/lib/xterm.js',
  '/terminal.css': 'node_modules/@xterm/xterm/css/xterm.css',
}).map(([route, path]) => [route, readFileSync(new URL(path, import.meta.url))]))

const flows = new Map()
const sessions = new Map()
const peers = new Map()
let host
let attempts = 0
let minute = 0
const secure = site.protocol === 'https:'
const prefix = secure ? '__Host-awb-' : 'awb-'
const cookie = (req, name) => req.headers.cookie?.split(/;\s*/).find(s => s.startsWith(prefix + name + '='))?.split('=')[1]
function setCookie(res, name, value, seconds) {
  res.appendHeader('Set-Cookie', prefix + name + '=' + value + '; HttpOnly; Path=/; SameSite=Lax; Max-Age=' + seconds + (secure ? '; Secure' : ''))
}
function remove(id) {
  sessions.delete(id)
  for (const ws of peers.values()) if (ws.session === id) ws.close(4001)
}
const qr = config.qrOnly && pairing(config.devices, devices => save(file, { ...config, devices }), remove)
function session(req) {
  if (!qr) return cookie(req, 'session')
  const key = req.headers.upgrade
    ? /^awb,\s*auth\.([\w-]{43})$/.exec(req.headers['sec-websocket-protocol'])?.[1]
    : /^Bearer ([\w-]{43})$/.exec(req.headers.authorization)?.[1]
  return qr.identify(key)
}
function active(id) { return qr ? qr.active(id) : sessions.get(id) > Date.now() }
function issue(req, res) {
  remove(cookie(req, 'session'))
  if (sessions.size >= 32) remove(sessions.keys().next().value)
  const id = token()
  sessions.set(id, Date.now() + 8 * 3600_000)
  setCookie(res, 'session', id, 8 * 3600)
}
function fail(res, status = 403) {
  res.writeHead(status, { 'Content-Type': 'application/json' })
  res.end('{}')
}
function begin(res, flow) {
  if (flows.size >= 128) throw Error()
  const id = token()
  flows.set(id, { ...flow, expires: Date.now() + 180_000 })
  setCookie(res, 'flow', id, 180)
}
function consume(req, res, type) {
  const id = cookie(req, 'flow')
  const flow = flows.get(id)
  flows.delete(id)
  setCookie(res, 'flow', '', 0)
  if (!flow || flow.type !== type || flow.expires <= Date.now()) throw Error()
  return flow
}
async function handle(req, res) {
  res.setHeader('Cache-Control', 'no-store')
  res.setHeader('Cross-Origin-Resource-Policy', 'same-origin')
  res.setHeader('X-Content-Type-Options', 'nosniff')
  res.setHeader('Referrer-Policy', 'no-referrer')
  res.setHeader('Content-Security-Policy', "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' " + site.origin.replace(/^http/, 'ws') + "; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
  if (req.headers.host !== site.host) return fail(res)
  const id = session(req)
  const json = value => {
    res.writeHead(200, { 'Content-Type': 'application/json' })
    res.end(JSON.stringify(value))
  }
  if (req.method === 'GET' || (req.method === 'HEAD' && files.has(req.url))) {
    if (files.has(req.url)) {
      const type = req.url === '/' ? 'text/html' : req.url.endsWith('css') ? 'text/css' : 'text/javascript'
      res.writeHead(200, { 'Content-Type': type + '; charset=utf-8' })
      return res.end(files.get(req.url))
    }
    if (req.url === '/status') return json({
      signedIn: active(id), online: active(id) && !!host,
      qrOnly: !!qr, registration: !!config.bootstrapHash, passkey: !config.oidcOnly && !qr, oidc: !!provider,
    })
    if (provider && req.url.startsWith('/oidc/callback?')) {
      try {
        const flow = consume(req, res, 'oidc')
        if (!await provider.finish(new URL(req.url, site), flow)) throw Error()
        issue(req, res)
        res.writeHead(303, { Location: '/' })
      } catch { res.writeHead(303, { Location: '/#denied' }) }
      return res.end()
    }
    return fail(res, 404)
  }
  if (req.method !== 'POST' || req.headers.origin !== site.origin || req.headers['content-type'] !== 'application/json') return fail(res)
  if (req.url === '/logout') {
    if (qr) { qr.remove(id); return json({}) }
    remove(id)
    setCookie(res, 'session', '', 0)
    flows.delete(cookie(req, 'flow'))
    return json({})
  }
  // Single-owner server. Bound expensive login attempts independently of proxy headers.
  const window = Math.floor(Date.now() / 60_000)
  if (minute !== window) { attempts = 0; minute = window }
  if (++attempts > 60) return fail(res, 429)
  let length = 0
  const parts = []
  for await (const part of req) {
    if ((length += part.length) > 65536) return fail(res, 413)
    parts.push(part)
  }
  const body = JSON.parse(Buffer.concat(parts).toString())
  if (qr) {
    if (req.url !== '/pair' || !host) return fail(res)
    const key = qr.exchange(body.code)
    send(host, { consumed: true })
    return json({ key })
  }
  if (req.url === '/oidc' && provider) {
    const { redirect, ...flow } = await provider.begin(site.origin)
    begin(res, { type: 'oidc', ...flow })
    return json({ redirect })
  }
  if (config.oidcOnly) return fail(res)
  if (req.url === '/options') {
    const registration = !config.credential
    const opts = await options(config, body.code)
    begin(res, { type: 'passkey', registration, challenge: opts.challenge })
    return json({ registration, optionsJSON: opts })
  }
  if (req.url === '/finish') {
    const flow = consume(req, res, 'passkey')
    await finish(config, flow, body, next => {
      save(file, next)
      Object.assign(config, next)
    })
    if (flow.registration) {
      try { unlinkSync(join(root, 'bootstrap.txt')) } catch { /* already invalidated */ }
    }
    issue(req, res)
    return json({})
  }
  fail(res, 404)
}

const server = createServer({ requestTimeout: 15000, headersTimeout: 10000 }, (req, res) => {
  handle(req, res).catch(() => fail(res))
})
server.maxConnections = 64
const sockets = new WebSocketServer({
  noServer: true, maxPayload: 2 * 1024 * 1024, perMessageDeflate: false,
  handleProtocols: protocols => protocols.has('awb') ? 'awb' : false,
})
function send(ws, msg) {
  if (!ws || ws.readyState !== 1) return
  if (ws.bufferedAmount > 2 * 1024 * 1024) return ws.terminate()
  ws.send(JSON.stringify(msg))
}
server.on('upgrade', (req, socket, head) => {
  const deny = () => socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n')
  if (req.headers.host !== site.host) return deny()
  const desktop = req.url === '/host'
  const id = session(req)
  if (desktop) {
    if (host || req.headers.origin || !matches(/^Bearer (\S+)$/.exec(req.headers.authorization)?.[1], config.hostHash)) return deny()
  } else if (req.url !== '/device' || req.headers.origin !== site.origin || !active(id) || peers.size >= 8) return deny()
  sockets.handleUpgrade(req, socket, head, ws => {
    ws.alive = true
    ws.on('pong', () => { ws.alive = true })
    ws.on('error', () => ws.terminate())
    if (desktop) {
      host = ws
      ws.on('close', () => {
        host = null
        if (qr) qr.clear()
        for (const peer of peers.values()) peer.close(4004)
      })
      ws.on('message', raw => {
        try {
          const { route, packet, close, invite, forget, approved } = JSON.parse(raw)
          if (qr && invite) return send(ws, { code: qr.issue() })
          if (qr && forget) return qr.forget(forget)
          const peer = peers.get(route)
          if (!peer || !active(peer.session)) return
          if (qr && approved) {
            try { qr.approve(peer.session, approved) } catch { return peer.close(4001) }
          }
          if (close && qr && qr.pending(peer.session)) qr.remove(peer.session)
          else if (close) peer.close(4003)
          else send(peer, packet)
        } catch { ws.terminate() }
      })
    } else {
      if (!host) return ws.close(4004)
      const route = randomUUID()
      ws.session = id
      peers.set(route, ws)
      ws.on('close', () => {
        peers.delete(route)
        send(host, { route, close: true })
      })
      ws.on('message', raw => {
        if (!active(id) || raw.length > 65536) return ws.close(4001)
        try { send(host, { route, packet: JSON.parse(raw) }) }
        catch { ws.terminate() }
      })
    }
  })
})
setInterval(() => {
  if (qr) qr.prune()
  for (const [key, flow] of flows) if (flow.expires < Date.now()) flows.delete(key)
  for (const key of sessions.keys()) if (!active(key)) remove(key)
  for (const ws of sockets.clients) {
    if (!ws.alive) ws.terminate()
    else { ws.alive = false; ws.ping() }
  }
}, 15000).unref()

server.listen(Number(process.env.PORT || 8787), '127.0.0.1', () => console.log('中继已启动 ' + site.origin))
