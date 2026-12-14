package com.cassette.workbench

import org.junit.Assert.*
import org.junit.Test

class RemoteConversationTest {
    @Test fun attentionUsesReplyIdentityAndOnlyActiveTasks() {
        val running = RemoteTask("one", "task", "/project", running = true)
        assertFalse(running.needsAttention(null))
        assertFalse(running.copy(phase = "interrupted").needsAttention(null))
        assertTrue(running.copy(phase = "failed").needsAttention(null))
        val answered = running.copy(phase = "completed", replyId = "r2")
        assertTrue(answered.needsAttention("r1"))
        assertTrue(answered.unread(null))
        assertFalse(answered.needsAttention("r2"))
        assertFalse(answered.copy(running = false).needsAttention(null))
        for (phase in listOf("awaitingReply", "awaiting_input", "awaiting_reply", "awaitingApproval", "awaiting_approval")) {
            val task = running.copy(phase = phase)
            assertTrue(phase, task.needsAttention(null))
            assertEquals(if (awaitingApproval(phase)) "等待审批" else "等待回答", task.status())
        }
    }

    @Test fun officialCodexHasNoGatewayParametersAndRequiresACapableComputer() {
        val options = listOf("official-codex", "conversation")
        for (client in listOf("claude", "agy")) {
            assertNull(officialLaunch(client, options, "/p", ""))
            assertFalse(remoteLaunchScopes(client, options).any { it.first == "official" })
        }
        assertNull(officialLaunch("codex", emptyList(), "/p", ""))
        assertNull(officialLaunch("codex", options, "/p", "fork"))
        assertNull(officialLaunch("codex", options, "/p", "original"))
        assertTrue(remoteLaunchScopes("codex", options).any { it.first == "official" })
        val expected = mapOf("op" to "launch", "scope" to "official", "client" to "codex", "workspace" to "/p")
        assertEquals(expected + ("mode" to "new"), officialLaunch("codex", options, "/p", ""))
        assertEquals(expected + mapOf("mode" to "resume", "history_action" to "recent"),
            officialLaunch("codex", options, "/p", "recent"))
    }

    @Test fun onlyMatchingRevisionCanReuseMessagesAndUnavailableClearsThem() {
        val before = RemoteConversation("a", "r1", "working", listOf(RemoteMessage("user", "one")), false, "")
        val after = before.copy(revision = "r2", phase = "completed")
        assertSame(before, RemoteConversation.resolve("a", "a", true, "r1", true, before) { error("unchanged") })
        assertSame(after, RemoteConversation.resolve("a", "a", true, "r2", false, before) { after })
        assertNull(RemoteConversation.resolve("a", "a", false, "", false, before) { error("unavailable") })
        for ((id, response, revision) in listOf(Triple("a", "b", "r1"), Triple("b", "b", "r1"),
            Triple("a", "a", "r2"), Triple("a", "a", ""))) {
            assertThrows(IllegalArgumentException::class.java) {
                RemoteConversation.resolve(id, response, true, revision, true, before) { after }
            }
        }
    }

    @Test fun draftOnlyPastesTextAndNeverAddsAnEnter() {
        assertEquals("\u001b[200~你好 👋\u001b[201~", draftPaste("你好 👋"))
        for (text in listOf("", " ", "ok\r", "ok\n", "a\tb", "a\u001b[201~", "a\u009b", "a\u007f", "a\u2028", "a".repeat(4097))) {
            assertNull(draftPaste(text))
        }
    }

    @Test fun draftIsBoundToTheForegroundControlledConversation() {
        val source = TerminalSession("tab", "task", "/p", "codex", bridgePort = 123, remoteTarget = "pc",
            remoteId = "session", conversationOpen = true, conversationDraft = "go")
        assertTrue(source.acceptsDraft(source, "pc", "tab", true))
        assertFalse(source.acceptsDraft(source, "pc", "other", true))
        assertFalse(source.acceptsDraft(source, "pc", "tab", false))
        assertFalse(source.acceptsDraft(source, "other", "tab", true))
        for (stale in listOf(source.copy(remoteId = "other"), source.copy(bridgePort = 456),
            source.copy(input = source.input.claimed()), source.copy(input = source.input.copy(observing = true)),
            source.copy(input = source.input.snapshot(false, "desktop")), source.copy(conversationOpen = false),
            source.copy(exitCode = 1), source.copy(conversationDraft = "changed"))) {
            assertFalse(stale.acceptsDraft(source, "pc", "tab", true))
        }
    }
}
