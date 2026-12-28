import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { FormEvent } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWebview } from "@tauri-apps/api/webview";
import { open } from "@tauri-apps/plugin-dialog";
import { FitAddon } from "@xterm/addon-fit";
import { Terminal } from "@xterm/xterm";
import {
  Activity,
  Check,
  ChevronDown,
  Cloud,
  Copy,
  CornerDownRight,
  CircleHelp,
  FileDiff,
  FolderOpen,
  GitBranch,
  KeyRound,
  Layers,
  List,
  Maximize2,
  MessageSquare,
  Minimize2,
  Plus,
  RefreshCw,
  Search,
  Settings2,
  SlidersHorizontal,
  Square,
  TerminalSquare,
  Trash2,
  X,
  Zap,
} from "lucide-react";
import "@xterm/xterm/css/xterm.css";
import "./App.css";
import { CurrentReasoningDialog, ReasoningSlider, effortKey, readEffortPreferences, effectiveEffort, effortOptions, scopeEffortPreferences } from "./ReasoningEffort";
import type { Effort, EffortOptions } from "./ReasoningEffort";
import { UsageStatus } from "./UsagePanel";
import { WorkbenchUpdate } from "./WorkbenchUpdate";
import { SSHConnection } from "./SSHConnection";
import { OfficialCodexField, officialProfile, useOfficialCodex } from "./OfficialCodex";
import { AgentPermissionDialog, permissionLabel, permissionStorageKey, readAgentPermissions } from "./AgentPermissions";
import { ToolBridge } from "./ToolBridge";
import { installImagePaste } from "./TerminalClipboard";
import { ProjectNavigator, pathBasename } from "./ProjectNavigator";
import { bookmark, historyScope as tabScopeOf, insertRestored, matchesTab, readSavedTabs, resolveTab, sameWorkspacePath, snapshotTabs, tabsKey, type SavedTab, type TabScope } from "./WorkspaceTabs";
import { reorderSessions, tabDropTarget } from "./SessionOrder";
import { ConversationPane, phaseLabel, sessionDotKind, useSessionActivity } from "./SessionActivity";
import { SwitchApiForkDialog, type ForkTarget } from "./SwitchApiForkDialog";
import { RouteComposer } from "./RouteComposer";
import { VaultSyncDialog, type VaultSyncStatus } from "./VaultSyncDialog";
import { formatDuration as formatRouteDuration, type RouteConfig, type RouteRuntimeStatus } from "./RouteModel";
import { DiffDrawer, useGitStatus } from "./DiffDrawer";
import { CommandPalette } from "./CommandPalette";
import { dropInChat } from "./ChatAttachments";
import { ChatPane } from "./ChatPane";
import { ClientPicker, clients, clientName, type ClientKind } from "./ClientPicker";
import { AppearancePicker, terminalTheme, useAppearance } from "./Appearance";
import type { ResolvedTheme } from "./Appearance";
import type { AgentPermissions } from "./AgentPermissions";
import type { UsageSnapshot } from "./UsagePanel";

type AgyProtocol = "openai" | "genai";
type SessionMode = "new" | "continue" | "resume";
type LaunchScope = "workbench" | "system" | "official";

interface KeyProfile {
  id: string;
  name: string;
  gateway: string;
  model_catalog_url?: string;
}

interface AppConfig {
  profiles: KeyProfile[];
  selected_profile_id: string;
  client: ClientKind;
  model: string;
  workspace: string;
}

interface AppStateResponse {
  config: AppConfig;
  config_path: string;
}

interface ModelCatalog { models: string[]; catalog_notice?: string; effort_levels?: Record<string, string[]>; }
const catalogScope = (p: KeyProfile) => JSON.stringify([p.id, p.gateway, p.model_catalog_url ?? ""]);
interface AddProfileResponse extends ModelCatalog { profile: KeyProfile; }

interface TerminalInfo {
  id: string;
  title: string;
  workspace: string;
  history_ref?: string;
  thread_id?: string;
  chat?: boolean;
}

export interface LocalConversation {
  id: string;
  history_ref: string;
  client: ClientKind;
  title: string;
  preview?: string;
  workspace: string;
  model: string;
  configured_model?: string;
  agy_protocol?: AgyProtocol;
  profile_id: string;
  profile_name: string;
  updated_at: number;
  scope?: "local" | "workbench" | "global" | "official";
  archived?: boolean;
  project_id?: string;
  project_path?: string;
  custom_title?: boolean;
  gateway?: string;
  fork_source_ref?: string;
  fork_source_id?: string;
  fork_source_title?: string;
  fork_source_profile?: string;
  fork_source_model?: string;
}

function officialHistory(row: LocalConversation) {
  return row.client === "codex" && (row.scope === "official" || row.profile_id === officialProfile);
}

interface HistoryProject {
  id: string;
  name: string;
  parent_id?: string | null;
  archived?: boolean;
  parent_archived?: boolean;
}

export interface Session extends TerminalInfo {
  thread_id?: string;
  tabScope?: TabScope;
  profileId?: string;
  restoredSlot?: number;
  customTitle?: string;
  autoTitle?: string;
  effortOptions?: EffortOptions;
  sshHost?: string;
  sshProject?: string;
  client: ClientKind;
  model: string;
  profileName: string;
  mode: SessionMode;
  exitCode: number | null;
  originalHistoryRef?: string;
  forkSourceRef?: string;
  forkSourceId?: string;
  forkSourceTitle?: string;
  forkSourceProfile?: string;
  official?: boolean;
  permissions?: string;
  conversation?: boolean;
  inlineTerminal?: boolean;
}

interface TerminalOutput {
  session_id: string;
  data: number[];
}

interface TerminalExit {
  session_id: string;
  exit_code: number | null;
}

const emptyConfig: AppConfig = {
  profiles: [],
  selected_profile_id: "",
  client: "claude",
  model: "",
  workspace: "",
};

