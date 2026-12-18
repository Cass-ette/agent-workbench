import { chromium } from 'playwright-core'
import { execFileSync, spawn } from 'node:child_process'
import { mkdtempSync, readFileSync, existsSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { createServer } from 'node:http'
import { join } from 'node:path'
import { once } from 'node:events'
import { setTimeout as sleep } from 'node:timers/promises'
import assert from 'node:assert/strict'
import { save } from '../config.js'
import { randomUUID } from 'node:crypto'

const root = mkdtempSync(join(tmpdir(), 'workbench-test-'))
const env = { ...process.env, RELAY_DATA: root, WORKBENCH_HOME: root }
for (const name of Object.keys(env)) if (name.startsWith('OIDC_')) delete env[name]
const children = []
const key = randomUUID() + randomUUID()
const calls = []
let owner = ''
let last_input_id = ''
let turn_id = ''
let phase = 'idle'
let approval = { id: 'request-one', command: '示例操作', reason: '需要确认' }
let messages = [{ role: 'assistant', text: '已完成第一步，请核对结果。' }]
const desktop = createServer(async (req, res) => {
  assert.equal(req.headers.authorization, 'Bearer ' + key)
  assert.equal(req.url, '/rpc')
  let text = ''
  for await (const part of req) text += part
  const body = JSON.parse(text)
  calls.push(body)
  const { op, action, client_id } = body
  let value = {}
  if (op === 'state') value = { profiles: [{ gateway: 'private' }], sessions: [
    { id: 'one', chat: true, title: '工作台更新', client: 'codex', running: true },
    { id: 'two', title: '构建检查', client: 'claude', running: true },
  ] }
  if (op === 'chat') {
    if (action === 'claim') owner = client_id
    if (action === 'release' && owner === client_id) owner = ''
    if (action === 'decision') {
      assert.equal(client_id, owner)
      assert.equal(body.request_id, approval.id)
      approval = null
    }
    if (action === 'send') {
      assert.equal(client_id, owner)
      assert.equal(turn_id, '')
      last_input_id = body.input_id
      messages.push({ role: 'user', text: body.text })
      turn_id = randomUUID()
      phase = 'working'
    }
    if (action === 'stop') {
      assert.equal(body.turn_id, turn_id)
      turn_id = ''
      phase = 'interrupted'
    }
    value = { messages, approval, last_input_id, turn_id, phase: approval ? 'approval' : phase, can_write: owner === client_id }
  }
  if (op === 'output') value = { after: 4, data: body.after ? '' : Buffer.from('test').toString('base64'), can_write: false }
  res.end(JSON.stringify({ ok: true, value }))
})
async function run(name, args, match) {
  const child = spawn(process.execPath, [name, ...args], { env, stdio: ['pipe', 'pipe', 'inherit'] })
  children.push(child)
  child.log = ''
  child.stdout.on('data', data => { child.log += data })
  for (let t = 0; t < 200; t++) {
    if (child.log.includes(match)) return child
    if (child.exitCode != null) break
    await sleep(50)
  }
  throw Error(name + ' 未正常启动 ' + child.log)
}
let browser
let page
try {
  desktop.listen(0, '127.0.0.1')
  await once(desktop, 'listening')
  save(join(root, 'remote.json'), { schema: 1, token: key, port: desktop.address().port })
  const port = createServer().listen(0, '127.0.0.1')
  await once(port, 'listening')
  env.PORT = String(port.address().port)
  port.close()
  const site = 'http://localhost:' + env.PORT
  execFileSync(process.execPath, ['setup.js', site], { env })
  const code = readFileSync(join(root, 'bootstrap.txt'), 'utf8').trim()
  await run('server.js', [], '中继已启动')
  const host = await run('host.js', [join(root, 'host.json')], '工作台已就绪')
  browser = await chromium.launch({ executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    headless: true, args: ['--disable-background-networking', '--disable-sync', '--disable-extensions'] })
  page = await browser.newPage({ viewport: { width: 390, height: 844 } })
  page.setDefaultTimeout(8000)
  const cdp = await page.context().newCDPSession(page)
  await cdp.send('WebAuthn.enable')
  await cdp.send('WebAuthn.addVirtualAuthenticator', { options: {
    protocol: 'ctap2', transport: 'internal', hasResidentKey: true, hasUserVerification: true,
    isUserVerified: true, automaticPresenceSimulation: true,
  } })
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  const frames = []
  page.on('websocket', socket => {
    for (const event of ['framesent', 'framereceived']) socket.on(event, ({ payload }) => frames.push(payload))
  })
  const click = selector => page.locator(selector).click()
  const visible = selector => page.locator(selector).waitFor({ state: 'visible' })
  const shot = async name => {
    if (process.env.TEST_SHOTS) await page.screenshot({ path: join(process.env.TEST_SHOTS, name + '.png') })
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth))
  }
  await page.goto(site)
  await visible('#code')
  await shot('login')
  await page.fill('#code', code)
  await click('#passkey')
  await visible('#pair')
  assert.ok(!existsSync(join(root, 'bootstrap.txt')))
  const id = await page.textContent('#deviceId')
  assert.ok(host.log.includes(id) && host.log.includes(await page.textContent('#hostId')))
  assert.deepEqual(calls.map(body => body.op), ['ping'])
  host.stdin.write('control ' + id + '\n')
  await visible('#sessions button:first-child')
  await shot('sessions')
  await click('#sessions button:first-child')
  await visible('#lease')
  assert.equal(await page.textContent('#lease'), '接管输入')
  assert.equal(await page.locator('#allow').isVisible(), false)
  await click('#lease')
  await visible('#allow')
  await shot('chat')
  await click('#deny')
  await page.fill('#text', '接着处理')
  await click('#send')
  await visible('article.mine')
  await page.fill('#text', '留在队列')
  await click('#send')
  await visible('#queueStatus span')
  await page.fill('#text', '优先执行')
  await click('#interruptSend')
  await visible('article.mine:last-child:nth-of-type(3)')
  assert.deepEqual(calls.filter(body => body.action === 'send').map(body => body.text), ['接着处理', '优先执行'])
  await click('#stop')
  await visible('#queueStatus > button')
  await click('#queueStatus > button')
  await visible('article.mine:nth-of-type(4)')
  assert.equal(messages.at(-1).text, '留在队列')
  await click('#back')
  await click('#sessions button:last-child')
  await visible('#terminal .xterm')
  await click('#logout')
  await visible('#passkey')
  await click('#passkey')
  await visible('#sessions button:first-child')
  await click('#sessions button:first-child')
  await visible('#lease')
  assert.equal(await page.textContent('#lease'), '接管输入')
  host.stdin.write('revoke ' + id + '\n')
  await visible('#retry')
  await click('#retry')
  await visible('#pair')
  host.stdin.write('view ' + id + '\n')
  await click('#sessions button:first-child')
  await visible('article.mine:last-child')
  assert.equal(await page.locator('#lease').isVisible(), false)
  assert.equal(calls.filter(body => body.action === 'send').length, 3)
  assert.equal(calls.filter(body => body.action === 'decision').length, 1)
  assert.equal(new Set(calls.filter(body => body.op === 'state').map(body => body.client_id)).size, 3)
  assert.ok(frames.length > 12)
  for (const value of ['接着处理', '示例操作', '工作台更新', key, code]) assert.ok(!frames.join('').includes(value))
  assert.deepEqual(errors, [])
  console.log('通过 Chrome 通行密钥注册与登录、设备核对、接管、审批、发信、终端查看、撤销及只读重配测试')
} catch (error) {
  if (page) console.error('页面状态', await page.locator('#status').textContent().catch(() => '未加载'))
  throw error
} finally {
  if (browser) await browser.close()
  for (const child of children) child.kill()
  desktop.close()
  rmSync(root, { recursive: true, force: true })
}
