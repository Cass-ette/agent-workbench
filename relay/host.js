import { existsSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import WebSocket from 'ws'
import qrcode from 'qrcode-generator'
import { directory, digest, origin, read, save } from './config.js'
import { desktop, rpc } from './desktop.js'
import { phoneApprovals } from './phone.js'
import { handshake, createIdentity, fingerprint } from './public/channel.js'

const managed = process.argv[2] === '--managed'
const root = directory(process.env.WORKBENCH_HOME || join(homedir(), '.agent-workbench'))
const endpoint = join(root, 'remote.json')
const config = read((!managed && process.argv[2]) || join(root, 'host.json'))
if (!/^[\w-]{43}$/.test(config.token)) throw Error('主机配置无效')
const site = origin(config.origin)
const path = join(root, 'trust-' + digest(site.origin).toString('hex').slice(0, 24) + '.json')
if (!existsSync(path)) {
  const identity = await createIdentity(true)
  save(path, { key: await crypto.subtle.exportKey('jwk', identity.privateKey), devices: {} })
}
const trust = read(path)
const { d, ...publicKey } = trust.key
const algorithm = { name: 'ECDSA', namedCurve: 'P-256' }
const identity = {
  privateKey: await crypto.subtle.importKey('jwk', trust.key, algorithm, false, ['sign']),
  publicKey: await crypto.subtle.importKey('jwk', { ...publicKey, key_ops: ['verify'] }, algorithm, true, ['verify']),
}
const peers = new Map()
const hostId = await fingerprint(btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.exportKey('raw', identity.publicKey)))))
const phone = phoneApprovals({
  origin: site.origin, hostId, enrolled: trust.phone,
  persist(key) {
    save(path, { ...trust, phone: key })
    trust.phone = key
  },
})
const log = message => { if (!managed) console.log(message) }
const emit = data => process.stdout.write(JSON.stringify(data) + '\n')
const requests = new Map()
let serial = 0
function call(payload) {
  if (!managed) return rpc(endpoint, payload)
  return new Promise((resolve, reject) => {
    const rpc = ++serial
    const timeout = setTimeout(() => { requests.delete(rpc); reject(Error()) }, 12000)
    requests.set(rpc, response => { clearTimeout(timeout); requests.delete(rpc); resolve(response) })
    emit({ rpc, payload })
  })
}
let qr = ''
let expiry
function report() {
  if (!managed || stopping) return
  emit({ state: {
    origin: site.origin, hostId, online: socket?.readyState === 1, qr, temporary: !!config.qrOnly,
    phone: phone.state(),
    pending: [...peers.values()].filter(p => p.id && !p.desktop).map(p => p.id),
    devices: Object.entries(trust.devices).map(([id, item]) => ({ id, mode: item.mode })),
  } })
}
function hideCode() { clearTimeout(expiry); qr = ''; report() }
function showCode(code) {
  if (config.qrOnly && !/^[\w-]{43}$/.test(code)) throw Error()
  const image = qrcode(0, 'M')
  const pairUrl = site.origin + '/#pair=' + hostId + (code ? '.' + code : '')
  image.addData(pairUrl)
  image.make()
  qr = image.createDataURL(5).split(',')[1]
  clearTimeout(expiry)
  if (code) expiry = setTimeout(hideCode, 120000)
  report()
}
function invite() {
  if (!managed || socket?.readyState !== 1) return
  if (config.qrOnly) socket.send(JSON.stringify({ invite: true }))
  else showCode()
}
let backoff = 1000
let stopping = false
let socket
let retry
function disconnect(peer, notify = true) {
  if (peers.get(peer.route) !== peer) return
  peers.delete(peer.route)
  phone.forget(peer)
  report()
  clearTimeout(peer.timer)
  peer.desktop?.close().catch(() => {})
  if (notify && peer.ws.readyState === 1) peer.ws.send(JSON.stringify({ route: peer.route, close: true }))
}
function send(peer, packet, approved) {
  if (peers.get(peer.route) !== peer || peer.ws.readyState !== 1) return
  const frame = JSON.stringify({ route: peer.route, packet, approved })
  if (frame.length > 2000000 || peer.ws.bufferedAmount > 2000000) return disconnect(peer)
  peer.ws.send(frame)
}
async function approve(peer, mode) {
  phone.forget(peer)
  clearTimeout(peer.timer)
  peer.desktop = desktop(call, mode)
  report()
  send(peer, await peer.channel.seal({ ready: true, mode }), config.qrOnly ? peer.id : undefined)
}
async function receive(peer, packet) {
  if (!peer.exchange) {
    peer.exchange = await handshake(identity, 'host', site.origin)
    if (typeof packet.id !== 'string' || typeof packet.eph !== 'string') throw Error()
    peer.hello = { id: packet.id, eph: packet.eph }
    const proof = await peer.exchange.sign(peer.hello)
    send(peer, { ...peer.exchange.hello, proof })
    return
  }
  if (!peer.channel) {
    peer.channel = await peer.exchange.complete(peer.hello, packet.proof)
    peer.id = await fingerprint(peer.hello.id)
    const saved = trust.devices[peer.id]
    if (peers.get(peer.route) !== peer) return
    if (saved?.key === peer.hello.id) return approve(peer, saved.mode)
    if (managed) phone.request(peer)
    log('新设备 ' + peer.id + ' · 电脑 ' + hostId)
    log('请在浏览器核对两个指纹。只读输入 view ' + peer.id + '，允许接管输入 control ' + peer.id)
    send(peer, await peer.channel.seal({ pending: true }))
    report()
    return
  }
  if (!peer.desktop) throw Error()
  const req = await peer.channel.open(packet)
  let response
  try {
    response = { value: await peer.desktop.handle(req) }
  } catch {
    response = { error: '操作未确认，请检查工作台是否已开启接续、任务是否仍在运行，并核对输入权。' }
  }
  send(peer, await peer.channel.seal(response))
}
function connect() {
  const ws = socket = new WebSocket(site.origin.replace(/^http/, 'ws') + '/host', {
    headers: { Authorization: 'Bearer ' + config.token }, handshakeTimeout: 10000,
    maxPayload: 70000, perMessageDeflate: false, followRedirects: false,
  })
  let lastPing = Date.now()
  const interval = setInterval(() => {
    if (Date.now() - lastPing > 45000) ws.terminate()
  }, 10000)
  ws.on('ping', () => { lastPing = Date.now() })
  ws.on('open', () => {
    log('已连接 ' + site.origin + '，输入 list 查看设备，revoke 加指纹可撤销，quit 断开。')
    backoff = 1000
    if (managed) { report(); invite(); return }
    Promise.resolve().then(() => rpc(endpoint, { op: 'ping' })).then(result => {
      if (!result.ok) throw Error()
      console.log('工作台已就绪')
    }).catch(() => console.log('请在桌面工作台「手机连接」中开启接续。'))
  })
  ws.on('message', raw => {
    try {
      const { route, packet, close, code, consumed } = JSON.parse(raw)
      if (managed && config.qrOnly && code) return showCode(code)
      if (managed && config.qrOnly && consumed) return hideCode()
      if (typeof route !== 'string' || !/^[a-f0-9-]{36}$/.test(route)) throw Error()
      let peer = peers.get(route)
      if (close) { if (peer) disconnect(peer, false); return }
      if (!peer) {
        if (peers.size >= 8 || !packet?.eph) throw Error()
        peer = { route, ws }
        peer.timer = setTimeout(() => disconnect(peer), 120000)
        peers.set(route, peer)
      }
      if (peer.busy) return disconnect(peer)
      peer.busy = true
      receive(peer, packet).catch(() => disconnect(peer)).finally(() => { peer.busy = false })
    } catch { ws.terminate() }
  })
  ws.on('error', () => ws.terminate())
  ws.on('close', () => {
    clearInterval(interval)
    hideCode()
    for (const peer of peers.values()) disconnect(peer, false)
    if (stopping) return
    log('中继已断开，请检查主机配置或网络。稍后自动重连。')
    retry = setTimeout(connect, backoff)
    backoff = Math.min(30000, backoff * 2)
  })
}

