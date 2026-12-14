import { afterEach, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { ToolBridge } from "../src/ToolBridge";

const { invoke, open } = vi.hoisted(() => ({ invoke: vi.fn(), open: vi.fn() }));
vi.mock("@tauri-apps/api/core", () => ({ invoke }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open }));
afterEach(() => { cleanup(); invoke.mockReset(); open.mockReset(); });

it("工具保存须明确确认，修改配置后重新确认；不会操作系统客户端设置", async () => {
  const value = { config: '{"mcpServers":{}}', screen: false, items: [] };
  invoke.mockResolvedValue(value);
  render(<ToolBridge close={() => {}} />);
  const editor = await screen.findByLabelText("MCP 服务 JSON");
  const save = screen.getByRole<HTMLButtonElement>("button", { name: "保存工具设置" });
  expect(save.disabled).toBe(true);
  fireEvent.click(screen.getByLabelText("我已核对服务程序、地址和组件，允许后续工作台会话加载它们。"));
  expect(save.disabled).toBe(false);
  fireEvent.change(editor, { target: { value: '{"mcpServers":{"demo":{"command":"test"}}}' } });
  expect(save.disabled).toBe(true);
  fireEvent.click(screen.getByLabelText("我已核对服务程序、地址和组件，允许后续工作台会话加载它们。"));
  fireEvent.click(save);
  await screen.findByText("已保存。下次新建、恢复或创建分支时生效。");
  expect(invoke).toHaveBeenCalledWith("tools_save", { client: "codex", config: '{"mcpServers":{"demo":{"command":"test"}}}', screen: false, disabled: [] });
  expect(invoke.mock.calls.every(([name]) => ["tools_get", "tools_save"].includes(name))).toBe(true);
});

it("Antigravity 导入默认停用，切换客户端保留各自草稿并重新确认", async () => {
  const initial = { config: '{"mcpServers":{}}', screen: false, items: [] };
  const skill = { name: "Notes", kind: "skill", id: "s", enabled: true };
  const plugin = { name: "Charts", kind: "plugin", id: "p", enabled: false };
  const config = '{"mcpServers":{"demo":{"serverUrl":"https://mcp.test/"}}}';
  invoke.mockResolvedValueOnce({ ...initial, items: [skill] })
    .mockResolvedValueOnce({ ...initial, items: [skill, plugin] })
    .mockResolvedValueOnce(initial)
    .mockResolvedValueOnce({ config, screen: true, items: [{ ...skill, enabled: false }, { ...plugin, enabled: true }] });
  render(<ToolBridge initialClient="agy" close={() => {}} />);
  expect(invoke).toHaveBeenCalledWith("tools_get", { client: "agy" });
  fireEvent.change(await screen.findByLabelText("MCP 服务 JSON"), { target: { value: config } });
  fireEvent.click(screen.getByLabelText("启用本机屏幕读取"));
  fireEvent.click(screen.getByLabelText("Notes · 技能"));
  fireEvent.click(screen.getByLabelText(/我已核对/));
  open.mockResolvedValueOnce("C:\\Charts");
  fireEvent.click(screen.getByRole("button", { name: "导入 Antigravity 插件目录" }));
  const imported = await screen.findByLabelText<HTMLInputElement>("Charts · Antigravity 插件");
  expect(imported.checked).toBe(false);
  expect(invoke).toHaveBeenCalledWith("tools_import", { client: "agy", path: "C:\\Charts", kind: "plugin" });
  const save = screen.getByRole<HTMLButtonElement>("button", { name: "保存工具设置" });
  expect(save.disabled).toBe(true);
  fireEvent.click(imported);
  fireEvent.click(screen.getByLabelText(/我已核对/));
  fireEvent.click(screen.getByRole("button", { name: "Codex" }));
  expect((await screen.findByLabelText<HTMLTextAreaElement>("MCP 服务 JSON")).value).toBe(initial.config);
  expect(screen.getByLabelText<HTMLInputElement>("启用本机屏幕读取").checked).toBe(false);
  expect(screen.queryByRole("button", { name: /插件目录/ })).toBeNull();
  expect(save.disabled).toBe(true);
  fireEvent.click(screen.getByRole("button", { name: "Antigravity" }));
  expect(screen.getByLabelText<HTMLTextAreaElement>("MCP 服务 JSON").value).toBe(config);
  expect(screen.getByLabelText<HTMLInputElement>("Charts · Antigravity 插件").checked).toBe(true);
  expect(save.disabled).toBe(true);
  fireEvent.click(screen.getByLabelText(/我已核对/));
  fireEvent.click(save);
  await screen.findByText(/已保存/);
  expect(invoke).toHaveBeenCalledWith("tools_save", { client: "agy", config, screen: true, disabled: ["s"] });
});

it("迟到的结果或读取失败不会让其他客户端的工具设置显示在当前页", async () => {
  const initial = { config: "{}", screen: false, items: [] };
  let finish!: (value: typeof initial) => void;
  invoke.mockReturnValueOnce(new Promise(resolve => { finish = resolve; }))
    .mockRejectedValueOnce("读取失败")
    .mockResolvedValueOnce(initial);
  render(<ToolBridge initialClient="agy" close={() => {}} />);
  fireEvent.click(screen.getByRole("button", { name: "Claude Code" }));
  await screen.findByText("读取失败");
  await act(async () => { finish({ ...initial, config: "other client" }); });
  expect(screen.queryByLabelText("MCP 服务 JSON")).toBeNull();
  expect(screen.getByRole<HTMLButtonElement>("button", { name: "保存工具设置" }).disabled).toBe(true);
  fireEvent.click(screen.getByRole("button", { name: "重新加载" }));
  expect((await screen.findByLabelText<HTMLTextAreaElement>("MCP 服务 JSON")).value).toBe(initial.config);
  expect(invoke).toHaveBeenLastCalledWith("tools_get", { client: "claude" });
  expect(screen.getByRole("button", { name: "导入 Claude 插件目录" })).toBeTruthy();
});
