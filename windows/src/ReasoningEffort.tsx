import { useId, useState } from "react";

export const effortLevels = ["default", "low", "medium", "high", "xhigh", "max"] as const;
export type Effort = typeof effortLevels[number];
export function isEffort(value: unknown): value is Effort { return effortLevels.includes(value as Effort); }
export const effortLabel = (value: Effort) => value === "default" ? "客户端默认" : value;
export const effortKey = (client: string, profile: string, model: string, gateway = "", protocol = "openai") =>
  JSON.stringify([client, profile, model, ...(gateway ? [gateway] : []), ...(client === "agy" && protocol !== "openai" ? [protocol] : [])]);
export interface EffortOptions { levels: readonly Effort[]; source: string }
export function effortOptions(client: string, gateway: string, model: string, declared?: string[]): EffortOptions {
  if (Array.isArray(declared)) return {
    levels: effortLevels.filter(v => v === "default" || declared.includes(v)), source: "模型目录声明",
  };
  if (client === "codex" && gateway === "https://open.bigmodel.cn/api/v1" && model === "glm-5.3") {
    return { levels: ["default", "low", "high", "max"], source: "智谱 Responses · 内置参考" };
  }
  return { levels: effortLevels, source: "目录未声明 · 手动档位未经验证" };
}
export function effectiveEffort(options: EffortOptions, value: Effort): Effort {
  return options.levels.includes(value) ? value : "default";
}
export function effortCommand(client: "codex" | "claude", value: Effort): string {
  if (!isEffort(value)) throw new Error("思考强度无效");
  if (value === "default") return client === "codex" ? "/model" : "/effort";
  return client === "codex" ? `/model --reasoning=${value}` : `/effort ${value}`;
}
export function readEffortPreferences(): Record<string, Effort> {
  try {
    const value = JSON.parse(window.localStorage.getItem("reasoning.preferences") ?? "{}");
    if (!value || typeof value !== "object" || Array.isArray(value)) return {};
    return Object.fromEntries(Object.entries(value).filter(([, effort]) => isEffort(effort))) as Record<string, Effort>;
  } catch { return {}; }
}

export function scopeEffortPreferences(saved: Record<string, Effort>, profiles: { id: string; gateway: string }[], protocols: Record<string, string>) {
  const next = { ...saved };
  for (const [key, value] of Object.entries(saved)) {
    let parts: unknown;
    try { parts = JSON.parse(key); } catch { continue; }
    if (!Array.isArray(parts) || parts.length !== 3 || !parts.every(p => typeof p === "string")) continue;
    const [client, profile, model] = parts;
    const gateway = profiles.find(p => p.id === profile)?.gateway;
    if (!gateway) continue;
    next[effortKey(client, profile, model, gateway, protocols[profile])] ??= value;
    delete next[key];
  }
  return next;
}

export function ReasoningSlider({ value, onChange, label, options }: { value: Effort; onChange: (value: Effort) => void; label: string; options: EffortOptions }) {
  const id = useId();
  const { levels, source } = options;
  const current = effectiveEffort(options, value);
  return <div className="reasoning-control">
    <label htmlFor={id}>{label}<strong>{effortLabel(current)}</strong></label>
    {levels.length > 1 && <input id={id} type="range" min="0" max={levels.length - 1} step="1" value={levels.indexOf(current)}
      aria-valuetext={effortLabel(current)} onChange={(event) => onChange(levels[Number(event.currentTarget.value)])} />}
    <div className="reasoning-ticks">{levels.map((level) => <button key={level} type="button" aria-pressed={current === level}
      onClick={() => onChange(level)}>{level === "default" ? "默认" : level}</button>)}</div>
    {current !== value && <small role="status">旧选择 {value} 不在当前档位中，暂不额外指定。</small>}
    <small>{source} · {levels.length === 1 ? "暂无兼容档位" : "以客户端实际支持为准"}</small>
  </div>;
}

export function CurrentReasoningDialog({ client, options, insert, close }: { client: "codex" | "claude"; options: EffortOptions; insert: (command: string) => boolean; close: () => void }) {
  const [value, setValue] = useState<Effort>("default");
  const command = effortCommand(client, value);
  return <div className="dialog-backdrop"><section className="profile-dialog" role="dialog" aria-label="当前会话思考强度">
    <h2>当前会话 · {client === "codex" ? "Codex" : "Claude"}</h2>
    <ReasoningSlider value={value} onChange={setValue} options={options} label="选择思考强度" />
    <p>明确档位只调整强度，保留模型；客户端默认会打开原生设置。命令会填入当前终端，请在 CLI 输入框确认后按回车；由客户端确认生效。</p>
    <code>{command}</code>
    {client === "codex" && <p>Codex 原生目录未收录的第三方模型可能拒绝 /model。若提示 Model unavailable，请设置该模型的启动默认强度，再自行结束并按原配置恢复对话；无需创建分支。</p>}
    {client === "claude" && <p>Claude 可能把 /effort 选择保存为其默认值；系统 CLI 会话也遵循客户端自身规则。</p>}
    <div className="dialog-actions"><button className="secondary-button" onClick={close}>关闭</button>
      <button className="primary-button" onClick={() => { if (insert(command)) close(); }}>填入当前终端</button></div>
  </section></div>;
}
