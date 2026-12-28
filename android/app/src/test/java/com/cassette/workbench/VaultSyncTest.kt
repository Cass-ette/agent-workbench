package com.cassette.workbench

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.Base64

class VaultSyncTest {
    @Test
    fun matchesSharedCrossPlatformE2eeTestVector() {
        val salt = byteArrayOf(
            0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
            0x88.toByte(), 0x99.toByte(), 0xaa.toByte(), 0xbb.toByte(),
            0xcc.toByte(), 0xdd.toByte(), 0xee.toByte(), 0xff.toByte(),
        )
        val nonce = byteArrayOf(0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c)
        val plaintext = """{"schema":1,"profiles":[{"id":"p-demo","name":"Demo","gateway":"https://api.example.com/v1","api_key":"sk-secret-123"}],"routes":[]}"""
            .toByteArray(Charsets.UTF_8)

        val env = VaultCrypto.encryptBytes(
            plaintext = plaintext,
            passphrase = "workbench-test-pass",
            salt = salt,
            nonce = nonce,
            iterations = 1000,
            updatedAt = 1798447200L,
            deviceName = "TestAndroid",
        )

        assertEquals("ABEiM0RVZneImaq7zN3u/w==", env.salt)
        assertEquals("AQIDBAUGBwgJCgsM", env.nonce)
        assertEquals(
            "x3O+mxMobzCzLXgvZgFJe5ZhF5I+/IdwT7sVtzTVXPpdPQ3M/rwFSwyGlNARYJmNeCswSZIUisHDC81EQQ4uTmPZvDwKa2iSOxiKqM+cgpyJxLZj8wqSp2IFrNoOgGvNJtgqbFJZv5pTh1ZEs3bYqZ1E0AfVDuUxw176jE17NAU5wHRWHHKRLXwY/dLGSLlTkam6AA==",
            env.ciphertext,
        )

        assertArrayEquals(plaintext, VaultCrypto.decryptBytes(env, "workbench-test-pass"))

        try {
            VaultCrypto.decryptBytes(env, "wrong-pass")
            fail("Wrong passphrase must fail")
        } catch (_: IllegalStateException) {
            // expected
        }

        val ctBytes = Base64.getDecoder().decode(env.ciphertext)
        ctBytes[0] = (ctBytes[0].toInt() xor 0x01).toByte()
        val tampered = env.copy(ciphertext = Base64.getEncoder().encodeToString(ctBytes))
        try {
            VaultCrypto.decryptBytes(tampered, "workbench-test-pass")
            fail("Tampered ciphertext must fail")
        } catch (_: IllegalStateException) {
            // expected
        }

        try {
            VaultCrypto.decryptBytes(env.copy(aad = "other-aad"), "workbench-test-pass")
            fail("Wrong AAD must fail")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }

    @Test
    fun mergeRespectsTimestampsTombstonesAndRemapsDeduplicatedRoutes() {
        val route = JSONObject()
            .put("id", "route-1")
            .put("name", "主路由")
            .put("protocol", "anthropic")
            .put("updated_at", 150L)
            .put("rules", JSONArray().put(
                JSONObject().put("id", "r1").put("label", "默认").put("match_pattern", "*")
                    .put("nodes", JSONArray().put(JSONObject().put("id", "n1").put("profile_id", "local-dup")))
            ))

        val local = VaultPayload(
            schema = 1,
            updatedAt = 200L,
            profiles = listOf(
                SyncedProfile("local-dup", "AutoBits", "https://api.autobits.cc", "", "sk-old", 100L),
                SyncedProfile("p-deleted", "OldOne", "https://old.example.com", "", "sk-del", 100L),
                SyncedProfile("p-local-only", "LocalOnly", "https://local.example.com", "", "sk-local", 180L),
            ),
            routes = listOf(route),
        )

        val remote = VaultPayload(
            schema = 1,
            updatedAt = 210L,
            profiles = listOf(
                SyncedProfile("p-mac-123", "AutoBits", "https://api.autobits.cc/", "", "sk-newer", 205L),
                SyncedProfile("p-remote-new", "RemoteNew", "https://remote.example.com", "", "sk-remote", 200L),
            ),
            routes = emptyList(),
            deletedProfiles = mapOf("p-deleted" to 190L),
        )

        val (merged, summary) = VaultMerger.merge(local, remote, VaultSyncDirection.MERGE, now = 220L)
        assertEquals(listOf("p-mac-123", "p-local-only", "p-remote-new"), merged.profiles.map { it.id })
        assertEquals("sk-newer", merged.profiles[0].apiKey)
        assertEquals(
            "p-mac-123",
            merged.routes[0].getJSONArray("rules").getJSONObject(0).getJSONArray("nodes").getJSONObject(0).getString("profile_id"),
        )
        assertEquals(3, summary.totalProfiles)
        assertEquals(1, summary.totalRoutes)
    }

    @Test
    fun pairingCodeRoundtripsAndWebDavRejectsRemoteHttp() {
        val bundle = VaultPairingBundle(
            v = 1,
            provider = "github_gist",
            githubToken = "ghp_demo123",
            gistId = "gist42",
            passphrase = "my-secret-pass",
        )
        val code = VaultCrypto.encodePairingCode(bundle)
        assertTrue(code.startsWith(VAULT_PAIRING_PREFIX))
        assertEquals(bundle, VaultCrypto.decodePairingCode(code))

        assertEquals("https://nas.example.com/vault.json", VaultTransport.validateWebDavUrl("https://nas.example.com/vault.json", false))
        assertEquals("http://127.0.0.1:8080/vault.json", VaultTransport.validateWebDavUrl("http://127.0.0.1:8080/vault.json", false))
        try {
            VaultTransport.validateWebDavUrl("http://cloud.example.com/vault.json", false)
            fail("Remote HTTP must be rejected")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }
}
