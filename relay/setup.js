import { existsSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { directory, origin, digest, save, token } from './config.js'

const site = origin(process.argv[2] || 'http://localhost:8787')
const root = directory(process.env.RELAY_DATA || 'data')
const path = name => join(root, name)
if (['server.json', 'host.json', 'bootstrap.txt'].some(name => existsSync(path(name)))) {
  throw Error('目录已初始化，保留原配置。')
}
const host = token()
const setup = token()
const oidcOnly = process.argv.includes('--oidc-only')
const qrOnly = process.argv.includes('--qr-only')
if (qrOnly && oidcOnly) throw Error('扫码与 OIDC 专用模式不能同时开启。')
const register = !oidcOnly && !qrOnly
save(path('host.json'), { origin: site.origin, token: host, qrOnly })
if (register) writeFileSync(path('bootstrap.txt'), setup + '\n', { flag: 'wx', mode: 0o600 })
save(path('server.json'), {
  origin: site.origin, hostHash: digest(host).toString('hex'),
  bootstrapHash: register ? digest(setup).toString('hex') : null,
  expires: Date.now() + 30 * 60_000, oidcOnly, qrOnly,
})
console.log('已生成私有配置，目录为 ' + root + '。请将 host.json 安全转移至电脑。')
if (register) console.log('首次注册使用 bootstrap.txt 中的一次性注册码，30 分钟内有效。')
