import { chromium } from 'playwright-core'
import { generateKeyPairSync, randomUUID, sign } from 'node:crypto'
import { mkdtempSync, mkdirSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { createServer } from 'node:http'
import { join } from 'node:path'
import { once } from 'node:events'
import { setTimeout as sleep } from 'node:timers/promises'
import { spawn, spawnSync } from 'node:child_process'
import assert from 'node:assert/strict'
import jsQR from 'jsqr'
import { save } from '../config.js'

const root = mkdtempSync(join(tmpdir(), 'workbench-qr-'))
const serverData = join(root, 'server')
const home = join(root, 'home')
const workbenchHome = join(home, '.agent-workbench')
mkdirSync(workbenchHome, { recursive: true, mode: 0o700 })
const env = { ...process.env, RELAY_DATA: serverData, WORKBENCH_HOME: workbenchHome }
for (const name of Object.keys(env)) if (name.startsWith('OIDC_')) delete env[name]
const children = []
const desktopCalls = []
const desktop = createServer(async (req, res) => {
  assert.equal(req.headers.authorization, 'Bearer ' + key)
  assert.equal(req.url, '/rpc')
  let raw = ''
  for await (const part of req) raw += part
  const body = JSON.parse(raw)
  desktopCalls.push(body)
  const value = body.op === 'state' ? { sessions: [
    { id: 'one', running: true, chat: true, title: '二维码接续测试', client: 'codex' },
  ] } : {}
  res.end(JSON.stringify({ ok: true, value }))
})
const key = randomUUID() + randomUUID()
let browser
let page
let hostChild

async function run(file, args, match) {
  const child = spawn(process.execPath, [file, ...args], { cwd: new URL('..', import.meta.url), env, stdio: ['pipe', 'pipe', 'inherit'] })
  child.lines = []
  child.latest = null
  child.stdout.setEncoding('utf8')
  let buffer = ''
  child.stdout.on('data', value => {
    buffer += value
    for (;;) {
      const end = buffer.indexOf('\n')
      if (end < 0) break
      const line = buffer.slice(0, end)
      buffer = buffer.slice(end + 1)
      try {
        const data = JSON.parse(line)
        child.lines.push(data)
        if (data.state) child.latest = data.state
        if (data.rpc) {
          const req = { ...data.payload }
          fetch('http://127.0.0.1:' + desktop.address().port + '/rpc', {
            method: 'POST', headers: { Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' },
            body: JSON.stringify(req),
          }).then(response => response.json()).then(response => child.stdin.write(JSON.stringify({ rpc: data.rpc, response }) + '\n'))
        }
      } catch { child.lines.push({ text: line }) }
    }
  })
  children.push(child)
  for (let i = 0; i < 240; i++) {
    if (match(child)) return child
    if (child.exitCode != null) break
    await sleep(50)
  }
  throw Error(file + ' did not reach the requested state')
}

async function until(check, message) {
  for (let i = 0; i < 180; i++) {
    const value = check()
    if (value) return value
    await sleep(50)
  }
  throw Error(message)
}

try {
  desktop.listen(0, '127.0.0.1')
  await once(desktop, 'listening')
  save(join(workbenchHome, 'remote.json'), { schema: 1, token: key, port: desktop.address().port })
  const reservation = createServer().listen(0, '127.0.0.1')
  await once(reservation, 'listening')
  const port = reservation.address().port
  await new Promise(resolve => reservation.close(resolve))
  const site = 'http://localhost:' + port
  const setup = spawnSync(process.execPath, ['setup.js', site, '--qr-only'], { cwd: new URL('..', import.meta.url), env, encoding: 'utf8' })
  assert.equal(setup.status, 0, setup.stderr)
  const host = readFileSync(join(serverData, 'host.json'))
  save(join(workbenchHome, 'host.json'), JSON.parse(host))
  env.PORT = String(port)
  await run('server.js', [], child => child.lines.some(line => line.text?.includes('中继已启动')))
  hostChild = await run('host.js', ['--managed'], child => child.latest?.online)
  const state = await until(() => hostChild.latest?.online && hostChild.latest?.qr && hostChild.latest, 'QR invite unavailable')
  assert.equal(state.temporary, true)
  assert.ok(state.qr)
  assert.ok(/^[a-f0-9]{20}$/.test(state.hostId))
  const phone = generateKeyPairSync('ec', { namedCurve: 'prime256v1' })
  function submitPhone(body) {
    const phoneRequest = { origin: site, hostId: state.hostId, ...body }
    hostChild.stdin.write(JSON.stringify({ phoneRequest }) + '\n')
  }
  submitPhone({ action: 'enroll', key: phone.publicKey.export({ type: 'spki', format: 'der' }).toString('base64') })
  const fingerprint = await until(() => hostChild.latest.phone?.candidate, 'phone enrollment missing')
  assert.equal(hostChild.latest.phone.enrolled, undefined)
  hostChild.stdin.write('phone-accept ' + fingerprint + '\n')
  await until(() => hostChild.latest.phone.enrolled === fingerprint, 'phone was not enrolled')

  browser = await chromium.launch({ executablePath: env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    headless: true, args: ['--disable-background-networking', '--disable-sync', '--disable-extensions'] })
  page = await browser.newPage({ viewport: { width: 390, height: 844 } })
  page.setDefaultTimeout(8000)
  const errors = []
  page.on('pageerror', error => errors.push(error.message))
  const pixels = await page.evaluate(async image => {
    const element = new Image()
    element.src = 'data:image/gif;base64,' + image
    await element.decode()
    const canvas = document.createElement('canvas')
    canvas.width = element.naturalWidth
    canvas.height = element.naturalHeight
    const context = canvas.getContext('2d')
    context.drawImage(element, 0, 0)
    return { width: canvas.width, height: canvas.height, data: [...context.getImageData(0, 0, canvas.width, canvas.height).data] }
  }, state.qr)
  const decoded = jsQR(new Uint8ClampedArray(pixels.data), pixels.width, pixels.height)
  assert.ok(decoded, '无法读取实际二维码图片')
  const invitation = new URL(decoded.data)
  assert.equal(invitation.origin, site)
  assert.ok(invitation.hash.startsWith('#pair=' + state.hostId + '.'))
  await page.goto(decoded.data)
  assert.equal(new URL(page.url()).hash, '')
  await page.locator('#pair').waitFor({ state: 'visible' })
  const id = await page.locator('#deviceId').textContent()
  assert.ok(hostChild.lines.some(line => line.state?.pending?.includes(id)))
  const hostId = await page.locator('#hostId').textContent()
  assert.equal(hostId, state.hostId)
  const request = await until(() => hostChild.latest.phone.requests.find(item => item.id === id), 'phone request missing')
  const message = ['awb-login-v1', site, hostId, id, request.nonce, 'view'].join('\n')
  const signature = sign('sha256', Buffer.from(message), phone.privateKey).toString('base64')
  submitPhone({ ...request, action: 'view', signature })
  await until(() => hostChild.latest.phone.last?.nonce === request.nonce, 'phone approval not confirmed')
  assert.equal(hostChild.latest.devices.find(device => device.id === id)?.mode, 'view')
  await page.locator('#sessions button').waitFor({ state: 'visible' })
  await page.reload()
  await page.locator('#sessions button').waitFor({ state: 'visible' })
  assert.equal(await page.locator('#access').textContent(), '电脑已授权只读查看。')
  assert.ok(desktopCalls.some(call => call.op === 'state'))
  hostChild.stdin.write('phone-remove ' + fingerprint + '\n')
  await until(() => !hostChild.latest.phone.enrolled, 'phone binding not removed')
  assert.ok(hostChild.latest.devices.some(device => device.id === id))
  hostChild.stdin.write('revoke ' + id + '\n')
  await page.locator('#retry').waitFor({ state: 'visible' })
  await page.reload()
  await page.locator('#qrHint').waitFor({ state: 'visible' })
  assert.deepEqual(errors, [])
  console.log('通过扫码 URL、手机绑定、签名审批、只读重连、解除绑定和撤销测试')
} catch (error) {
  if (page) console.error('二维码页面状态', await page.locator('#status').textContent().catch(() => '未加载'),
    await page.locator('#sessions').textContent().catch(() => '无会话'))
  throw error
} finally {
  if (browser) await browser.close()
  for (const child of children) child.kill()
  desktop.close()
  rmSync(root, { recursive: true, force: true })
}
