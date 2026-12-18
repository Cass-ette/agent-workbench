import test from 'node:test'
import assert from 'node:assert/strict'
import { generateKeyPairSync, sign, randomUUID } from 'node:crypto'
import { origin, digest, token } from '../config.js'
import { createIdentity, handshake } from '../public/channel.js'
import { desktop } from '../desktop.js'
import { identityProvider, options } from '../auth.js'

const site = 'https://workbench.example.com'
test('origin must be HTTPS or loopback development', () => {
  for (const invalid of ['http://example.com', site + '/', site + '/path', 'https://user@example.com', 'http://localhost.other']) {
    assert.throws(() => origin(invalid))
  }
  assert.equal(origin(site).origin, site)
  assert.equal(origin('https://203.0.113.10:9443').origin, 'https://203.0.113.10:9443')
  assert.equal(origin('http://localhost:8787').hostname, 'localhost')
})
test('registration requires a valid, unexpired single owner code and user verification', async () => {
  const code = token()
  const config = { origin: site, expires: Date.now() + 60000, bootstrapHash: digest(code).toString('hex') }
  await assert.rejects(options(config, token()))
  await assert.rejects(options({ ...config, expires: 0 }, code))
  await assert.rejects(options({ ...config, bootstrapHash: null }, code))
  const request = await options(config, code)
  assert.equal(request.authenticatorSelection.userVerification, 'required')
  assert.equal(request.rp.id, 'workbench.example.com')
  const login = await options({ ...config, credential: { id: 'abc' } })
  assert.equal(login.userVerification, 'required')
})
test('OIDC discovery, signed ID token, state, nonce, PKCE and exact subject', async () => {
  const issuer = 'https://identity.example.com'
  const client = 'awb'
  const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 })
  const encode = obj => Buffer.from(JSON.stringify(obj)).toString('base64url')
  let nonce
  let subject = 'owner'
  let challenge
  const transport = async (url, options) => {
    if (String(url).endsWith('/.well-known/openid-configuration')) return Response.json({
      issuer, authorization_endpoint: issuer + '/authorize', token_endpoint: issuer + '/token', jwks_uri: issuer + '/keys',
      id_token_signing_alg_values_supported: ['RS256'], code_challenge_methods_supported: ['S256'],
    })
    if (String(url) === issuer + '/keys') return Response.json({ keys: [
      { ...publicKey.export({ format: 'jwk' }), kid: 'one', alg: 'RS256', use: 'sig' },
    ] })
    assert.equal(String(url), issuer + '/token')
    const body = new URLSearchParams(options.body)
    assert.equal(digest(body.get('code_verifier')).toString('base64url'), challenge)
    assert.equal(body.get('redirect_uri'), site + '/oidc/callback')
    const now = Math.floor(Date.now() / 1000)
    const parts = encode({ alg: 'RS256', kid: 'one' }) + '.' + encode({
      iss: issuer, aud: client, sub: subject, iat: now, exp: now + 60, nonce,
    })
    const id_token = parts + '.' + sign('sha256', Buffer.from(parts), privateKey).toString('base64url')
    return Response.json({ token_type: 'bearer', access_token: 'test', id_token })
  }
  assert.throws(() => identityProvider({ OIDC_ISSUER: issuer }))
  const provider = identityProvider({ OIDC_ISSUER: issuer, OIDC_CLIENT_ID: client, OIDC_CLIENT_SECRET: token(), OIDC_SUBJECT: subject }, transport)
  async function round(override = {}) {
    const flow = await provider.begin(site)
    const params = new URL(flow.redirect).searchParams
    challenge = params.get('code_challenge')
    nonce = params.get('nonce')
    assert.equal(params.get('code_challenge_method'), 'S256')
    const url = new URL(site + '/oidc/callback?code=test&state=' + params.get('state'))
    return provider.finish(url, { ...flow, ...override })
  }
  assert.equal(await round(), true)
  subject = 'another'
  assert.equal(await round(), false)
  await assert.rejects(round({ state: token() }))
  await assert.rejects(round({ nonce: token() }))
})
async function pair() {
  const host = await handshake(await createIdentity(), 'host', site)
  const device = await handshake(await createIdentity(), 'device', site)
  const signed = await device.sign(host.hello)
  return { host, device, signed,
    a: await host.complete(device.hello, signed),
    b: await device.complete(host.hello, await host.sign(device.hello)) }
}
test('each packet is bound to a connection, direction and sequence', async () => {
  const { a, b, host, device, signed } = await pair()
  const packet = await a.seal({ text: 'hello' })
  assert.deepEqual(await b.open(packet), { text: 'hello' })
  assert.equal(await a.open(await b.seal('ack')), 'ack')
  await assert.rejects(b.open(packet))
  await assert.rejects(a.open(packet))
  const next = await pair()
  await assert.rejects(next.b.open(packet))
  await assert.rejects(host.complete(next.device.hello, signed))
  await assert.rejects(next.host.complete(device.hello, signed))
})
test('view permission is enforced on the computer and filters metadata', async () => {
  const calls = []
  const client = desktop(async body => {
    calls.push(body)
    return { ok: true, value: body.op === 'state' ? { profiles: [1], sessions: [
      { id: 'one', running: true, workspace: '/private', title: 'A' }, { id: 'two', running: false },
    ] } : {} }
  }, 'view')
  const result = await client.handle({ op: 'list' })
  assert.equal(result.sessions.length, 1)
  assert.ok(!JSON.stringify(result).includes('private'))
  await client.handle({ op: 'open', id: 'one' })
  for (const op of ['claim', 'decision', 'send', 'launch', 'input', 'stop', 'chat']) {
    await assert.rejects(client.handle({ op, id: 'one', text: 't', input_id: randomUUID(), action: 'claim' }))
  }
  await assert.rejects(client.handle({ op: 'poll', id: 'two' }))
  assert.deepEqual(calls.map(c => c.op), ['state', 'state', 'output'])
})
test('terminal input is explicit, scoped and never retried after loss of confirmation', async () => {
  const calls = []
  const client = desktop(async body => {
    calls.push(body)
    if (body.op === 'input') throw Error('disconnected')
    return { ok: true, value: { sessions: [{ id: 'one', running: true }], can_write: !body.read_only } }
  }, 'control')
  await client.handle({ op: 'open', id: 'one' })
  await assert.rejects(client.handle({ op: 'send', id: 'one', input_id: randomUUID(), text: 'premature' }))
  await client.handle({ op: 'claim', id: 'one' })
  const request = { id: 'one', op: 'send', input_id: randomUUID(), client_id: 'foreign' }
  await assert.rejects(client.handle({ ...request, text: 'two\nlines' }))
  await assert.rejects(client.handle({ ...request, text: 'hello' }))
  await client.close()
  assert.equal(calls.filter(c => c.op === 'input').length, 1)
  assert.equal(calls.at(-1).op, 'detach')
  assert.ok(calls.every(c => c.client_id === calls[0].client_id && c.client_id !== 'foreign'))
})

test('active graphical conversations can queue follow-ups or stop the current turn', async () => {
  const calls = []
  const client = desktop(async body => {
    calls.push(body)
    if (body.op === 'state') return { ok: true, value: { sessions: [
      { id: 'chat', running: true, chat: true, title: 'Codex' },
    ] } }
    if (body.action === 'state') return { ok: true, value: {
      can_write: true, phase: 'working', turn_id: 'turn-one', messages: [],
    } }
    return { ok: true, value: { can_write: true, phase: 'interrupted', turn_id: '' } }
  }, 'control')
  await client.handle({ op: 'open', id: 'chat' })
  await client.handle({ op: 'claim', id: 'chat' })
  await client.handle({ op: 'stop', id: 'chat', turn_id: 'turn-one' })
  assert.deepEqual(calls.filter(call => call.op === 'chat').map(({ action, turn_id }) => ({ action, turn_id })), [
    { action: 'state', turn_id: undefined },
    { action: 'claim', turn_id: undefined },
    { action: 'stop', turn_id: 'turn-one' },
  ])
  assert.ok(calls.every(call => call.client_id === calls[0].client_id))
  await client.close()
})
