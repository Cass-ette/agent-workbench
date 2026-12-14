package com.cassette.workbench

import androidx.compose.ui.graphics.Color
import org.junit.Assert.*
import org.junit.Test

class ManagedChatTest {
    private val idle = ChatSnapshot("session", "thread", "idle", true)
    private val prompt = ChatAction.Send("你好\n下一行")
    private val ready = ChatTab(snapshot = idle, draft = prompt.text, synced = true)

    @Test fun launchIsExplicitlyCapabilityGated() {
        assertTrue(supportsChat("codex"))
        assertTrue(supportsChat("codex", host = listOf("chat-v1")))
        assertTrue(supportsChat("codex", scope = "official", host = listOf("chat-v1", "official-codex")))
        assertFalse(supportsChat("codex", scope = "official", host = listOf("chat-v1")))
        assertFalse(supportsChat("codex", scope = "system", host = listOf("chat-v1")))
        assertFalse(supportsChat("codex", host = listOf("conversation")))
        listOf("claude", "agy", "shell", "ssh").forEach { assertFalse(supportsChat(it)) }
        listOf("resume", "fork", "continue").forEach { assertFalse(supportsChat("codex", mode = it)) }
    }

    @Test fun historyReusesOnlyTheLiveLocalOwner() {
        val history = LocalConversation("thread", "ref", "codex", "title", "/p", "model", "profile", 1L)
        val tab = TerminalSession("session", "t", "/p", "codex", isChat = true)
        val tabs = listOf(tab.copy(remoteTarget = "mac", remoteId = "session"), tab.copy(isChat = false),
            tab.copy(client = "claude"), tab.copy(exitCode = 1), tab)
        assertEquals(tab, localChatOwner(history, tabs) { assertEquals(tab, it); idle })
        assertNull(localChatOwner(history, tabs) { idle.copy(threadId = "different") })
        assertNull(localChatOwner(history, tabs) { idle.copy(sessionId = "different") })
        assertNull(localChatOwner(history, tabs) { idle.copy(closed = true) })
        assertNull(localChatOwner(history, tabs) { null })
    }

    @Test fun multilineIsAllowedAndLimitCountsUtf8Bytes() {
        assertTrue(validChatText(prompt.text))
        assertTrue(validChatText("a".repeat(16384)))
        assertFalse(validChatText("a".repeat(16385)))
        assertFalse(validChatText("中".repeat(6000)))
        assertFalse(validChatText(" \n"))
        assertFalse(validChatText("a\u0000b"))
    }

    @Test fun cannotWriteToTerminalOrOtherThread() {
        assertFalse(TerminalSession("id", "t", "p", "codex", isChat = true).canWrite)
        assertThrows(IllegalArgumentException::class.java) { ready.receive(idle.copy(sessionId = "another")) }
        assertThrows(IllegalArgumentException::class.java) { ready.receive(idle.copy(threadId = "another")) }
        assertFalse(ready.accepts(prompt.copy(text = "replaced"), false))
        for (state in listOf(idle.copy(threadId = ""), idle.copy(canWrite = false), idle.copy(closed = true),
            idle.copy(phase = "starting"), idle.copy(phase = "working"), idle.copy(turnId = "1"))) {
            assertFalse(ready.copy(snapshot = state).accepts(prompt, true))
        }
    }

    @Test fun uncertainAcknowledgmentRequiresConfirmationAndNeverResends() {
        assertTrue(ready.accepts(prompt, true))
        val waiting = ready.begin(prompt)
        assertFalse(waiting.accepts(prompt, true))
        val reconnected = waiting.disconnected("timeout").begin(ChatAction.State).receive(idle)
        assertFalse(reconnected.canSend)
        assertEquals(prompt.text, reconnected.draft)
        assertEquals(prompt.id, reconnected.pending?.id)
        val acknowledged = reconnected.receive(idle.copy(lastInputId = prompt.id))
        assertNull(acknowledged.pending)
        assertEquals("", acknowledged.draft)
        assertEquals("new", reconnected.copy(draft = "new").receive(idle.copy(lastInputId = prompt.id)).draft)
    }

    @Test fun approvalsAndStopsMustTargetTheCurrentRoundAndController() {
        val pending = idle.copy(phase = "approval", turnId = "now", approval = ChatApproval("token", "date", ""))
        val approval = ready.receive(pending)
        for (allow in listOf(true, false)) {
            val action = ChatAction.Decision("token", allow)
            assertTrue(approval.accepts(action, true))
            assertFalse(approval.accepts(action.copy(request = "stale"), true))
            assertFalse(approval.begin(action).accepts(action, true))
            assertFalse(approval.receive(pending.copy(canWrite = false)).accepts(action, true))
        }
        assertTrue(approval.accepts(ChatAction.Stop("now"), false))
        assertFalse(approval.accepts(ChatAction.Stop("old"), false))
        assertFalse(approval.accepts(prompt, true))
        assertFalse(approval.accepts(ChatAction.Claim, false))
        assertFalse(approval.accepts(ChatAction.Release, false))
        assertTrue(approval.accepts(ChatAction.Release, true))
        assertTrue(approval.receive(pending.copy(canWrite = false)).accepts(ChatAction.Claim, true))
        assertFalse(approval.disconnected("").accepts(ChatAction.Stop("now"), true))
    }

    @Test fun markdownSupportsStreamingFencesAndLeavesHtmlInert() {
        val message = "# 标题\n- **重点**和`文件`\n```kt\n**源码**\n<img src=x>"
        val result = chatMarkdown(message, Color.White)
        assertEquals("标题\n• 重点和文件\n**源码**\n<img src=x>", result.text)
        assertTrue(result.spanStyles.size >= 4)
    }
}
