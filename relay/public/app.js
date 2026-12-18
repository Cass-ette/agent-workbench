import { createIdentity, handshake, fingerprint } from './channel.js'
let invite = /^#pair=([a-f0-9]{20})(?:\.([\w-]{43}))?$/.exec(location.hash)
if (invite) history.replaceState(null, '', '/')
const expectedHost = invite?.[1]
let key
const authorization = () => key ? { Authorization: 'Bearer ' + key } : {}
const $ = id => document.getElementById(id)
const status = message => { $('status').textContent = message }
const show = id => {
  for (const section of document.querySelectorAll('section')) section.hidden = section.id !== id
}
async function post(path, data = {}) {
  const result = await fetch(path, { method: 'POST', redirect: 'error', headers: { 'Content-Type': 'application/json', ...authorization() }, body: JSON.stringify(data) })
  if (!result.ok) throw Error()
  return result.json()
}

function stored(key, value) {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('workbench', 1)
    open.onupgradeneeded = () => open.result.createObjectStore('devices')
    open.onerror = () => reject(open.error)
    open.onsuccess = () => {
      const tx = open.result.transaction('devices', value !== undefined ? 'readwrite' : 'readonly')
      const store = tx.objectStore('devices')
      const request = value === null ? store.delete(key) : value ? store.put(value, key) : store.get(key)
      tx.oncomplete = () => { open.result.close(); resolve(request.result) }
      tx.onabort = () => reject(tx.error)
    }
  })
}
async function device() {
  let identity = await stored('identity')
  if (!identity) {
    identity = await createIdentity()
    await stored('identity', identity)
  }
  return identity
}

let current
let selected
let terminal
let after = 0
let approval
let writing = false
let snapshot = ''
const queued = new Map()
const pausedQueues = new Set()
const drafts = new Map()
function resetSelection() {
  if (selected && queued.has(selected.id)) pausedQueues.add(selected.id)
  if (selected) drafts.set(selected.id, $('text').value)
  selected = null
  terminal?.dispose()
  terminal = null
  after = 0
  approval = null
  writing = false
  snapshot = ''
  $('messages').replaceChildren()
  $('terminal').replaceChildren()
  $('text').value = ''
  $('command').textContent = ''
  $('sessions').replaceChildren()
  $('title').textContent = ''
  $('compose').hidden = $('approval').hidden = true
}
function list(rows) {
  resetSelection()
  show('library')
  $('access').textContent = current.mode === 'control' ? '只读打开，接管输入后可以操作。' : '电脑已授权只读查看。'
  $('sessions').replaceChildren()
  if (!rows.length) $('sessions').textContent = '暂无运行中的任务，请先在电脑上打开一个会话。'
  for (const row of rows) {
    const button = document.createElement('button')
    const caption = document.createElement('small')
    caption.textContent = (row.client || '工作台') + (row.chat ? ' · 图形对话' : ' · 终端')
    button.append(caption, document.createTextNode(row.title || '未命名会话'))
    button.onclick = () => {
      if (current.busy) return
      selected = row
      $('text').value = drafts.get(row.id) || ''
      send('open')
    }
    $('sessions').append(button)
  }
}
function render(value) {
  show('workspace')
  selected.value = value
  $('title').textContent = selected.title
  writing = value.can_write === true && current.mode === 'control'
  $('lease').hidden = current.mode !== 'control'
  $('lease').textContent = writing ? '交还输入' : '接管输入'
  $('phase').textContent = (writing ? '正在控制' : '只读查看') + (value.phase === 'working' ? ' · 正在执行' : '')
  $('compose').hidden = !writing
  $('messages').hidden = !selected.chat
  $('terminal').hidden = selected.chat
  $('text').placeholder = selected.chat ? '输入消息' : '单行终端输入，发送时会按下回车'
  if (selected.chat) {
    const waiting = queued.get(selected.id)
    if (waiting?.length && waiting[0].input_id === value.last_input_id) {
      waiting.shift()
      if (!waiting.length) { queued.delete(selected.id); pausedQueues.delete(selected.id) }
    }
    if (waiting?.length && (!writing || value.phase === 'failed' || value.error ||
        value.rejected_input_id === waiting[0].input_id)) pausedQueues.add(selected.id)
  }
  updateComposer()
  if (selected.chat) {
    const content = JSON.stringify([value.messages, value.error])
    if (snapshot !== content) {
      snapshot = content
      const container = $('messages')
      const follow = container.scrollHeight - container.clientHeight - container.scrollTop < 60
      container.replaceChildren()
      for (const item of value.messages ?? []) {
        const block = document.createElement('article')
        const role = document.createElement('small')
        const mine = item.role === 'user'
        role.textContent = mine ? '你' : '助手'
        if (mine) block.className = 'mine'
        block.append(role, document.createTextNode(item.text))
        container.append(block)
      }
      if (value.error) container.append(document.createTextNode(value.error))
      if (follow) container.scrollTop = container.scrollHeight
    }
    approval = value.approval
    $('approval').hidden = !approval
    $('command').textContent = approval ? [approval.reason, approval.command].filter(Boolean).join('\n') : ''
    $('allow').hidden = $('deny').hidden = !writing
  } else {
    if (!terminal) {
      terminal = new window.Terminal({ cols: 90, rows: 23, fontSize: 13, disableStdin: true, scrollback: 1500,
        theme: { background: '#181825', foreground: '#e5e7f8' } })
      terminal.open($('terminal'))
    }
    if (value.truncated) terminal.writeln('\r\n[较早输出已截断]')
    if (value.data) terminal.write(Uint8Array.from(atob(value.data), c => c.charCodeAt(0)))
    after = value.after
  }
}

