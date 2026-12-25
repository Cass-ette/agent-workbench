import { beforeEach, describe, expect, it } from "vitest";
import type { LocalConversation, Session } from "../src/App";
import {
  bookmark,
  historyScope,
  insertRestored,
  matchesTab,
  normalizeWorkspacePath,
  previousTabs,
  readSavedTabs,
  resolveTab,
  sameWorkspacePath,
  snapshotTabs,
  tabsKey,
  type SavedTab,
} from "../src/WorkspaceTabs";

function makeRow(overrides: Partial<LocalConversation> = {}): LocalConversation {
  return {
    id: "thread-1",
    history_ref: "ref-1",
    client: "codex",
    title: "Review tests",
    workspace: "C:\\demo",
    model: "m",
    profile_id: "p-one",
    profile_name: "Lab API",
    updated_at: 1,
    scope: "workbench",
    ...overrides,
  };
}

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: "tab-1",
    title: "Terminal",
    workspace: "C:\\demo",
    client: "codex",
    model: "m",
    profileName: "Lab API",
    tabScope: "workbench",
    profileId: "p-one",
    mode: "new",
    exitCode: null,
    ...overrides,
  };
}

describe("WorkspaceTabs", () => {
  beforeEach(() => {
    window.localStorage.clear();
  });

  it("normalizes equivalent Windows paths without merging distinct directories", () => {
    expect(sameWorkspacePath("C:\\demo", "c:/demo/")).toBe(true);
    expect(sameWorkspacePath("C:\\", "c:/")).toBe(true);
    expect(sameWorkspacePath("\\\\files\\team\\web\\", "//FILES/team/web")).toBe(true);
    expect(sameWorkspacePath("C:\\client-a\\web", "C:\\client-b\\web")).toBe(false);
    expect(normalizeWorkspacePath("/tmp/a")).not.toBe(normalizeWorkspacePath("/tmp/A"));
  });

  it("keeps legacy bookmarks readable and flags corrupt JSON without losing data", () => {
    localStorage.setItem(tabsKey, "{corrupt");
    expect(readSavedTabs()).toEqual({ tabs: [], corrupt: true });
    expect(previousTabs()).toEqual([]);

    localStorage.setItem(
      tabsKey,
      JSON.stringify([
        { workspace: "C:/legacy", client: "codex", ref: "old-ref" },
        { workspace: "C:/bad-scope", client: "codex", scope: "other", ref: "x" },
        { workspace: "C:/valid", client: "claude", scope: "global", profileId: "global", thread: "t-1", customTitle: "Sys", selected: true },
      ]),
    );
    const parsed = readSavedTabs();
    expect(parsed.corrupt).toBe(false);
    expect(parsed.tabs).toEqual([
      { slot: 0, workspace: "C:/legacy", client: "codex", scope: undefined, profileId: undefined, ref: "old-ref", thread: undefined, customTitle: undefined, selected: false },
      { slot: 2, workspace: "C:/valid", client: "claude", scope: "global", profileId: "global", ref: undefined, thread: "t-1", customTitle: "Sys", selected: true },
    ]);
  });

  it("never falls back to latest, archived, ambiguous, or cross-scope history", () => {
    const tab: SavedTab = {
      slot: 0,
      workspace: "C:/demo/",
      client: "codex",
      scope: "workbench",
      profileId: "p-one",
      thread: "thread-1",
    };
    const original = makeRow();
    const wrong = [
      makeRow({ id: "thread-2", history_ref: "ref-2" }),
      makeRow({ profile_id: "p-two", history_ref: "ref-p2" }),
      makeRow({ scope: "global", profile_id: "global", history_ref: "ref-sys" }),
      makeRow({ scope: "official", profile_id: "official-codex", history_ref: "ref-off" }),
      makeRow({ client: "claude", history_ref: "ref-claude" }),
      makeRow({ workspace: "C:\\other", history_ref: "ref-other" }),
      makeRow({ archived: true, history_ref: "ref-arch" }),
    ];
    expect(resolveTab(tab, wrong)).toBeUndefined();
    expect(resolveTab(tab, [...wrong, original])).toEqual(original);
    // Duplicate match must refuse to guess.
    expect(resolveTab(tab, [original, makeRow({ history_ref: "ref-copy" })])).toBeUndefined();
    // Unbound tab without ref or thread never guesses.
    expect(resolveTab({ ...tab, thread: undefined, ref: undefined }, [original])).toBeUndefined();

    // System CLI tab never matches a workbench row even if profile_id is "global".
    const sysTab: SavedTab = { slot: 1, workspace: "C:\\demo", client: "claude", scope: "global", profileId: "global", thread: "sys-1" };
    const fakeWorkbench = makeRow({ id: "sys-1", history_ref: "wb", client: "claude", scope: "workbench", profile_id: "global" });
    const realGlobal = makeRow({ id: "sys-1", history_ref: "sys", client: "claude", scope: "global", profile_id: "global" });
    expect(matchesTab(sysTab, fakeWorkbench)).toBe(false);
    expect(matchesTab(sysTab, realGlobal)).toBe(true);
    expect(historyScope(fakeWorkbench)).toBe("workbench");
    expect(historyScope(realGlobal)).toBe("global");
  });

  it("preserves slot order across out-of-order restores, closed slots, new tabs, and reorders", () => {
    const a: SavedTab = { slot: 0, workspace: "C:\\demo", client: "claude", scope: "workbench", profileId: "p-one", thread: "t-a", customTitle: "A" };
    const b: SavedTab = { slot: 1, workspace: "C:\\demo", client: "codex", scope: "workbench", profileId: "p-one", thread: "t-b", customTitle: "B", selected: true };
    const c: SavedTab = { slot: 2, workspace: "C:\\demo", client: "claude", scope: "global", profileId: "global", thread: "t-c", customTitle: "C" };

    // Restore slot 2 first -> snapshot keeps [A, B, C] order and C selected.
    const liveC = makeSession({ id: "live-c", client: "claude", tabScope: "global", profileId: "global", thread_id: "t-c", customTitle: "C", restoredSlot: 2 });
    const afterC = snapshotTabs([liveC], [a, b], "live-c");
    expect(afterC.map(t => t.customTitle)).toEqual(["A", "B", "C"]);
    expect(afterC.map(t => t.selected)).toEqual([false, false, true]);

    // Open two brand-new tabs while slot 0 was closed (pending = [B(1), C(2)]):
    // new tabs stay together after pending slots rather than getting split.
    const n1 = makeSession({ id: "n1", customTitle: "N1" });
    const n2 = makeSession({ id: "n2", customTitle: "N2" });
    const withNew = snapshotTabs([n1, n2], [b, c], "n2");
    expect(withNew.map(t => t.customTitle)).toEqual(["B", "C", "N1", "N2"]);

    // Restore A(0), drag N1 before A(0) -> [N1, A(0)], while B(1) is pending:
    // both snapshotTabs and insertRestored place B(1) right after A(0).
    const liveA = makeSession({ id: "live-a", customTitle: "A", restoredSlot: 0 });
    expect(snapshotTabs([n1, liveA], [b], "live-a").map(t => t.customTitle)).toEqual(["N1", "A", "B"]);
    const liveB = makeSession({ id: "live-b", customTitle: "B", restoredSlot: 1 });
    expect(insertRestored([n1, liveA], liveB).map(t => t.customTitle)).toEqual(["N1", "A", "B"]);

    // Restore out of order: C(2) -> A(0) -> B(1) yields [A, B, C].
    let list = insertRestored([], liveC);
    list = insertRestored(list, liveA);
    list = insertRestored(list, liveB);
    expect(list.map(t => t.customTitle)).toEqual(["A", "B", "C"]);

    // SSH and exited tabs are excluded from snapshots; bookmark never leaks secrets/prompts.
    const ssh = makeSession({ id: "ssh-1", sshHost: "lab", workspace: "~/demo" });
    const ended = makeSession({ id: "ended-1", exitCode: 0, customTitle: "Ended" });
    expect(snapshotTabs([ssh, ended, liveA], [], "live-a").map(t => t.customTitle)).toEqual(["A"]);
    expect(Object.keys(bookmark(liveA)).sort()).toEqual(["client", "customTitle", "profileId", "ref", "scope", "slot", "thread", "workspace"]);
  });
});