const input = createInterface({ input: process.stdin })
function grant(peer, mode) {
  if (!peer || peer.desktop || peers.get(peer.route) !== peer || peer.ws.readyState !== 1) return false
  const devices = { ...trust.devices, [peer.id]: { key: peer.hello.id, mode } }
  save(path, { ...trust, devices })
  trust.devices = devices
  approve(peer, mode).catch(() => disconnect(peer))
  return true
}
input.on('line', line => {
  if (managed && line.startsWith('{')) {
    const { rpc, response, phoneRequest } = JSON.parse(line)
    if (phoneRequest) {
      try {
        if (phoneRequest.hostId !== hostId || phoneRequest.origin !== site.origin) return
        if (phoneRequest.action === 'enroll') {
          if (phone.enroll(phoneRequest.key)) setTimeout(report, 120100).unref()
        } else {
          phone.answer(phoneRequest, (peer, action) => {
            if (action !== 'deny') return grant(peer, action)
            disconnect(peer)
            return true
          })
        }
      } catch { /* Invalid, expired or unpersistable request: do not grant access. */ }
      report()
      return
    }
    requests.get(rpc)?.(response)
    return
  }
  const [action, id] = line.trim().split(/\s+/)
  if (action === 'quit') return stop()
  if (action === 'invite') return invite()
  if (action === 'list') {
    for (const [key, value] of Object.entries(trust.devices)) log(key + ' ' + value.mode)
    return
  }
  if (!/^[a-f0-9]{20}$/.test(id)) return log('请输入有效设备指纹。')
  if (managed && action.startsWith('phone-')) {
    try { phone.local(action, id) } catch { /* Keep the previous binding. */ }
    report()
    return
  }
  if (action === 'revoke') {
    delete trust.devices[id]
    if (config.qrOnly && socket?.readyState === 1) socket.send(JSON.stringify({ forget: id }))
    for (const peer of peers.values()) if (peer.id === id) disconnect(peer)
    save(path, trust)
    report()
    return log('已撤销 ' + id)
  }
  const peer = [...peers.values()].find(item => item.id === id && !item.desktop)
  if (!peer || !['control', 'view'].includes(action)) return log('没有对应的待确认设备。')
  try { grant(peer, action) } catch { log('未能保存授权，请检查设备信任目录。') }
})
function stop() {
  if (stopping) return
  stopping = true
  clearTimeout(expiry)
  clearTimeout(retry)
  input.close()
  socket?.terminate()
}
if (managed) {
  process.stdout.on('error', () => process.exit(1))
  input.on('close', stop)
  report()
}
process.on('SIGINT', stop)
process.on('SIGTERM', stop)
connect()