function App() {
  const appearance = useAppearance();
  const [effortPreferences, setEffortPreferences] = useState(readEffortPreferences);
  const [reasoningTarget, setReasoningTarget] = useState<{ id: string; client: "codex" | "claude"; options: EffortOptions } | null>(null);
  const [effortCatalogs, setEffortCatalogs] = useState<Record<string, Record<string, string[]>>>({});
  function rememberEfforts(profile: KeyProfile, catalog: ModelCatalog) {
    setEffortCatalogs(current => ({ ...current, [catalogScope(profile)]: catalog.effort_levels ?? {} }));
  }
  const [agyProtocols, setAgyProtocols] = useState<Record<string, AgyProtocol>>({});
  const [showTools, setShowTools] = useState(false);
  const [agentPermissions, setAgentPermissions] = useState(readAgentPermissions);
  const [showPermissions, setShowPermissions] = useState(() => readAgentPermissions() === null);
  const [config, setConfig] = useState<AppConfig>(emptyConfig);
  const [configPath, setConfigPath] = useState("");
  const [loaded, setLoaded] = useState(false);
  const [models, setModels] = useState<string[]>([]);
  const [modelQuery, setModelQuery] = useState("");
  const [isLoadingModels, setIsLoadingModels] = useState(false);
  const [modelLoadError, setModelLoadError] = useState("");
  const [catalogNotice, setCatalogNotice] = useState("");
  const [modelReload, setModelReload] = useState(0);
  const [sessionMode, setSessionMode] = useState<SessionMode>("new");
  const [launchScope, setLaunchScope] = useState<LaunchScope>(() => {
    const saved = window.localStorage.getItem("launchScope");
    return saved === "system" || saved === "official" ? saved : "workbench";
  });
  const official = launchScope === "official";
  const account = useOfficialCodex(loaded && official && config.client === "codex");
  const [history, setHistory] = useState<LocalConversation[]>([]);
  const [showSSHConnection, setShowSSHConnection] = useState(false);
  const [sshLaunch, setSSHLaunch] = useState<{ alias: string; project: string; client: ClientKind }>();
  const [sshError, setSSHError] = useState("");
  const [historyByDirectory, setHistoryByDirectory] = useState(false);
  const [historyView, setHistoryView] = useState<"recent" | "directory" | "project">("recent");
  const [archivedProjects, setArchivedProjects] = useState(false);
  const [historyProjects, setHistoryProjects] = useState<HistoryProject[]>([]);
  const [historyScope, setHistoryScope] = useState<"workspace" | "global">("workspace");
  const [historyOpen, setHistoryOpen] = useState(false);
  const [historyLoading, setHistoryLoading] = useState(false);
  const [historyQuery, setHistoryQuery] = useState("");
  const [historyError, setHistoryError] = useState("");
  const [historyArchived, setHistoryArchived] = useState(false);
  const [historyArchiveBusy, setHistoryArchiveBusy] = useState("");
  const [selectedHistory, setSelectedHistory] = useState<LocalConversation | null>(null);
  const [sessions, setSessions] = useState<Session[]>([]);
  const initialTabs = useRef<{ tabs: SavedTab[]; corrupt: boolean } | null>(null);
  if (initialTabs.current === null) initialTabs.current = readSavedTabs();
  const [pendingTabs, setPendingTabs] = useState(() => initialTabs.current!.tabs);
  const preserveCorruptTabs = useRef(initialTabs.current!.corrupt);
  const [historyTab, setHistoryTab] = useState<SavedTab>();
  const [historyNotice, setHistoryNotice] = useState("");
  const [renamingTab, setRenamingTab] = useState("");
  const [showSessions, setShowSessions] = useState(false);
  const sessionsRef = useRef<Session[]>([]);
  const [draggedSessionId, setDraggedSessionId] = useState("");
  const [dropTargetId, setDropTargetId] = useState("");
  const [dropAfter, setDropAfter] = useState(false);
  const tabPointer = useRef<{ id: string; x: number; y: number; moving: boolean; target: string; after: boolean } | null>(null);
  const suppressTabClick = useRef(false);
  const [selectedSessionId, setSelectedSessionId] = useState("");
  const currentSessionId = useRef("");
  const [isStarting, setIsStarting] = useState(false);
  const starting = useRef(false);
  const closing = useRef(new Map<string, Promise<boolean>>());
  const [closingIds, setClosingIds] = useState<string[]>([]);
  const [copyingResume, setCopyingResume] = useState(false);
  const [setupClients, setSetupClients] = useState(0);
  const [showProfileDialog, setShowProfileDialog] = useState(false);
  const [editingConnection, setEditingConnection] = useState<KeyProfile | null>(null);
  const [terminalFullscreen, setTerminalFullscreen] = useState(false);
  const [configureChat, setConfigureChat] = useState(false);
  const [setupCollapsed, setSetupCollapsed] = useState(false);
  const [diffOpen, setDiffOpen] = useState(false);
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [forkSource, setForkSource] = useState<LocalConversation | null>(null);
  const [resolvingFork, setResolvingFork] = useState(false);
  const [routes, setRoutes] = useState<RouteConfig[]>([]);
  const [routeComposerOpen, setRouteComposerOpen] = useState(false);
  const [editingRouteId, setEditingRouteId] = useState<string | undefined>(undefined);
  const [vaultSyncOpen, setVaultSyncOpen] = useState(false);
  const [vaultSyncStatus, setVaultSyncStatus] = useState<VaultSyncStatus | null>(null);
  const [routeStatus, setRouteStatus] = useState<RouteRuntimeStatus>({ active: {}, pins: {}, cooldowns: {}, events: [] });
  const [routePopoverOpen, setRoutePopoverOpen] = useState(false);
  const [historyVersion, setHistoryVersion] = useState(0);
  const [notice, setNotice] = useState("");
  const [error, setError] = useState("");
  const [usage, setUsage] = useState<UsageSnapshot | null>(null);
  const [isLoadingUsage, setIsLoadingUsage] = useState(false);
  const [usageError, setUsageError] = useState("");
  const usageBusy = useRef(false);
  const terminalRefs = useRef(new Map<string, Terminal>());
  const pendingOutput = useRef(new Map<string, Uint8Array[]>());
  const addedCatalog = useRef<{ id: string; reload: number; catalog: ModelCatalog } | null>(null);
  const pendingExits = useRef(new Map<string, number>());

  const selectedProfile = useMemo(() => {
    const direct = config.profiles.find((profile) => profile.id === config.selected_profile_id);
    if (direct) return direct;
    const route = routes.find((r) => r.id === config.selected_profile_id);
    return route ? { id: route.id, name: route.name, gateway: `route://${route.id}` } : undefined;
  }, [config.profiles, config.selected_profile_id, routes]);
  const activeSession = sessions.find((session) => session.id === selectedSessionId);
  const gitWorkspace = activeSession && !activeSession.sshHost ? activeSession.workspace : config.workspace;
  const git = useGitStatus(gitWorkspace, loaded && !!gitWorkspace && !activeSession?.sshHost);
  const gitRefreshRef = useRef(git.refresh);
  gitRefreshRef.current = git.refresh;
  sessionsRef.current = sessions;
  const activity = useSessionActivity(sessions, selectedSessionId, showSessions, (id) => {
    if (sessionsRef.current.some(item => item.id === id)) selectSession(id);
  });
  const agyProtocol = agyProtocols[config.selected_profile_id] ?? "openai";
  function setProtocol(protocol: AgyProtocol) {
    const profileId = config.selected_profile_id;
    if (!profileId || agyProtocol === protocol) return;
    const previous = agyProtocol;
    setAgyProtocols(current => ({ ...current, [profileId]: protocol }));
    invoke("set_agy_protocol", {profileId, protocol}).catch((cause: unknown) => {
      setAgyProtocols(current => current[profileId] === protocol ? { ...current, [profileId]: previous } : current);
      setError(errorMessage(cause));
    });
  }
  function reasoningFor(client: ClientKind, profile: KeyProfile | undefined, model: string, protocol?: AgyProtocol) {
    const id = profile?.id ?? "";
    const key = effortKey(client, id, model, profile?.gateway, protocol);
    const saved = effortPreferences[key] ?? "default";
    const options = effortOptions(client, profile?.gateway ?? "", model, profile ? effortCatalogs[catalogScope(profile)]?.[model] : undefined);
    return { key, saved, options, value: effectiveEffort(options, saved) };
  }
  const startup = reasoningFor(config.client, selectedProfile, config.model, agyProtocol);
  const startupEffort = startup.value;
  function setStartupEffort(value: Effort) {
    if (!startup.options.levels.includes(value)) return;
    const next = { ...effortPreferences, [startup.key]: value };
    try { window.localStorage.setItem("reasoning.preferences", JSON.stringify(next)); setEffortPreferences(next); }
    catch { setError("无法保存思考强度设置，请重试。"); }
  }

  const matchingHistory = history.filter((entry) => (historyScope === "global" ||
    (entry.client === config.client && (!official || officialHistory(entry))))
    && Boolean(entry.archived) === historyArchived && [entry.title, entry.preview ?? "", entry.workspace, entry.client, clientName[entry.client], entry.model, entry.profile_name, entry.project_path ?? ""].some(
    (value) => value.toLocaleLowerCase().includes(historyQuery.trim().toLocaleLowerCase()),
  ));

  const filteredModels = useMemo(() => {
    const query = modelQuery.trim().toLocaleLowerCase();
    if (!query) return models;
    return models.filter((model) => model.toLocaleLowerCase().includes(query));
  }, [modelQuery, models]);

  const selectedModelOutsideFilter = !!config.model && !filteredModels.includes(config.model);
  const supportsChat = config.client === "codex" && launchScope !== "system" && sessionMode === "new";
  const canStart = !!config.workspace && !isStarting
    && (official ? config.client === "codex" && account.ready
      : launchScope === "system" || (!!selectedProfile && !!config.model));

  const leaveFullscreen = useCallback(() => setTerminalFullscreen(false), []);
  useEffect(() => {
    setSessions(current => {
      let changed = false;
      const next = current.map(tab => {
        const thread = activity.activity.get(tab.id)?.thread_id;
        if (!thread || tab.client !== "codex" || tab.sshHost || tab.thread_id === thread) return tab;
        changed = true;
        return { ...tab, thread_id: thread, ...(tab.thread_id ? { originalHistoryRef: undefined } : {}) };
      });
      return changed ? next : current;
    });
  }, [activity.activity]);

  useEffect(() => {
    if (sessions.length > 0) preserveCorruptTabs.current = false;
    if (preserveCorruptTabs.current) return;
    try { localStorage.setItem(tabsKey, JSON.stringify(snapshotTabs(sessions, pendingTabs, selectedSessionId))); }
    catch { /* Storage may be unavailable; keep live tabs usable. */ }
  }, [sessions, pendingTabs, selectedSessionId]);

  async function reopenTab(tab: SavedTab) {
    if (!tab.ref && !tab.thread) {
      return openHistory("global", tab.workspace, tab.slot >= 0 ? tab : undefined, undefined, "无法唯一确认原对话，请手动选择。未启动任何任务。");
    }
    try {
      const rows = await invoke<LocalConversation[]>("list_all_history");
      const row = resolveTab(tab, rows);
      if (!row) {
        await openHistory("global", tab.workspace, tab.slot >= 0 ? tab : undefined, rows, "无法唯一确认原对话，请手动选择。未启动任何任务。");
        return;
      }
      await startSession("resume", row, false, tab.slot >= 0 ? tab : undefined);
    } catch (cause) { setError(errorMessage(cause)); }
  }

  function prepareWorkspace(workspace: string) {
    setConfig(current => current.workspace === workspace ? current : { ...current, workspace });
    setSelectedHistory(null);
    setSessionMode("new");
    setConfigureChat(true);
    setSetupCollapsed(false);
  }

  function selectSession(id: string) {
    const tab = sessionsRef.current.find(item => item.id === id);
    if (tab && !tab.sshHost && tab.workspace !== config.workspace) prepareWorkspace(tab.workspace);
    currentSessionId.current = id;
    setConfigureChat(false);
    setSelectedSessionId(id);
  }

  function showConversation(id: string, visible: boolean, inlineTerminal = false) {
    if (id !== currentSessionId.current) return;
    setSessions(current => current.map(tab => tab.id === id && tab.client === "codex"
      ? { ...tab, conversation: visible, inlineTerminal: visible && inlineTerminal } : tab));
  }

  useEffect(() => {
    function onKeyDown(event: KeyboardEvent) {
      if (event.isComposing || event.altKey || event.metaKey || !event.ctrlKey) return;
      if (document.querySelector('[role=dialog], .dialog-backdrop')) return;
      const key = event.key.toLowerCase();
      if (!event.shiftKey && key === "k") {
        event.preventDefault();
        event.stopPropagation();
        setTerminalFullscreen(false);
        setPaletteOpen(true);
        return;
      }
      if (event.shiftKey && key === "d") {
        event.preventDefault();
        event.stopPropagation();
        setDiffOpen(open => {
          if (!open) void gitRefreshRef.current();
          return !open;
        });
        return;
      }
      if (event.shiftKey && key === "m") {
        const current = sessionsRef.current.find(tab => tab.id === currentSessionId.current);
        if (!current || current.sshHost || current.client !== "codex" || current.chat) return;
        event.preventDefault();
        event.stopPropagation();
        showConversation(current.id, !current.conversation);
      }
    }
    window.addEventListener("keydown", onKeyDown, true);
    return () => window.removeEventListener("keydown", onKeyDown, true);
  }, []);

  async function openForkForSession(session: Session) {
    if (resolvingFork || session.sshHost) return;
    if (!config.profiles.length) {
      setError("请先在左侧添加调用配置，再换 API 注入上下文。");
      return;
    }
    setResolvingFork(true);
    setError("");
    try {
      const rows = await invoke<LocalConversation[]>("list_all_history");
      const match = resolveTab(bookmark(session), rows ?? []);
      if (!match) {
        setNotice("当前会话尚未保存唯一历史记录，请先完成一轮对话后再换 API 注入上下文。");
        return;
      }
      setForkSource(match);
    } catch (cause) {
      setError(errorMessage(cause));
    } finally {
      setResolvingFork(false);
    }
  }

  async function forkWithTarget(source: LocalConversation, target: ForkTarget) {
    if (starting.current) return;
    if (!agentPermissions) {
      setForkSource(null);
      setShowPermissions(true);
      return;
    }
    setError("");
    setNotice("");
    starting.current = true;
    setIsStarting(true);
    try {
      const reasoning = reasoningFor(source.client, target.profile, target.model, target.agyProtocol);
      const info = await invoke<TerminalInfo>("start_terminal", {
        request: {
          profile_id: target.profile.id,
          client: source.client,
          model: target.model,
          workspace: source.workspace,
          session_mode: "resume",
          history_ref: source.history_ref,
          history_id: source.id,
          confirmed_gateway: target.profile.gateway,
          history_action: "fork",
          permission_mode: agentPermissions[source.client],
          agy_protocol: source.client === "agy" ? target.agyProtocol : undefined,
          reasoning_effort: reasoning.value,
        },
      });
      const session: Session = {
        ...info,
        client: source.client,
        model: target.model,
        effortOptions: reasoning.options,
        profileName: target.profile.name,
        official: false,
        mode: "resume",
        exitCode: pendingExits.current.get(info.id) ?? null,
        originalHistoryRef: info.history_ref,
        forkSourceRef: source.history_ref,
        forkSourceId: source.id,
        forkSourceTitle: source.title,
        forkSourceProfile: source.profile_name || (source.scope === "global" ? "系统全局" : ""),
        tabScope: "workbench",
        profileId: target.profile.id,
        permissions: permissionLabel(source.client, agentPermissions[source.client]),
      };
      setSessions(current => [...current, session]);
      selectSession(info.id);
      setForkSource(null);
      if (session.exitCode === null) {
        setNotice(`已将「${source.title}」上下文注入到 ${target.profile.name} · ${target.model}。`);
      }
    } finally {
      starting.current = false;
      pendingExits.current.clear();
      setIsStarting(false);
    }
  }

  const canReceiveInput = useCallback((id: string) =>
    currentSessionId.current === id && !closing.current.has(id) &&
    sessionsRef.current.some(tab => tab.id === id && tab.exitCode === null && !tab.chat &&
      (!tab.conversation || tab.inlineTerminal)), []);

  useEffect(() => {
    window.localStorage.setItem("launchScope", launchScope);
  }, [launchScope]);

  useEffect(() => {
    if (!isTauri()) {
      setLoaded(true);
      return;
    }
    let cancelled = false;
    invoke<AppStateResponse>("load_app_state")
      .then((response) => {
        if (cancelled) return;
        setConfig({
          ...emptyConfig,
          ...response.config,
          client: official ? "codex" : clients.includes(response.config.client) ? response.config.client : "claude",
        });
        const protocols = (response.config as AppConfig & { agy_protocols?: Record<string, AgyProtocol> }).agy_protocols ?? {};
        setAgyProtocols(protocols);
        const scoped = scopeEffortPreferences(effortPreferences, response.config.profiles, protocols);
        if (JSON.stringify(scoped) !== JSON.stringify(effortPreferences)) {
          setEffortPreferences(scoped);
          try { localStorage.setItem("reasoning.preferences", JSON.stringify(scoped)); }
          catch { setError("无法保存思考强度设置，请重试。"); }
        }
        setConfigPath(response.config_path);
      })
      .catch((cause: unknown) => setError(errorMessage(cause)))
      .finally(() => {
        if (!cancelled) setLoaded(true);
      });
    invoke<RouteConfig[]>("list_routes")
      .then((items) => { if (!cancelled && Array.isArray(items)) setRoutes(items); })
      .catch(() => undefined);
    invoke<VaultSyncStatus>("vault_sync_status")
      .then((status) => { if (!cancelled && status) setVaultSyncStatus(status); })
      .catch(() => undefined);
    return () => {
      cancelled = true;
    };
  }, []);

  useEffect(() => {
    if (!loaded || !isTauri()) return;
    const hasRunningRoute = sessions.some(s => s.exitCode === null && s.profileId?.startsWith("route-"));
    if (!hasRunningRoute) return;
    let cancelled = false;
    const poll = () => {
      invoke<RouteRuntimeStatus>("route_runtime_status")
        .then(status => { if (!cancelled && status) setRouteStatus(status); })
        .catch(() => undefined);
    };
    poll();
    const timer = window.setInterval(poll, 3000);
    return () => { cancelled = true; window.clearInterval(timer); };
  }, [loaded, sessions]);

  useEffect(() => {
    if (!isTauri() || !loaded) return;
    let cancelled = false;
    const unlisteners: Array<() => void> = [];
    listen<TerminalInfo & {client: ClientKind; model: string; scope: string}>("remote-terminal-created", event => {
      const info = event.payload;
      const tabScope: TabScope = info.scope === "system" ? "global" : info.scope === "official" ? "official" : "workbench";
      setSessions(current => current.some(s => s.id === info.id) ? current : [...current, {
        ...info, mode: info.history_ref ? "resume" : "new", originalHistoryRef: info.history_ref,
        tabScope, profileId: tabScope === "global" ? "global" : tabScope === "official" ? officialProfile : undefined,
        exitCode: null, official: info.scope === "official",
        profileName: info.scope === "system" ? "系统 CLI" : info.scope === "official" ? "Codex 官方账号" : "电脑工作台配置",
      }]);
    }).then(unlisten => { if (cancelled) unlisten(); else unlisteners.push(unlisten); });
    listen<TerminalOutput>("terminal-output", (event) => {
      const { session_id, data } = event.payload;
      const bytes = new Uint8Array(data);
      const terminal = terminalRefs.current.get(session_id);
      if (terminal) {
        terminal.write(bytes);
      } else {
        const queue = pendingOutput.current.get(session_id) ?? [];
        queue.push(bytes);
        pendingOutput.current.set(session_id, queue);
      }
    }).then((unlisten) => {
      if (cancelled) unlisten();
      else unlisteners.push(unlisten);
    });
    listen<TerminalExit>("terminal-exit", (event) => {
      const { session_id, exit_code } = event.payload;
      if (starting.current) pendingExits.current.set(session_id, exit_code ?? 1);
      setSessions((current) => current.map((session) => session.id === session_id ? { ...session, exitCode: exit_code ?? 1 } : session));
    }).then((unlisten) => {
      if (cancelled) unlisten();
      else unlisteners.push(unlisten);
    });
    listen<{ session_id: string; error: string }>("terminal-stop-error", (event) => {
      setError(event.payload.error);
    }).then((unlisten) => {
      if (cancelled) unlisten();
      else unlisteners.push(unlisten);
    });
    return () => {
      cancelled = true;
      unlisteners.forEach((unlisten) => unlisten());
    };
  }, [loaded, canReceiveInput]);

  useEffect(() => {
    if (!isNativeTauri() || !loaded) return;
    let cancelled = false;
    let unlisten: (() => void) | undefined;
    let entered: string | undefined;
    getCurrentWebview().onDragDropEvent((event) => {
      if (cancelled) return;
      if (event.payload.type === "enter") entered = currentSessionId.current;
      if (event.payload.type === "leave") entered = undefined;
      if (event.payload.type !== "drop") return;
      const target = entered;
      entered = undefined;
      if (target !== undefined && target !== currentSessionId.current) {
        setNotice("标签已切换，请重新拖入附件。");
        return;
      }
      const { paths } = event.payload;
      if (!paths.length) return;
      const sessionId = currentSessionId.current;
      if (!sessionId) {
        setNotice("请先启动终端，再拖入文件。");
        return;
      }
      const tab = sessionsRef.current.find(t => t.id === sessionId);
      if (tab?.sshHost) {
        setNotice("SSH 终端不能直接使用本机文件路径，请先把文件传到服务器。");
        return;
      }
      if (tab && (tab.chat || tab.conversation)) {
        if (!dropInChat(sessionId, paths)) setNotice("当前对话暂时无法接收附件，请稍后重试。");
        return;
      }
      if (!canReceiveInput(sessionId)) {
        setNotice("请切回运行中的终端，再拖入文件。");
        return;
      }
      const text = `${paths.map(shellQuotePowerShell).join(" ")} `;
      invoke("write_terminal", {
        sessionId,
        data: Array.from(new TextEncoder().encode(text)),
      })
        .then(() => setNotice(`已将 ${paths.length} 个路径插入当前终端。`))
        .catch((cause: unknown) => setError(errorMessage(cause)));
    }).then((remove) => {
      if (cancelled) remove();
      else unlisten = remove;
    }).catch((cause: unknown) => setError(errorMessage(cause)));
    return () => {
      cancelled = true;
      unlisten?.();
    };
  }, [loaded]);

  const refreshUsage = useCallback(async () => {
    if (!isTauri() || usageBusy.current) return;
    usageBusy.current = true;
    setIsLoadingUsage(true);
    try {
      setUsage(await invoke<UsageSnapshot>("usage_snapshot"));
      setUsageError("");
    } catch {
      setUsageError("用量读取失败；保留上次结果");
    } finally {
      usageBusy.current = false;
      setIsLoadingUsage(false);
    }
  }, []);

  useEffect(() => {
    if (!loaded || !isTauri()) return;
    void refreshUsage();
    const timer = window.setInterval(() => void refreshUsage(), 10000);
    return () => window.clearInterval(timer);
  }, [loaded, refreshUsage]);

  useEffect(() => {
    if (!loaded || !isTauri()) return;
    const timer = window.setTimeout(() => {
      invoke("save_preferences", {
        request: { client: config.client, model: config.model, workspace: config.workspace },
      }).catch((cause: unknown) => setError(errorMessage(cause)));
    }, 250);
    return () => window.clearTimeout(timer);
  }, [config.client, config.model, config.workspace, loaded]);

  useEffect(() => {
    if (!loaded || launchScope !== "workbench" || !selectedProfile || !isTauri()) {
      setModels([]);
      setIsLoadingModels(false);
      setModelLoadError(""); setCatalogNotice("");
      return;
    }
    const added = addedCatalog.current;
    if (added?.id === selectedProfile.id && added.reload === modelReload) {
      setModels(added.catalog.models);
      rememberEfforts(selectedProfile, added.catalog);
      setCatalogNotice(added.catalog.catalog_notice ?? "");
      setModelLoadError("");
      setIsLoadingModels(false);
      return;
    }
    let cancelled = false;
    setIsLoadingModels(true);
    setModelLoadError(""); setCatalogNotice("");
    invoke<ModelCatalog>("models_for_profile", { profileId: selectedProfile.id })
      .then((catalog) => {
        if (cancelled) return;
        const items = catalog.models;
        rememberEfforts(selectedProfile, catalog);
        setCatalogNotice(catalog.catalog_notice ?? "");
        setModels((previous) => items.length ? items : previous);
        setConfig((current) => ({
          ...current,
          model: current.model || items[0] || "",
        }));
      })
      .catch((cause: unknown) => {
        if (!cancelled) {
          setModelLoadError(errorMessage(cause));
        }
      })
      .finally(() => {
        if (!cancelled) setIsLoadingModels(false);
      });
    return () => {
      cancelled = true;
    };
  }, [launchScope, loaded, selectedProfile?.id, selectedProfile?.gateway, selectedProfile?.model_catalog_url, modelReload]);

  const registerTerminal = useCallback((id: string, terminal: Terminal) => {
    terminalRefs.current.set(id, terminal);
    const queued = pendingOutput.current.get(id) ?? [];
    queued.forEach((chunk) => terminal.write(chunk));
    pendingOutput.current.delete(id);
  }, []);

  const unregisterTerminal = useCallback((id: string, terminal: Terminal) => {
    if (terminalRefs.current.get(id) === terminal) terminalRefs.current.delete(id);
  }, []);

  async function selectProfile(profile: KeyProfile) {
    setLaunchScope("workbench");
    setConfigureChat(true);
    if (profile.id === config.selected_profile_id) return;
    setError("");
    setModelQuery("");
    setModels([]);
    setModelLoadError(""); setCatalogNotice("");
    setConfig((current) => ({ ...current, selected_profile_id: profile.id, model: "" }));
    try {
      await invoke("select_profile", { profileId: profile.id });
    } catch (cause) {
      setError(errorMessage(cause));
    }
  }

  async function chooseWorkspace() {
    if (!isTauri()) return;
    const result = await open({ directory: true, multiple: false, title: "选择项目工作目录" });
    if (typeof result === "string") prepareWorkspace(result);
  }

  async function startSession(mode: SessionMode = sessionMode, original?: LocalConversation, chat = false, saved?: SavedTab) {
    if (starting.current) return;
    if (chat && (!supportsChat || mode !== "new" || original)) return;
    if (!original && !canStart) return;
    if (!original && launchScope === "system") {
      return startGlobalSession(config.client);
    }
    const useOfficial = original ? officialHistory(original) : official;
    if (!original && useOfficial && mode !== "new") return;
    if (!original && !useOfficial && (!selectedProfile || !config.model || !config.workspace)) return;
    const source = original ?? (mode === "resume" ? selectedHistory : null);
    if (mode === "resume" && !source) return openHistory();
    if (!original && source && !window.confirm(
      "从「" + source.title + "」创建分支？\n调用配置：" + selectedProfile?.name +
      "\n网关：" + selectedProfile?.gateway + "\n模型：" + config.model +
      "\n历史上下文会发往该网关，原对话保留。"
    )) return;
    const client = source?.client ?? config.client;
    const model = useOfficial ? original?.model || "官方默认" : original ? (original.configured_model || original.model) : config.model;
    const profileName = useOfficial ? "Codex 官方账号" : original
      ? (original.scope === "global" ? "系统 CLI" : config.profiles.find((profile) => profile.id === original.profile_id)?.name ?? original.profile_name)
      : selectedProfile?.name ?? "";
    const previous = saved ?? (original && pendingTabs.find(tab => matchesTab(tab, original)));
    const existing = original && sessionsRef.current.find(session => !session.sshHost && session.exitCode === null &&
      (session.originalHistoryRef === original.history_ref || matchesTab(bookmark(session), original)));
    if (existing) {
      const closingSession = closing.current.get(existing.id);
      if (!closingSession) {
        selectSession(existing.id);
        if (previous) setPendingTabs(tabs => tabs.filter(tab => tab.slot !== previous.slot));
        setError("");
        setNotice("已切回正在运行的对话。");
        return;
      }
      if (!await closingSession || starting.current) return;
    }
    if (original?.scope !== "global" && !agentPermissions) {
      setShowPermissions(true);
      return;
    }
    setError("");
    setNotice("");
    starting.current = true;
    setIsStarting(true);
    try {
      const reasoning = reasoningFor(client, original ? config.profiles.find(p => p.id === original.profile_id) : selectedProfile,
        model, original ? original.agy_protocol : agyProtocol);
      const info = await invoke<TerminalInfo>("start_terminal", {
        request: {
          profile_id: useOfficial ? officialProfile : original ? "" : selectedProfile?.id,
          client,
          model: useOfficial || original ? "" : model,
          workspace: original?.workspace ?? config.workspace,
          session_mode: mode,
          ...(chat ? { chat: true } : {}),
          history_ref: source?.history_ref,
          history_id: source?.id,
          confirmed_gateway: source && !original ? selectedProfile?.gateway : undefined,
          history_action: original ? "original" : source ? "fork" : undefined,
          permission_mode: agentPermissions?.[client] ?? "restricted",
          agy_protocol: client === "agy" ? (original ? original.agy_protocol : agyProtocol) : undefined,
          reasoning_effort: useOfficial || original?.scope === "global" ? "default" : reasoning.value,
        },
      });
      if (chat && info.chat !== true) throw new Error("工作台未确认图形对话，请检查版本。");
      const tabScope: TabScope = useOfficial ? "official" : original ? tabScopeOf(original) : "workbench";
      const session: Session = {
        ...info,
        client,
        model,
        effortOptions: useOfficial || original?.scope === "global" ? undefined : reasoning.options,
        profileName,
        official: useOfficial,
        mode,
        exitCode: pendingExits.current.get(info.id) ?? null,
        originalHistoryRef: original?.history_ref ?? info.history_ref,
        forkSourceRef: original ? original.fork_source_ref : source?.history_ref,
        forkSourceId: original ? original.fork_source_id : source?.id,
        forkSourceTitle: original ? original.fork_source_title : source?.title,
        forkSourceProfile: original ? original.fork_source_profile : (source ? (source.profile_name || (source.scope === "global" ? "系统全局" : "")) : undefined),
        tabScope,
        profileId: useOfficial ? officialProfile : tabScope === "global" ? "global" : original?.profile_id ?? selectedProfile?.id,
        ...(original && { thread_id: original.id }),
        restoredSlot: previous?.slot,
        customTitle: previous?.customTitle ?? (original?.custom_title ? original.title : undefined),
        autoTitle: original && !original.custom_title ? original.title : undefined,
        permissions: original?.scope === "global" ? "系统 CLI 权限" : permissionLabel(client, agentPermissions![client]),
      };
      setSessions(current => insertRestored(current, session));
      if (previous && session.exitCode === null) setPendingTabs(tabs => tabs.filter(tab => tab.slot !== previous.slot));
      if (original) prepareWorkspace(original.workspace);
      selectSession(info.id);
      if (session.exitCode === null) setNotice(source
        ? original ? `已用原配置恢复「${source.title}」。` : `已从「${source.title}」创建分支。`
        : chat ? "已新建 Codex 图形对话。" : `${clientName[client]} 已在独立终端中启动。`);
      if (source && !original) {
        setSelectedHistory(null);
        setSessionMode("new");
      }
    } catch (cause) {
      setError(errorMessage(cause));
    } finally {
      starting.current = false;
      pendingExits.current.clear();
      setIsStarting(false);
    }
  }

  async function copyResumeCommand(session: Session) {
    const id = session.id;
    if (copyingResume || currentSessionId.current !== id || closing.current.has(id)) return;
    setError("");
    setCopyingResume(true);
    try {
      const command = await invoke<string>("codex_resume_command", { sessionId: id });
      if (currentSessionId.current !== id || closing.current.has(id) ||
          !sessionsRef.current.some(tab => tab.id === id && tab.exitCode === null)) return;
      if (!command) throw new Error("未能确认当前会话。");
      await navigator.clipboard.writeText(command);
      setNotice("已复制 PowerShell 接续命令。请结束本轮并关闭原标签，再在本机 PowerShell 粘贴运行。");
    } catch (cause) {
      if (currentSessionId.current === id) setError(typeof cause === "string" ? cause : "复制失败，请检查剪贴板权限后重试。");
    } finally {
      setCopyingResume(false);
    }
  }

  async function resumeInTerminal(session: Session, threadId: string, revision: string) {
    if (starting.current || closing.current.has(session.id) || currentSessionId.current !== session.id) return;
    if (!window.confirm("在终端接续这条对话？\n将关闭当前图形对话进程，按原配置在同一标签恢复已保存的历史。之后仍可切到「对话」查看排版和发送消息，审批在原终端内处理。")) return;
    setError("");
    setNotice("正在核对原会话并启动终端…");
    starting.current = true;
    setIsStarting(true);
    setClosingIds(ids => [...ids, session.id]);
    try {
      const info = await invoke<TerminalInfo>("resume_chat_in_terminal", { sessionId: session.id, threadId, revision });
      if (!info.id || info.chat !== false || !info.history_ref) throw new Error("无法确认终端状态，请先检查运行列表。");
      const next: Session = {
        ...session, ...info, mode: "resume", originalHistoryRef: info.history_ref, thread_id: threadId,
        exitCode: pendingExits.current.get(info.id) ?? null,
      };
      setSessions(current => current.map(tab => tab.id === session.id ? next : tab));
      if (currentSessionId.current === session.id) selectSession(info.id);
      setNotice("已在原标签启动终端，请核对恢复的对话。");
    } catch (cause) {
      setNotice("");
      setError(errorMessage(cause));
    } finally {
      setClosingIds(ids => ids.filter(id => id !== session.id));
      starting.current = false;
      pendingExits.current.clear();
      setIsStarting(false);
    }
  }

  function configureSSH() {
    setSSHError("");
    setSSHLaunch({
      alias: activeSession?.sshHost ?? "",
      project: activeSession?.sshProject ?? "~",
      client: activeSession?.sshHost ? activeSession.client : config.client,
    });
  }

  async function startSSHSession(event: FormEvent) {
    event.preventDefault();
    if (!sshLaunch || starting.current) return;
    const { project, client } = sshLaunch;
    const alias = sshLaunch.alias.trim();
    starting.current = true;
    setIsStarting(true);
    setSSHError("");
    try {
      const info = await invoke<TerminalInfo>("start_ssh_terminal", { alias, project, client });
      const session: Session = {
        ...info, client, sshHost: alias, sshProject: project, profileName: `SSH · ${alias}`, model: "远端配置",
        mode: "new", permissions: "远端系统 CLI", exitCode: pendingExits.current.get(info.id) ?? null,
      };
      setSessions(current => [...current, session]);
      selectSession(info.id);
      setSSHLaunch(undefined);
      setError("");
      setNotice(`正在连接 ${alias}，请在终端核对主机身份。`);
    } catch (cause) {
      setSSHError(errorMessage(cause));
    } finally {
      starting.current = false;
      pendingExits.current.clear();
      setIsStarting(false);
    }
  }

  async function startGlobalSession(client: ClientKind) {
    if (starting.current || !config.workspace) return;
    setError("");
    setNotice("");
    starting.current = true;
    setIsStarting(true);
    try {
      const info = await invoke<TerminalInfo>("start_global_terminal", {
        client,
        workspace: config.workspace,
      });
      const session: Session = {
        ...info,
        client,
        model: "系统配置",
        profileName: "系统全局",
        tabScope: "global",
        profileId: "global",
        mode: "new",
        exitCode: pendingExits.current.get(info.id) ?? null,
        permissions: "系统 CLI 权限",
      };
      setSessions((current) => [...current, session]);
      selectSession(info.id);
      if (session.exitCode === null) setNotice(`已启动系统全局 ${clientName[client]}；沿用系统配置，不会修改工作台配置。`);
    } catch (cause) {
      setError(errorMessage(cause));
    } finally {
      starting.current = false;
      pendingExits.current.clear();
      setIsStarting(false);
    }
  }

  async function openHistory(scope: "workspace" | "global" = "workspace", directory?: string, tab?: SavedTab, existing?: LocalConversation[], notice = "") {
    if (scope === "workspace" && !config.workspace.trim()) { setError("请先选择项目目录。"); return; }
    setHistoryScope(scope);
    setHistoryTab(tab);
    setHistoryNotice(notice);
    setHistoryByDirectory(false);
    setArchivedProjects(false);
    setHistoryView("recent");
    setHistoryArchived(false);
    setHistoryQuery("");
    setHistoryOpen(true);
    setHistoryLoading(true);
    setHistoryError("");
    try {
      const rows = existing ?? (scope === "global"
        ? await invoke<LocalConversation[]>("list_all_history")
        : await invoke<LocalConversation[]>("list_history", { workspace: config.workspace }));
      setHistory(directory ? (rows ?? []).filter(row => sameWorkspacePath(row.workspace, directory)) : (rows ?? []));
      setHistoryProjects(scope === "global" ? (await invoke<HistoryProject[]>("list_history_projects")) ?? [] : []);
    } catch (cause) {
      setHistoryError(errorMessage(cause));
    } finally {
      setHistoryLoading(false);
    }
  }

  async function restoreRecentInProject() {
    if (isStarting || !config.workspace.trim()) { setError("请先选择项目目录。"); return; }
    try {
      const rows = await invoke<LocalConversation[]>("list_history", { workspace: config.workspace });
      const latest = rows.find((entry) => entry.client === config.client && !entry.archived && (!official || officialHistory(entry)));
      if (!latest) { setError(official ? "当前项目暂无 Codex 官方账号对话可恢复。" : "当前项目暂无该客户端的对话可恢复。"); return; }
      await startSession("resume", latest);
    } catch (cause) {
      setError(errorMessage(cause));
    }
  }

  async function archiveHistory(entry: LocalConversation) {
    if (historyArchiveBusy) return;
    setHistoryArchiveBusy(entry.history_ref);
    try {
      await invoke("set_history_archived", { historyRef: entry.history_ref, historyId: entry.id, client: entry.client, archived: !entry.archived });
      setHistory((rows) => rows.map((row) => row.history_ref === entry.history_ref ? { ...row, archived: !entry.archived } : row));
      setHistoryVersion((v) => v + 1);
      setNotice(entry.archived ? "已取消归档。" : "已归档；可在「已归档」中查找和取消归档。");
    } catch (cause) { setHistoryError(errorMessage(cause)); }
    finally { setHistoryArchiveBusy(""); }
  }

  async function renameHistory(entry: LocalConversation) {
    const title = window.prompt("重命名对话", entry.title)?.trim();
    if (!title || title === entry.title) return;
    try {
      await invoke("rename_history", { historyRef: entry.history_ref, title });
      setHistory((rows) => rows.map((row) => row.history_ref === entry.history_ref ? { ...row, title, custom_title: true } : row));
      setPendingTabs(tabs => tabs.map(tab => matchesTab(tab, entry) ? { ...tab, customTitle: title } : tab));
      setSessions(tabs => tabs.map(tab => matchesTab(bookmark(tab), entry) ? { ...tab, customTitle: title } : tab));
      setHistoryVersion((v) => v + 1);
    } catch (cause) { setHistoryError(errorMessage(cause)); }
  }

  async function assignHistoryProject(entry: LocalConversation, projectId: string) {
    try {
      await invoke("assign_history_project", { historyRef: entry.history_ref, projectId: projectId || null });
      const project = historyProjects.find((item) => item.id === projectId);
      setHistory((rows) => rows.map((row) => row.history_ref === entry.history_ref ? { ...row, project_id: projectId || undefined, project_path: project ? project.name : undefined } : row));
      setHistoryVersion((v) => v + 1);
    } catch (cause) { setHistoryError(errorMessage(cause)); }
  }

  async function createHistoryProject(parentId?: string) {
    const name = window.prompt(parentId ? "新建子项目" : "新建项目")?.trim();
    if (!name) return;
    try {
      const project = await invoke<HistoryProject>("create_history_project", { name, parentId: parentId ?? null });
      setHistoryProjects((items) => [...items, project]);
    } catch (cause) { setHistoryError(errorMessage(cause)); }
  }

  async function changeProject(project: HistoryProject, action: "archive" | "delete") {
    if (historyArchiveBusy) return;
    if (action === "delete" && !window.confirm(`删除分类“${project.name}”？其中的对话将转入「未分类」。`)) return;
    setHistoryArchiveBusy(project.id);
    try {
      if (action === "delete") {
        await invoke("delete_history_project", { projectId: project.id });
        setHistory((items) => items.map((row) => row.project_id === project.id ? { ...row, project_id: undefined, project_path: undefined } : row));
        setHistoryVersion((v) => v + 1);
      } else {
        await invoke("set_history_project_archived", { projectId: project.id, archived: !project.archived });
      }
      setHistoryProjects(await invoke<HistoryProject[]>("list_history_projects"));
    } catch (cause) { setHistoryError(errorMessage(cause)); }
    finally { setHistoryArchiveBusy(""); }
  }

  function closeHistoryDialog() {
    setHistoryOpen(false);
    setHistoryTab(undefined);
    setHistoryNotice("");
  }

  function selectHistory(entry: LocalConversation) {
    const pendingTab = historyTab;
    closeHistoryDialog();
    if (historyScope === "global" || official) {
      const slot = pendingTab && sameWorkspacePath(pendingTab.workspace, entry.workspace) && pendingTab.client === entry.client
        && (!pendingTab.scope || pendingTab.scope === tabScopeOf(entry))
        && (!pendingTab.profileId || pendingTab.profileId === entry.profile_id) ? pendingTab : undefined;
      void startSession("resume", entry, false, slot);
      return;
    }
    setSelectedHistory(entry);
    setSessionMode("resume");
    setConfig((current) => ({ ...current, client: entry.client }));
  }

  function selectClient(client: ClientKind) {
    if (official && client !== "codex") setLaunchScope("workbench");
    if (selectedHistory && selectedHistory.client !== client) {
      setSelectedHistory(null);
      setSessionMode("new");
    }
    setConfig((current) => ({ ...current, client }));
  }

  function selectOfficial() {
    setSelectedHistory(null);
    setSessionMode("new");
    selectClient("codex");
    setLaunchScope("official");
    setShowProfileDialog(false);
    setError("");
    setNotice("");
  }

  async function closeSession(session: Session) {
    if (closing.current.has(session.id)) return;
    setError("");
    setClosingIds((ids) => [...ids, session.id]);
    const completion = (async () => {
      try {
        if (isTauri() && (session.exitCode === null || session.chat)) {
          await invoke("stop_terminal", { sessionId: session.id });
        }
        const closingWasSelected = currentSessionId.current === session.id;
        setSessions((current) => current.filter((item) => item.id !== session.id));
        if (closingWasSelected) {
          const remaining = sessionsRef.current.filter((item) => item.id !== session.id);
          selectSession(remaining[remaining.length - 1]?.id ?? "");
        }
        pendingOutput.current.delete(session.id);
        return true;
      } catch (cause) {
        setError("关闭终端失败：" + errorMessage(cause));
        return false;
      }
    })();
    closing.current.set(session.id, completion);
    await completion;
    closing.current.delete(session.id);
    setClosingIds((ids) => ids.filter((id) => id !== session.id));
  }

  function jumpToForkSource(ref?: string, id?: string) {
    const live = sessionsRef.current.find(s =>
      (ref && s.originalHistoryRef === ref) || (id && s.thread_id === id)
    );
    if (live) { selectSession(live.id); return; }
    const pending = pendingTabs.find(t => (ref && t.ref === ref) || (id && t.thread === id));
    if (pending) { void reopenTab(pending); return; }
    invoke<LocalConversation[]>("list_all_history")
      .then(rows => {
        const match = (rows ?? []).find(r => (ref && r.history_ref === ref) || (id && r.id === id));
        if (match) void startSession("resume", match);
        else setNotice("未在本地历史中找到源对话，可能已归档或删除。");
      })
      .catch(cause => setError(errorMessage(cause)));
  }

  async function removeProfile(profile: KeyProfile) {
    if (!window.confirm(`删除“${profile.name}”及其本机调用 Key？`)) return;
    setError("");
    try {
      await invoke("remove_profile", { profileId: profile.id });
      const remaining = config.profiles.filter((item) => item.id !== profile.id);
      setConfig((current) => ({
        ...current,
        profiles: remaining,
        selected_profile_id: current.selected_profile_id === profile.id ? (remaining[0]?.id ?? "") : current.selected_profile_id,
        model: current.selected_profile_id === profile.id ? "" : current.model,
      }));
      setNotice("已删除本机 Key 配置。");
    } catch (cause) {
      setError(errorMessage(cause));
    }
  }

  const setupHidden = !!activeSession && (activeSession.chat ? !configureChat : setupCollapsed);
  const activeDot = activeSession ? sessionDotKind(activeSession.exitCode, activity.activity.get(activeSession.id), activity.unread.has(activeSession.id)) : null;

  return (
    <div className={`app-shell ${terminalFullscreen ? "terminal-fullscreen" : ""}`}>
      <header className="topbar">
        <div className="brand-lockup">
          <div className="brand-mark"><Activity size={15} strokeWidth={2.1} /></div>
          <div className="brand-name">Agent Workbench</div>
          <span className="topbar-context">{activeSession?.sshHost ? `SSH · ${activeSession.sshHost}` : "本机工作区"}</span>
        </div>
        <div className="topbar-status">
          <AppearancePicker value={appearance.mode} change={appearance.changeMode} />
          <WorkbenchUpdate setupClients={setupClients} running={sessions.filter((session) => session.exitCode === null).length} />
        </div>
      </header>

      <div className="app-body">
        <aside className="sidebar">
          <ProjectNavigator workspace={config.workspace} sessions={sessions} selected={selectedSessionId} pending={pendingTabs}
            profiles={config.profiles} busy={isStarting} activity={activity.activity} unread={activity.unread}
            historyVersion={historyVersion}
            choose={chooseWorkspace} select={selectSession} prepare={prepareWorkspace} reopen={reopenTab}
            onHistoryLoaded={(rows) => {
              setSessions(current => {
                let changed = false;
                const next = current.map(tab => {
                  if (tab.customTitle || tab.sshHost) return tab;
                  const match = resolveTab(bookmark(tab), rows);
                  if (!match?.title || match.title === tab.autoTitle) return tab;
                  changed = true;
                  return { ...tab, autoTitle: match.title };
                });
                return changed ? next : current;
              });
            }}
            onForkHistory={(entry) => setForkSource(entry)}
            onOpenPalette={() => { leaveFullscreen(); setPaletteOpen(true); }} clear={() => { preserveCorruptTabs.current = false; setPendingTabs([]); }} />
          <div className="sidebar-heading">
            <div>
              <h2>调用配置</h2>
            </div>
            <button type="button" className="sidebar-route-btn" title="积木式编排多个 API 的模型白名单、优先级与自动回退"
              onClick={() => { setEditingRouteId(undefined); setRouteComposerOpen(true); }}>
              <Layers size={12} />编排
            </button>
            <button className="icon-button sidebar-add" title="添加调用配置" onClick={() => setShowProfileDialog(true)}>
              <Plus size={16} />
            </button>
          </div>

          <div className="profile-list">
            {config.profiles.map((profile) => (
              <div key={profile.id} className={`profile-row ${launchScope === "workbench" && profile.id === config.selected_profile_id ? "selected" : ""}`}>
                <button className="profile-select" onClick={() => selectProfile(profile)}>
                  <span className="profile-indicator"><KeyRound size={14} /></span>
                  <span className="profile-copy">
                    <strong>{profile.name}</strong>
                    <small>{gatewayLabel(profile.gateway)}</small>
                  </span>
                  {launchScope === "workbench" && profile.id === config.selected_profile_id && <Check size={14} className="profile-check" />}
                </button>
                <button className="icon-button" title={`连接设置 ${profile.name}`} onClick={() => setEditingConnection(profile)}><Settings2 size={13} /></button>
                <button className="profile-remove" title={`删除 ${profile.name}`} onClick={() => removeProfile(profile)}>
                  <Trash2 size={13} />
                </button>
              </div>
            ))}
            {routes.length > 0 && <div className="route-subhead">路由方案</div>}
            {routes.map((route) => {
              const virtualProfile: KeyProfile = { id: route.id, name: route.name, gateway: `route://${route.id}` };
              const nodeCount = route.rules.reduce((sum, r) => sum + r.nodes.length, 0);
              return (
                <div key={route.id} className={`profile-row ${launchScope === "workbench" && route.id === config.selected_profile_id ? "selected" : ""}`}>
                  <button className="profile-select" onClick={() => selectProfile(virtualProfile)}>
                    <span className="profile-indicator"><Layers size={14} /></span>
                    <span className="profile-copy">
                      <strong>{route.name}</strong>
                      <small>本地路由 · {nodeCount} 节点</small>
                    </span>
                    {launchScope === "workbench" && route.id === config.selected_profile_id && <Check size={14} className="profile-check" />}
                  </button>
                  <button className="icon-button" title={`编辑路由积木 ${route.name}`} onClick={() => { setEditingRouteId(route.id); setRouteComposerOpen(true); }}>
                    <SlidersHorizontal size={13} />
                  </button>
                </div>
              );
            })}
            {!config.profiles.length && (
              <button className="empty-profile" onClick={() => setShowProfileDialog(true)}>
                <KeyRound size={17} />
                <span>添加本机调用 Key</span>
                <Plus size={15} />
              </button>
            )}
          </div>

          <div className="sidebar-bottom">
            <button className="sidebar-link sidebar-sync-btn" onClick={() => setVaultSyncOpen(true)}>
              <span><Cloud size={13} />多端加密同步</span>
              {vaultSyncStatus?.connected && (
                <span className="sync-pill">
                  {vaultSyncStatus.provider === "github_gist" ? `@${vaultSyncStatus.github_login}` : "WebDAV"}
                </span>
              )}
            </button>
            <button className="sidebar-link" onClick={() => setShowPermissions(true)}>权限设置</button>
            <button className="sidebar-link" onClick={() => setShowTools(true)}>工具与插件</button>
            <button className="sidebar-link" onClick={() => void openHistory("global")}>恢复最近对话</button>
            <button className="sidebar-link" onClick={() => setShowSSHConnection(true)}>手机连接</button>
            <button className="sidebar-link" disabled={isStarting} onClick={configureSSH}>在 SSH 服务器运行</button>
            <div className="security-note"><span className="security-dot" />网关密钥保存在 Windows 凭据管理器</div>

          </div>
        </aside>

        <main className="main-pane">
          <section className="setup-panel" hidden={setupHidden}>
            <div className="section-heading">
              <div>
                <h1>{activeSession?.sshHost ? "在本机新建任务" : "启动工作会话"}</h1>
              </div>
              <div className="profile-current">
                <span>新任务使用</span>
                <strong>{official ? "Codex 官方账号" : launchScope === "system" ? "系统配置" : (selectedProfile?.name ?? "尚未配置")}</strong>
              </div>
            </div>

            <div className={`setup-grid ${launchScope === "system" ? "system-scope" : ""}`}>
              <div className="field client-field">
                <label>客户端</label>
                <ClientPicker client={config.client} select={selectClient} />
              </div>

              <div className="field scope-field">
                <label>启动方式</label>
                <div className="segmented-control" role="group" aria-label="选择启动方式">
                  <button aria-pressed={launchScope === "workbench"} onClick={() => setLaunchScope("workbench")}>工作台配置</button>
                  {config.client === "codex" && <button aria-pressed={official} onClick={selectOfficial}>官方账号</button>}
                  <button aria-pressed={launchScope === "system"} onClick={() => { setSelectedHistory(null); setSessionMode("new"); setLaunchScope("system"); }}>系统 CLI</button>
                </div>
              </div>

              <div className="field workspace-field">
                <label htmlFor="workspace">项目目录</label>
                <div className="path-control">
                  <input id="workspace" value={config.workspace} onChange={(event) => {
                    const workspace = event.currentTarget.value;
                    setConfig((current) => ({ ...current, workspace }));
                    if (selectedHistory && selectedHistory.workspace !== workspace) {
                      setSelectedHistory(null);
                      setSessionMode("new");
                    }
                  }} placeholder="选择或输入项目目录" />
                  <button className="browse-button" onClick={chooseWorkspace} title="浏览项目目录"><FolderOpen size={16} /><span>浏览</span></button>
                </div>
              </div>

              {launchScope === "workbench" && (
                <div className="field model-field">
                  <label htmlFor="model-query">模型 <span>{models.length ? `${models.length} 个可用` : ""}</span></label>
                  <div className="model-picker">
                    <div className="search-box">
                      <Search size={14} />
                      <input id="model-query" value={modelQuery} onChange={(event) => setModelQuery(event.currentTarget.value)} placeholder="搜索模型" />
                    </div>
                    <div className="model-select-wrap">
                      <select aria-label="选择模型" value={config.model} onChange={(event) => {
                        const model = event.currentTarget.value;
                        setConfig((current) => ({ ...current, model }));
                      }} disabled={!selectedProfile || isLoadingModels || !filteredModels.length}>
                        {isLoadingModels && <option value="">正在读取模型…</option>}
                        {!isLoadingModels && !selectedProfile && <option value="">先添加调用配置</option>}
                        {!isLoadingModels && selectedProfile && !models.length && !config.model && <option value="">{modelLoadError ? "模型列表读取失败" : "网关未返回可用模型"}</option>}
                        {!isLoadingModels && models.length > 0 && !filteredModels.length && <option value="" disabled>没有匹配模型</option>}
                        {selectedModelOutsideFilter && <option value={config.model}>{config.model}（{models.includes(config.model) ? "当前" : "已保存"}）</option>}
                        {filteredModels.map((model) => <option key={model} value={model}>{model}</option>)}
                      </select>
                      <ChevronDown size={14} className="select-chevron" />
                    </div>
                    <button className="model-refresh" aria-label="刷新模型列表" title="刷新模型列表" onClick={() => setModelReload((value) => value + 1)} disabled={!selectedProfile || isLoadingModels}>
                      <RefreshCw size={14} className={isLoadingModels ? "spinning" : ""} />
                    </button>
                  </div>
                  {modelLoadError && <span className="model-load-error" role="status">模型列表读取失败：{modelLoadError}</span>}
                  {catalogNotice && <span className="model-load-note" role="status">{catalogNotice}</span>}
                  {!catalogNotice && !modelLoadError && !isLoadingModels && selectedProfile && !models.length && <span className="model-load-note">网关未返回可用模型</span>}
                </div>
              )}

              {official && <OfficialCodexField account={account} running={sessions.some(s => s.official && s.exitCode === null)} />}
              {launchScope !== "system" && (
                <div className="field mode-field">
                  <label>项目历史</label>
                  {selectedHistory ? <button className="secondary-button branch-clear" title={selectedHistory.title}
                    onClick={() => { setSelectedHistory(null); setSessionMode("new"); }}>
                    <span>分支 · {selectedHistory.title}</span><X size={14}/>取消
                  </button> : <div className="segmented-control history-shortcuts">
                    <button disabled={isStarting || !config.workspace.trim() || (official && !account.ready)}
                      title="使用原配置接续本项目该客户端的最近对话" onClick={() => void restoreRecentInProject()}>继续最近</button>
                    <button disabled={isStarting || !config.workspace.trim() || (official && !account.ready)}
                      onClick={() => void openHistory("workspace")}>{official ? "选择历史" : "创建分支"}</button>
                  </div>}
                </div>
              )}

              <div className="chat-launch">
                <button className={supportsChat ? "secondary-button" : "launch-button"}
                  title={supportsChat ? "启动 Codex 终端" : undefined} aria-label={supportsChat ? "启动" : undefined}
                  disabled={!canStart} onClick={() => startSession()}>
                  {supportsChat ? <TerminalSquare size={16} /> : <>
                    <Zap size={16} fill="currentColor" />
                    {isStarting ? "正在启动" : sessionMode === "resume" && launchScope === "workbench" ? "启动分支" : "启动"}
                  </>}
                </button>
                {supportsChat && <button className="launch-button" disabled={!canStart} onClick={() => startSession("new", undefined, true)}>
                  <MessageSquare size={15} />图形对话
                </button>}
              </div>
            </div>
            {launchScope === "workbench" && <details className="advanced-launch">
              <summary>更多启动设置{config.client === "agy" && (agyProtocol === "genai" ? " · Gemini GenerateContent" : " · OpenAI Chat Completions")} · 思考强度 {startupEffort === "default" ? "客户端默认" : startupEffort}</summary>
              <div className="advanced-fields">
                <div>
                  <div className="manual-model">
                    <label htmlFor="manual-model-id">模型 ID（可手动填写）</label>
                    <input id="manual-model-id" value={config.model} maxLength={250} disabled={!selectedProfile} placeholder="输入网关支持的模型 ID" onChange={(event) => {
                      const model = event.currentTarget.value.trim();
                      setConfig((current) => ({ ...current, model }));
                    }} />
                  </div>
                  {config.client === "agy" ? <label className="manual-model">调用协议
                    <select value={agyProtocol} disabled={!selectedProfile}
                      onChange={event => setProtocol(event.target.value === "genai" ? "genai" : "openai")}>
                      <option value="openai">OpenAI Chat Completions</option>
                      <option value="genai">Gemini GenerateContent</option>
                    </select>
                  </label> : <small>{config.client === "codex" ? "Codex 使用 Responses 接口。" : "Claude 使用 Messages 接口。"}</small>}
                </div>
                <ReasoningSlider value={startup.saved} options={startup.options} onChange={setStartupEffort} label="启动默认思考强度" />
              </div>
            </details>}
            <div className="setup-footnote">
              <span><CircleHelp size={13} />{official ? "工作台独立保存登录。图形对话使用官方默认模型，终端可用 /model 切换。" : launchScope === "system" ? "沿用系统已有命令、Key 和配置" : supportsChat ? "图形对话可直接发送、停止和审批。也可用旁边的终端按钮启动。" : "每个标签使用独立终端进程"}</span>
              {launchScope === "workbench" && selectedProfile && <span className="gateway-address">{selectedProfile.gateway}</span>}
            </div>
          </section>

          <section className="terminal-panel">
            <div className="terminal-toolbar">
              <div className="terminal-heading">
                {activeDot ? <i className={`session-dot ${activeDot}`} aria-hidden="true" /> : (activeSession?.chat ? <MessageSquare size={15} /> : <TerminalSquare size={15} />)}
                <strong>{activeSession ? (activeSession.customTitle ?? activeSession.autoTitle ?? (activeSession.chat ? "图形对话" : `${clientName[activeSession.client]} · ${pathBasename(activeSession.workspace)}`)) : "终端工作区"}</strong>
                {activeSession?.forkSourceTitle && (
                  <button
                    type="button"
                    className="fork-origin-chip"
                    title={`分支自「${activeSession.forkSourceTitle}」${activeSession.forkSourceProfile && activeSession.forkSourceProfile !== activeSession.profileName ? `（${activeSession.forkSourceProfile} → ${activeSession.profileName}）` : ""}\n点击跳转到源对话`}
                    onClick={() => jumpToForkSource(activeSession.forkSourceRef, activeSession.forkSourceId)}
                  >
                    <CornerDownRight size={11} />
                    <span>{activeSession.forkSourceTitle}</span>
                  </button>
                )}
                <button className="session-list-trigger" title="运行列表" aria-label="运行列表"
                  aria-haspopup="dialog" aria-expanded={showSessions} disabled={!sessions.length}
                  onClick={() => setShowSessions(true)}>
                  <List size={14} /><span>运行列表</span>{sessions.length}
                  {activity.unread.size > 0 && <b className="unread-count" title="新回复">{activity.unread.size}</b>}
                </button>
                {activeSession && (() => {
                  const activeRoute = activeSession.profileId?.startsWith("route-")
                    ? routes.find(r => r.id === activeSession.profileId)
                    : undefined;
                  if (!activeRoute) {
                    return <small className="session-meta-pill" title={`${activeSession.workspace} · ${activeSession.profileName} · ${activeSession.model}`}>
                      {activeSession.profileName}{activeSession.model ? ` · ${activeSession.model}` : ""}{activeSession.permissions && ` · ${activeSession.permissions}`}
                    </small>;
                  }
                  const ev = routeStatus.active[activeRoute.id];
                  const pinnedNodeId = routeStatus.pins[activeRoute.id];
                  const cds = routeStatus.cooldowns[activeRoute.id] ?? {};
                  const failedOver = !!(ev?.failovers?.length);
                  const pillText = ev
                    ? (ev.failovers.length
                      ? `${ev.failovers[0].profile_name}(${ev.failovers[0].reason}) ↪ ${ev.profile_name}`
                      : `${ev.profile_name} · ${activeSession.model}`)
                    : `路由 · ${activeRoute.name}`;
                  return (
                    <div className="route-status-wrap">
                      <button type="button" className={`route-status-pill ${failedOver ? "failover" : ""}`}
                        title="点击查看实时路由状态或运行中热切换上游（无需重启终端）"
                        onClick={() => {
                          setRoutePopoverOpen(o => !o);
                          invoke<RouteRuntimeStatus>("route_runtime_status", { routeId: activeRoute.id })
                            .then(st => { if (st) setRouteStatus(st); }).catch(() => undefined);
                        }}>
                        <span className="route-status-dot" />
                        <span>{pillText}</span>
                        <ChevronDown size={11} />
                      </button>
                      {routePopoverOpen && (
                        <div className="route-popover" role="dialog" aria-label="路由实时控制">
                          <div className="route-popover-head">
                            <strong>{activeRoute.name}</strong>
                            <button type="button" className="rc-link-btn" onClick={() => {
                              setRoutePopoverOpen(false);
                              setEditingRouteId(activeRoute.id);
                              setRouteComposerOpen(true);
                            }}>编辑积木…</button>
                          </div>
                          <p className="route-popover-note">点击任意上游即可在运行中热切换，下一轮请求立即生效，不中断当前终端。</p>
                          {activeRoute.rules.flatMap(r => r.nodes).map(node => {
                            const pname = config.profiles.find(p => p.id === node.profile_id)?.name ?? node.profile_id;
                            const isPinned = pinnedNodeId === node.id;
                            const isHit = ev?.node_id === node.id;
                            const cd = cds[node.id];
                            return (
                              <div key={node.id} className="route-popover-node">
                                <div>
                                  <strong>{pname}</strong>
                                  {cd ? <small className="cooling">冷却中 {formatRouteDuration(cd.remaining_sec)}（{cd.reason}）</small>
                                    : isPinned ? <small className="pinned">已手动锁定此上游</small>
                                    : isHit ? <small>当前命中 · TTFB {ev.ttfb_ms}ms</small>
                                    : <small>待命</small>}
                                </div>
                                <button type="button" className="secondary-button" onClick={() => {
                                  invoke<RouteRuntimeStatus>("pin_route_upstream", {
                                    routeId: activeRoute.id,
                                    nodeId: isPinned ? null : node.id,
                                  }).then(st => {
                                    if (st) setRouteStatus(st);
                                    setNotice(isPinned ? "已恢复自动优先。" : `已热切到 ${pname}，下一轮请求立即生效。`);
                                  }).catch(cause => setError(errorMessage(cause)));
                                }}>
                                  {isPinned ? "取消锁定" : "热切到此"}
                                </button>
                              </div>
                            );
                          })}
                          {(pinnedNodeId || Object.keys(cds).length > 0) && (
                            <div className="route-popover-foot">
                              {pinnedNodeId && (
                                <button type="button" className="rc-link-btn" onClick={() => {
                                  invoke<RouteRuntimeStatus>("pin_route_upstream", { routeId: activeRoute.id, nodeId: null })
                                    .then(st => { if (st) setRouteStatus(st); }).catch(() => undefined);
                                }}>恢复自动优先</button>
                              )}
                              {Object.keys(cds).length > 0 && (
                                <button type="button" className="rc-link-btn" onClick={() => {
                                  invoke<RouteRuntimeStatus>("reset_route_cooldowns", { routeId: activeRoute.id })
                                    .then(st => { if (st) setRouteStatus(st); }).catch(() => undefined);
                                }}>清除冷却</button>
                              )}
                            </div>
                          )}
                        </div>
                      )}
                    </div>
                  );
                })()}
              </div>
              <div className="terminal-toolbar-actions">
                {activeSession && !terminalFullscreen &&
                  <button className="new-terminal-button" aria-expanded={!setupHidden} onClick={() => {
                    if (activeSession.chat) setConfigureChat(!configureChat);
                    else setSetupCollapsed(!setupCollapsed);
                  }}>
                    <Settings2 size={14} />{!setupHidden ? "收起配置" : "新任务设置"}
                  </button>}
                {activeSession?.client === "codex" && !activeSession.sshHost && !activeSession.chat && <div className="segmented-control view-switch" role="group" aria-label="会话视图" title="切换终端与图形对话 (Ctrl+Shift+M)">
                  <button aria-pressed={!activeSession.conversation} onClick={() => showConversation(activeSession.id, false)}>终端</button>
                  <button aria-pressed={!!activeSession.conversation} title="在当前终端中查看并继续对话 (Ctrl+Shift+M)" onClick={() => showConversation(activeSession.id, true)}>对话</button>
                </div>}
                {activeSession && !activeSession.sshHost &&
                  <button className="new-terminal-button fork-api-button" disabled={resolvingFork || isStarting}
                    title="把当前对话上下文分支到另一套 API 配置或模型继续，原对话完整保留"
                    onClick={() => void openForkForSession(activeSession)}>
                    <GitBranch size={14} /><span>{resolvingFork ? "核对中…" : "换 API 继续"}</span>
                  </button>}
                {!activeSession?.sshHost && gitWorkspace &&
                  <button type="button" className={`new-terminal-button git-branch-pill ${diffOpen ? "active" : ""}`}
                    aria-pressed={diffOpen}
                    title={git.status?.is_repo ? `Git 分支 ${git.status.branch} · 变更审阅与 Worktree (Ctrl+Shift+D)` : "打开变更审阅与 Worktree 面板 (Ctrl+Shift+D)"}
                    onClick={() => { setDiffOpen(open => !open); void git.refresh(); }}>
                    <FileDiff size={14} />
                    <span>{git.status?.is_repo ? git.status.branch : "变更"}</span>
                    {git.status?.is_repo && git.status.files.length > 0 && <b className="git-changes-badge">{git.status.files.length}</b>}
                  </button>}
                {activeSession?.client === "codex" && !activeSession.sshHost && activeSession.exitCode === null &&
                  <button className="new-terminal-button copy-resume" aria-label="复制接续命令"
                    title="复制本机 PowerShell 接续命令，请先结束本轮并关闭原标签后再运行"
                    disabled={copyingResume || closingIds.includes(activeSession.id)}
                    onClick={() => void copyResumeCommand(activeSession)}>
                    <Copy size={14} /><span>{copyingResume ? "核对中…" : "复制接续命令"}</span>
                  </button>}
                {activeSession && !activeSession.sshHost && activeSession.client !== "agy" && !activeSession.chat && !activeSession.conversation && activeSession.exitCode === null &&
                  <button className="secondary-button" onClick={() => {
                    if (activeSession.client !== "agy") setReasoningTarget({ id: activeSession.id, client: activeSession.client,
                      options: activeSession.effortOptions ?? effortOptions(activeSession.client, "", activeSession.model) });
                  }}>思考强度</button>}
                {activeSession && !activeSession.chat && activeSession.exitCode === null && (
                  <button className="icon-button stop-button" title="停止并关闭此终端" disabled={closingIds.includes(activeSession.id)} onClick={() => closeSession(activeSession)}><Square size={13} fill="currentColor" /></button>
                )}
                <button className="icon-button fullscreen-button" title={terminalFullscreen ? "退出终端全屏" : "终端全屏"} onClick={() => setTerminalFullscreen((value) => !value)}>
                  {terminalFullscreen ? <Minimize2 size={15} /> : <Maximize2 size={15} />}
                </button>
                {activeSession?.sshHost ? (
                  <button className="new-terminal-button" disabled={isStarting} onClick={configureSSH}>
                    <Plus size={14} />新建 SSH 会话
                  </button>
                ) : (
                  <button className="new-terminal-button" disabled={!canStart} onClick={() => startSession("new", undefined, !!activeSession?.chat && supportsChat)}>
                    <Plus size={14} />{activeSession?.chat && supportsChat ? "新建对话" : "新建会话"}
                  </button>
                )}
              </div>
            </div>

            {sessions.length > 0 && (
              <div className="terminal-tabs" role="tablist">
                {sessions.map((session) => (
                  <div key={session.id} data-session-id={session.id}
                    className={`terminal-tab ${session.id === selectedSessionId ? "active" : ""} ${draggedSessionId === session.id ? "dragging" : ""} ${dropTargetId === session.id ? "drop-target" : ""} ${dropTargetId === session.id && dropAfter ? "drop-after" : ""}`}
                    onPointerDown={(event) => {
                      if (event.button !== 0 || (event.target as Element).closest(".tab-close, input")) return;
                      suppressTabClick.current = false;
                      tabPointer.current = { id: session.id, x: event.clientX, y: event.clientY, moving: false, target: "", after: false };
                      (event.target as Element).closest("button")?.setPointerCapture?.(event.pointerId);
                    }}
                    onPointerMove={(event) => {
                      const drag = tabPointer.current;
                      if (!drag) return;
                      if (!drag.moving && Math.hypot(event.clientX - drag.x, event.clientY - drag.y) < 6) return;
                      drag.moving = true;
                      setDraggedSessionId(drag.id);
                      const row = event.currentTarget.closest<HTMLElement>(".terminal-tabs");
                      if (!row) return;
                      const rect = row.getBoundingClientRect();
                      if (event.clientX < rect.left + 32) row.scrollLeft -= 20;
                      else if (event.clientX > rect.right - 32) row.scrollLeft += 20;
                      const target = tabDropTarget(event.clientX, Array.from(row.querySelectorAll<HTMLElement>(".terminal-tab")).map(tab => {
                        const bounds = tab.getBoundingClientRect(); return { id: tab.dataset.sessionId!, left: bounds.left, right: bounds.right };
                      }), drag.id);
                      drag.target = target?.id ?? "";
                      drag.after = target?.after ?? false;
                      setDropTargetId(drag.target);
                      setDropAfter(drag.after);
                    }}
                    onPointerUp={(event) => {
                      const drag = tabPointer.current;
                      tabPointer.current = null;
                      if (drag?.moving) {
                        suppressTabClick.current = true;
                        setSessions((current) => reorderSessions(current, drag.id, drag.target, drag.after));
                      }
                      (event.target as Element).closest("button")?.releasePointerCapture?.(event.pointerId);
                      setDraggedSessionId("");
                      setDropTargetId("");
                    }}
                    onPointerCancel={() => { tabPointer.current = null; setDraggedSessionId(""); setDropTargetId(""); }}>
                    {renamingTab === session.id ? <input className="tab-rename" autoFocus maxLength={80} aria-label="标签名称"
                      defaultValue={session.customTitle ?? ""} onBlur={() => setRenamingTab("")} onKeyDown={event => {
                        if (event.nativeEvent.isComposing) return;
                        if (event.key === "Escape") setRenamingTab("");
                        if (event.key !== "Enter") return;
                        const customTitle = event.currentTarget.value.trim() || undefined;
                        setSessions(tabs => tabs.map(t => t.id === session.id ? { ...t, customTitle } : t));
                        setRenamingTab("");
                      }} /> : <button className="terminal-tab-select" role="tab" aria-selected={session.id === selectedSessionId}
                      title="双击或按 F2 重命名标签" onDoubleClick={() => setRenamingTab(session.id)}
                      onKeyDown={event => { if (event.key === "F2") setRenamingTab(session.id); }} onClick={() => {
                      if (suppressTabClick.current) { suppressTabClick.current = false; return; }
                      selectSession(session.id);
                    }}>
                      <span className={`tab-state ${sessionDotKind(session.exitCode, activity.activity.get(session.id), activity.unread.has(session.id))}`} />
                      <span className="tab-label" title={`${session.customTitle ?? session.autoTitle ?? session.title}\n${session.workspace}\n配置：${session.profileName}`}>
                        {clientName[session.client]} · {session.customTitle ?? session.autoTitle ?? (session.sshHost ? `SSH · ${session.sshHost}` : session.chat ? "图形对话" : modeLabel(session.mode))}
                        {activity.unread.has(session.id) && <b className="unread-label">新回复</b>}
                        <small>{pathBasename(session.workspace)} · {session.model}</small>
                      </span>
                    </button>}
                    <button className="tab-close" title={closingIds.includes(session.id) ? "正在关闭…" : "关闭会话标签"} disabled={closingIds.includes(session.id)} onClick={() => closeSession(session)}><X size={13} /></button>
                  </div>
                ))}
              </div>
            )}

            <div className="workspace-stage-split">
              <div className={`terminal-stage${activeSession?.inlineTerminal ? " with-inline-terminal" : ""}`}>
                {!sessions.length && (
                  <div className="terminal-empty">
                    <div className="empty-icon"><TerminalSquare size={22} /></div>
                    <strong>准备运行</strong>
                    <span>{official ? "登录 ChatGPT 后，选择项目目录启动 Codex。" : launchScope === "system" ? "选择项目目录，使用系统配置启动。" : "选择模型和项目目录，启动一个终端工作会话。"}</span>
                    {launchScope !== "system" && !config.profiles.length && <button onClick={() => setSetupClients(value => value + 1)}>安装客户端</button>}
                    {launchScope === "workbench" && !selectedProfile && <button onClick={() => setShowProfileDialog(true)}><Plus size={14} />添加调用配置</button>}
                  </div>
                )}
                {sessions.map((session) => session.chat ? (
                  <ChatPane key={session.id} sessionId={session.id} project={pathBasename(session.workspace)}
                    workspace={session.workspace}
                    model={session.model} active={session.id === selectedSessionId}
                    onResume={(thread, revision) => resumeInTerminal(session, thread, revision)}
                    starting={isStarting}
                    running={session.exitCode === null && !closingIds.includes(session.id)} />
                ) : (
                  <TerminalPane
                    key={session.id}
                    session={session}
                    active={session.id === selectedSessionId && (!session.conversation || !!session.inlineTerminal)}
                    theme={appearance.resolved}
                    register={registerTerminal}
                    unregister={unregisterTerminal}
                    canReceiveInput={canReceiveInput}
                  />
                ))}
                {sessions.map(session => session.client === "codex" && !session.sshHost && !session.chat &&
                  <ConversationPane key={session.id} sessionId={session.id} model={session.model}
                    workspace={session.workspace}
                    active={session.id === selectedSessionId && !!session.conversation}
                    remoteControl={!!activity.activity.get(session.id)?.remote_control}
                    running={session.exitCode === null && !closingIds.includes(session.id)}
                    inlineTerminal={session.inlineTerminal}
                    toggleTerminal={() => showConversation(session.id, true, !session.inlineTerminal)}
                    back={() => showConversation(session.id, false)} />)}
              </div>
              {diffOpen && gitWorkspace && !activeSession?.sshHost && (
                <DiffDrawer
                  workspace={gitWorkspace}
                  status={git.status}
                  loading={git.loading}
                  onRefresh={git.refresh}
                  onClose={() => setDiffOpen(false)}
                  onUseWorkspace={(path) => {
                    prepareWorkspace(path);
                    setNotice(`已切换到工作目录 ${path}，可直接启动新任务。`);
                  }}
                />
              )}
            </div>
          </section>

          <footer className="statusbar">
            <div className={`status-message ${error ? "error" : ""}`}>
              <span className="status-dot" />{error || (closingIds.length > 0 ? "正在关闭终端…" : activeSession?.exitCode ? "终端退出码 " + activeSession.exitCode : notice) || (loaded ? "就绪" : "正在读取本机配置…")}
            </div>
            {launchScope === "workbench" && <UsageStatus usage={usage} error={usageError} busy={isLoadingUsage} refresh={() => void refreshUsage()} profileId={config.selected_profile_id} />}
            <span className="config-location">{configPath ? `配置文件 · ${configPath}` : "本机配置"}</span>
          </footer>
        </main>
      </div>

      {showSessions && <SessionList sessions={sessions} selected={selectedSessionId} {...activity}
        close={() => setShowSessions(false)} select={(id) => {
          setShowSessions(false);
          if (!sessionsRef.current.some(session => session.id === id)) return;
          selectSession(id);
          requestAnimationFrame(() => {
            if (currentSessionId.current !== id) return;
            document.querySelector(".terminal-tab.active")?.scrollIntoView?.({ block: "nearest", inline: "nearest" });
            if (canReceiveInput(id)) terminalRefs.current.get(id)?.focus?.();
          });
        }} />}
      {reasoningTarget && <CurrentReasoningDialog client={reasoningTarget.client} options={reasoningTarget.options} close={() => setReasoningTarget(null)} insert={(command) => {
        const session = sessionsRef.current.find((item) => item.id === reasoningTarget.id);
        const terminal = terminalRefs.current.get(reasoningTarget.id);
        if (!canReceiveInput(reasoningTarget.id) || !session || !terminal) {
          setError("目标终端已切换或结束，请重新打开思考强度入口。"); return false;
        }
        terminal.paste(command);
        terminal.focus?.();
        setNotice(`已填入 ${command}；确认输入框内容后按回车，生效情况由 CLI 确认。`);
        return true;
      }} />}
      {showTools && <ToolBridge initialClient={config.client} close={() => setShowTools(false)} />}
      {loaded && showPermissions && <AgentPermissionDialog settings={agentPermissions} close={() => setShowPermissions(false)} save={(settings: AgentPermissions) => {
        try {
          window.localStorage.setItem(permissionStorageKey, JSON.stringify(settings));
          setAgentPermissions(settings);
          void invoke("sync_remote_permissions", { permissions: settings }).catch(cause => setError(String(cause)));
          setShowPermissions(false);
          setNotice("已保存权限设置；之后新建、恢复和分支的工作台会话使用此设置。");
        } catch { setError("无法保存权限设置，请重试。"); }
      }} />}
      {historyOpen && (
        <div className="dialog-backdrop" onKeyDown={(event) => { if (event.key === "Escape") closeHistoryDialog(); }}>
          <section className="profile-dialog history-dialog" role="dialog" aria-label="本地对话历史" aria-modal="true">
            <div className="history-heading-row">
              <div>
                <h2>{historyScope === "global" ? "恢复最近对话" : official ? "恢复当前项目的官方账号对话" : "从当前项目的历史创建分支"}</h2>
                {historyNotice && <small role="status">{historyNotice}</small>}
                <small>{historyScope === "workspace" ? config.workspace + (official ? " · 使用 Codex 官方账号原地恢复" : " · 分支使用当前调用配置与模型") : "点击任意对话，用原配置恢复。"}</small>
              </div>
            </div>
            <div className="segmented-control history-view-switch" role="group" aria-label="归档状态">
              <button aria-pressed={!historyArchived} onClick={() => setHistoryArchived(false)}>未归档</button>
              <button aria-pressed={historyArchived} onClick={() => setHistoryArchived(true)}>已归档</button>
            </div>
            {historyScope === "global" && <div className="segmented-control history-view-switch" role="group" aria-label="浏览方式">
              <button aria-pressed={historyView === "recent"} onClick={() => { setHistoryView("recent"); setHistoryByDirectory(false); }}>最近</button>
              <button aria-pressed={historyView === "directory"} onClick={() => { setHistoryView("directory"); setHistoryByDirectory(true); }}>按目录</button>
              <button aria-pressed={historyView === "project"} onClick={() => { setHistoryView("project"); setHistoryByDirectory(false); }}>按项目</button>
            </div>}
            {historyScope === "global" && historyView === "project" && <div className="history-project-actions">
              <button aria-pressed={!archivedProjects} onClick={() => setArchivedProjects(false)}>活跃项目</button>
              <button aria-pressed={archivedProjects} onClick={() => setArchivedProjects(true)}>已归档项目</button>
              <button className="secondary-button" onClick={() => void createHistoryProject()}>新建项目</button>
            </div>}
            <label className="dialog-field">
              搜索对话
              <input autoFocus value={historyQuery} onChange={(event) => setHistoryQuery(event.currentTarget.value)}
                placeholder="标题、客户端、模型或项目" />
            </label>
            <div className="history-list">
              {historyLoading ? <p>正在读取本地会话…</p> : historyError ? <p role="alert">{historyError}</p>
                : historyView === "project" ? <HistoryProjectOutline
                    archivedProjects={archivedProjects} onChangeProject={changeProject} rows={matchingHistory} projects={historyProjects} profiles={config.profiles}
                    onSelect={selectHistory} onFork={(entry) => { closeHistoryDialog(); setForkSource(entry); }} onArchive={(entry) => void archiveHistory(entry)}
                    onRename={(entry) => void renameHistory(entry)} onAssign={(entry, projectId) => void assignHistoryProject(entry, projectId)}
                    onCreateChild={(projectId) => void createHistoryProject(projectId)} archiving={Boolean(historyArchiveBusy)} />
                : <HistoryOutline
                    rows={matchingHistory.map((entry) => ({ entry, path: historyByDirectory ? historyPathParts(entry.workspace) : [] }))}
                    profiles={config.profiles}
                    onSelect={selectHistory}
                    onFork={(entry) => { closeHistoryDialog(); setForkSource(entry); }}
                    onArchive={(entry) => void archiveHistory(entry)}
                    onRename={(entry) => void renameHistory(entry)}
                    archiving={Boolean(historyArchiveBusy)}
                  />}
              {!historyLoading && !historyError && !matchingHistory.length && <p>暂无可恢复的本地对话。</p>}
            </div>
            <div className="dialog-actions"><button className="secondary-button" onClick={closeHistoryDialog}>关闭</button></div>
          </section>
        </div>
      )}
      {paletteOpen && (
        <CommandPalette
          sessions={sessions}
          selectedSessionId={selectedSessionId}
          pendingTabs={pendingTabs}
          profiles={config.profiles}
          selectedProfileId={launchScope === "workbench" ? config.selected_profile_id : ""}
          activeSession={activeSession}
          diffOpen={diffOpen}
          onClose={() => setPaletteOpen(false)}
          onSelectSession={selectSession}
          onReopenTab={(tab) => void reopenTab(tab)}
          onSelectProfile={(profile) => {
            const full = config.profiles.find(p => p.id === profile.id);
            if (full) selectProfile(full);
          }}
          onToggleDiff={() => { setDiffOpen(open => !open); void git.refresh(); }}
          onToggleConversation={activeSession?.client === "codex" && !activeSession.sshHost && !activeSession.chat
            ? () => showConversation(activeSession.id, !activeSession.conversation)
            : undefined}
          onOpenFork={activeSession && !activeSession.sshHost ? () => void openForkForSession(activeSession) : undefined}
          onToggleSetup={activeSession && !terminalFullscreen ? () => {
            if (activeSession.chat) setConfigureChat(v => !v);
            else setSetupCollapsed(v => !v);
          } : undefined}
          onOpenHistory={() => void openHistory("global")}
          onOpenSSH={configureSSH}
          onOpenPhone={() => setShowSSHConnection(true)}
          onOpenTools={() => setShowTools(true)}
        />
      )}
      {forkSource && (
        <SwitchApiForkDialog
          source={forkSource}
          profiles={config.profiles}
          agyProtocols={agyProtocols}
          busy={isStarting}
          onClose={() => setForkSource(null)}
          onConfirm={(target) => forkWithTarget(forkSource, target)}
        />
      )}
      {routeComposerOpen && (
        <RouteComposer
          routes={routes}
          profiles={config.profiles}
          initialRouteId={editingRouteId}
          defaultProtocol={config.client === "codex" ? "openai_responses" : config.client === "agy" ? "openai_chat" : "anthropic"}
          onClose={() => setRouteComposerOpen(false)}
          onSave={async (draft) => {
            const saved = await invoke<RouteConfig>("save_route", { route: draft });
            setRoutes(prev => prev.some(r => r.id === saved.id)
              ? prev.map(r => r.id === saved.id ? saved : r)
              : [...prev, saved]);
            await selectProfile({ id: saved.id, name: saved.name, gateway: `route://${saved.id}` });
            setNotice(`已保存并选中路由方案「${saved.name}」。`);
            return saved;
          }}
          onDelete={async (routeId) => {
            await invoke("delete_route", { routeId });
            setRoutes(prev => prev.filter(r => r.id !== routeId));
            if (config.selected_profile_id === routeId && config.profiles[0]) {
              await selectProfile(config.profiles[0]);
            }
            setNotice("已删除路由方案。");
          }}
        />
      )}
      {showSSHConnection && <SSHConnection close={() => setShowSSHConnection(false)} />}
      {vaultSyncOpen && (
        <VaultSyncDialog
          onClose={() => setVaultSyncOpen(false)}
          onSynced={(nextStatus, message) => {
            setVaultSyncStatus(nextStatus);
            setNotice(message);
            void invoke<AppStateResponse>("load_app_state")
              .then((res) => setConfig((cur) => ({ ...cur, ...res.config })))
              .catch(() => undefined);
            void invoke<RouteConfig[]>("list_routes")
              .then((items) => { if (Array.isArray(items)) setRoutes(items); })
              .catch(() => undefined);
          }}
        />
      )}
      {sshLaunch && <div className="dialog-backdrop" onKeyDown={e => {
        if (e.key === "Escape" && !isStarting) setSSHLaunch(undefined);
      }}>
        <form className="profile-dialog" role="dialog" aria-modal="true" aria-label="在 SSH 服务器运行" onSubmit={startSSHSession}>
          <h2>在 SSH 服务器运行</h2>
          <label className="dialog-field">系统 SSH 别名
            <input autoFocus required placeholder="如 lab" value={sshLaunch.alias} disabled={isStarting}
              onChange={e => setSSHLaunch({ ...sshLaunch, alias: e.target.value })} />
          </label>
          <label className="dialog-field">远端项目目录
            <input required placeholder="~/projects/demo" value={sshLaunch.project} disabled={isStarting}
              onChange={e => setSSHLaunch({ ...sshLaunch, project: e.target.value })} />
          </label>
          <ClientPicker client={sshLaunch.client} select={client => setSSHLaunch({ ...sshLaunch, client })} disabled={isStarting} showNames />
          <small>使用服务器上的系统 CLI、账号和权限，不传本机调用 Key。每次启动新进程，断开 SSH 可能结束任务。</small>
          {sshError && <div role="alert" className="dialog-error">{sshError}</div>}
          <div className="dialog-actions">
            <button type="button" className="secondary-button" disabled={isStarting} onClick={() => setSSHLaunch(undefined)}>取消</button>
            <button className="primary-button" type="submit" disabled={isStarting}>连接并启动</button>
          </div>
        </form>
      </div>}
      {editingConnection && <ProfileDialog initial={editingConnection}
        onClose={() => setEditingConnection(null)} onError={setError}
        onSave={async (name, gateway, key, read_models, model_catalog_url) => {
          if (key) {
            await invoke("replace_profile_key", { profileId: editingConnection.id, gateway: editingConnection.gateway, key });
            rememberEfforts(editingConnection, { models: [] });
            addedCatalog.current = null;
            setEditingConnection(null);
            setNotice("调用 Key 已更换，已运行终端不受影响。");
            return;
          }
          const response = await invoke<AddProfileResponse>("update_profile_connection", { request: {
            profile_id: editingConnection.id, ...(name !== editingConnection.name ? { name } : {}), gateway, model_catalog_url, read_models,
          } });
          const selected = config.selected_profile_id === response.profile.id;
          rememberEfforts(response.profile, response);
          if (selected) {
            addedCatalog.current = { id: response.profile.id, reload: modelReload, catalog: response };
            setModels(response.models); setCatalogNotice(response.catalog_notice ?? ""); setModelLoadError("");
          }
          setConfig((current) => ({ ...current, profiles: current.profiles.map((p) => p.id === response.profile.id ? response.profile : p) }));
          setEditingConnection(null);
          setNotice("连接设置已保存；后续启动使用新调用地址，已运行终端保留原配置。" + (response.catalog_notice || ""));
        }} />}
      {showProfileDialog && (
        <ProfileDialog
          onClose={() => setShowProfileDialog(false)}
          onOfficial={selectOfficial}
          onSave={async (name, gateway, key, read_models, model_catalog_url) => {
            setError("");
            const response = await invoke<AddProfileResponse>("add_profile", { request: { name, gateway, key, read_models, model_catalog_url } });
            setLaunchScope("workbench");
            setConfigureChat(true);
            addedCatalog.current = { id: response.profile.id, reload: modelReload, catalog: response };
            setConfig((current) => ({
              ...current,
              profiles: [...current.profiles, response.profile],
              selected_profile_id: response.profile.id,
              model: response.models[0] ?? "",
            }));
            setModels(response.models);
            rememberEfforts(response.profile, response);
            setCatalogNotice(response.catalog_notice ?? "");
            setModelQuery("");
            setShowProfileDialog(false);
            setNotice(response.catalog_notice || `已保存调用配置，读取到 ${response.models.length} 个模型；未发起推理。`);
          }}
          onError={(message) => setError(message)}
        />
      )}
    </div>
  );
}

