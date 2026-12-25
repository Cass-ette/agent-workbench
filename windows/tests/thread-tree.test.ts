import { describe, expect, it } from "vitest";
import {
  formatForkRoute,
  formatRelativeTime,
  orderProjectThreads,
  reorderProjectPaths,
  resolveAssignedWorkspace,
  threadAssignmentKey,
} from "../src/ThreadTree";

describe("ThreadTree", () => {
  it("nests forked threads under their parent in the same project and caps depth at 2", () => {
    const ordered = orderProjectThreads([
      { id: "root-a", data: "A", ref: "ref-a", threadId: "id-a", updatedAt: 100 },
      { id: "other", data: "O", ref: "ref-o", threadId: "id-o", updatedAt: 95 },
      { id: "child-1", data: "A1", ref: "ref-a1", threadId: "id-a1", forkSourceRef: "ref-a", forkSourceTitle: "A", forkSourceProfile: "GLM", updatedAt: 90 },
      { id: "grandchild", data: "A1a", ref: "ref-a1a", forkSourceRef: "ref-a1", forkSourceTitle: "A1", updatedAt: 85 },
      { id: "greatgrand", data: "A1a1", ref: "ref-a1a1", forkSourceRef: "ref-a1a", forkSourceTitle: "A1a", updatedAt: 80 },
      { id: "orphan", data: "Orphan", ref: "ref-x", forkSourceRef: "missing-ref", forkSourceTitle: "Deleted Parent", updatedAt: 70 },
    ]);

    expect(ordered.map(n => [n.data, n.depth, n.nestedUnderParent, n.isFork])).toEqual([
      ["A", 0, false, false],
      ["A1", 1, true, true],
      ["A1a", 2, true, true],
      ["A1a1", 2, true, true],
      ["O", 0, false, false],
      ["Orphan", 0, false, true],
    ]);
  });

  it("formats relative times and cross-API fork routes without redundancy", () => {
    const now = 1_800_000_000_000;
    expect(formatRelativeTime(1_800_000_000 - 20, now)).toBe("刚刚");
    expect(formatRelativeTime(1_800_000_000 - 300, now)).toBe("5m");
    expect(formatRelativeTime(1_800_000_000 - 7200, now)).toBe("2h");
    expect(formatRelativeTime(1_800_000_000 - 100_000, now)).toBe("昨天");
    expect(formatRelativeTime(1_800_000_000 - 300_000, now)).toBe("3d");

    expect(formatForkRoute("GLM", "Claude")).toBe("GLM → Claude");
    expect(formatForkRoute("GLM", "GLM")).toBe("");
    expect(formatForkRoute("", "Claude")).toBe("");
  });

  it("reorders projects cleanly and resolves thread-to-project assignments with priority", () => {
    const norm = (p: string) => p.toLowerCase();
    expect(reorderProjectPaths(["C:\\a", "C:\\b", "C:\\c"], [], "C:\\c", "C:\\a", norm)).toEqual(["C:\\c", "C:\\a", "C:\\b"]);
    expect(threadAssignmentKey("ref-1", "t-1")).toBe("ref:ref-1");
    expect(threadAssignmentKey(undefined, "t-1")).toBe("thread:t-1");
    expect(resolveAssignedWorkspace({ "ref:ref-1": "C:\\target" }, "ref-1", "t-1")).toBe("C:\\target");
    expect(resolveAssignedWorkspace({ "thread:t-1": "C:\\target" }, undefined, "t-1")).toBe("C:\\target");
  });
});
