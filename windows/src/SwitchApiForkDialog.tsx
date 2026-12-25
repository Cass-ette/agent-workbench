import { useEffect, useMemo, useState } from "react";
import type { FormEvent } from "react";
import { invoke } from "@tauri-apps/api/core";
import { ArrowRight, Check, GitBranch, KeyRound, RefreshCw, Search, X } from "lucide-react";
import type { LocalConversation } from "./App";
import { clientName } from "./ClientPicker";

export interface ForkProfile {
  id: string;
  name: string;
  gateway: string;
  model_catalog_url?: string;
}

interface ModelCatalog {
  models: string[];
  catalog_notice?: string;
  effort_levels?: Record<string, string[]>;
}

export interface ForkTarget {
  profile: ForkProfile;
  model: string;
  agyProtocol?: "openai" | "genai";
}

function gatewayHost(gateway: string) {
  try { return new URL(gateway).host; }
  catch { return gateway; }
}

export function SwitchApiForkDialog({
  source,
  profiles,
  agyProtocols,
  busy,
  onClose,
  onConfirm,
}: {
  source: LocalConversation;
  profiles: ForkProfile[];
  agyProtocols: Record<string, "openai" | "genai">;
  busy: boolean;
  onClose: () => void;
  onConfirm: (target: ForkTarget) => Promise<void>;
}) {
  const defaultProfile = profiles.find(p => p.id !== source.profile_id) ?? profiles[0];
  const [profileId, setProfileId] = useState(defaultProfile?.id ?? "");
  const [models, setModels] = useState<string[]>([]);
  const [model, setModel] = useState("");
  const [query, setQuery] = useState("");
  const [loadingModels, setLoadingModels] = useState(false);
  const [catalogNotice, setCatalogNotice] = useState("");
  const [loadError, setLoadError] = useState("");
  const [reloadTick, setReloadTick] = useState(0);
  const [protocol, setProtocol] = useState<"openai" | "genai">(
    (defaultProfile ? agyProtocols[defaultProfile.id] : undefined) ?? source.agy_protocol ?? "openai",
  );
  const [submitting, setSubmitting] = useState(false);
  const [submitError, setSubmitError] = useState("");

  const selectedProfile = useMemo(
    () => profiles.find(p => p.id === profileId),
    [profiles, profileId],
  );

  useEffect(() => {
    if (!selectedProfile) {
      setModels([]);
      setModel("");
      return;
    }
    let cancelled = false;
    setLoadingModels(true);
    setLoadError("");
    setCatalogNotice("");
    setProtocol(agyProtocols[selectedProfile.id] ?? source.agy_protocol ?? "openai");
    invoke<ModelCatalog>("models_for_profile", { profileId: selectedProfile.id })
      .then(catalog => {
        if (cancelled) return;
        const list = catalog?.models ?? [];
        setModels(list);
        setCatalogNotice(catalog?.catalog_notice ?? "");
        setModel(current => (current && list.includes(current)) ? current : (list[0] ?? current));
      })
      .catch(cause => {
        if (cancelled) return;
        setModels([]);
        setLoadError(typeof cause === "string" ? cause : cause instanceof Error ? cause.message : "模型列表读取失败");
      })
      .finally(() => { if (!cancelled) setLoadingModels(false); });
    return () => { cancelled = true; };
  }, [selectedProfile?.id, reloadTick]);

  const filteredModels = useMemo(() => {
    const needle = query.trim().toLocaleLowerCase();
    if (!needle) return models;
    return models.filter(item => item.toLocaleLowerCase().includes(needle));
  }, [models, query]);

  const trimmedModel = model.trim();
  const disabled = busy || submitting || !selectedProfile || !trimmedModel;

  async function handleSubmit(event: FormEvent) {
    event.preventDefault();
    if (disabled || !selectedProfile) return;
    setSubmitting(true);
    setSubmitError("");
    try {
      await onConfirm({
        profile: selectedProfile,
        model: trimmedModel,
        agyProtocol: source.client === "agy" ? protocol : undefined,
      });
    } catch (cause) {
      setSubmitError(typeof cause === "string" ? cause : cause instanceof Error ? cause.message : "创建分支失败，请重试。");
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <div
      className="dialog-backdrop"
      role="presentation"
      onMouseDown={event => { if (event.target === event.currentTarget && !submitting) onClose(); }}
      onKeyDown={event => { if (event.key === "Escape" && !submitting) onClose(); }}
    >
      <form className="profile-dialog fork-dialog" role="dialog" aria-modal="true" aria-label="换 API 继续" onSubmit={handleSubmit}>
        <div className="dialog-header">
          <div className="dialog-icon"><GitBranch size={17} /></div>
          <div>
            <h2>换 API 继续 · 注入上下文</h2>
            <p>将当前对话上下文分支到目标调用配置，原对话与原配置完整保留</p>
          </div>
          <button type="button" className="icon-button" title="关闭" disabled={submitting} onClick={onClose}><X size={16} /></button>
        </div>

        <div className="fork-source-card">
          <div className="fork-source-meta">
            <span>来源上下文</span>
            <strong>{source.title}</strong>
          </div>
          <small>{clientName[source.client]} · {source.scope === "global" ? "系统 CLI" : (source.profile_name || "未知配置")} · {source.model || "默认模型"}</small>
          <small className="fork-path" title={source.workspace}>{source.workspace}</small>
        </div>

        {!profiles.length ? (
          <p className="dialog-error" role="alert">还没有可用的工作台调用配置，请先在左侧添加调用配置。</p>
        ) : (
          <>
            <div className="fork-section">
              <label className="fork-label">目标调用配置</label>
              <div className="fork-profile-list" role="radiogroup" aria-label="目标调用配置">
                {profiles.map(profile => {
                  const chosen = profile.id === profileId;
                  const sameAsSource = profile.id === source.profile_id && source.scope !== "global";
                  return (
                    <button
                      type="button"
                      key={profile.id}
                      role="radio"
                      aria-checked={chosen}
                      className={`fork-profile-option ${chosen ? "selected" : ""}`}
                      onClick={() => { setProfileId(profile.id); setModel(""); setQuery(""); }}
                    >
                      <KeyRound size={14} />
                      <span className="fork-profile-copy">
                        <strong>{profile.name}{sameAsSource ? "（原配置）" : ""}</strong>
                        <small>{gatewayHost(profile.gateway)}</small>
                      </span>
                      {chosen && <Check size={14} />}
                    </button>
                  );
                })}
              </div>
            </div>

            <div className="fork-section">
              <div className="fork-label-row">
                <label className="fork-label" htmlFor="fork-model-select">目标模型</label>
                <span>{models.length ? `${models.length} 个可用` : ""}</span>
              </div>
              <div className="model-picker">
                <div className="search-box">
                  <Search size={14} />
                  <input aria-label="筛选目标模型" value={query} onChange={e => setQuery(e.target.value)} placeholder="搜索模型" />
                </div>
                <div className="model-select-wrap">
                  <select
                    id="fork-model-select"
                    aria-label="选择目标模型"
                    value={model}
                    onChange={e => setModel(e.target.value)}
                    disabled={loadingModels || !filteredModels.length}
                  >
                    {loadingModels && <option value="">正在读取模型…</option>}
                    {!loadingModels && !filteredModels.length && <option value="">{models.length ? "无匹配模型" : "可下方手填模型 ID"}</option>}
                    {model && !filteredModels.includes(model) && <option value={model}>{model}</option>}
                    {filteredModels.map(item => <option key={item} value={item}>{item}</option>)}
                  </select>
                </div>
                <button
                  type="button"
                  className="model-refresh"
                  title="刷新目标模型列表"
                  disabled={loadingModels || !selectedProfile}
                  onClick={() => setReloadTick(n => n + 1)}
                >
                  <RefreshCw size={14} className={loadingModels ? "spinning" : ""} />
                </button>
              </div>
              <label className="dialog-field">
                模型 ID（可手动填写）
                <input value={model} maxLength={250} placeholder="输入目标网关支持的模型 ID" onChange={e => setModel(e.target.value)} />
              </label>
              {loadError && <small className="model-load-error" role="status">模型列表读取失败：{loadError}</small>}
              {catalogNotice && <small className="model-load-note" role="status">{catalogNotice}</small>}
            </div>

            {source.client === "agy" && (
              <label className="dialog-field">
                Antigravity 调用协议
                <select value={protocol} onChange={e => setProtocol(e.target.value === "genai" ? "genai" : "openai")}>
                  <option value="openai">OpenAI Chat Completions</option>
                  <option value="genai">Gemini GenerateContent</option>
                </select>
              </label>
            )}

            {selectedProfile && (
              <div className="fork-confirm-box">
                <ArrowRight size={14} />
                <div>
                  <strong>目标网关确认：{selectedProfile.name} · {trimmedModel || "未选模型"}</strong>
                  <small>历史上下文将发往 {selectedProfile.gateway}，原对话不受影响。</small>
                </div>
              </div>
            )}
          </>
        )}

        {submitError && <div className="dialog-error" role="alert">{submitError}</div>}

        <div className="dialog-actions">
          <button type="button" className="secondary-button" disabled={submitting} onClick={onClose}>取消</button>
          <button type="submit" className="primary-button" disabled={disabled}>
            {submitting ? "正在创建分支…" : "确认注入并启动分支"}
          </button>
        </div>
      </form>
    </div>
  );
}
