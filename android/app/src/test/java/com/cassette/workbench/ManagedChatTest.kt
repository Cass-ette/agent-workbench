package com.cassette.workbench

import androidx.compose.ui.graphics.Color
import org.junit.Assert.*
import org.junit.Test

class ManagedChatTest {
    private val idle = ChatSnapshot("session", "thread", "idle", true)
    private val prompt = ChatAction.Send("你好\n下一行")
    private val ready = ChatTab(snapshot = idle, draft = prompt.text, synced = true)

    @Test fun taskListPrioritizesConnectionAndApprovalWithoutShowingDraftText() {
        val tab = TerminalSession("session", "demo", "/demo", "codex", isChat = true)
        val approval = ready.copy(snapshot = idle.copy(phase = "approval", approval = ChatApproval("id", "cmd", "why")))
        assertEquals("待审批", taskStatus(tab, approval, true, true))
        assertEquals("未连接", taskStatus(tab, approval, false, true))
        assertEquals("有草稿", taskStatus(tab, ready, true, false))
        assertEquals("需我处理", taskStatus(tab, ready, true, true))
        assertEquals("已结束", taskStatus(tab.copy(exitCode = 0), ready, false, false))
        assertEquals("发送待确认", taskStatus(tab, ready.copy(pending = prompt), true, false))
    }

    @Test fun onlyAnExplicitClaimCanUnlockRemoteChatAfterDisconnect() {
        val viewer = ready.disconnected("").begin(ChatAction.State).receiveRemote(idle)
        assertFalse(viewer.writable)
        assertFalse(viewer.begin(ChatAction.State).receiveRemote(idle).writable)
        val claimed = viewer.begin(ChatAction.Claim).receiveRemote(idle)
        assertTrue(claimed.writable)
        assertFalse(claimed.begin(ChatAction.Release).receiveRemote(idle).writable)
        assertFalse(claimed.begin(ChatAction.State).receiveRemote(idle.copy(canWrite = false)).writable)
        assertTrue(ready.disconnected("").begin(ChatAction.State).receive(idle).writable)
    }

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

    @Test fun attachmentOnlyDraftIsBoundToItsOwnerUntilAcknowledged() {
        val file = ChatAttachment(java.io.File("cache"), "图.jpg", 1, null)
        val message = ChatAction.Send("", files = listOf(file))
        val tab = ready.copy(draft = "")
        assertFalse(tab.canSend)
        assertTrue(tab.accepts(message, false))
        assertFalse(tab.canSendWith(List(9) { file }))
        val waiting = tab.begin(message).disconnected("timeout").receive(idle)
        assertEquals(listOf(file), waiting.pending?.files)
        val rejected = waiting.receive(idle.copy(rejectedInputId = message.id))
        assertNull(rejected.pending)
        assertTrue(rejected.canSendWith(listOf(file)))
        val withText = ready.begin(prompt).receive(idle.copy(rejectedInputId = prompt.id))
        assertEquals(prompt.text, withText.draft)
        assertTrue(withText.canSend)
        assertEquals(prompt, ready.begin(prompt).receive(idle.copy(rejectedInputId = "stale")).pending)
        assertNull(waiting.receive(idle.copy(lastInputId = message.id)).pending)
        assertEquals("示例.png", attachmentName("../示例.bad", "png"))
        val local = TerminalSession("a", "t", "p", "codex", bridgePort = 1)
        assertNotEquals(local.draftOwner, local.copy(bridgePort = 2).draftOwner)
        val remote = local.copy(remoteTarget = "mac", remoteId = "chat")
        assertNotEquals(remote.draftOwner, remote.copy(remoteTarget = "pc").draftOwner)
    }

    @Test fun terminalResumeRequiresIdleLocalThreadAndExactRevisionWithoutPendingDraft() {
        val snapshot = idle.copy(lastInputId = "ack", terminalProfile = "profile", revision = "2")
        val local = ready.copy(snapshot = snapshot, draft = "")
        val resume = checkNotNull(local.terminalAction())
        assertTrue(local.accepts(resume, false))
        assertFalse(local.accepts(resume, true))
        assertFalse(local.accepts(resume.copy(thread = "other"), false))
        assertFalse(local.accepts(resume.copy(revision = "1"), false))
        assertFalse(local.accepts(resume.copy(profile = "other"), false))
        for (blocked in listOf(local.copy(draft = "x"), local.copy(pending = prompt), local.begin(resume),
            local.disconnected("offline"), local.receive(snapshot.copy(lastInputId = "")),
            local.receive(snapshot.copy(terminalProfile = "")), local.receive(snapshot.copy(phase = "working")),
            local.receive(snapshot.copy(phase = "approval", approval = ChatApproval("a", "", ""))))) {
            assertNull(blocked.terminalAction())
        }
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

    @Test fun queuedFollowupsAdvanceOnlyAfterAcknowledgmentAndPauseOnUncertainty() {
        val working = idle.copy(phase = "working", turnId = "turn")
        val second = ChatAction.Send("下一步")
        val queued = ready.copy(snapshot = working, queued = listOf(second))
        assertEquals(listOf(second), queued.queued)
        val priority = queued.enqueue(emptyList(), interrupt = true)
        assertEquals(listOf(prompt.text, second.text), priority.queued.map { it.text })
        assertFalse(priority.canQueue(emptyList()))
        assertTrue(priority.receive(working.copy(canWrite = false)).queuePaused)
        assertFalse(ready.disconnected("offline").receive(idle).queuePaused)
        assertEquals(prompt.text, priority.copy(draft = prompt.text).begin(priority.queued.first())
            .receive(working.copy(lastInputId = priority.queued.first().id)).draft)
        val inFlight = queued.copy(snapshot = idle, queued = listOf(second)).begin(second)
        val acknowledged = inFlight.receive(working.copy(lastInputId = second.id))
        assertTrue(acknowledged.queued.isEmpty())
        assertFalse(acknowledged.queuePaused)
        assertEquals(second.id, acknowledged.snapshot?.lastInputId)

        val rejected = inFlight.receive(idle.copy(rejectedInputId = second.id))
        assertNull(rejected.pending)
        assertEquals(listOf(second), rejected.queued)
        assertTrue(rejected.queuePaused)

        val uncertain = inFlight.disconnected("断线")
        assertEquals(second.id, uncertain.pending?.id)
        assertTrue(uncertain.queuePaused)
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
