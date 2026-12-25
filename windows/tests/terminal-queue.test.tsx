import { afterEach, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { ConversationPane } from "../src/SessionActivity";

const { invoke } = vi.hoisted(() => ({ invoke: vi.fn() }));
vi.mock("@tauri-apps/api/core", () => ({ invoke }));
afterEach(() => { cleanup(); vi.useRealTimers(); invoke.mockReset(); });

const props = { active: true, running: true, remoteControl: false, model: "Codex", back: vi.fn() };
const field = () => screen.getByLabelText<HTMLTextAreaElement>("对话输入框");
const send = () => screen.getByLabelText<HTMLButtonElement>("发送消息");
const step = (ms = 1) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });

it("中断、远程控制和未知状态保留草稿并阻止排队，只有原消息 ID 才能确认", async () => {
  vi.useFakeTimers();
  const data = { id: "t", phase: "interrupted", messages: [], received_inputs: [] as string[] };
  let token = "";
  invoke.mockImplementation(async (cmd, args) => {
    if (cmd === "codex_transcript") return { ...data };
    token = args.inputId;
    return { input_id: token, thread_id: "t" };
  });
  const { rerender } = render(<ConversationPane {...props} sessionId="one" />);
  await step();
  fireEvent.change(field(), { target: { value: "继续" } });
  expect(send().disabled).toBe(true);
  expect(screen.getByText(/已中断/)).toBeTruthy();
  data.phase = "unknown";
  await step(600);
  expect(send().disabled).toBe(true);
  rerender(<ConversationPane {...props} remoteControl sessionId="one" />);
  data.phase = "completed";
  await step(600);
  expect(send().disabled).toBe(true);
  rerender(<ConversationPane {...props} sessionId="one" />);
  expect(field().value).toBe("继续");
  fireEvent.click(send());
  await step();
  expect(field().value).toBe("");
  fireEvent.change(field(), { target: { value: "第二条" } });
  data.received_inputs = ["other"];
  await step(16000);
  expect(screen.getByText(/仍未收到/)).toBeTruthy();
  expect(send().disabled).toBe(true);
  data.received_inputs = [token];
  await step(600);
  expect(send().disabled).toBe(false);
  expect(screen.queryByText(/仍未收到/)).toBeNull();
  expect(invoke.mock.calls.filter(([c]) => c === "codex_queue_message")).toHaveLength(1);
});

it("不确定的提交保留输入且不自动重发，切换线程隔离草稿", async () => {
  vi.useFakeTimers();
  let current = "original";
  invoke.mockImplementation(async cmd => cmd === "codex_transcript" ?
    { id: current, phase: "working", messages: [] } : { thread_id: "wrong", input_id: "wrong" });
  render(<ConversationPane {...props} sessionId="one" />);
  await step();
  fireEvent.change(field(), { target: { value: "项目 A" } });
  fireEvent.click(send());
  await step(5000);
  expect(screen.getByRole("alert").textContent).toContain("未确认");
  expect(field().value).toBe("项目 A");
  expect(invoke.mock.calls.filter(([c]) => c === "codex_queue_message")).toHaveLength(1);
  current = "new";
  await step(600);
  expect(field().value).toBe("");
  expect(screen.queryByRole("alert")).toBeNull();
});

it('重新加载原线程时恢复阅读位置，新线程不继承旧位置', async () => {
  vi.useFakeTimers();
  let id = 'first';
  invoke.mockImplementation(async () => ({ id, phase: 'completed', messages: [{ id: 'm', role: 'user', text: '历史' }] }));
  const view = (active: boolean) => <ConversationPane {...props} active={active} sessionId="one" />;
  const { container, rerender } = render(view(true));
  await step();
  const log = () => container.querySelector<HTMLDivElement>('.chat-scroll')!;
  Object.defineProperties(log(), { clientHeight: { value: 300 }, scrollHeight: { value: 1600 } });
  log().scrollTop = 320;
  fireEvent.scroll(log());
  rerender(view(false));
  rerender(view(true));
  await step();
  expect(log().scrollTop).toBe(320);
  id = 'second';
  await step(600);
  expect(screen.queryByTitle('回到最新消息')).toBeNull();
});
