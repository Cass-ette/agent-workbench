package com.cassette.workbench

import org.junit.Assert.*
import org.junit.Test

class TerminalInputStateTest {
    @Test fun onlyUnreviewedLocalAgentLaunchRequiresReview() {
        assertTrue(needsLocalAgentReview(local = true, shell = false, reviewed = false))
        assertFalse(needsLocalAgentReview(local = true, shell = false, reviewed = true))
        assertFalse(needsLocalAgentReview(local = false, shell = false, reviewed = false))
        assertFalse(needsLocalAgentReview(local = true, shell = true, reviewed = false))
    }

    @Test fun setupRequiresInstallationAndPermissionEvenWithStaleConnection() {
        assertEquals(SetupStage.Install, setupStage(false, true, true))
        assertEquals(SetupStage.Permission, setupStage(true, false, true))
        assertEquals(SetupStage.Connect, setupStage(true, true, false))
        assertEquals(SetupStage.Ready, setupStage(true, true, true))
    }

    @Test fun taskActionsGuideSetupAndNeverSkipConfirmation() {
        val task = TaskOptions(workspace = "~/demo", model = "example")
        assertEquals(TaskAction.Environment, localTaskAction(false, false, task))
        assertEquals(TaskAction.Profile, localTaskAction(true, false, task))
        assertEquals(TaskAction.Model, localTaskAction(true, true, task.copy(model = "")))
        assertEquals(TaskAction.Directory, localTaskAction(true, true, task.copy(workspace = " ")))
        assertEquals(TaskAction.Confirm, localTaskAction(true, true, task.copy(mode = "resume")))
        assertEquals(TaskAction.Confirm, localTaskAction(true, true, task.copy(mode = "continue")))
        assertEquals(TaskAction.Start, localTaskAction(true, true, task))
    }

    @Test fun restoreOnlyExistingTabs() {
        assertEquals("b", restoredTab(listOf("a", "b"), "b"))
        assertEquals("a", restoredTab(listOf("a"), "closed"))
        assertEquals("", restoredTab(emptyList(), "closed"))
    }

    @Test fun samePathOnlyPreparesTasksWithinAKnownMatchingEnvironment() {
        val old = TerminalSession("a", "demo", "/demo", "codex")
        val vm = old.copy(localEnvironment = "vm").projectKey()
        val debian = old.copy(localEnvironment = "debian").projectKey()
        assertNotEquals(vm, debian)
        assertEquals(vm, old.copy(client = "vm-shell").projectKey())
        assertFalse(old.projectKey().canPrepare(true, "debian"))
        assertFalse(vm.canPrepare(true, "debian"))
        assertFalse(debian.canPrepare(false, "debian"))
        assertFalse(old.copy(remoteTarget = "host").projectKey().canPrepare(true, "vm"))
        assertTrue(debian.canPrepare(true, "debian"))
    }

    @Test fun projectsSeparateHostsAndLegacySshFromLocal() {
        val tab = TerminalSession("a", "demo", "/demo", "codex")
        val remote = tab.copy(remoteTarget = "one")
        assertNotEquals(tab.projectKey(), tab.copy(client = "ssh").projectKey())
        assertNotEquals(remote.projectKey(), tab.copy(remoteTarget = "two").projectKey())
        assertEquals(remote.projectKey(), tab.copy(sshTargetId = "one").projectKey())
    }

