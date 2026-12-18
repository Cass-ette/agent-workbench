import test from 'node:test'
import assert from 'node:assert/strict'
import { pairing } from '../pairing.js'

test('QR grants one short-lived handshake and desktop approval persists access', () => {
  let now = 1000
  let devices = {}
  const closed = []
  const relay = pairing(devices, value => { devices = value }, id => closed.push(id), () => now)
  const code = relay.issue()
  assert.equal(relay.active('unknown'), false)
  const key = relay.exchange(code)
  const id = relay.identify(key)
  assert.ok(id)
  assert.equal(relay.active(id), true)
  assert.equal(relay.pending(id), true)
  assert.throws(() => relay.exchange(code))
  relay.approve(id, '0123456789abcdefabcd')
  assert.equal(relay.active(id), true)
  assert.equal(relay.pending(id), false)
  assert.equal(Object.keys(devices).length, 1)
  now += 29 * 86400000
  assert.throws(() => relay.approve(id, '0123456789abcdefabce'))
  relay.approve(id, '0123456789abcdefabcd')
  now += 2 * 86400000
  assert.equal(relay.active(id), true)
  relay.forget('0123456789abcdefabcd')
  assert.equal(relay.active(id), false)
  assert.ok(closed.includes(id))
  assert.deepEqual(devices, {})
})

test('QR invitation and pending device expire after two minutes', () => {
  let now = 0
  const closed = []
  const relay = pairing({}, () => {}, id => closed.push(id), () => now)
  const code = relay.issue()
  const key = relay.exchange(code)
  const id = relay.identify(key)
  now = 120001
  relay.prune()
  assert.equal(relay.active(id), false)
  assert.ok(closed.includes(id))
  assert.throws(() => relay.exchange(code))
})

test('pairing refuses excess connections and invalid device approvals', () => {
  const relay = pairing({}, () => {}, () => {})
  const code = relay.issue()
  const key = relay.exchange(code)
  const id = relay.identify(key)
  assert.throws(() => relay.exchange(code))
  assert.throws(() => relay.approve(id, 'not-a-device'))
  for (let i = 1; i < 8; ++i) relay.exchange(relay.issue())
  assert.throws(() => relay.exchange(relay.issue()))
  relay.clear()
  assert.equal(relay.active(id), false)
})