function updateComposer() {
  if (!selected?.value) return
  const { id, chat, value } = selected
  const busy = !!current?.busy
  const waiting = queued.get(id) || []
  const paused = pausedQueues.has(id)
  const active = chat && value.phase === 'working'
  const canStop = writing && active && !!value.turn_id
  $('stop').hidden = !canStop
  $('interruptSend').hidden = !canStop || paused || !$('text').value.trim()
  $('interruptSend').disabled = busy || waiting.length >= 10
  $('send').disabled = busy || !writing || paused || (chat && (value.closed || value.approval ||
    !['idle', 'interrupted', 'failed', 'working'].includes(value.phase) || waiting.length >= 10))
  $('send').textContent = active ? '排队发送' : '发送'
  const container = $('queueStatus')
  container.hidden = !chat || !waiting.length
  container.replaceChildren()
  if (!waiting.length) return
  container.append(`${paused ? '队列暂停' : '排队中'} · ${waiting.length}/10`)
  if (paused) {
    const resume = document.createElement('button')
    resume.textContent = '核对后继续'
    resume.disabled = busy || !writing
    resume.onclick = () => {
      if (current?.busy || !writing || selected?.id !== id) return
      pausedQueues.delete(id)
      updateComposer()
      drainQueue()
    }
    container.append(resume)
  }
  for (const item of waiting) {
    const row = document.createElement('div')
    const text = document.createElement('span')
    text.textContent = item.text
    const remove = document.createElement('button')
    remove.textContent = '移除'
    remove.disabled = busy
    remove.onclick = () => {
      if (current?.busy || !writing || selected?.id !== id) return
      const rest = waiting.filter(entry => entry !== item)
      if (rest.length) queued.set(id, rest)
      else { queued.delete(id); pausedQueues.delete(id) }
      updateComposer()
    }
    row.append(text, remove)
    container.append(row)
  }
}

function send(op, fields = {}) {
  const c = current
  if (!c?.mode || c.busy) return
  c.busy = op
  clearTimeout(c.poll)
  c.timeout = setTimeout(() => c.ws.close(), 16000)
  for (const id of ['send', 'stop', 'interruptSend', 'lease', 'back', 'refresh', 'allow', 'deny']) $(id).disabled = true
  const req = { op, id: selected?.id, after, ...fields }
  c.pending = req
  c.channel.seal(req).then(packet => c.ws.send(JSON.stringify(packet))).catch(() => c.ws.close())
}