function historyPathParts(workspace: string): string[] {
  // Keep the server and share together as the root for UNC paths.
  const unc = workspace.startsWith("\\\\");
  const parts = workspace.split(/[\\/]+/).filter(Boolean);
  return unc && parts.length >= 2 ? ["\\\\" + parts[0] + "\\" + parts[1], ...parts.slice(2)] : parts;
}

function HistoryOutline({ rows, profiles, onSelect, onFork, onArchive, onRename, archiving }: {
  rows: { entry: LocalConversation; path: string[] }[];
  profiles: KeyProfile[];
  onSelect: (entry: LocalConversation) => void;
  onFork: (entry: LocalConversation) => void;
  onArchive: (entry: LocalConversation) => void;
  onRename: (entry: LocalConversation) => void;
  archiving: boolean;
}) {
  const folders = new Map<string, typeof rows>();
  for (const row of rows) {
    const folder = row.path[0];
    if (!folder) continue;
    const group = folders.get(folder) ?? [];
    group.push(row);
    folders.set(folder, group);
  }
  return <>
    {[...folders].sort(([a], [b]) => a.localeCompare(b)).map(([folder, group]) => {
      const parts = [folder];
      for (const part of group[0].path.slice(1)) {
        if (!group.every((row) => row.path[parts.length] === part)) break;
        parts.push(part);
      }
      const label = parts.join("\\");
      return <details key={label} className="history-directory">
        <summary title={label}><FolderOpen size={16} /> <strong>{label}</strong></summary>
        <div className="history-directory-children">
          <HistoryOutline rows={group.map((row) => ({ ...row, path: row.path.slice(parts.length) }))}
            profiles={profiles} onSelect={onSelect} onFork={onFork} onArchive={onArchive} onRename={onRename} archiving={archiving} />
        </div>
      </details>;
    })}
    {rows.filter((row) => !row.path.length).map(({ entry }) => (
      <div className="history-row" key={entry.history_ref}><button onClick={() => onSelect(entry)}>
        <strong>{entry.title}</strong>
        <small>{clientName[entry.client]} · {entry.model || "模型未知"} · {entry.scope === "global" ? "系统 CLI" : (profiles.find((profile) => profile.id === entry.profile_id)?.name ?? (entry.profile_name || "来源配置未知"))} · {new Date(entry.updated_at * 1000).toLocaleString()}</small>
        {entry.preview && <small>{entry.preview}</small>}
        <small title={entry.workspace}>{entry.workspace || "项目目录未知"}</small>
      </button>
      {profiles.length > 0 && <button className="history-archive-button" onClick={() => onFork(entry)}
        aria-label={`换 API 继续：${entry.title}`} title="把这条对话上下文分支到其他调用配置或模型继续">换 API</button>}
      <button className="history-archive-button" onClick={() => onRename(entry)} aria-label={`重命名对话：${entry.title}`} title="重命名对话">重命名</button>
      <button className="history-archive-button" disabled={archiving} onClick={() => onArchive(entry)}
        aria-label={`${entry.archived ? "取消归档" : "归档"}对话：${entry.title}`}
        title="只改变历史列表显示，保留对话、原配置和运行终端">{entry.archived ? "取消归档" : "归档"}</button></div>
    ))}
  </>;
}

