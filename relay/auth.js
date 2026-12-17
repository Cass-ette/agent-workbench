import * as oidc from 'openid-client'
import {
  generateRegistrationOptions, generateAuthenticationOptions,
  verifyRegistrationResponse, verifyAuthenticationResponse,
} from '@simplewebauthn/server'
import { matches } from './config.js'

export function identityProvider(env, transport = fetch) {
  const values = ['OIDC_ISSUER', 'OIDC_CLIENT_ID', 'OIDC_CLIENT_SECRET', 'OIDC_SUBJECT'].map(key => env[key])
  if (!values.some(Boolean)) return null
  if (!values.every(Boolean)) throw Error('缺少 OIDC 参数')
  const [issuer, clientId, clientSecret, subject] = values
  const url = new URL(issuer)
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) throw Error('OIDC 需要 HTTPS')
  let config
  const discover = async () => config ??= await oidc.discovery(url, clientId, clientSecret, undefined, {
    [oidc.customFetch]: transport, execute: [oidc.enableNonRepudiationChecks],
  })
  return {
    async begin(site) {
      const verifier = oidc.randomPKCECodeVerifier()
      const state = oidc.randomState()
      const nonce = oidc.randomNonce()
      const redirect = oidc.buildAuthorizationUrl(await discover(), {
        redirect_uri: site + '/oidc/callback', scope: 'openid', response_type: 'code',
        state, nonce, code_challenge: await oidc.calculatePKCECodeChallenge(verifier),
        code_challenge_method: 'S256',
      })
      return { state, nonce, verifier, redirect: redirect.href }
    },
    async finish(url, flow) {
      const result = await oidc.authorizationCodeGrant(await discover(), url, {
        expectedState: flow.state, expectedNonce: flow.nonce, pkceCodeVerifier: flow.verifier,
        idTokenExpected: true,
      })
      return result.claims()?.sub === subject
    },
  }
}

export async function options(config, code) {
  const rpID = new URL(config.origin).hostname
  if (config.credential) {
    return generateAuthenticationOptions({
      rpID, userVerification: 'required', allowCredentials: [{ id: config.credential.id }],
    })
  }
  if (!config.bootstrapHash || Date.now() >= config.expires || !matches(code, config.bootstrapHash)) throw Error()
  return generateRegistrationOptions({
    rpID, rpName: 'Agent Workbench', userName: 'owner',
    authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
    attestationType: 'none', supportedAlgorithmIDs: [-7, -257],
  })
}

export async function finish(config, flow, response, persist) {
  const checks = {
    response, expectedChallenge: flow.challenge, expectedOrigin: config.origin,
    expectedRPID: new URL(config.origin).hostname, requireUserVerification: true,
  }
  const previous = config.credential
  if (flow.registration) {
    if (previous || !config.bootstrapHash || Date.now() >= config.expires) throw Error()
    const result = await verifyRegistrationResponse(checks)
    if (!result.verified || config.credential) throw Error()
    const { id, publicKey, counter } = result.registrationInfo.credential
    persist({ ...config, credential: { id, publicKey: Buffer.from(publicKey).toString('base64url'), counter }, bootstrapHash: null })
  } else {
    if (!previous || previous.id !== response.id) throw Error()
    const result = await verifyAuthenticationResponse({
      ...checks, credential: { ...previous, publicKey: Buffer.from(previous.publicKey, 'base64url') },
    })
    if (!result.verified || previous !== config.credential) throw Error()
    persist({ ...config, credential: { ...previous, counter: result.authenticationInfo.newCounter } })
  }
}