async function receive(c, data) {
  const packet = JSON.parse(data)
  if (!c.channel) {
    c.channel = await c.exchange.complete(packet, packet.proof)
    c.host = packet.id
    if ((c.pinned && c.pinned !== c.host) || (expectedHost && expectedHost !== await fingerprint(c.host))) {
      c.error = '电脑身份已改变，已停止连接。请在电脑核实后重新配对。'
      throw Error()
    }
    $('hostId').textContent = await fingerprint(packet.id)
    $('deviceId').textContent = await fingerprint(c.exchange.hello.id)
    c.ws.send(JSON.stringify({ proof: await c.exchange.sign(packet) }))
    return
  }
  const message = await c.channel.open(packet)
  if (current !== c) return
  if (message.pending) { show('pair'); status('等待电脑确认…'); return }
  if (message.ready) {
    await stored('host', c.host)
    clearTimeout(c.handshakeTimer)
    c.mode = message.mode
    status('已加密连接')
    send('list')
    return
  }
  clearTimeout(c.timeout)
  for (const id of ['send', 'stop', 'interruptSend', 'lease', 'back', 'refresh', 'allow', 'deny']) $(id).disabled = false
  const op = c.busy
  const sent = c.pending
  c.busy = c.pending = null
  if (message.error) {
    status(message.error)
    if (op === 'open') { resetSelection(); send('list'); return }
    if (op === 'poll') { c.ws.close(); return }
    if (op === 'list') $('retry').hidden = false
    if (queued.has(selected?.id)) pausedQueues.add(selected.id)
    updateComposer()
  } else {
    if (op !== 'poll') status('已加密连接')
    if (op === 'list') list(message.value.sessions)
    else {
      if (op === 'send') {
        const fromQueue = queued.get(selected.id)?.[0]?.input_id === sent.input_id
        if (selected.chat && message.value.last_input_id !== sent.input_id) {
          if (fromQueue) pausedQueues.add(selected.id)
          status('未收到匹配的发送回执，请先核对对话。')
        } else if (!fromQueue && $('text').value === sent.text) $('text').value = ''
      }
      render(message.value)
      drainQueue()
    }
  }
  if (selected && !c.busy) c.poll = setTimeout(() => { if (current === c && !document.hidden) send('poll') }, 1500)
}

function queueCurrent(interrupt = false) {
  if (!selected?.chat || !writing || current?.busy || pausedQueues.has(selected.id) ||
      selected.value.phase !== 'working' || selected.value.approval || (interrupt && !selected.value.turn_id)) return
  const text = $('text').value
  if (!text.trim() || text.includes('\0') || new TextEncoder().encode(text).length > 16384) return status('请输入有效内容，最多 16 KiB。')
  const waiting = queued.get(selected.id) || []
  if (waiting.length >= 10) return status('最多排队 10 条消息。')
  const item = { text, input_id: crypto.randomUUID() }
  if (interrupt) waiting.unshift(item)
  else waiting.push(item)
  queued.set(selected.id, waiting)
  $('text').value = ''
  updateComposer()
  if (interrupt) send('stop', { turn_id: selected.value.turn_id })
}

function drainQueue() {
  if (!selected?.chat || !writing || current?.busy || document.hidden || pausedQueues.has(selected.id)) return
  const value = selected.value
  if (value.closed || value.turn_id || value.approval || !['idle', 'interrupted', 'failed'].includes(value.phase)) return
  const item = queued.get(selected.id)?.[0]
  if (item) send('send', item)
}
$('text').oninput = updateComposer