function HistoryProjectOutline({ rows, projects, profiles, onSelect, onFork, onArchive, onRename, onAssign, onCreateChild, archivedProjects, onChangeProject, archiving }: {
  rows: LocalConversation[]; projects: HistoryProject[]; profiles: KeyProfile[];
  onSelect: (entry: LocalConversation) => void; onFork: (entry: LocalConversation) => void; onArchive: (entry: LocalConversation) => void;
  onRename: (entry: LocalConversation) => void; onAssign: (entry: LocalConversation, projectId: string) => void;
  onCreateChild: (projectId: string) => void; archiving: boolean;
  archivedProjects: boolean; onChangeProject: (project: HistoryProject, action: "archive" | "delete") => void;
}) {
  const children = (parentId?: string | null) => projects.filter((project) => (project.parent_id ?? undefined) === (parentId ?? undefined));
  const renderProject = (project: HistoryProject) => <details key={project.id} open className="history-directory">
    <summary><FolderOpen size={16} /> <strong>{project.name}</strong></summary>
    {!project.archived && <button onClick={() => onCreateChild(project.id)}>新建子项目</button>}
    {project.parent_archived ? <small>随父项目归档</small> :
      <button disabled={archiving} onClick={() => onChangeProject(project, "archive")}>{project.archived ? "取消项目归档" : "归档项目"}</button>}
    {project.archived && !project.parent_archived && !children(project.id).length &&
      <button disabled={archiving} onClick={() => onChangeProject(project, "delete")}>删除分类</button>}
    <div className="history-directory-children">
      {rows.filter((entry) => entry.project_id === project.id).map((entry) => <HistoryProjectRow key={entry.history_ref} entry={entry} projects={projects} profiles={profiles} onSelect={onSelect} onFork={onFork} onArchive={onArchive} onRename={onRename} onAssign={onAssign} archiving={archiving} />)}
      {children(project.id).filter((p) => !!p.archived === archivedProjects).map(renderProject)}
    </div>
  </details>;
  const roots = archivedProjects ? projects.filter((p) => p.archived && !p.parent_archived) : children().filter((p) => !p.archived);
  return <>{archivedProjects && !roots.length && <p>没有已归档项目</p>}{roots.map(renderProject)}{!archivedProjects && rows.filter((entry) => !entry.project_id).map((entry) => <HistoryProjectRow key={entry.history_ref} entry={entry} projects={projects} profiles={profiles} onSelect={onSelect} onFork={onFork} onArchive={onArchive} onRename={onRename} onAssign={onAssign} archiving={archiving} />)}</>;
}

