export type RouteProtocol = "anthropic" | "openai_responses" | "openai_chat";

export interface RouteFallbackPolicy {
  on_status: number[];
  on_timeout: boolean;
  on_network: boolean;
  cooldown_402_sec: number;
  cooldown_429_sec: number;
  cooldown_5xx_sec: number;
}

export interface RouteNode {
  id: string;
  profile_id: string;
  allowed_models: string[];
  model_map: Record<string, string>;
  timeout_sec: number;
  enabled: boolean;
  guardrail: "none" | "confirm";
  fallback: RouteFallbackPolicy;
}

export interface RouteRule {
  id: string;
  label: string;
  match_pattern: string;
  nodes: RouteNode[];
}

export interface RouteConfig {
  id: string;
  name: string;
  protocol: RouteProtocol;
  sticky: boolean;
  recover_mode: "cooldown" | "manual";
  default_model: string;
  rules: RouteRule[];
}

export interface RouteFailoverHop {
  node_id: string;
  profile_name: string;
  status?: number;
  reason: string;
  cooldown_sec: number;
}

export interface RouteOutcomeEvent {
  timestamp: number;
  route_id: string;
  node_id: string;
  profile_id: string;
  profile_name: string;
  requested_model: string;
  upstream_model: string;
  status: number;
  ttfb_ms: number;
  failovers: RouteFailoverHop[];
}

export interface RouteRuntimeStatus {
  active: Record<string, RouteOutcomeEvent>;
  pins: Record<string, string>;
  cooldowns: Record<string, Record<string, { remaining_sec: number; reason: string }>>;
  events: RouteOutcomeEvent[];
}

export type SimulatedFault = 402 | 429 | 503 | 400 | "timeout" | "network";

export interface SimulationStep {
  nodeId: string;
  profileName: string;
  status: "hit" | "tripped" | "error_stop" | "skipped_model" | "disabled" | "standby";
  reason: string;
  cooldownSec: number;
  mappedModel: string;
}

export interface SimulationResult {
  matchedRuleId: string | null;
  steps: SimulationStep[];
  finalNodeId: string | null;
  finalModel: string;
  summary: string;
}

export const PROTOCOL_LABELS: Record<RouteProtocol, { full: string; short: string }> = {
  anthropic: { full: "Claude Messages", short: "Claude" },
  openai_responses: { full: "Codex Responses", short: "Codex" },
  openai_chat: { full: "Chat Completions", short: "Chat" },
};

export function defaultFallback(): RouteFallbackPolicy {
  return {
    on_status: [401, 402, 403, 429, 500, 502, 503, 504, 529],
    on_timeout: true,
    on_network: true,
    cooldown_402_sec: 1800,
    cooldown_429_sec: 60,
    cooldown_5xx_sec: 30,
  };
}

export function makeNode(profileId: string): RouteNode {
  return {
    id: `node-${Math.random().toString(36).slice(2, 10)}`,
    profile_id: profileId,
    allowed_models: [],
    model_map: {},
    timeout_sec: 20,
    enabled: true,
    guardrail: "none",
    fallback: defaultFallback(),
  };
}

export function makeDraftRoute(protocol: RouteProtocol, profileIds: string[]): RouteConfig {
  return {
    id: "",
    name: protocol === "anthropic" ? "Claude 主备自动回退" : protocol === "openai_responses" ? "Codex 主备自动回退" : "Chat 主备自动回退",
    protocol,
    sticky: true,
    recover_mode: "cooldown",
    default_model: "",
    rules: [
      {
        id: `rule-${Math.random().toString(36).slice(2, 10)}`,
        label: "默认主链路",
        match_pattern: "*",
        nodes: profileIds.slice(0, 2).map(makeNode),
      },
    ],
  };
}

export function formatDuration(seconds: number): string {
  if (seconds >= 3600) return `${Math.floor(seconds / 3600)}h`;
  if (seconds >= 60) return `${Math.floor(seconds / 60)}m`;
  return `${seconds}s`;
}

function globMatch(text: string, pattern: string): boolean {
  const t = text.toLowerCase();
  const p = pattern.toLowerCase();
  let ti = 0, pi = 0, star = -1, matchIdx = 0;
  while (ti < t.length) {
    if (pi < p.length && (p[pi] === "?" || p[pi] === t[ti])) {
      ti++; pi++;
    } else if (pi < p.length && p[pi] === "*") {
      star = pi++; matchIdx = ti;
    } else if (star !== -1) {
      pi = star + 1; ti = ++matchIdx;
    } else {
      return false;
    }
  }
  while (pi < p.length && p[pi] === "*") pi++;
  return pi === p.length;
}

export function modelMatchesPattern(model: string, pattern: string): boolean {
  const pat = (pattern || "*").trim();
  if (!pat || pat === "*") return true;
  if (!model) return false;
  return pat.split(",").map(s => s.trim()).filter(Boolean).some(part => globMatch(model, part));
}

export function nodeSupportsModel(node: RouteNode, requested: string): boolean {
  if (!node.enabled) return false;
  if (!node.allowed_models.length || !requested) return true;
  if (requested in node.model_map) return true;
  return node.allowed_models.some(pat => modelMatchesPattern(requested, pat));
}

