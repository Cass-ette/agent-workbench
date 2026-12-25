// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { applyAtMention, classifyActivity, extractAtMention, summarizeActivities } from "../src/ChatActivity";

const invoke = vi.fn();

vi.mock("@tauri-apps/api/core", () => ({
  invoke: (...args: unknown[]) => invoke(...args),
  isTauri: () => true,
}));
vi.mock("@tauri-apps/api/webview", () => ({
  getCurrentWebview: () => ({ onDragDropEvent: () => Promise.resolve(() => undefined) }),
}));

import { ChatPane } from "../src/ChatPane";

beforeEach(() => {
  invoke.mockReset();
});

afterEach(() => {
  cleanup();
});

describe("ChatActivity helpers", () => {
  it("classifies command, edit, read, search and other activities", () => {
    const items = [
      classifyActivity("执行 npm test"),
      classifyActivity("修改 windows/src/App.tsx"),
      classifyActivity("读取 README.md"),
      classifyActivity("grep -rn Foo src/"),
      classifyActivity("等待外部工具返回"),
    ];
    expect(items.map(i => i.kind)).toEqual(["command", "edit", "read", "search", "other"]);
    expect(items.map(i => i.label)).toEqual(["命令", "编辑", "读取", "搜索", "操作"]);
    expect(summarizeActivities(items)).toBe("编辑 1 · 命令 1 · 读取 1 · 搜索 1");
  });

  it("extracts @file mentions only at word boundaries and applies cleanly", () => {
    expect(extractAtMention("email user@example.com", 22)).toBeNull();
    expect(extractAtMention("查看 @src/app", 11)).toEqual({ start: 3, end: 11, query: "src/app" });
    expect(extractAtMention("@", 1)).toEqual({ start: 0, end: 1, query: "" });
    expect(extractAtMention("(@README", 8)).toEqual({ start: 1, end: 8, query: "README" });

    const mention = extractAtMention("检查 @src/a 和测试", 9)!;
    expect(applyAtMention("检查 @src/a 和测试", mention, "src/App.tsx")).toEqual({
      next: "检查 @src/App.tsx 和测试",
      cursor: 15,
    });
    const atEnd = extractAtMention("检查 @src/a", 9)!;
    expect(applyAtMention("检查 @src/a", atEnd, "src/App.tsx")).toEqual({
      next: "检查 @src/App.tsx ",
      cursor: 16,
    });
  });
});

describe("ChatPane P1 enhancements", () => {
  it("renders structured activity summary and inserts @file without prematurely sending", async () => {
    const sent: unknown[] = [];
    invoke.mockImplementation(async (cmd: string, args: { request?: { action: string }; query?: string }) => {
      if (cmd === "chat_action" && args.request?.action === "state") {
        return {
          session_id: "s1",
          thread_id: "t1",
          revision: "r1",
          turn_id: "",
          last_input_id: "i1",
          phase: "idle",
          messages: [{ role: "assistant", text: "已检查代码。" }],
          activities: ["读取 src/App.tsx", "执行 cargo test", "修改 src/DiffDrawer.tsx"],
          diff: "",
          model: "gpt-5",
          error: "",
          closed: false,
          remote_control: false,
        };
      }
      if (cmd === "chat_action" && args.request?.action === "send") {
        sent.push(args.request);
        return {
          session_id: "s1", thread_id: "t1", revision: "r2", turn_id: "", last_input_id: (args.request as { input_id: string }).input_id,
          phase: "idle", messages: [], activities: [], diff: "", model: "gpt-5", error: "", closed: false, remote_control: false,
        };
      }
      if (cmd === "git_list_files") {
        return ["src/App.tsx", "src/DiffDrawer.tsx"].filter(f => f.toLowerCase().includes((args.query ?? "").toLowerCase()));
      }
      return undefined;
    });

    render(<ChatPane sessionId="s1" active running project="demo" workspace="C:\\demo" model="gpt-5" />);
    await screen.findByText(/本轮操作 · 3（编辑 1 · 命令 1 · 读取 1）/);

    const box = screen.getByLabelText<HTMLTextAreaElement>("对话输入框");
    fireEvent.change(box, { target: { value: "请看 @Diff", selectionStart: 8 } });
    box.setSelectionRange(8, 8);
    fireEvent.keyUp(box);

    const option = await screen.findByRole("option", { name: "src/DiffDrawer.tsx" });
    expect(option).toBeTruthy();

    // Pressing Enter while the @file popover is open inserts the path instead of sending the chat message
    fireEvent.keyDown(box, { key: "Enter" });
    await waitFor(() => expect(box.value).toBe("请看 @src/DiffDrawer.tsx "));
    expect(sent).toHaveLength(0);
  });
});