function HistoryProjectRow({ entry, projects, profiles, onSelect, onFork, onArchive, onRename, onAssign, archiving }: {
  entry: LocalConversation; projects: HistoryProject[]; profiles: KeyProfile[]; onSelect: (entry: LocalConversation) => void;
  onFork: (entry: LocalConversation) => void; onArchive: (entry: LocalConversation) => void; onRename: (entry: LocalConversation) => void;
  onAssign: (entry: LocalConversation, projectId: string) => void; archiving: boolean;
}) {
  return <div className="history-row"><button onClick={() => onSelect(entry)}>
    <strong>{entry.title}</strong><small>{clientName[entry.client]} · {entry.model || "模型未知"} · {entry.scope === "global" ? "系统 CLI" : (profiles.find((profile) => profile.id === entry.profile_id)?.name ?? (entry.profile_name || "来源配置未知"))} · {new Date(entry.updated_at * 1000).toLocaleString()}</small>
    {entry.preview && <small>{entry.preview}</small>}<small title={entry.workspace}>{entry.workspace || "项目目录未知"}</small>
  </button>
  <select aria-label="归类到项目" value={entry.project_id ?? ""} onChange={(event) => onAssign(entry, event.currentTarget.value)}><option value="">未分类</option>{projects.filter((p) => !p.archived || p.id === entry.project_id).map((project) => <option disabled={project.archived} key={project.id} value={project.id}>{project.name}</option>)}</select>
  {profiles.length > 0 && <button className="history-archive-button" onClick={() => onFork(entry)}
    aria-label={`换 API 继续：${entry.title}`} title="把这条对话上下文分支到其他调用配置或模型继续">换 API</button>}
  <button className="history-archive-button" onClick={() => onRename(entry)}>重命名</button>
  <button className="history-archive-button" disabled={archiving} onClick={() => onArchive(entry)}>{entry.archived ? "取消归档" : "归档"}</button></div>;
}