async function connect() {
  $('retry').hidden = true
  status('正在连接电脑…')
  const exchange = await handshake(await device(), 'device', location.origin)
  const pinned = await stored('host')
  const ws = new WebSocket(location.origin.replace(/^http/, 'ws') + '/device', key ? ['awb', 'auth.' + key] : [])
  const c = current = { ws, exchange, pinned }
  c.handshakeTimer = setTimeout(() => ws.close(), 125000)
  ws.onopen = () => ws.send(JSON.stringify(exchange.hello))
  ws.onmessage = event => receive(c, event.data).catch(() => ws.close())
  ws.onclose = event => {
    if (current !== c) return
    clearTimeout(c.poll)
    clearTimeout(c.handshakeTimer)
    clearTimeout(c.timeout)
    current = null
    resetSelection()
    show('')
    $('retry').hidden = false
    status(c.error || ({
      4001: '登录已到期，请重新登录。',
      4003: '设备未获授权或已被撤销。',
      4004: '电脑离线，请确认电脑已联网并运行接续程序。',
    }[event.code] || '连接已断开。请核对最后一次操作，未确认的消息和审批不会自动重发。'))
  }
}

async function start() {
  try {
    key = await stored('access')
    const state = await (await fetch('/status', { headers: authorization(), redirect: 'error' })).json()
    if (!state.qrOnly) key = undefined
    if (state.qrOnly && invite?.[2]) {
      const code = invite[2]
      invite = null
      try {
        key = (await post('/pair', { code })).key
        await stored('access', key)
        state.signedIn = true
      } catch {
        if (!state.signedIn) return status('二维码无效或已过期，请在电脑上刷新并重新扫码。')
      }
    }
    $('logout').hidden = !state.signedIn
    $('retry').hidden = true
    if (state.signedIn) return await connect()
    show('login')
    $('qrHint').hidden = !state.qrOnly
    $('passkey').hidden = !state.passkey
    $('passkey').textContent = state.registration ? '创建通行密钥' : '使用通行密钥登录'
    $('codeLabel').hidden = !state.registration
    $('sso').hidden = !state.oidc
    status(location.hash === '#denied' ? '单点登录未通过，请核对授权账号。' : '')
  } catch {
    status('连接失败，请检查网络及浏览器的站点存储权限。')
    $('retry').hidden = false
  }
}
$('passkey').onclick = async () => {
  $('passkey').disabled = true
  try {
    const { registration, optionsJSON } = await post('/options', { code: $('code').value.trim() })
    const api = window.SimpleWebAuthnBrowser
    const result = await (registration ? api.startRegistration : api.startAuthentication)({ optionsJSON })
    await post('/finish', result)
    $('code').value = ''
    show('')
    await start()
  } catch { status('验证未完成，请检查注册码、通行密钥与浏览器支持。') }
  finally { $('passkey').disabled = false }
}
$('sso').onclick = async () => {
  try { location.assign((await post('/oidc')).redirect) } catch { status('无法连接身份提供商。') }
}
$('logout').onclick = async () => {
  current?.ws.close()
  try { await post('/logout'); await stored('access', null); location.replace('/') } catch { status('退出未确认，请重试。') }
}
$('retry').onclick = () => { current?.ws.close(); start() }
$('refresh').onclick = $('back').onclick = () => send('list')
$('lease').onclick = () => send(writing ? 'release' : 'claim')
$('send').onclick = () => {
  const text = $('text').value
  if (!writing || !text.trim()) return
  if (!selected.chat && /[\x00-\x1f\x7f]/.test(text)) return status('终端仅支持单行文字。')
  if (new TextEncoder().encode(text).length > 16384) return status('消息超过 16 KiB，请分段发送。')
  if (selected.chat && selected.value?.phase === 'working') return queueCurrent()
  if (queued.has(selected.id)) return
  send('send', { text, input_id: crypto.randomUUID() })
}
for (const id of ['allow', 'deny']) $(id).onclick = () => {
  if (writing && approval) send('decision', { request_id: approval.id, allow: id === 'allow' })
}
$('stop').onclick = () => {
  if (!writing || current?.busy || !selected?.value?.turn_id) return
  if (queued.has(selected.id)) pausedQueues.add(selected.id)
  send('stop', { turn_id: selected.value.turn_id })
}
$('interruptSend').onclick = () => queueCurrent(true)
document.addEventListener('visibilitychange', () => {
  if (document.hidden) current?.ws.close()
  else if (!current && !$('logout').hidden) start()
})
window.addEventListener('pagehide', () => current?.ws.close())
start()
