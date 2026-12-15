package com.cassette.workbench

import org.junit.Assert.*
import org.junit.Test

class RemoteConversationTest {
    @Test fun chatLinksRouteOnlyWebUrlsToTheViewingDevice() {
        for (href in listOf("https://example.org/docs?a=1+2#b", "HTTP://localhost:8123/", "https://docs.example.org/文档")) {
            assertEquals(ChatLink.Web(href), chatLink(href))
        }
        for (href in listOf("intent://open", "javascript:alert(1)", "data:text/html,Hello", "content://x/doc",
            "file://host/file.md", "//example.test/path.md", "https://u:p@host/", "https://", "http://foo\\@bar",
            "http%3A%2F%2Fexample.test", "doc%00.md", "%2F%2Fhost/path.md", "doc%ZZ.md", "x%0ay.md", "#heading")) {
            assertNull(href, chatLink(href))
        }
    }

    @Test fun fileDestinationsAreDecodedOnceAndKeepLiteralPluses() {
        assertEquals(ChatLink.Document("文档/草稿 A+B#1.md", true), chatLink("文档/%E8%8D%89%E7%A8%BF%20A+B%231.md#part"))
        assertEquals(ChatLink.Document("notes/%20.md", true), chatLink("notes/%2520.md?query#part"))
        assertEquals(ChatLink.Document("C:\\docs\\readme.md", true), chatLink("C:%5Cdocs%5Creadme.md"))
        assertEquals(ChatLink.Document("/C:/docs/readme.md", true), chatLink("/C:/docs/readme.md"))
        assertEquals(ChatLink.Document("/tmp/a/b.md", true), chatLink("b.md", "/tmp/a/file.md"))
        assertEquals(ChatLink.Document("a.pdf", false), chatLink("a.pdf"))
        assertEquals(ChatLink.Document("../doc.md", false), chatLink("%2E%2E/doc.md"))
        assertEquals(ChatLink.Document("/p/n.MDX", true), chatLink("/p/n.MDX"))
    }

    @Test fun previewsAreWholeTextFilesAndNamesMustMatchTheRequest() {
        val text = "a".repeat(256 * 1024)
        assertEquals(text, checkedChatFile("docs/notes.md", "notes.md", text).text)
        for (bad in listOf(text + "x", "中".repeat(90000), "bad\u0000value", "\u001b[0m")) {
            assertThrows(IllegalArgumentException::class.java) { checkedChatFile("notes.md", "notes.md", bad) }
        }
        assertThrows(IllegalArgumentException::class.java) { checkedChatFile("notes.md", "wrong.md", "x") }
        assertThrows(IllegalArgumentException::class.java) { checkedChatFile("notes.html", "notes.html", "x") }
    }

    @Test fun localTranscriptBelongsToOneRunningTerminalAndBridge() {
        val active = TerminalSession("one", "Codex", "/p", "codex", localConversation = true,
            bridgePort = 123, conversationOpen = true)
        assertTrue(active.sameLocalConversation(active))
        for (other in listOf(active.copy(id = "two"), active.copy(bridgePort = 321), active.copy(client = "agy"),
            active.copy(remoteTarget = "pc"), active.copy(localConversation = false), active.copy(isChat = true),
            active.copy(exitCode = 1), active.copy(conversationOpen = false))) {
            assertFalse(other.sameLocalConversation(active))
        }
    }

    @Test fun directSendRequiresHostCapabilityCurrentRevisionControlAndUnambiguousDraft() {
        val tab = TerminalSession("tab", "task", "/p", "codex", remoteTarget = "pc",
            remoteId = "session", conversationOpen = true, conversationDraft = "第一行\n第二行")
        val page = RemoteConversation("session", "r1", "working", emptyList(), false, "", true)
        assertTrue(page.acceptsSend(tab))
        for (inactive in listOf(page.copy(canSend = false), page.copy(revision = ""),
            page.copy(sessionId = "other"), page.copy(phase = "approval"))) {
            assertFalse(inactive.acceptsSend(tab))
        }
        for (blocked in listOf(tab.copy(client = "claude"), tab.copy(remoteTarget = ""),
            tab.copy(input = tab.input.copy(observing = true)), tab.copy(conversationOpen = false),
            tab.copy(transferringDraft = true), tab.copy(confirmConversationDraft = true),
            tab.copy(conversationDraft = "字".repeat(5462)))) {
            assertFalse(page.acceptsSend(blocked))
        }
        assertFalse(tab.copy(confirmConversationDraft = true).acceptsDraft(tab, "pc", "tab", true))
    }

    @Test fun offlineRendererAllowsOnlyBundledResourcesAndReplacesStreamedTail() {
        val base = "https://appassets.androidplatform.net/ChatMarkdown/"
        assertEquals("application/javascript", chatAssetType(base + "math.js"))
        assertEquals("font/woff2", chatAssetType(base + "vendor/fonts/KaTeX_Size1-Regular.woff2"))
        for (url in listOf(base + "../a.js", base + "mobile.js?q", "file:///chat.js", "https://example.org/math.js")) {
            assertNull(chatAssetType(url))
        }
        val history = listOf(RemoteMessage("user", "问"), RemoteMessage("assistant", "答"))
        assertEquals(2, commonMessages(history, history))
        assertEquals(1, commonMessages(history, history.take(1) + RemoteMessage("assistant", "答复")))
        assertEquals(0, commonMessages(history, emptyList()))
    }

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