function SessionList({ sessions, selected, close, select, activity, unread, unavailable }: {
  sessions: Session[];
  selected: string;
  close: () => void;
  select: (id: string) => void;
} & ReturnType<typeof useSessionActivity>) {
  const [query, setQuery] = useState("");
  const [onlyUnread, setOnlyUnread] = useState(false);
  const needle = query.trim().toLocaleLowerCase();
  const rows = sessions.filter(session => (!onlyUnread || unread.has(session.id))
    && [session.workspace, session.client, clientName[session.client], session.model, session.profileName, session.id]
    .some(text => text.toLocaleLowerCase().includes(needle)));
  return <div className="dialog-backdrop" onMouseDown={event => { if (event.target === event.currentTarget) close(); }}
    onKeyDown={event => { if (event.key === "Escape") close(); }}>
    <section className="profile-dialog session-list" role="dialog" aria-modal="true" aria-label="运行列表">
      <div className="dialog-header">
        <div className="dialog-icon"><List size={18} /></div>
        <div><h2>运行列表</h2><p>本机 · Windows · {sessions.length} 个标签</p></div>
        <button className="icon-button" aria-label="关闭运行列表" title="关闭" onClick={close}><X size={16} /></button>
      </div>
      <div className="session-filter"><div className="search-box"><Search size={14} />
        <input autoFocus aria-label="搜索运行列表" placeholder="搜索项目、客户端、模型或配置"
          value={query} onChange={event => setQuery(event.currentTarget.value)} />
      </div><label><input type="checkbox" checked={onlyUnread} onChange={event => setOnlyUnread(event.target.checked)} />
        需我处理 {unread.size}</label></div>
      {unavailable && <small role="status">暂时无法同步终端状态，正在重试</small>}
      <div className="session-rows">
        {!rows.length && <p>{onlyUnread && !needle ? "暂无待处理会话" : "没有匹配的标签"}</p>}
        {rows.map(session => {
          const state = activity.get(session.id);
          const ended = session.exitCode !== null || state?.running === false;
          const control = unavailable ? undefined : state?.remote_control;
          const when = state?.last_activity ? new Date(state.last_activity * 1000) : null;
          const client = clientName[session.client];
          return <button key={session.id} aria-current={selected === session.id} onClick={() => select(session.id)}>
            <span className="session-copy">
              <strong>{pathBasename(session.workspace)} · {client}{unread.has(session.id) && <b className="unread-label">新回复</b>}</strong>
              <small title={session.workspace}>{session.workspace}</small>
              <small title={session.id}>{session.profileName} · {session.model} · #{session.id.slice(0, 8)}</small>
            </span>
            <span className="session-activity">
              <span>{ended ? (session.chat ? "对话已结束" : "终端已退出") : !unavailable && phaseLabel(state?.phase) || (session.chat ? "图形对话" : "终端已打开")}</span>
              {!ended && <small>{control === undefined ? "输入方未知" : control ? "移动端控制" : "本机控制"}</small>}
              {when && <time dateTime={when.toISOString()}>最近活动 {when.toLocaleString("zh-CN", { hour12: false })}</time>}
            </span>
          </button>;
        })}
      </div>
    </section>
  </div>;
}