export function resolveUpstreamModel(node: RouteNode, requested: string): string {
  if (requested && node.model_map[requested]) return node.model_map[requested];
  if (node.model_map["*"]) return node.model_map["*"];
  return requested;
}

export function selectRule(route: RouteConfig, requested: string): RouteRule | null {
  let wildcard: RouteRule | null = null;
  for (const rule of route.rules) {
    const pat = (rule.match_pattern || "*").trim();
    if (!pat || pat === "*") {
      if (!wildcard) wildcard = rule;
      continue;
    }
    if (modelMatchesPattern(requested, pat)) return rule;
  }
  return wildcard ?? route.rules[0] ?? null;
}

export function simulateRoute(
  route: RouteConfig,
  requestedModel: string,
  faults: Record<string, SimulatedFault | undefined>,
  profileNames: Record<string, string>,
): SimulationResult {
  const rule = selectRule(route, requestedModel);
  if (!rule) {
    return { matchedRuleId: null, steps: [], finalNodeId: null, finalModel: "", summary: "没有匹配的路由规则" };
  }
  const steps: SimulationStep[] = [];
  let finalNodeId: string | null = null;
  let finalModel = "";

  for (const node of rule.nodes) {
    const pname = profileNames[node.profile_id] ?? node.profile_id;
    if (finalNodeId) {
      steps.push({ nodeId: node.id, profileName: pname, status: "standby", reason: "待命（前置节点已命中）", cooldownSec: 0, mappedModel: "" });
      continue;
    }
    if (!node.enabled) {
      steps.push({ nodeId: node.id, profileName: pname, status: "disabled", reason: "节点已停用", cooldownSec: 0, mappedModel: "" });
      continue;
    }
    if (!nodeSupportsModel(node, requestedModel)) {
      steps.push({ nodeId: node.id, profileName: pname, status: "skipped_model", reason: "不在该 API 白名单内", cooldownSec: 0, mappedModel: "" });
      continue;
    }
    const mapped = resolveUpstreamModel(node, requestedModel);
    const fault = faults[node.id];
    if (!fault) {
      finalNodeId = node.id;
      finalModel = mapped;
      const suffix = mapped && mapped !== requestedModel ? ` · 改写为 ${mapped}` : "";
      steps.push({ nodeId: node.id, profileName: pname, status: "hit", reason: `命中${suffix}`, cooldownSec: 0, mappedModel: mapped });
      continue;
    }
    const fb = node.fallback;
    if (fault === "timeout") {
      if (fb.on_timeout) {
        steps.push({ nodeId: node.id, profileName: pname, status: "tripped", reason: `首字节超时 · 冷却 ${formatDuration(fb.cooldown_5xx_sec)} → 回退`, cooldownSec: fb.cooldown_5xx_sec, mappedModel: mapped });
        continue;
      }
      steps.push({ nodeId: node.id, profileName: pname, status: "error_stop", reason: "超时不回退（直接返回）", cooldownSec: 0, mappedModel: mapped });
      break;
    }
    if (fault === "network") {
      if (fb.on_network) {
        steps.push({ nodeId: node.id, profileName: pname, status: "tripped", reason: `网络不可达 · 冷却 ${formatDuration(fb.cooldown_5xx_sec)} → 回退`, cooldownSec: fb.cooldown_5xx_sec, mappedModel: mapped });
        continue;
      }
      steps.push({ nodeId: node.id, profileName: pname, status: "error_stop", reason: "网络错误直接返回", cooldownSec: 0, mappedModel: mapped });
      break;
    }
    if (fault !== 400 && fb.on_status.includes(fault)) {
      const cd = fault === 402 ? fb.cooldown_402_sec : fault === 429 ? fb.cooldown_429_sec : fb.cooldown_5xx_sec;
      steps.push({ nodeId: node.id, profileName: pname, status: "tripped", reason: `HTTP ${fault} · 冷却 ${formatDuration(cd)} → 回退`, cooldownSec: cd, mappedModel: mapped });
      continue;
    }
    steps.push({ nodeId: node.id, profileName: pname, status: "error_stop", reason: `HTTP ${fault}（客户端错误，直接返回不回退）`, cooldownSec: 0, mappedModel: mapped });
    break;
  }

  const label = requestedModel || "默认模型";
  let summary = `${label}：所有候选节点均不可用或已终止`;
  if (finalNodeId) {
    const hit = steps.find(s => s.nodeId === finalNodeId)!;
    const tripped = steps.filter(s => s.status === "tripped");
    const mappedSuffix = finalModel && finalModel !== requestedModel ? ` (${finalModel})` : "";
    if (!tripped.length) {
      summary = `${label}：直连命中 ${hit.profileName}${mappedSuffix}`;
    } else {
      const chain = tripped.map(s => `${s.profileName}(${s.reason.split(" ")[0]})`).join(" → ");
      summary = `${label}：${chain} ↪ 命中 ${hit.profileName}${mappedSuffix}`;
    }
  }
  return { matchedRuleId: rule.id, steps, finalNodeId, finalModel, summary };
}
