import { useMemo, useState } from "react";
import {
  Activity, ArrowDown, ArrowLeftRight, ArrowUp, ChevronDown, Filter,
  GitMerge, GripVertical, ListChecks, Plus, Server, Trash2, X,
} from "lucide-react";
import {
  formatDuration, makeDraftRoute, makeNode, PROTOCOL_LABELS, simulateRoute,
  type RouteConfig, type RouteProtocol, type SimulatedFault,
} from "./RouteModel";
import "./RouteComposer.css";

interface SimpleProfile {
  id: string;
  name: string;
  gateway: string;
}

interface Props {
  routes: RouteConfig[];
  profiles: SimpleProfile[];
  initialRouteId?: string;
  defaultProtocol?: RouteProtocol;
  onClose: () => void;
  onSave: (route: RouteConfig) => Promise<RouteConfig>;
  onDelete: (routeId: string) => Promise<void>;
}

const FAULTS: { key: SimulatedFault; label: string }[] = [
  { key: 402, label: "402" },
  { key: 429, label: "429" },
  { key: 503, label: "503" },
  { key: "timeout", label: "超时" },
  { key: 400, label: "400" },
];

export function RouteComposer({
  routes, profiles, initialRouteId, defaultProtocol = "anthropic", onClose, onSave, onDelete,
}: Props) {
  const initial = useMemo(() => {
    const found = initialRouteId ? routes.find(r => r.id === initialRouteId) : routes[0];
    return found ? structuredClone(found) : makeDraftRoute(defaultProtocol, profiles.map(p => p.id));
  }, [initialRouteId, routes, defaultProtocol, profiles]);

  const [draft, setDraft] = useState<RouteConfig>(initial);
  const [selectedRuleId, setSelectedRuleId] = useState(initial.rules[0]?.id ?? "");
  const [simModel, setSimModel] = useState(
    initial.default_model || initial.rules[0]?.nodes[0]?.allowed_models[0] || (initial.protocol === "openai_responses" ? "gpt-5.4" : "claude-opus-4-6"),
  );
  const [simFaults, setSimFaults] = useState<Record<string, SimulatedFault | undefined>>({});
  const [openModelsNode, setOpenModelsNode] = useState("");
  const [openAliasNode, setOpenAliasNode] = useState("");
  const [whitelistInput, setWhitelistInput] = useState("");
  const [aliasSrc, setAliasSrc] = useState("");
  const [aliasDst, setAliasDst] = useState("");
  const [dragPayload, setDragPayload] = useState<
    | { kind: "tray"; profileId: string }
    | { kind: "node"; ruleIdx: number; nodeIdx: number }
    | null
  >(null);
  const [dropSlot, setDropSlot] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");

  const profileNames = useMemo(
    () => Object.fromEntries(profiles.map(p => [p.id, p.name])),
    [profiles],
  );
  const simulation = useMemo(
    () => simulateRoute(draft, simModel, simFaults, profileNames),
    [draft, simModel, simFaults, profileNames],
  );
  const totalNodes = draft.rules.reduce((sum, r) => sum + r.nodes.length, 0);

  function selectExisting(route: RouteConfig) {
    const copy = structuredClone(route);
    setDraft(copy);
    setSelectedRuleId(copy.rules[0]?.id ?? "");
    setSimFaults({});
    setError("");
  }

  function createNew() {
    const fresh = makeDraftRoute(draft.protocol, profiles.map(p => p.id));
    setDraft(fresh);
    setSelectedRuleId(fresh.rules[0]?.id ?? "");
    setSimFaults({});
    setError("");
  }

  function addRule() {
    const id = `rule-${Math.random().toString(36).slice(2, 10)}`;
    const pattern = draft.protocol === "anthropic" ? "claude-haiku-*" : "gpt-5*-mini";
    setDraft(prev => ({
      ...prev,
      rules: [
        { id, label: "轻量模型分流", match_pattern: pattern, nodes: profiles[0] ? [makeNode(profiles[0].id)] : [] },
        ...prev.rules,
      ],
    }));
    setSelectedRuleId(id);
  }

  function appendProvider(profileId: string, ruleId?: string) {
    setDraft(prev => {
      const idx = ruleId ? prev.rules.findIndex(r => r.id === ruleId) : 0;
      const target = idx >= 0 ? idx : 0;
      if (!prev.rules[target]) return prev;
      const rules = prev.rules.map((r, i) => i === target ? { ...r, nodes: [...r.nodes, makeNode(profileId)] } : r);
      return { ...prev, rules };
    });
  }

  function updateNode(ruleIdx: number, nodeIdx: number, updater: (node: RouteConfig["rules"][0]["nodes"][0]) => RouteConfig["rules"][0]["nodes"][0]) {
    setDraft(prev => ({
      ...prev,
      rules: prev.rules.map((r, ri) => ri !== ruleIdx ? r : {
        ...r,
        nodes: r.nodes.map((n, ni) => ni !== nodeIdx ? n : updater(n)),
      }),
    }));
  }

  function moveNode(ruleIdx: number, from: number, to: number) {
    setDraft(prev => {
      const rule = prev.rules[ruleIdx];
      if (!rule || from < 0 || to < 0 || from >= rule.nodes.length || to >= rule.nodes.length) return prev;
      const nodes = [...rule.nodes];
      const [moved] = nodes.splice(from, 1);
      nodes.splice(to, 0, moved);
      return { ...prev, rules: prev.rules.map((r, i) => i === ruleIdx ? { ...r, nodes } : r) };
    });
  }

  function removeNode(ruleIdx: number, nodeIdx: number) {
    setDraft(prev => ({
      ...prev,
      rules: prev.rules.map((r, i) => i !== ruleIdx ? r : { ...r, nodes: r.nodes.filter((_, ni) => ni !== nodeIdx) }),
    }));
  }

  function handleDrop(targetRuleIdx: number, targetNodeIdx: number, raw?: string) {
    setDropSlot("");
    let active = dragPayload;
    setDragPayload(null);
    if (!active && raw) {
      if (raw.startsWith("tray:")) active = { kind: "tray", profileId: raw.slice(5) };
      else if (raw.startsWith("node:")) {
        const [, r, n] = raw.split(":");
        active = { kind: "node", ruleIdx: Number(r), nodeIdx: Number(n) };
      }
    }
    if (!active) return;
    if (active.kind === "tray") {
      const pid = active.profileId;
      setDraft(prev => ({
        ...prev,
        rules: prev.rules.map((r, ri) => {
          if (ri !== targetRuleIdx) return r;
          const nodes = [...r.nodes];
          nodes.splice(Math.min(targetNodeIdx, nodes.length), 0, makeNode(pid));
          return { ...r, nodes };
        }),
      }));
      return;
    }
    const { ruleIdx: srcRule, nodeIdx: srcNode } = active;
    setDraft(prev => {
      const rules = prev.rules.map(r => ({ ...r, nodes: [...r.nodes] }));
      const moved = rules[srcRule]?.nodes.splice(srcNode, 1)[0];
      if (!moved || !rules[targetRuleIdx]) return prev;
      let dest = Math.min(targetNodeIdx, rules[targetRuleIdx].nodes.length);
      if (srcRule === targetRuleIdx && srcNode < dest) dest = Math.max(0, dest - 1);
      rules[targetRuleIdx].nodes.splice(dest, 0, moved);
      return { ...prev, rules };
    });
  }

  function toggleStatusCodes(ruleIdx: number, nodeIdx: number, codes: number[]) {
    updateNode(ruleIdx, nodeIdx, n => {
      const hasAny = codes.some(c => n.fallback.on_status.includes(c));
      const next = hasAny
        ? n.fallback.on_status.filter(c => !codes.includes(c))
        : [...new Set([...n.fallback.on_status, ...codes])];
      return { ...n, fallback: { ...n.fallback, on_status: next } };
    });
  }

  async function save() {
    setSaving(true);
    setError("");
    try {
      await onSave(draft);
      onClose();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSaving(false);
    }
  }

  return (
    <div className="dialog-backdrop" onKeyDown={e => { if (e.key === "Escape") onClose(); }}>
      <section className="route-composer-dialog" role="dialog" aria-modal="true" aria-label="本地 API 路由编排">
        <header className="rc-header">
          <div>
            <h2>本地 API 路由编排</h2>
            <small>积木式串联多个 API 配置、模型白名单与自动回退；仅监听 127.0.0.1，Key 留在 Windows 凭据管理器</small>
          </div>
          <div className="segmented-control rc-proto-switch" role="group" aria-label="路由协议">
            {(["anthropic", "openai_responses", "openai_chat"] as RouteProtocol[]).map(proto => (
              <button key={proto} type="button" aria-pressed={draft.protocol === proto}
                onClick={() => setDraft(prev => ({ ...prev, protocol: proto }))}>
                {PROTOCOL_LABELS[proto].full}
              </button>
            ))}
          </div>
          <button type="button" className="icon-button" title="关闭" onClick={onClose}><X size={15} /></button>
        </header>

        <div className="rc-body">
          <aside className="rc-rail">
            <div className="rc-rail-section">
              <div className="rc-rail-head">
                <span>已保存路由</span>
                <button type="button" className="rc-link-btn" onClick={createNew}><Plus size={12} />新建</button>
              </div>
              {!routes.length ? (
                <p className="rc-muted">保存后可在左侧调用配置栏直接选中启用</p>
              ) : (
                <div className="rc-route-list">
                  {routes.map(route => {
                    const count = route.rules.reduce((s, r) => s + r.nodes.length, 0);
                    return (
                      <div key={route.id} className={`rc-route-item ${draft.id === route.id ? "active" : ""}`}>
                        <button type="button" onClick={() => selectExisting(route)}>
                          <strong>{route.name}</strong>
                          <small>{PROTOCOL_LABELS[route.protocol]?.short ?? route.protocol} · {count} 节点</small>
                        </button>
                        <button type="button" className="icon-button" title={`删除路由 ${route.name}`}
                          onClick={() => void onDelete(route.id).then(() => { if (draft.id === route.id) createNew(); })}>
                          <Trash2 size={12} />
                        </button>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>

            <div className="rc-rail-section rc-tray-section">
              <div className="rc-rail-head"><span>积木组件箱</span></div>
              <p className="rc-muted">拖入画布或点击直接拼到当前链路</p>
              <button type="button" className="rc-tray-block hat" onClick={addRule}>
                <Filter size={13} />
                <div>
                  <strong>模型分流帽块</strong>
                  <small>按模型通配走独立回退链</small>
                </div>
                <Plus size={12} />
              </button>
              <div className="rc-tray-list">
                {profiles.map(prof => (
                  <button key={prof.id} type="button" className="rc-tray-block provider"
                    draggable
                    onDragStart={e => {
                      setDragPayload({ kind: "tray", profileId: prof.id });
                      e.dataTransfer?.setData("text/plain", `tray:${prof.id}`);
                    }}
                    onDragEnd={() => { setDragPayload(null); setDropSlot(""); }}
                    onClick={() => appendProvider(prof.id, selectedRuleId)}>
                    <Server size={13} />
                    <div>
                      <strong>{prof.name}</strong>
                      <small>{prof.gateway}</small>
                    </div>
                    <Plus size={12} />
                  </button>
                ))}
              </div>
            </div>
          </aside>

          <div className="rc-canvas-wrap">
            <div className="rc-meta-bar">
              <input aria-label="路由方案名称" placeholder="路由方案名称，如 Claude 主备自动回退"
                value={draft.name} onChange={e => setDraft(prev => ({ ...prev, name: e.target.value }))} />
              <input aria-label="默认模型" placeholder="默认模型（可选）"
                value={draft.default_model} onChange={e => setDraft(prev => ({ ...prev, default_model: e.target.value }))} />
              <label className="rc-check">
                <input type="checkbox" checked={draft.sticky} onChange={e => setDraft(prev => ({ ...prev, sticky: e.target.checked }))} />
                粘性优先（保 Prompt Cache）
              </label>
            </div>

            <div className="rc-canvas">
              {draft.rules.map((rule, ruleIdx) => {
                const ruleMatched = simulation.matchedRuleId === rule.id;
                const slotId = `slot:${ruleIdx}`;
                return (
                  <div key={rule.id} className="rc-rule-stack" onClick={() => setSelectedRuleId(rule.id)}>
                    <div className={`scratch-block scratch-hat ${ruleMatched ? "matched" : ""}`}>
                      <Filter size={13} className="rc-accent-icon" />
                      <span className="rc-hat-label">当模型匹配</span>
                      <input className="rc-mono-input" aria-label="模型匹配模式" value={rule.match_pattern}
                        onChange={e => setDraft(prev => ({
                          ...prev,
                          rules: prev.rules.map((r, i) => i === ruleIdx ? { ...r, match_pattern: e.target.value } : r),
                        }))} />
                      <input className="rc-rule-desc" aria-label="规则说明" value={rule.label}
                        onChange={e => setDraft(prev => ({
                          ...prev,
                          rules: prev.rules.map((r, i) => i === ruleIdx ? { ...r, label: e.target.value } : r),
                        }))} />
                      {ruleMatched && <span className="rc-pill accent">演练命中</span>}
                      {draft.rules.length > 1 && (
                        <button type="button" className="icon-button" title="删除该分流规则"
                          onClick={() => setDraft(prev => ({ ...prev, rules: prev.rules.filter((_, i) => i !== ruleIdx) }))}>
                          <Trash2 size={12} />
                        </button>
                      )}
                    </div>

                    {rule.nodes.map((node, nodeIdx) => {
                      const step = ruleMatched ? simulation.steps.find(s => s.nodeId === node.id) : undefined;
                      const nodeKey = `node:${ruleIdx}:${nodeIdx}`;
                      return (
                        <div key={node.id} className="rc-node-wrap">
                          <div
                            className={`scratch-block scratch-provider ${step?.status ?? ""} ${!node.enabled ? "disabled" : ""} ${dropSlot === nodeKey ? "drop-active" : ""}`}
                            draggable
                            onDragStart={e => {
                              e.stopPropagation();
                              setDragPayload({ kind: "node", ruleIdx, nodeIdx });
                              e.dataTransfer?.setData("text/plain", `node:${ruleIdx}:${nodeIdx}`);
                            }}
                            onDragEnd={() => { setDragPayload(null); setDropSlot(""); }}
                            onDragOver={e => { e.preventDefault(); setDropSlot(nodeKey); }}
                            onDrop={e => { e.preventDefault(); handleDrop(ruleIdx, nodeIdx, e.dataTransfer?.getData("text/plain")); }}
                          >
                            <div className="rc-provider-top">
                              <GripVertical size={13} className="rc-grip" />
                              <span className="rc-rank">#{nodeIdx + 1}</span>
                              <select aria-label={`第 ${nodeIdx + 1} 级上游配置`} value={node.profile_id}
                                onChange={e => updateNode(ruleIdx, nodeIdx, n => ({ ...n, profile_id: e.target.value }))}>
                                {profiles.map(p => <option key={p.id} value={p.id}>{p.name}</option>)}
                              </select>
                              <button type="button" className="rc-chip-btn"
                                onClick={() => setOpenModelsNode(openModelsNode === node.id ? "" : node.id)}>
                                <ListChecks size={11} />
                                {node.allowed_models.length ? `仅 ${node.allowed_models.length} 个模型` : "全部模型"}
                              </button>
                              <button type="button" className="rc-chip-btn"
                                onClick={() => setOpenAliasNode(openAliasNode === node.id ? "" : node.id)}>
                                <ArrowLeftRight size={11} />
                                {Object.keys(node.model_map).length ? `${Object.keys(node.model_map).length} 条改写` : "别名映射"}
                              </button>
                              <label className="rc-timeout">
                                超时
                                <input type="number" min={3} max={300} value={node.timeout_sec}
                                  onChange={e => updateNode(ruleIdx, nodeIdx, n => ({ ...n, timeout_sec: Math.max(3, Math.min(300, Number(e.target.value) || 20)) }))} />
                                s
                              </label>
                              <div className="rc-node-actions">
                                <button type="button" className="icon-button" title="上移优先级" disabled={nodeIdx === 0}
                                  onClick={() => moveNode(ruleIdx, nodeIdx, nodeIdx - 1)}><ArrowUp size={12} /></button>
                                <button type="button" className="icon-button" title="下移优先级" disabled={nodeIdx === rule.nodes.length - 1}
                                  onClick={() => moveNode(ruleIdx, nodeIdx, nodeIdx + 1)}><ArrowDown size={12} /></button>
                                <input type="checkbox" aria-label="启用节点" checked={node.enabled}
                                  onChange={e => updateNode(ruleIdx, nodeIdx, n => ({ ...n, enabled: e.target.checked }))} />
                                <button type="button" className="icon-button" title="移除节点"
                                  onClick={() => removeNode(ruleIdx, nodeIdx)}><X size={12} /></button>
                              </div>
                            </div>

                            <div className="rc-provider-sim">
                              <span>演练故障：</span>
                              {FAULTS.map(f => {
                                const on = simFaults[node.id] === f.key;
                                return (
                                  <button key={String(f.key)} type="button"
                                    className={`rc-fault-btn ${on ? (f.key === 400 ? "on-red" : "on-amber") : ""}`}
                                    onClick={() => setSimFaults(prev => ({ ...prev, [node.id]: on ? undefined : f.key }))}>
                                    {f.label}
                                  </button>
                                );
                              })}
                              {step && <strong className={`rc-step-status ${step.status}`}>{step.reason}</strong>}
                            </div>

                            {openModelsNode === node.id && (
                              <div className="rc-subpanel">
                                <small>仅允许该 API 承担以下模型（留空表示全部模型均可用）：</small>
                                <div className="rc-tag-row">
                                  {node.allowed_models.map(m => (
                                    <span key={m} className="rc-model-tag">
                                      {m}
                                      <button type="button" onClick={() => updateNode(ruleIdx, nodeIdx, n => ({
                                        ...n, allowed_models: n.allowed_models.filter(x => x !== m),
                                      }))}><X size={10} /></button>
                                    </span>
                                  ))}
                                </div>
                                <div className="rc-inline-add">
                                  <input placeholder="输入模型 ID（如 claude-opus-4-6）" value={whitelistInput}
                                    onChange={e => setWhitelistInput(e.target.value)}
                                    onKeyDown={e => {
                                      if (e.key === "Enter" && whitelistInput.trim()) {
                                        const val = whitelistInput.trim();
                                        updateNode(ruleIdx, nodeIdx, n => ({
                                          ...n, allowed_models: n.allowed_models.includes(val) ? n.allowed_models : [...n.allowed_models, val],
                                        }));
                                        setWhitelistInput("");
                                      }
                                    }} />
                                  <button type="button" className="secondary-button" onClick={() => {
                                    const val = whitelistInput.trim();
                                    if (!val) return;
                                    updateNode(ruleIdx, nodeIdx, n => ({
                                      ...n, allowed_models: n.allowed_models.includes(val) ? n.allowed_models : [...n.allowed_models, val],
                                    }));
                                    setWhitelistInput("");
                                  }}>添加</button>
                                </div>
                              </div>
                            )}

                            {openAliasNode === node.id && (
                              <div className="rc-subpanel">
                                <small>将对外虚拟模型名自动改写为该上游的实际模型 ID：</small>
                                {Object.entries(node.model_map).map(([src, dst]) => (
                                  <div key={src} className="rc-alias-row">
                                    <code>{src}</code>
                                    <span>→</span>
                                    <code className="rc-accent-code">{dst}</code>
                                    <button type="button" className="icon-button" onClick={() => updateNode(ruleIdx, nodeIdx, n => {
                                      const next = { ...n.model_map };
                                      delete next[src];
                                      return { ...n, model_map: next };
                                    })}><Trash2 size={11} /></button>
                                  </div>
                                ))}
                                <div className="rc-inline-add">
                                  <input placeholder="请求模型名" value={aliasSrc} onChange={e => setAliasSrc(e.target.value)} />
                                  <span>→</span>
                                  <input placeholder="上游实际模型 ID" value={aliasDst} onChange={e => setAliasDst(e.target.value)} />
                                  <button type="button" className="secondary-button" onClick={() => {
                                    if (!aliasSrc.trim() || !aliasDst.trim()) return;
                                    const s = aliasSrc.trim(), d = aliasDst.trim();
                                    updateNode(ruleIdx, nodeIdx, n => ({ ...n, model_map: { ...n.model_map, [s]: d } }));
                                    setAliasSrc(""); setAliasDst("");
                                  }}>添加</button>
                                </div>
                              </div>
                            )}
                          </div>

                          {nodeIdx < rule.nodes.length - 1 && (
                            <div className={`scratch-block scratch-connector ${step?.status === "tripped" ? "tripped" : ""}`}>
                              <GitMerge size={12} className="rc-amber-icon" />
                              <span>首字节前失败：</span>
                              <button type="button" className={`rc-cond-btn ${node.fallback.on_status.includes(402) ? "on" : ""}`}
                                onClick={() => toggleStatusCodes(ruleIdx, nodeIdx, [401, 402, 403])}>402 欠费</button>
                              <button type="button" className={`rc-cond-btn ${node.fallback.on_status.includes(429) ? "on" : ""}`}
                                onClick={() => toggleStatusCodes(ruleIdx, nodeIdx, [429])}>429 限流</button>
                              <button type="button" className={`rc-cond-btn ${node.fallback.on_status.includes(503) ? "on" : ""}`}
                                onClick={() => toggleStatusCodes(ruleIdx, nodeIdx, [500, 502, 503, 504, 529])}>5xx 过载</button>
                              <button type="button" className={`rc-cond-btn ${node.fallback.on_timeout ? "on" : ""}`}
                                onClick={() => updateNode(ruleIdx, nodeIdx, n => ({ ...n, fallback: { ...n.fallback, on_timeout: !n.fallback.on_timeout } }))}>超时</button>
                              <small className="rc-cooldown-note">
                                冷却 402:{formatDuration(node.fallback.cooldown_402_sec)} · 429:{formatDuration(node.fallback.cooldown_429_sec)}
                              </small>
                              {step?.status === "tripped" && <strong className="rc-trip-tag">↪ 已触发回退</strong>}
                            </div>
                          )}
                        </div>
                      );
                    })}

                    <div
                      className={`scratch-block scratch-drop-slot ${dropSlot === slotId ? "drop-active" : ""}`}
                      onDragOver={e => { e.preventDefault(); setDropSlot(slotId); }}
                      onDragLeave={() => { if (dropSlot === slotId) setDropSlot(""); }}
                      onDrop={e => { e.preventDefault(); handleDrop(ruleIdx, rule.nodes.length, e.dataTransfer?.getData("text/plain")); }}
                    >
                      <span>{rule.nodes.length ? `拖入 API 积木添加第 #${rule.nodes.length + 1} 级回退` : "从左侧积木箱拖入或点击 API 节点"}</span>
                      {profiles.length > 0 && (
                        <div className="rc-quick-add">
                          <ChevronDown size={11} />
                          <select aria-label="快捷拼入上游" value="" onChange={e => { if (e.target.value) appendProvider(e.target.value, rule.id); }}>
                            <option value="">+ 拼入 API</option>
                            {profiles.map(p => <option key={p.id} value={p.id}>{p.name}</option>)}
                          </select>
                        </div>
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          </div>
        </div>

        <footer className="rc-footer">
          <div className="rc-sim-bar">
            <Activity size={14} className="rc-accent-icon" />
            <span>实时演练</span>
            <input aria-label="演练模型" value={simModel} onChange={e => setSimModel(e.target.value)} placeholder="输入模型 ID" />
            <code className={simulation.finalNodeId ? "ok" : "err"}>{simulation.summary}</code>
            {Object.values(simFaults).some(Boolean) && (
              <button type="button" className="rc-link-btn" onClick={() => setSimFaults({})}>清空故障</button>
            )}
          </div>
          {error && <div role="alert" className="dialog-error">{error}</div>}
          <div className="rc-footer-actions">
            <small>400/422 与流式吐字后断流绝不自动重放，避免重复调用带副作用的工具。</small>
            <div className="rc-action-btns">
              <button type="button" className="secondary-button" onClick={onClose}>取消</button>
              <button type="button" className="primary-button" disabled={saving || !draft.name.trim() || totalNodes === 0}
                onClick={() => void save()}>
                {saving ? "保存中…" : "保存并启用路由"}
              </button>
            </div>
          </div>
        </footer>
      </section>
    </div>
  );
}