function TerminalPane({
  session,
  active,
  theme,
  register,
  unregister,
  canReceiveInput,
}: {
  session: Session;
  active: boolean;
  theme: ResolvedTheme;
  register: (id: string, terminal: Terminal) => void;
  unregister: (id: string, terminal: Terminal) => void;
  canReceiveInput: (id: string) => boolean;
}) {
  const host = useRef<HTMLDivElement>(null);
  const selected = useRef(active);
  selected.current = active;
  const running = useRef(session.exitCode === null);
  running.current = session.exitCode === null;
  const [pasteError, setPasteError] = useState("");
  const terminalInstance = useRef<Terminal | null>(null);
  const initialTheme = useRef(theme);

  useEffect(() => {
    if (terminalInstance.current) terminalInstance.current.options.theme = terminalTheme(theme);
  }, [theme]);

  useEffect(() => {
    if (!active) {
      host.current?.dispatchEvent(new Event("workbench-input-revoked"));
      terminalInstance.current?.blur?.();
    } else {
      terminalInstance.current?.focus?.();
    }
  }, [active]);

  useEffect(() => {
    if (!host.current) return;
    const terminal = new Terminal({
      allowProposedApi: false,
      cursorBlink: true,
      cursorStyle: "block",
      fontFamily: "Cascadia Code, Consolas, 'Courier New', monospace",
      fontSize: 13,
      minimumContrastRatio: 4.5,
      lineHeight: 1.18,
      scrollback: 5000,
      theme: terminalTheme(initialTheme.current),
    });
    terminalInstance.current = terminal;
    const fitAddon = new FitAddon();
    terminal.loadAddon(fitAddon);
    terminal.open(host.current);
    const removePaste = installImagePaste(host.current, {
      isCurrent: () => selected.current && running.current && canReceiveInput(session.id),
      stage: (data) => session.sshHost ? Promise.reject(new Error("SSH 终端不能使用本机图片路径。"))
        : invoke<string>("stage_clipboard_image", { data }),
      paste: (text) => { setPasteError(""); terminal.paste(text); },
      onError: setPasteError,
    });
    register(session.id, terminal);
    const resize = () => {
      if (!host.current || host.current.clientWidth === 0 || host.current.clientHeight === 0) return;
      fitAddon.fit();
      if (isTauri() && terminal.cols > 0 && terminal.rows > 0) {
        invoke("resize_terminal", { sessionId: session.id, cols: terminal.cols, rows: terminal.rows }).catch(() => undefined);
      }
    };
    const observer = new ResizeObserver(resize);
    observer.observe(host.current);
    const input = terminal.onData((data) => {
      if (isTauri() && selected.current && running.current && canReceiveInput(session.id)) {
        invoke("write_terminal", { sessionId: session.id, data: Array.from(new TextEncoder().encode(data)) }).catch(() => undefined);
      }
    });
    terminal.writeln(`\x1b[2m${session.title}  ·  ${session.workspace}\x1b[0m`);
    terminal.writeln("");
    if (session.permissions) terminal.writeln("权限：" + session.permissions);
    resize();
    return () => {
      removePaste();
      observer.disconnect();
      input.dispose();
      unregister(session.id, terminal);
      terminalInstance.current = null;
      terminal.dispose();
    };
  }, [register, session.id, session.title, session.workspace, unregister, canReceiveInput]);

  return <div className={`terminal-pane ${active ? "visible" : "hidden"}`} aria-hidden={!active} inert={!active}
    role="region" aria-label={session.inlineTerminal ? "原终端交互" : "终端输出"}>
    {pasteError && <div className="terminal-paste-error" role="alert">粘贴图片失败：{pasteError}</div>}
    <div ref={host} style={{ width: "100%", height: "100%" }} />
  </div>;
}

