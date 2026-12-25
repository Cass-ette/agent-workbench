import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { RouteComposer } from "../src/RouteComposer";
import { makeDraftRoute, simulateRoute, type RouteConfig } from "../src/RouteModel";

describe("RouteComposer & RouteModel", () => {
  afterEach(() => cleanup());

  it("simulates model whitelist, alias rewrite, 402 failover with cooldown, and never retries 400", () => {
    const route: RouteConfig = {
      id: "route-1",
      name: "Claude 主备",
      protocol: "anthropic",
      sticky: true,
      recover_mode: "cooldown",
      default_model: "claude-opus-4-6",
      rules: [
        {
          id: "r-haiku",
          label: "轻量",
          match_pattern: "claude-haiku-*",
          nodes: [
            {
              id: "n-fast",
              profile_id: "p-fast",
              allowed_models: ["claude-haiku-4-5"],
              model_map: {},
              timeout_sec: 15,
              enabled: true,
              guardrail: "none",
              fallback: { on_status: [402, 429, 503], on_timeout: true, on_network: true, cooldown_402_sec: 1800, cooldown_429_sec: 60, cooldown_5xx_sec: 30 },
            },
          ],
        },
        {
          id: "r-main",
          label: "主力",
          match_pattern: "*",
          nodes: [
            {
              id: "n-1",
              profile_id: "p-1",
              allowed_models: ["claude-opus-4-6"],
              model_map: {},
              timeout_sec: 20,
              enabled: true,
              guardrail: "none",
              fallback: { on_status: [401, 402, 403, 429, 503], on_timeout: true, on_network: true, cooldown_402_sec: 1800, cooldown_429_sec: 60, cooldown_5xx_sec: 30 },
            },
            {
              id: "n-2",
              profile_id: "p-2",
              allowed_models: [],
              model_map: { "claude-opus-4-6": "anthropic/claude-opus-4.6" },
              timeout_sec: 20,
              enabled: true,
              guardrail: "none",
              fallback: { on_status: [402, 429, 503], on_timeout: true, on_network: true, cooldown_402_sec: 1800, cooldown_429_sec: 60, cooldown_5xx_sec: 30 },
            },
          ],
        },
      ],
    };
    const names = { "p-fast": "极速", "p-1": "主力中转", "p-2": "备用 API" };

    const sim402 = simulateRoute(route, "claude-opus-4-6", { "n-1": 402 }, names);
    expect(sim402.matchedRuleId).toBe("r-main");
    expect(sim402.finalNodeId).toBe("n-2");
    expect(sim402.finalModel).toBe("anthropic/claude-opus-4.6");
    expect(sim402.steps[0].status).toBe("tripped");
    expect(sim402.steps[0].cooldownSec).toBe(1800);

    const sim400 = simulateRoute(route, "claude-opus-4-6", { "n-1": 400 }, names);
    expect(sim400.finalNodeId).toBeNull();
    expect(sim400.steps[0].status).toBe("error_stop");

    const simSkip = simulateRoute(route, "claude-sonnet-4-6", {}, names);
    expect(simSkip.steps[0].status).toBe("skipped_model");
    expect(simSkip.finalNodeId).toBe("n-2");

    const simHaiku = simulateRoute(route, "claude-haiku-4-5", {}, names);
    expect(simHaiku.matchedRuleId).toBe("r-haiku");
    expect(simHaiku.finalNodeId).toBe("n-fast");
  });

  it("renders interlocking Scratch-style blocks, supports live 402 simulation and saving", async () => {
    const profiles = [
      { id: "p-1", name: "主力中转", gateway: "https://main.test" },
      { id: "p-2", name: "备用 API", gateway: "https://backup.test" },
    ];
    const onSave = vi.fn(async (route: RouteConfig) => ({ ...route, id: "route-saved" }));
    const onClose = vi.fn();

    render(
      <RouteComposer
        routes={[]}
        profiles={profiles}
        onClose={onClose}
        onSave={onSave}
        onDelete={vi.fn(async () => undefined)}
      />,
    );

    // Default draft pre-populates #1 主力中转 and #2 备用 API with a fallback connector between them
    expect(screen.getByText("#1")).toBeTruthy();
    expect(screen.getByText("#2")).toBeTruthy();
    expect(screen.getByText("402 欠费")).toBeTruthy();
    expect(screen.getByText(/直连命中 主力中转/)).toBeTruthy();

    // Click "402" fault simulator on first block -> connector lights up & fallback hits 备用 API
    const fault402Buttons = screen.getAllByRole("button", { name: "402" });
    fireEvent.click(fault402Buttons[0]);
    expect(screen.getByText(/↪ 已触发回退/)).toBeTruthy();
    expect(screen.getByText(/↪ 命中 备用 API/)).toBeTruthy();

    // Save route
    fireEvent.click(screen.getByRole("button", { name: "保存并启用路由" }));
    expect(onSave).toHaveBeenCalledTimes(1);
    const savedArg = onSave.mock.calls[0][0];
    expect(savedArg.rules[0].nodes.map(n => n.profile_id)).toEqual(["p-1", "p-2"]);
    expect(makeDraftRoute("anthropic", ["p-1"]).rules[0].nodes).toHaveLength(1);
  });
});
