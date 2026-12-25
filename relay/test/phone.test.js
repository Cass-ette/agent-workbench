import test from 'node:test'
import assert from 'node:assert/strict'
import { createPublicKey, generateKeyPairSync, sign } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { phoneApprovals, validDecision } from '../phone.js'

const site = { origin: 'https://relay.example.test', hostId: '0123456789abcdef0123' }
const peer = () => ({ id: 'a'.repeat(20) })
function makePhone() {
  const keys = generateKeyPairSync('ec', { namedCurve: 'prime256v1' })
  const key = keys.publicKey.export({ type: 'spki', format: 'der' }).toString('base64')
  return { key, answer({ id, nonce }, action) {
    const message = ['awb-login-v1', site.origin, site.hostId, id, nonce, action].join('\n')
    return { ...site, id, nonce, action, signature: sign('sha256', Buffer.from(message), keys.privateKey).toString('base64') }
  } }
}

test('only local fingerprint confirmation enrolls one phone; rejected and expired candidates cannot bind', () => {
  let clock = 0
  const saved = []
  const phone = makePhone()
  const auth = phoneApprovals({ ...site, persist: value => saved.push(value), now: () => clock })
  assert.throws(() => auth.enroll('not-a-public-key'))
  assert.ok(auth.enroll(phone.key))
  const id = auth.state().candidate
  assert.match(id, /^[0-9a-f]{20}$/)
  assert.equal(auth.enroll(makePhone().key), false)
  assert.equal(auth.local('phone-accept', 'wrong'), false)
  auth.request(peer())
  assert.deepEqual(auth.state().requests, [])
  assert.ok(auth.local('phone-reject', id))
  assert.equal(auth.local('phone-accept', id), false)
  auth.enroll(phone.key)
  clock += 120000
  assert.equal(auth.local('phone-accept', id), false)
  assert.deepEqual(saved, [])
  auth.enroll(phone.key)
  assert.ok(auth.local('phone-accept', id))
  assert.equal(auth.state().enrolled, id)
  assert.equal(auth.enroll(makePhone().key), false)
  assert.deepEqual(saved, [phone.key])
  assert.equal(phoneApprovals({ ...site, enrolled: saved[0] }).state().enrolled, id)
})

test('each approval is specific to one live browser connection, origin, host and decision', () => {
  const phone = makePhone()
  const auth = phoneApprovals({ ...site, enrolled: phone.key })
  for (const action of ['view', 'control', 'deny']) {
    const browser = peer()
    auth.request(browser)
    const [entry] = auth.state().requests
    const answer = phone.answer(entry, action)
    const applied = []
    const apply = (target, mode) => { applied.push([target, mode]); return true }
    for (const invalid of [makePhone().answer(entry, action), { ...answer, nonce: 'B'.repeat(43) },
      { ...answer, id: 'f'.repeat(20) }, { ...answer, action: action === 'view' ? 'control' : 'view' },
      { ...answer, origin: 'https://other.test' }, { ...answer, hostId: 'b'.repeat(20) },
      { ...answer, signature: '' }, phone.answer(entry, 'phone-accept')]) {
      assert.equal(auth.answer(invalid, apply), false)
    }
    assert.deepEqual(applied, [])
    assert.equal(auth.answer(answer, () => false), false)
    assert.notEqual(auth.state().last?.nonce, entry.nonce)
    assert.equal(auth.answer(answer, apply), true)
    assert.deepEqual(auth.state().last, { nonce: entry.nonce, action })
    assert.equal(auth.answer(answer, apply), false)
    assert.deepEqual(applied, [[browser, action]])
    assert.deepEqual(auth.state().requests, [])
  }
})

test('disconnect, manual approval, expiry and unbinding invalidate pending answers', () => {
  const phone = makePhone()
  for (const reason of ['closed', 'approved', 'expired', 'removed']) {
    let clock = 1000
    const auth = phoneApprovals({ ...site, enrolled: phone.key, persist: key => assert.equal(key, null), now: () => clock })
    const browser = peer()
    auth.request(browser)
    const answer = phone.answer(auth.state().requests[0], 'control')
    if (reason === 'closed') auth.forget(browser)
    if (reason === 'approved') browser.desktop = {}
    if (reason === 'expired') clock += 120000
    if (reason === 'removed') {
      assert.ok(auth.local('phone-remove', auth.state().enrolled))
      assert.equal(auth.state().enrolled, undefined)
    }
    assert.equal(auth.answer(answer, () => assert.fail()), false)
    assert.deepEqual(auth.state().requests, [])
    auth.request(peer())
    assert.equal(auth.answer(answer, () => assert.fail()), false)
  }
})

if (process.env.AWB_PHONE_FIXTURES) test('Android JVM signs the same three decisions verified by the desktop helper', () => {
  const data = JSON.parse(readFileSync(join(process.env.AWB_PHONE_FIXTURES, 'android-signatures.json'), 'utf8'))
  const key = createPublicKey({ key: Buffer.from(data.key, 'base64'), type: 'spki', format: 'der' })
  assert.deepEqual(data.answers.map(a => a.action), ['view', 'control', 'deny'])
  for (const answer of data.answers) assert.ok(validDecision(key, answer))
})
