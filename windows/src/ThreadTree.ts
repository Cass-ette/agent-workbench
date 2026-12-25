export interface ThreadNodeInput<T> {
  id: string;
  data: T;
  ref?: string;
  threadId?: string;
  forkSourceRef?: string;
  forkSourceId?: string;
  forkSourceTitle?: string;
  forkSourceProfile?: string;
  updatedAt?: number;
}

export interface OrderedThreadNode<T> {
  id: string;
  data: T;
  depth: number;
  isFork: boolean;
  nestedUnderParent: boolean;
  forkSourceRef?: string;
  forkSourceId?: string;
  forkSourceTitle?: string;
  forkSourceProfile?: string;
  updatedAt: number;
}

export function orderProjectThreads<T>(nodes: ThreadNodeInput<T>[]): OrderedThreadNode<T>[] {
  const byRef = new Map<string, string>();
  const byThread = new Map<string, string>();
  for (const node of nodes) {
    if (node.ref && !byRef.has(node.ref)) byRef.set(node.ref, node.id);
    if (node.threadId && !byThread.has(node.threadId)) byThread.set(node.threadId, node.id);
  }

  const parentOf = new Map<string, string>();
  const children = new Map<string, ThreadNodeInput<T>[]>();
  for (const node of nodes) {
    const parentId = (node.forkSourceRef && byRef.get(node.forkSourceRef))
      || (node.forkSourceId && byThread.get(node.forkSourceId));
    if (parentId && parentId !== node.id) {
      parentOf.set(node.id, parentId);
      const list = children.get(parentId) ?? [];
      list.push(node);
      children.set(parentId, list);
    }
  }

  const ordered: OrderedThreadNode<T>[] = [];
  const visited = new Set<string>();
  const emit = (node: ThreadNodeInput<T>, depth: number, nested: boolean) => {
    if (visited.has(node.id)) return;
    visited.add(node.id);
    const isFork = !!(node.forkSourceRef || node.forkSourceId || node.forkSourceTitle);
    ordered.push({
      id: node.id,
      data: node.data,
      depth: Math.min(depth, 2),
      isFork,
      nestedUnderParent: nested,
      forkSourceRef: node.forkSourceRef,
      forkSourceId: node.forkSourceId,
      forkSourceTitle: node.forkSourceTitle,
      forkSourceProfile: node.forkSourceProfile,
      updatedAt: node.updatedAt ?? 0,
    });
    for (const child of children.get(node.id) ?? []) {
      emit(child, depth + 1, true);
    }
  };

  for (const node of nodes) {
    if (!parentOf.has(node.id)) emit(node, 0, false);
  }
  for (const node of nodes) {
    if (!visited.has(node.id)) emit(node, 0, false);
  }
  return ordered;
}

export function formatRelativeTime(timestampSec: number, nowMs = Date.now()): string {
  if (!timestampSec || timestampSec <= 0) return "";
  const delta = Math.max(0, Math.floor(nowMs / 1000) - timestampSec);
  if (delta < 60) return "刚刚";
  if (delta < 3600) return `${Math.floor(delta / 60)}m`;
  if (delta < 86400) return `${Math.floor(delta / 3600)}h`;
  if (delta < 172800) return "昨天";
  if (delta < 604800) return `${Math.floor(delta / 86400)}d`;
  const d = new Date(timestampSec * 1000);
  return `${d.getMonth() + 1}/${d.getDate()}`;
}

export function formatForkRoute(sourceProfile?: string, currentProfile?: string): string {
  const src = sourceProfile?.trim();
  const dst = currentProfile?.trim();
  if (!src || !dst || src === dst) return "";
  return `${src} → ${dst}`;
}

export function threadAssignmentKey(ref?: string, threadId?: string, tabId?: string): string | undefined {
  if (ref) return `ref:${ref}`;
  if (threadId) return `thread:${threadId}`;
  if (tabId) return `tab:${tabId}`;
  return undefined;
}

export function resolveAssignedWorkspace(
  assignments: Record<string, string>,
  ref?: string,
  threadId?: string,
  tabId?: string,
): string | undefined {
  if (ref && assignments[`ref:${ref}`]) return assignments[`ref:${ref}`];
  if (threadId && assignments[`thread:${threadId}`]) return assignments[`thread:${threadId}`];
  if (tabId && assignments[`tab:${tabId}`]) return assignments[`tab:${tabId}`];
  return undefined;
}

export function reorderProjectPaths(
  visible: string[],
  savedOrder: string[],
  source: string,
  target: string,
  normalize: (path: string) => string,
): string[] {
  const srcKey = normalize(source);
  const dstKey = normalize(target);
  if (!srcKey || !dstKey || srcKey === dstKey) return savedOrder;
  const list: string[] = [];
  const seen = new Set<string>();
  for (const path of [...visible, ...savedOrder]) {
    const key = normalize(path);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    list.push(path);
  }
  const from = list.findIndex(p => normalize(p) === srcKey);
  const to = list.findIndex(p => normalize(p) === dstKey);
  if (from < 0 || to < 0) return list;
  const [moved] = list.splice(from, 1);
  list.splice(to, 0, moved);
  return list;
}
