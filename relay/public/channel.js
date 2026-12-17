// Shared WebCrypto channel. Fresh ephemeral keys for each connection. A device
// must prove possession of its persistent signing key before host approval.
const { subtle } = crypto
const bytes = value => new TextEncoder().encode(value)
const signing = { name: 'ECDSA', namedCurve: 'P-256' }
const signature = { name: 'ECDSA', hash: 'SHA-256' }
const exchange = { name: 'ECDH', namedCurve: 'P-256' }
function encode(buffer) {
  const data = new Uint8Array(buffer)
  let result = ''
  for (let i = 0; i < data.length; i += 16384) result += String.fromCharCode(...data.subarray(i, i + 16384))
  return btoa(result)
}
function decode(str) {
  return Uint8Array.from(atob(str), c => c.charCodeAt(0))
}
const raw = async key => encode(await subtle.exportKey('raw', key))
export const createIdentity = (exportable = false) => subtle.generateKey(signing, exportable, ['sign', 'verify'])
export async function fingerprint(key) {
  const hash = new Uint8Array(await subtle.digest('SHA-256', decode(key)))
  return [...hash.slice(0, 10)].map(n => n.toString(16).padStart(2, '0')).join('')
}

export async function handshake(identity, role, origin) {
  const ephemeral = await subtle.generateKey(exchange, false, ['deriveBits'])
  const local = { id: await raw(identity.publicKey), eph: await raw(ephemeral.publicKey) }
  const other = role === 'host' ? 'device' : 'host'
  const transcript = (peer, side) => bytes(JSON.stringify([
    'agent-workbench/1', origin, side,
    ...(role === 'host' ? [local.id, local.eph, peer.id, peer.eph] : [peer.id, peer.eph, local.id, local.eph]),
  ]))
  return {
    hello: local,
    async sign(peer) { return encode(await subtle.sign(signature, identity.privateKey, transcript(peer, role))) },
    async complete(peer, proof) {
      if (![peer.id, peer.eph, proof].every(s => typeof s === 'string' && s.length === 88 && encode(decode(s)) === s)) throw Error()
      const signer = await subtle.importKey('raw', decode(peer.id), signing, false, ['verify'])
      if (!await subtle.verify(signature, signer, decode(proof), transcript(peer, other))) throw Error()
      const pub = await subtle.importKey('raw', decode(peer.eph), exchange, false, [])
      const sharedBits = await subtle.deriveBits({ ...exchange, public: pub }, ephemeral.privateKey, 256)
      const base = await subtle.importKey('raw', sharedBits, 'HKDF', false, ['deriveKey'])
      const salt = await subtle.digest('SHA-256', transcript(peer, 'channel'))
      const key = direction => subtle.deriveKey({ name: 'HKDF', hash: 'SHA-256', salt, info: bytes(direction) },
        base, { name: 'AES-GCM', length: 256 }, false, [direction === role ? 'encrypt' : 'decrypt'])
      const tx = await key(role)
      const rx = await key(other)
      let sent = 0
      let received = 0
      function params(seq) {
        if (seq > 0xffffffff) throw Error()
        const iv = new Uint8Array(12)
        new DataView(iv.buffer).setUint32(8, seq)
        return { name: 'AES-GCM', iv }
      }
      return {
        async seal(value) {
          return encode(await subtle.encrypt(params(sent++), tx, bytes(JSON.stringify(value))))
        },
        async open(packet) {
          const clear = await subtle.decrypt(params(received++), rx, decode(packet))
          return JSON.parse(new TextDecoder().decode(clear))
        },
      }
    },
  }
}
