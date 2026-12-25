package com.cassette.workbench

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Test
import java.util.Base64
import org.json.JSONObject
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.Decoder
import com.google.zxing.qrcode.detector.Detector

class SshTargetPolicyTest {
    private val route = "8ee70182-b726-4a45-864c-b7797bacb421"
    private fun info() = JSONObject().put("name", "实验室电脑").put("host", "192.168.1.2").put("port", 22)
        .put("user", "PC\\tester").put("platform", "windows").put("remember", true)
        .put("host_key", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "A".repeat(43))
    private fun code(data: JSONObject, jump: Boolean = false) =
        (if (jump) "workbench-jump-v1:" else "workbench-ssh-v1:") + Base64.getEncoder().encodeToString(data.toString().toByteArray())

    @Test fun offlineScanAndPasteUseSameComputerAndNeverTakeAnAliasFromTheCode() {
        val lan = code(info())
        val matrix = QRCodeWriter().encode(lan, BarcodeFormat.QR_CODE, 600, 600)
        val text = Decoder().decode(Detector(matrix).detect().bits).text
        val target = SshTargetPolicy.connectionCode(text, false)
        assertEquals("实验室电脑", target.name)
        assertEquals("PC\\tester", target.user)
        assertFalse(target.remember)
        assertTrue(SshTargetPolicy.sameComputer(target, SshTargetPolicy.connectionCode(lan, true)))
        val relay = code(info().put("host", "127.0.0.1").put("route", route), true)
        assertEquals(route, SshTargetPolicy.previewCode(relay).route)
        assertThrows(IllegalArgumentException::class.java) { SshTargetPolicy.connectionCode(relay, true) }
        assertEquals("my-server", SshTargetPolicy.connectionCode(relay, true, "my-server").jump)
        assertFalse(SshTargetPolicy.connectionCode(code(info().put("remember", false)), true).remember)
    }

    @Test fun rejectsLinksMalformedAndMixedConnectionCodes() {
        for (invalid in listOf("https://example.test", "workbench-ssh-v1:!", "a".repeat(2049),
            code(info().put("jump", "injected")), code(info().put("port", 22.5)), code(info().put("host_key", "invalid")),
            code(info().put("route", route)), code(info(), true), code(info().put("route", route), true),
            code(info().put("host", "127.0.0.1").put("route", ""), true), code(info().put("name", "fake\nname")))) {
            assertThrows(IllegalArgumentException::class.java) { SshTargetPolicy.previewCode(invalid) }
        }
    }
    @Test fun changedNetworkKeepsPairingOnlyForTheVerifiedComputerAndAccount() {
        val old = SshTarget(name = "Mac", host = "192.168.8.65", user = "tester", platform = "macos",
            hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "A".repeat(43))
        assertTrue(SshTargetPolicy.sameComputer(old, old.copy(host = "100.64.1.2", port = 2222)))
        assertFalse(SshTargetPolicy.sameComputer(old, old.copy(jump = "lab")))
        val via = old.copy(jump = "lab", route = "original")
        assertTrue(SshTargetPolicy.sameComputer(via, via.copy(route = "new")))
        assertFalse(SshTargetPolicy.sameComputer(old, old.copy(user = "other")))
        assertFalse(SshTargetPolicy.sameComputer(old, old.copy(hostKey = old.hostKey.dropLast(1) + "B")))
        assertFalse(SshTargetPolicy.sameComputer(old.copy(platform = "", hostKey = ""), old.copy(platform = "", hostKey = "")))
    }
    @Test fun acceptsIpAndSshConfigAlias() {
        assertEquals("ASUS@100.105.10.85:22", SshTargetPolicy.validate("Windows", "100.105.10.85", "ASUS", "22").destination)
        assertEquals("laptop:22", SshTargetPolicy.validate("Windows", "laptop", "", "22").destination)
        assertEquals("lab", SshTargetPolicy.validate("Lab", "lab", "", "").destination)
        assertEquals("user@2001:db8::4:2222", SshTargetPolicy.validate("Server", "2001:db8::4", "user", "2222").destination)
    }

    @Test fun rejectsOptionsAndShellMetacharacters() {
        assertThrows(IllegalArgumentException::class.java) { SshTargetPolicy.validate("Windows", "-oProxyCommand=evil", "", "22") }
        assertThrows(IllegalArgumentException::class.java) { SshTargetPolicy.validate("Windows", "laptop", "user;id", "22") }
        assertThrows(IllegalArgumentException::class.java) { SshTargetPolicy.validate("Windows", "laptop", "", "65536") }
    }
}
