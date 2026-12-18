import { digest, matches, token } from './config.js'

// IP origins cannot rely on passkeys or share cookies with other ports. An
// invitation grants only a handshake. Only the authenticated desktop can
// promote that session after the browser has proved its device identity.
export function pairing(saved, persist, close, now = Date.now) {
  let invite
  const pending = new Map()
  const devices = new Map(Object.entries(saved || {}))
  const hash = value => digest(value).toString('hex')
  function remove(id) {
    pending.delete(id)
    if (devices.delete(id)) persist(Object.fromEntries(devices))
    close(id)
  }
  function prune() {
    for (const [id, entry] of [...devices, ...pending]) if (entry.expires <= now()) remove(id)
  }
  return {
    prune, remove,
    issue() {
      const code = token()
      invite = { hash: hash(code), expires: now() + 120000 }
      return code
    },
    clear() {
      invite = null
      for (const id of pending.keys()) remove(id)
    },
    exchange(code) {
      prune()
      if (!invite || invite.expires <= now() || !matches(code, invite.hash) || pending.size >= 8) throw Error()
      invite = null
      const key = token()
      pending.set(hash(key), { expires: now() + 120000 })
      return key
    },
    identify(key) { return key?.length === 43 ? hash(key) : null },
    active(id) { return (pending.get(id) || devices.get(id))?.expires > now() },
    pending(id) { return pending.has(id) },
    forget(device) {
      for (const [id, entry] of devices) if (entry.device === device) remove(id)
    },
    approve(id, device) {
      if (!/^[a-f0-9]{20}$/.test(device) || !this.active(id)) throw Error()
      if (!pending.has(id)) {
        const entry = devices.get(id)
        if (entry.device !== device) throw Error()
        // Renew only on a desktop-authenticated handshake, never a status check.
        if (entry.expires - now() < 29 * 86400000) {
          entry.expires = now() + 30 * 86400000
          persist(Object.fromEntries(devices))
        }
        return
      }
      pending.delete(id)
      this.forget(device)
      if (devices.size >= 32) remove(devices.keys().next().value)
      devices.set(id, { device, expires: now() + 30 * 86400000 })
      persist(Object.fromEntries(devices))
    },
  }
}
