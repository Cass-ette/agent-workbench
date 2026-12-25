package com.cassette.workbench

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONObject
import java.net.URI
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64

private val fingerprintPattern = Regex("[0-9a-f]{20}")
private val challengePattern = Regex("[A-Za-z0-9_-]{43}")
internal enum class LoginDecision(val wire: String, val label: String) {
    View("view", "仅查看"), Control("control", "允许接管"), Deny("deny", "拒绝")
}

data class BrowserRequest(val id: String, val nonce: String)
data class PhoneAuth(
    val origin: String, val hostId: String, val enrolled: String?, val candidate: String?,
    val requests: List<BrowserRequest>, val receiptNonce: String?, val receiptAction: String?,
) {
    companion object {
        // An older or incompatible helper must not break ordinary SSH viewing.
        fun parse(data: JSONObject?): PhoneAuth? {
            if (data == null) return null
            return runCatching {
                val origin = data.getString("origin")
                val site = URI(origin)
                require(origin.length <= 320 && site.host != null && site.rawUserInfo == null &&
                    origin == "${site.scheme}://${site.rawAuthority}" &&
                    (site.scheme == "https" || site.scheme == "http" && site.host in setOf("localhost", "127.0.0.1")))
                val host = data.getString("hostId")
                require(fingerprintPattern.matches(host))
                fun fingerprint(name: String) = if (data.isNull(name)) null else
                    data.getString(name).also { require(fingerprintPattern.matches(it)) }
                val enrolled = fingerprint("enrolled")
                val candidate = fingerprint("candidate")
                val rows = data.getJSONArray("requests")
                require(rows.length() <= 8 && (enrolled != null || rows.length() == 0))
                val requests = List(rows.length()) { index ->
                    val row = rows.getJSONObject(index)
                    BrowserRequest(row.getString("id"), row.getString("nonce")).also {
                        require(fingerprintPattern.matches(it.id) && challengePattern.matches(it.nonce))
                    }
                }
                val last = data.optJSONObject("last")
                PhoneAuth(origin, host, enrolled, candidate, requests, last?.optString("nonce"), last?.optString("action"))
            }.getOrNull()
        }
    }

    internal fun message(request: BrowserRequest, decision: LoginDecision): ByteArray {
        require(enrolled != null && request in requests)
        return listOf("awb-login-v1", origin, hostId, request.id, request.nonce, decision.wire)
            .joinToString("\n").toByteArray(Charsets.UTF_8)
    }

    internal fun body(action: String) = JSONObject().put("op", "phone-auth").put("origin", origin)
        .put("hostId", hostId).put("action", action)

    internal fun stillPending(latest: PhoneAuth?, request: BrowserRequest?) = latest != null &&
        latest.hostId == hostId && latest.origin == origin && latest.enrolled == enrolled &&
        if (request == null) latest.candidate == null && enrolled == null
        else enrolled != null && request in latest.requests

    internal fun signedAnswer(request: BrowserRequest, decision: LoginDecision, signer: Signature): JSONObject {
        signer.update(message(request, decision))
        return body(decision.wire).put("id", request.id).put("nonce", request.nonce)
            .put("signature", Base64.getEncoder().encodeToString(signer.sign()))
    }
}

internal data class PendingAnswer(val request: BrowserRequest, val decision: LoginDecision)

internal data class PhoneSubmission(val origin: String, val hostId: String, val answer: PendingAnswer?) {
    fun confirmedBy(phone: PhoneAuth): Boolean {
        if (origin != phone.origin || hostId != phone.hostId) return false
        return if (answer == null) phone.candidate != null || phone.enrolled != null
        else phone.receiptNonce == answer.request.nonce && phone.receiptAction == answer.decision.wire
    }
}

private fun digest(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
    .joinToString("") { "%02x".format(it) }

/** The same computer reached via LAN and a jump host uses one signing identity. */
internal class PhoneKey(target: SshTarget, phone: PhoneAuth) {
    private val alias = "awb-approval-v1-" + digest(listOf(target.hostKey, target.user, phone.origin, phone.hostId)
        .joinToString("\n").toByteArray())
    private fun store() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun publicBytes(): ByteArray? = store().getCertificate(alias)?.publicKey?.encoded
    fun fingerprint() = publicBytes()?.let { digest(it).take(20) }

    fun enrollmentKey(): String {
        check(Build.VERSION.SDK_INT >= 30)
        val bytes = publicBytes() ?: KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").run {
            initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256).setUserAuthenticationRequired(true)
                .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL)
                .build())
            generateKeyPair().public.encoded
        }
        return Base64.getEncoder().encodeToString(bytes)
    }

    fun signer(expected: String): Signature {
        check(Build.VERSION.SDK_INT >= 30 && fingerprint() == expected)
        return Signature.getInstance("SHA256withECDSA").apply { initSign(store().getKey(alias, null) as PrivateKey) }
    }
}
