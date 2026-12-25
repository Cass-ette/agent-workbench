import { clients, type ClientKind } from "./ClientPicker";
import type { LocalConversation, Session } from "./App";

export const tabsKey = "workspace.tabs.v1";
export type TabScope = "workbench" | "global" | "official";
const scopes: readonly TabScope[] = ["workbench", "global", "official"];

export interface SavedTab {
  slot: number;
  workspace: string;
  client: ClientKind;
  scope?: TabScope;
  profileId?: string;
  ref?: string;
  thread?: string;
  customTitle?: string;
  selected?: boolean;
}

export function normalizeWorkspacePath(path: string) {
  const trimmed = path.trim();
  if (!trimmed) return "";
  const unc = trimmed.startsWith("\\\\") || trimmed.startsWith("//");
  const unified = trimmed.replace(/[\\/]+/g, "/");
  const withoutTrailing = unified.length > 1 ? unified.replace(/\/+$/, "") : unified;
  const normalized = unc ? `//${withoutTrailing.replace(/^\/+/, "")}` : withoutTrailing;
  if (/^[A-Za-z]:$/.test(normalized)) return `${normalized.toLowerCase()}/`;
  if (/^[A-Za-z]:\//.test(normalized) || normalized.startsWith("//")) return normalized.toLowerCase();
  return normalized;
}

export function sameWorkspacePath(a: string, b: string) {
  const left = normalizeWorkspacePath(a);
  return !!left && left === normalizeWorkspacePath(b);
}

export function historyScope(row: Pick<LocalConversation, "client" | "profile_id" | "scope">): TabScope {
  if (row.scope === "global" || (!row.scope && row.profile_id === "global")) return "global";
  if (row.scope === "official" || (row.client === "codex" && row.profile_id === "official-codex")) return "official";
  return "workbench";
}

// Keep old {workspace, client, ref} bookmarks readable. Never persist a launch
// request, inferred history title (often a prompt), terminal contents or draft.
export function readSavedTabs(): { tabs: SavedTab[]; corrupt: boolean } {
  let raw: string | null;
  try { raw = localStorage.getItem(tabsKey); }
  catch { return { tabs: [], corrupt: false }; }
  if (raw === null) return { tabs: [], corrupt: false };
  try {
    const rows = JSON.parse(raw);
    if (!Array.isArray(rows)) return { tabs: [], corrupt: true };
    const tabs = rows.slice(0, 40).flatMap((row, slot) => {
      if (!row || typeof row.workspace !== "string" || !row.workspace.trim() || !clients.includes(row.client)) return [];
      const { workspace, client, scope, profileId, ref, thread, customTitle } = row;
      if (scope !== undefined && !scopes.includes(scope)) return [];
      if ([profileId, ref, thread, customTitle].some(v => v !== undefined && (typeof v !== "string" || !v.trim()))) return [];
      return [{ slot, workspace, client, scope, profileId, ref, thread, customTitle, selected: row.selected === true }];
    });
    return { tabs, corrupt: false };
  } catch { return { tabs: [], corrupt: true }; }
}

export function previousTabs(): SavedTab[] {
  return readSavedTabs().tabs;
}

export function matchesTab(tab: SavedTab, row: LocalConversation) {
  const scope = historyScope(row);
  return !!(tab.ref || tab.thread) && !!row.id && !!row.history_ref && !row.archived &&
    sameWorkspacePath(tab.workspace, row.workspace) && tab.client === row.client &&
    (!tab.scope || tab.scope === scope) &&
    (!tab.profileId || tab.profileId === row.profile_id) &&
    (!tab.ref || tab.ref === row.history_ref) && (!tab.thread || tab.thread === row.id);
}

export function resolveTab(tab: SavedTab, rows: LocalConversation[]) {
  const matches = rows.filter(row => matchesTab(tab, row));
  return matches.length === 1 ? matches[0] : undefined;
}

export function bookmark(tab: Session): SavedTab {
  return { slot: tab.restoredSlot ?? -1, workspace: tab.workspace, client: tab.client,
    scope: tab.tabScope, profileId: tab.profileId, ref: tab.originalHistoryRef, thread: tab.thread_id, customTitle: tab.customTitle };
}

function insertSlotIndex<T>(items: T[], slot: number, slotOf: (item: T) => number) {
  let after = -1;
  for (let i = 0; i < items.length; i++) {
    const current = slotOf(items[i]);
    if (current >= 0 && current < slot) after = i;
  }
  if (after !== -1) return after + 1;
  const before = items.findIndex(item => {
    const current = slotOf(item);
    return current < 0 || current > slot;
  });
  return before === -1 ? items.length : before;
}

export function snapshotTabs(sessions: Session[], pending: SavedTab[], selected: string) {
  const live = sessions.filter(s => !s.sshHost && s.workspace && s.exitCode === null);
  const records = live.map(s => ({ ...bookmark(s), selected: selected === s.id }));
  const hasSelection = records.some(s => s.selected);
  // Keep unopened slots interleaved without splitting or reordering newly opened tabs.
  for (const tab of [...pending].sort((a, b) => a.slot - b.slot)) {
    const entry = { ...tab, selected: !hasSelection && !!tab.selected };
    records.splice(insertSlotIndex(records, tab.slot, r => r.slot), 0, entry);
  }
  return records.slice(0, 40).map(({ slot: _slot, ...record }) => record);
}

export function insertRestored(sessions: Session[], next: Session) {
  if (sessions.some(tab => tab.id === next.id)) return sessions;
  const slot = next.restoredSlot;
  if (slot === undefined) return [...sessions, next];
  const index = insertSlotIndex(sessions, slot, tab => tab.restoredSlot ?? -1);
  return [...sessions.slice(0, index), next, ...sessions.slice(index)];
}
