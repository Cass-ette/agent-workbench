import { existsSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import WebSocket from 'ws'
import { directory, digest, origin, read, save } from './config.js'
import { desktop, rpc } from './desktop.js'
import { handshake, createIdentity, fingerprint } from './public/channel.js'

const root = directory(process.env.WORKBENCH_HOME || join(homedir(), '.agent-workbench'))
const endpoint = join(root, 'remote.json')
const config = read(process.argv[2] || join(root, 'host.json'))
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
let backoff = 1000
let stopping = false
let socket
let retry
function disconnect(peer, notify = true) {
  if (peers.get(peer.route) !== peer) return
  peers.delete(peer.route)
  clearTimeout(peer.timer)
  peer.desktop?.close().catch(() => {})
  if (notify && peer.ws.readyState === 1) peer.ws.send(JSON.stringify({ route: peer.route, close: true }))
}
function send(peer, packet) {
  if (peers.get(peer.route) !== peer || peer.ws.readyState !== 1) return
  const frame = JSON.stringify({ route: peer.route, packet })
  if (frame.length > 2000000 || peer.ws.bufferedAmount > 2000000) return disconnect(peer)
  peer.ws.send(frame)
}
async function approve(peer, mode) {
  clearTimeout(peer.timer)
  peer.desktop = desktop(value => rpc(endpoint, value), mode)
  send(peer, await peer.channel.seal({ ready: true, mode }))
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
    if (saved?.key === peer.hello.id) return approve(peer, saved.mode)
    console.log('新设备 ' + peer.id + ' · 电脑 ' + await fingerprint(peer.exchange.hello.id))
    console.log('请在浏览器核对两个指纹。只读输入 view ' + peer.id + '，允许接管输入 control ' + peer.id)
    send(peer, await peer.channel.seal({ pending: true }))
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
    console.log('已连接 ' + site.origin + '，输入 list 查看设备，revoke 加指纹可撤销，quit 断开。')
    backoff = 1000
    Promise.resolve().then(() => rpc(endpoint, { op: 'ping' })).then(result => {
      if (!result.ok) throw Error()
      console.log('工作台已就绪')
    }).catch(() => console.log('请在桌面工作台「手机连接」中开启接续。'))
  })
  ws.on('message', raw => {
    try {
      const { route, packet, close } = JSON.parse(raw)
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
    for (const peer of peers.values()) disconnect(peer, false)
    if (stopping) return
    console.log('中继已断开，请检查主机配置或网络。稍后自动重连。')
    retry = setTimeout(connect, backoff)
    backoff = Math.min(30000, backoff * 2)
  })
}

const input = createInterface({ input: process.stdin })
input.on('line', line => {
  const [action, id] = line.trim().split(/\s+/)
  if (action === 'quit') return stop()
  if (action === 'list') {
    for (const [key, value] of Object.entries(trust.devices)) console.log(key, value.mode)
    return
  }
  if (!/^[a-f0-9]{20}$/.test(id)) return console.log('请输入有效设备指纹。')
  if (action === 'revoke') {
    delete trust.devices[id]
    for (const peer of peers.values()) if (peer.id === id) disconnect(peer)
    save(path, trust)
    return console.log('已撤销 ' + id)
  }
  const peer = [...peers.values()].find(item => item.id === id && !item.desktop)
  if (!peer || !['control', 'view'].includes(action)) return console.log('没有对应的待确认设备。')
  trust.devices[id] = { key: peer.hello.id, mode: action }
  save(path, trust)
  approve(peer, action).catch(() => disconnect(peer))
})
function stop() {
  stopping = true
  clearTimeout(retry)
  input.close()
  socket?.terminate()
}
process.on('SIGINT', stop)
process.on('SIGTERM', stop)
connect()
