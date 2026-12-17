import { createHash, randomBytes, timingSafeEqual } from 'node:crypto'
import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'

export const token = () => randomBytes(32).toString('base64url')
export const digest = value => createHash('sha256').update(value).digest()
export function matches(value, hash) {
  return typeof value === 'string' && value.length === 43 && timingSafeEqual(digest(value), Buffer.from(hash, 'hex'))
}

export function origin(value) {
  const url = new URL(value)
  if (value !== url.origin || (url.protocol !== 'https:' && !['http://localhost', 'http://127.0.0.1'].includes(url.protocol + '//' + url.hostname))) {
    throw Error('请填写独立 HTTPS 站点的来源，不含路径。仅本机开发允许 HTTP。')
  }
  return url
}

export function directory(value) {
  const path = resolve(value)
  mkdirSync(path, { recursive: true, mode: 0o700 })
  return path
}

export function read(path) {
  return JSON.parse(readFileSync(path, 'utf8'))
}

export function save(path, data) {
  const tmp = path + '.' + token()
  writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { mode: 0o600, flag: 'wx' })
  renameSync(tmp, path)
}