function shellQuotePowerShell(path: string): string {
  return `'${path.replace(/'/g, "''")}'`;
}

function isNativeTauri(): boolean {
  return isTauri()
    && typeof window !== "undefined"
    && "__TAURI_INTERNALS__" in window;
}

function ProfileDialog({
  initial,
  onOfficial,
  onClose,
  onSave,
  onError,
}: {
  initial?: KeyProfile;
  onOfficial?: () => void;
  onClose: () => void;
  onSave: (name: string, gateway: string, key: string, readModels: boolean, modelCatalogURL: string) => Promise<void>;
  onError: (message: string) => void;
}) {
  const [name, setName] = useState(initial?.name ?? "");
  const [gateway, setGateway] = useState(initial?.gateway ?? "http://127.0.0.1:8081");
  const [sharedCatalog, setSharedCatalog] = useState(!initial?.model_catalog_url);
  const [catalogURL, setCatalogURL] = useState(initial?.model_catalog_url ?? "");
  const [key, setKey] = useState("");
  const [rotate, setRotate] = useState(false);
  const [readModels, setReadModels] = useState(true);
  const [busy, setBusy] = useState(false);
  const [dialogError, setDialogError] = useState("");

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setBusy(true);
    setDialogError("");
    try {
      await onSave(name.trim(), gateway.trim(), key.trim(), readModels, sharedCatalog ? "" : catalogURL.trim());
    } catch (cause) {
      const message = errorMessage(cause);
      setDialogError(message);
      onError(message);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="dialog-backdrop" role="presentation" onMouseDown={(event) => event.target === event.currentTarget && !busy && onClose()}>
      <form className="profile-dialog" role="dialog" aria-label={initial ? "连接设置" : "添加调用配置"} onSubmit={submit}>
        <div className="dialog-header">
          <div className="dialog-icon"><KeyRound size={18} /></div>
          <div><h2>{initial ? "连接设置" : "添加调用配置"}</h2><p>{initial ? initial.name + " · 保留对话历史" : "使用兼容网关创建可复用的调用配置。"}</p></div>
          <button type="button" className="icon-button" title="关闭" onClick={onClose} disabled={busy}><X size={17} /></button>
        </div>
        {onOfficial && <button className="secondary-button" type="button" onClick={onOfficial} disabled={busy}>使用 Codex 官方账号 · 无需 API Key</button>}
        {initial && <button type="button" className="secondary-button" disabled={busy} onClick={() => { setRotate(!rotate); setKey(""); setDialogError(""); }}>
          {rotate ? "返回连接设置" : "更换 Key"}</button>}
        {rotate && initial ? <label className="dialog-field">新调用 Key · {initial.gateway}
          <input type="password" autoComplete="new-password" required value={key} onChange={e => setKey(e.target.value)} />仅替换凭据，不更改连接设置或发起请求。</label> : <>
        <label className="dialog-field">配置名称<input autoFocus value={name} onChange={(event) => setName(event.currentTarget.value)} placeholder="例如：AutoBits 免费" maxLength={80} required /></label>
        <label className="dialog-field">调用 API 基础地址（可含路径）<input value={gateway} onChange={(event) => setGateway(event.currentTarget.value)} placeholder="http://127.0.0.1:8081" required /></label>
        <label><input type="checkbox" checked={sharedCatalog} onChange={(event) => setSharedCatalog(event.currentTarget.checked)} />模型目录与调用共用地址</label>
        {!sharedCatalog && <><label className="dialog-field">模型目录完整 URL<input value={catalogURL} onChange={(event) => setCatalogURL(event.currentTarget.value)} placeholder="https://服务商/api/paas/v4/models" required /></label><p>只向此地址读取模型列表，使用同一把调用 Key；请填写服务商可信地址。推理仍使用上方调用地址。</p></>}
        {!initial && <label className="dialog-field">下游调用 Key<input type="password" value={key} onChange={(event) => setKey(event.currentTarget.value)} autoComplete="new-password" placeholder="不会写入普通配置文件" required /></label>}
        <label><input type="checkbox" checked={readModels} onChange={(event) => setReadModels(event.currentTarget.checked)} />保存时读取模型列表</label>
        <p>支持 /proxy/v1 等 API 前缀；未提供模型列表时可手动填写模型 ID。取消读取时不校验 Key。</p></>}
        {dialogError && <div className="dialog-error" role="alert">{dialogError}</div>}
        <div className="dialog-security"><KeyRound size={14} />Key 将保存到 Windows 凭据管理器。可选读取模型列表，不发起推理。</div>
        <div className="dialog-actions"><button type="button" className="secondary-button" onClick={onClose} disabled={busy}>取消</button><button type="submit" className="primary-button" disabled={busy || (rotate ? !key.trim() : !name.trim() || (!initial && !key.trim()) || (!sharedCatalog && !catalogURL.trim()))}>{busy ? "保存中…" : rotate ? "确认更换" : "保存配置"}</button></div>
      </form>
    </div>
  );
}

function gatewayLabel(gateway: string) {
  try {
    const url = new URL(gateway);
    return url.host;
  } catch {
    return gateway;
  }
}

function modeLabel(mode: SessionMode) {
  if (mode === "continue") return "继续";
  if (mode === "resume") return "恢复";
  return "新建";
}

function errorMessage(cause: unknown) {
  if (typeof cause === "string") return cause;
  if (cause instanceof Error) return cause.message;
  return "操作失败，请检查配置后重试。";
}

export default App;
