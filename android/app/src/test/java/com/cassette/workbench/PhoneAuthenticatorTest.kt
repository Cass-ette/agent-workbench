package com.cassette.workbench

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64

class PhoneAuthenticatorTest {
    private val host = "0123456789abcdef0123"
    private val device = "f".repeat(20)
    private val nonce = "A".repeat(43)
    private val site = "https://relay.example.test"
    private val row = BrowserRequest(device, nonce)
    private fun state() = JSONObject().put("origin", site).put("hostId", host).put("enrolled", "1".repeat(20))
        .put("requests", JSONArray().put(JSONObject().put("id", device).put("nonce", nonce)))

    @Test fun olderDesktopOrInvalidRequestsDoNotEnableApproval() {
        assertNull(PhoneAuth.parse(null))
        for (origin in listOf("http://example.test", "https://user@host", "$site/path", "$site\ncontrol"))
            assertNull(PhoneAuth.parse(state().put("origin", origin)))
        assertNull(PhoneAuth.parse(state().put("hostId", "other")))
        assertNull(PhoneAuth.parse(state().apply { remove("enrolled") }))
        assertNull(PhoneAuth.parse(state().apply { getJSONArray("requests").getJSONObject(0).put("nonce", "") }))
        val candidate = PhoneAuth.parse(state().apply { remove("enrolled"); put("requests", JSONArray()) })!!
        assertTrue(candidate.stillPending(candidate, null))
        assertFalse(candidate.stillPending(candidate.copy(candidate = device), null))
    }

    @Test fun stalePromptOrReceiptNeverConfirmsAnotherDecision() {
        val phone = PhoneAuth.parse(state())!!
        assertTrue(phone.stillPending(phone, row))
        for (changed in listOf(phone.copy(origin = "https://other.test"), phone.copy(hostId = device),
            phone.copy(enrolled = null), phone.copy(requests = listOf(row.copy(nonce = "B".repeat(43))))))
            assertFalse(phone.stillPending(changed, row))
        val sent = PhoneSubmission(site, host, PendingAnswer(row, LoginDecision.View))
        val receipt = phone.copy(receiptNonce = nonce, receiptAction = "view")
        assertTrue(sent.confirmedBy(receipt))
        assertFalse(sent.confirmedBy(receipt.copy(receiptAction = "control")))
        assertFalse(sent.confirmedBy(receipt.copy(receiptNonce = "B".repeat(43))))
        assertFalse(sent.confirmedBy(receipt.copy(hostId = device)))
    }

    @Test fun signedDecisionsBindSiteHostBrowserNonceAndMode() {
        val keys = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val phone = PhoneAuth.parse(state())!!
        val output = JSONArray()
        for (decision in LoginDecision.values()) {
            val signature = Signature.getInstance("SHA256withECDSA").apply { initSign(keys.private) }
            val body = phone.signedAnswer(row, decision, signature)
            assertEquals(setOf("op", "origin", "hostId", "action", "id", "nonce", "signature"), body.keySet())
            val verifier = Signature.getInstance("SHA256withECDSA").apply { initVerify(keys.public) }
            verifier.update("awb-login-v1\n$site\n$host\n$device\n$nonce\n${decision.wire}".toByteArray())
            assertTrue(verifier.verify(Base64.getDecoder().decode(body.getString("signature"))))
            output.put(body)
        }
        // Optional interop fixture: only the generated public key and signed test data.
        System.getenv("AWB_PHONE_FIXTURES")?.let { folder ->
            File(folder, "android-signatures.json").writeText(JSONObject().put("key",
                Base64.getEncoder().encodeToString(keys.public.encoded)).put("answers", output).toString())
        }
    }
}