    @Test fun backgroundAndLostLeasesStayLockedEvenIfTheDesktopStillRemembersThePhone() {
        val writer = TerminalInputState().claimed()
        val locked = writer.locked()
        assertFalse(locked.remoteSnapshot(true, "controlled", writer.epoch, 123).canWrite)
        assertFalse(locked.remoteSnapshot(true, "controlled", locked.epoch, 124).canWrite)
        val lost = writer.remoteSnapshot(false, "desktop", writer.epoch, 125)
        assertFalse(lost.remoteSnapshot(true, "controlled", lost.epoch, 126).canWrite)
        assertTrue(lost.claimed().canWrite)
    }
    @Test fun disconnectedViewerKeepsOnlyTheLastSuccessfulSync() {
        val view = TerminalInputState(observing = true).snapshot(false, "other_device", syncedAt = 5000L)
        val lost = view.copy(control = RemoteControlState.Unavailable)
        assertTrue(lost.statusLabel.contains("上次同步"))
        assertEquals(lost, lost.snapshot(true, "controlled", -1, 9000L))
        val restored = lost.snapshot(false, "read_only", syncedAt = 10000L)
        assertEquals(10000L, restored.lastSync)
        assertFalse(restored.statusLabel.contains("上次同步"))
        assertFalse(restored.canWrite)
        assertEquals("", RemoteTask("1", "a", "/p", true).status())
        val running = RemoteTask("1", "a", "/p", true, remoteControl = false, phase = "working")
        assertEquals("处理中 · 电脑控制", running.status())
    }
    @Test fun runningTaskUsesOnlyTheAdvertisedActionAndExistingTabWins() {
        assertEquals(RemoteTaskAction.LegacyAttach, RemoteTaskAction.forTask(false, listOf("sessions")))
        assertEquals(RemoteTaskAction.Observe, RemoteTaskAction.forTask(false, listOf("observe")))
        assertEquals(RemoteTaskAction.ShowTab, RemoteTaskAction.forTask(true, listOf("observe")))
        assertEquals(RemoteTaskAction.ShowTab, RemoteTaskAction.forTask(true, emptyList()))
    }

    @Test fun observerStaysReadOnlyUntilExplicitClaimEvenAfterReconnecting() {
        val viewer = TerminalInputState(RemoteControlState.ReadOnly, observing = true)
        val reconnected = viewer.copy(control = RemoteControlState.Checking).snapshot(true, "controlled")
        assertFalse(reconnected.canWrite)
        assertEquals(RemoteControlState.ReadOnly, reconnected.control)
        val other = reconnected.snapshot(false, "other_device")
        assertEquals(RemoteControlState.OtherDevice, other.control)
        val writer = other.claimed()
        assertTrue(writer.canWrite)
        assertFalse(writer.observing)
        assertEquals(writer, writer.snapshot(false, "other_device", other.epoch))
        assertEquals(RemoteControlState.Desktop, writer.snapshot(false, "desktop").control)
    }

    @Test fun oldComputerCannotBeMistakenForDesktopTakeover() {
        val state = TerminalInputState().snapshot(false, "")
        assertEquals(RemoteControlState.ReadOnly, state.control)
        assertFalse(state.canWrite)
        assertEquals(RemoteControlState.Desktop, state.snapshot(false, "desktop").control)
        assertEquals(RemoteControlState.Expired, state.snapshot(false, "expired").control)
        assertEquals(RemoteControlState.OtherDevice, state.snapshot(false, "other_device").control)
    }

    @Test fun lateReadOnlyResponseCannotUndoExplicitReclaim() {
        val before = TerminalInputState().snapshot(false, "expired")
        val reclaimed = before.claimed()
        assertEquals(reclaimed, reclaimed.snapshot(false, "desktop", before.epoch))
        assertEquals(reclaimed, reclaimed.failed("当前为只读查看；请重新点接续并控制", before.epoch))
        assertTrue(reclaimed.canWrite)
    }

    @Test fun onlyActualInputFailureIsAnErrorAndItStaysWithItsSession() {
        val first = TerminalInputState().failed("无法连接服务")
        val other = TerminalInputState()
        assertTrue(first.error.contains("未送达"))
        assertTrue(other.error.isEmpty())
        val readOnly = first.failed("当前为只读查看；请重新点接续并控制")
        assertFalse(readOnly.canWrite)
        assertTrue(readOnly.error.isEmpty())
        assertTrue(first.snapshot(false, "expired").snapshot(true, "controlled").error.isEmpty())
    }

    @Test fun imeEnterUsesCarriageReturnAndMultilinePasteIsPreserved() {
        assertEquals("\r", terminalImeCommit("\n"))
        assertEquals("\r", terminalImeCommit("\r\n"))
        assertEquals("\r", terminalImeCommit("\r"))
        assertEquals("first\nsecond\n", terminalImeCommit("first\nsecond\n"))
    }
}
