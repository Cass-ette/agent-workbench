import { createPublicKey, verify } from 'node:crypto'
import { digest, token } from './config.js'

// The private desktop pipe is the only enrollment authority. SSH may submit
// a candidate public key or a signed answer, never a desktop trust command.
function publicKey(encoded) {
  if (typeof encoded !== 'string' || encoded.length > 160) throw Error()
  const key = createPublicKey({ key: Buffer.from(encoded, 'base64'), type: 'spki', format: 'der' })
  if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails.namedCurve !== 'prime256v1' ||
      key.export({ type: 'spki', format: 'der' }).toString('base64') !== encoded) throw Error()
  return { key, id: digest(Buffer.from(encoded, 'base64')).toString('hex').slice(0, 20) }
}

export function phoneApprovals({ origin, hostId, enrolled, persist, now = Date.now }) {
  let trusted = enrolled ? publicKey(enrolled) : null
  let candidate
  let last
  const pending = new Map()
  function expire() {
    const time = now()
    if (candidate?.expires <= time) candidate = undefined
    for (const [peer, request] of pending) {
      if (request.expires <= time || peer.desktop) pending.delete(peer)
    }
  }
  return {
    state() {
      expire()
      return {
        origin, hostId, enrolled: trusted?.id, candidate: candidate?.id, last,
        requests: [...pending.values()].map(({ id, nonce }) => ({ id, nonce })),
      }
    },
    enroll(encoded) {
      expire()
      if (trusted || candidate) return false
      const { id } = publicKey(encoded)
      candidate = { id, encoded, expires: now() + 120000 }
      return true
    },
    local(action, id) {
      expire()
      if (action === 'phone-remove' && trusted && id === trusted.id) {
        persist(null)
        trusted = null
        pending.clear()
        last = undefined
        return true
      }
      if (!candidate || candidate.id !== id || !['phone-accept', 'phone-reject'].includes(action)) return false
      if (action === 'phone-accept') {
        persist(candidate.encoded)
        trusted = publicKey(candidate.encoded)
      }
      candidate = undefined
      return true
    },
    request(peer) {
      if (trusted) pending.set(peer, { id: peer.id, nonce: token(), expires: now() + 120000 })
    },
    forget(peer) { pending.delete(peer) },
    answer(response, apply) {
      expire()
      const { id, nonce, action, signature } = response
      if (!trusted || response.origin !== origin || response.hostId !== hostId ||
          !['view', 'control', 'deny'].includes(action) || typeof signature !== 'string' || signature.length > 128) return false
      const match = [...pending].find(([, item]) => item.id === id && item.nonce === nonce)
      if (!match || !validDecision(trusted.key, response)) return false
      if (!apply(match[0], action)) return false
      pending.delete(match[0])
      last = { nonce, action }
      return true
    },
  }
}

export function validDecision(key, { origin, hostId, id, nonce, action, signature }) {
  const message = ['awb-login-v1', origin, hostId, id, nonce, action].join('\n')
  const bytes = Buffer.from(signature, 'base64')
  return bytes.toString('base64') === signature && verify('sha256', Buffer.from(message), key, bytes)
}
