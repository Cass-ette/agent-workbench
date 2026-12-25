//! Local loopback API route orchestrator & streaming failover proxy.
//! Shares the exact secret-free `routes.json` schema with macOS / Android.
//! Never logs request or response bodies and never leaks real upstream keys
//! into CLI child environments.

use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

const ROUTES_VERSION: u32 = 1;
const DEFAULT_FALLBACK_STATUSES: &[u16] = &[401, 402, 403, 429, 500, 502, 503, 504, 529];

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct FallbackPolicy {
    #[serde(default = "default_statuses")]
    pub on_status: Vec<u16>,
    #[serde(default = "default_true")]
    pub on_timeout: bool,
    #[serde(default = "default_true")]
    pub on_network: bool,
    #[serde(default = "default_402")]
    pub cooldown_402_sec: u64,
    #[serde(default = "default_429")]
    pub cooldown_429_sec: u64,
    #[serde(default = "default_5xx")]
    pub cooldown_5xx_sec: u64,
}

fn default_statuses() -> Vec<u16> { DEFAULT_FALLBACK_STATUSES.to_vec() }
fn default_true() -> bool { true }
fn default_402() -> u64 { 1800 }
fn default_429() -> u64 { 60 }
fn default_5xx() -> u64 { 30 }
fn default_timeout() -> u64 { 20 }
fn default_guardrail() -> String { "none".into() }
fn default_pattern() -> String { "*".into() }
fn default_recover() -> String { "cooldown".into() }

impl Default for FallbackPolicy {
    fn default() -> Self {
        Self {
            on_status: default_statuses(),
            on_timeout: true,
            on_network: true,
            cooldown_402_sec: 1800,
            cooldown_429_sec: 60,
            cooldown_5xx_sec: 30,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct RouteNode {
    #[serde(default)]
    pub id: String,
    pub profile_id: String,
    #[serde(default)]
    pub allowed_models: Vec<String>,
    #[serde(default)]
    pub model_map: HashMap<String, String>,
    #[serde(default = "default_timeout")]
    pub timeout_sec: u64,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_guardrail")]
    pub guardrail: String,
    #[serde(default)]
    pub fallback: FallbackPolicy,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct RouteRule {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_pattern")]
    pub match_pattern: String,
    #[serde(default)]
    pub nodes: Vec<RouteNode>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct RouteConfig {
    #[serde(default)]
    pub id: String,
    pub name: String,
    pub protocol: String,
    #[serde(default = "default_true")]
    pub sticky: bool,
    #[serde(default = "default_recover")]
    pub recover_mode: String,
    #[serde(default)]
    pub default_model: String,
    #[serde(default)]
    pub rules: Vec<RouteRule>,
}

#[derive(Serialize, Deserialize)]
struct RoutesFile {
    version: u32,
    routes: Vec<RouteConfig>,
}

#[derive(Clone, Debug, Serialize)]
pub struct RouteFailoverHop {
    pub node_id: String,
    pub profile_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<u16>,
    pub reason: String,
    pub cooldown_sec: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct RouteOutcomeEvent {
    pub timestamp: u64,
    pub route_id: String,
    pub node_id: String,
    pub profile_id: String,
    pub profile_name: String,
    pub requested_model: String,
    pub upstream_model: String,
    pub status: u16,
    pub ttfb_ms: u64,
    pub failovers: Vec<RouteFailoverHop>,
}

#[derive(Clone, Debug)]
struct CooldownEntry {
    until: Instant,
    reason: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct CooldownStatus {
    pub remaining_sec: u64,
    pub reason: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct RouteRuntimeStatus {
    pub active: HashMap<String, RouteOutcomeEvent>,
    pub pins: HashMap<String, String>,
    pub cooldowns: HashMap<String, HashMap<String, CooldownStatus>>,
    pub events: Vec<RouteOutcomeEvent>,
}

fn clean_text(raw: &str, max: usize) -> String {
    let trimmed = raw.trim();
    if trimmed.len() > max || trimmed.chars().any(|c| matches!(c, '\0' | '\r' | '\n')) {
        return String::new();
    }
    trimmed.to_string()
}

pub fn normalize_route(mut route: RouteConfig) -> Result<RouteConfig, String> {
    route.name = clean_text(&route.name, 80);
    if route.name.is_empty() {
        return Err("请填写路由方案名称".into());
    }
    if !matches!(route.protocol.as_str(), "anthropic" | "openai_responses" | "openai_chat") {
        return Err("不支持的路由协议".into());
    }
    let clean_id = clean_text(&route.id, 80);
    route.id = if clean_id.is_empty() {
        format!("route-{}", &Uuid::new_v4().simple().to_string()[..10])
    } else if clean_id.starts_with("route-") && clean_id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
        clean_id
    } else {
        return Err("路由标识无效".into());
    };
    if !matches!(route.recover_mode.as_str(), "cooldown" | "manual") {
        route.recover_mode = "cooldown".into();
    }
    route.default_model = clean_text(&route.default_model, 200);
    let mut rules = Vec::new();
    for (idx, mut rule) in route.rules.into_iter().enumerate() {
        rule.id = {
            let s = clean_text(&rule.id, 80);
            if s.is_empty() { format!("rule-{}", &Uuid::new_v4().simple().to_string()[..8]) } else { s }
        };
        rule.label = {
            let s = clean_text(&rule.label, 80);
            if s.is_empty() {
                if idx == 0 { "默认主链路".into() } else { format!("规则 {}", idx + 1) }
            } else { s }
        };
        rule.match_pattern = {
            let s = clean_text(&rule.match_pattern, 160);
            if s.is_empty() { "*".into() } else { s }
        };
        let mut nodes = Vec::new();
        for mut node in rule.nodes {
            node.profile_id = clean_text(&node.profile_id, 120);
            if node.profile_id.is_empty() || node.profile_id.starts_with("route-") {
                continue;
            }
            if clean_text(&node.id, 80).is_empty() {
                node.id = format!("node-{}", &Uuid::new_v4().simple().to_string()[..8]);
            }
            let mut allowed = Vec::new();
            for item in node.allowed_models {
                let m = clean_text(&item, 200);
                if !m.is_empty() && !allowed.contains(&m) { allowed.push(m); }
            }
            node.allowed_models = allowed;
            node.model_map = node.model_map.into_iter()
                .filter_map(|(k, v)| {
                    let ck = clean_text(&k, 200);
                    let cv = clean_text(&v, 200);
                    (!ck.is_empty() && !cv.is_empty()).then_some((ck, cv))
                })
                .collect();
            node.timeout_sec = node.timeout_sec.clamp(3, 300);
            if !matches!(node.guardrail.as_str(), "none" | "confirm") {
                node.guardrail = "none".into();
            }
            let mut codes = Vec::new();
            for code in node.fallback.on_status {
                if matches!(code, 401 | 402 | 403 | 408 | 429 | 500 | 502 | 503 | 504 | 529) && !codes.contains(&code) {
                    codes.push(code);
                }
            }
            node.fallback.on_status = codes;
            node.fallback.cooldown_402_sec = node.fallback.cooldown_402_sec.min(86_400);
            node.fallback.cooldown_429_sec = node.fallback.cooldown_429_sec.min(86_400);
            node.fallback.cooldown_5xx_sec = node.fallback.cooldown_5xx_sec.min(86_400);
            nodes.push(node);
        }
        rule.nodes = nodes;
        rules.push(rule);
    }
    if rules.is_empty() || !rules.iter().any(|r| !r.nodes.is_empty()) {
        return Err("请至少在路由画布中拼入一个上游 API 节点".into());
    }
    route.rules = rules;
    Ok(route)
}

pub fn routes_path(root: &Path) -> PathBuf {
    root.join("routes.json")
}

pub fn load_routes(root: &Path) -> Vec<RouteConfig> {
    let path = routes_path(root);
    if path.is_symlink() || !path.is_file() {
        return Vec::new();
    }
    let Ok(text) = fs::read_to_string(&path) else { return Vec::new() };
    let Ok(parsed) = serde_json::from_str::<RoutesFile>(&text) else { return Vec::new() };
    parsed.routes.into_iter().filter_map(|r| normalize_route(r).ok()).collect()
}

pub fn save_routes(root: &Path, routes: &[RouteConfig]) -> Result<(), String> {
    let path = routes_path(root);
    if path.is_symlink() || root.is_symlink() {
        return Err("路由配置文件路径无效".into());
    }
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    let payload = RoutesFile { version: ROUTES_VERSION, routes: routes.to_vec() };
    let text = serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?;
    let tmp = root.join(format!("routes.{}.tmp", Uuid::new_v4().simple()));
    fs::write(&tmp, text).map_err(|e| e.to_string())?;
    fs::rename(&tmp, &path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        e.to_string()
    })
}

pub fn upsert_route(root: &Path, raw: RouteConfig) -> Result<RouteConfig, String> {
    let route = normalize_route(raw)?;
    let mut list = load_routes(root);
    if let Some(slot) = list.iter_mut().find(|item| item.id == route.id) {
        *slot = route.clone();
    } else {
        list.push(route.clone());
    }
    save_routes(root, &list)?;
    Ok(route)
}

pub fn delete_route(root: &Path, route_id: &str) -> Result<bool, String> {
    let mut list = load_routes(root);
    let before = list.len();
    list.retain(|item| item.id != route_id);
    if list.len() == before {
        return Ok(false);
    }
    save_routes(root, &list)?;
    Ok(true)
}

fn glob_match(text: &str, pattern: &str) -> bool {
    let t: Vec<char> = text.to_ascii_lowercase().chars().collect();
    let p: Vec<char> = pattern.to_ascii_lowercase().chars().collect();
    let (mut ti, mut pi) = (0usize, 0usize);
    let (mut star, mut match_idx) = (None, 0usize);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            ti += 1;
            pi += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some(pi);
            match_idx = ti;
            pi += 1;
        } else if let Some(s) = star {
            pi = s + 1;
            match_idx += 1;
            ti = match_idx;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' { pi += 1; }
    pi == p.len()
}

pub fn model_matches_pattern(model: &str, pattern: &str) -> bool {
    let pat = pattern.trim();
    if pat.is_empty() || pat == "*" { return true; }
    if model.is_empty() { return false; }
    pat.split(',').map(str::trim).filter(|s| !s.is_empty()).any(|part| glob_match(model, part))
}

pub fn node_supports_model(node: &RouteNode, requested: &str) -> bool {
    if !node.enabled { return false; }
    if node.allowed_models.is_empty() || requested.is_empty() { return true; }
    if node.model_map.contains_key(requested) { return true; }
    node.allowed_models.iter().any(|pat| model_matches_pattern(requested, pat))
}

pub fn resolve_upstream_model(node: &RouteNode, requested: &str) -> String {
    if !requested.is_empty() {
        if let Some(mapped) = node.model_map.get(requested) {
            return mapped.clone();
        }
    }
    if let Some(mapped) = node.model_map.get("*") {
        return mapped.clone();
    }
    requested.to_string()
}

pub fn select_rule<'a>(route: &'a RouteConfig, requested: &str) -> Option<&'a RouteRule> {
    let mut wildcard = None;
    for rule in &route.rules {
        let pat = rule.match_pattern.trim();
        if pat.is_empty() || pat == "*" {
            if wildcard.is_none() { wildcard = Some(rule); }
            continue;
        }
        if model_matches_pattern(requested, pat) {
            return Some(rule);
        }
    }
    wildcard.or_else(|| route.rules.first())
}

pub fn virtual_models_for_route(route: &RouteConfig, profile_models: &HashMap<String, Vec<String>>) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |m: &str| {
        let c = clean_text(m, 200);
        if !c.is_empty() && !c.contains('*') && seen.insert(c.clone()) {
            out.push(c);
        }
    };
    if !route.default_model.is_empty() { push(&route.default_model); }
    for rule in &route.rules {
        for node in &rule.nodes {
            if !node.enabled { continue; }
            for alias in node.model_map.keys() { push(alias); }
            if !node.allowed_models.is_empty() {
                for m in &node.allowed_models { push(m); }
            } else if let Some(list) = profile_models.get(&node.profile_id) {
                for m in list { push(m); }
            }
        }
    }
    out
}

fn should_failover(policy: &FallbackPolicy, status: Option<u16>, is_timeout: bool, is_network: bool) -> bool {
    if is_timeout { return policy.on_timeout; }
    if is_network { return policy.on_network; }
    match status {
        None | Some(400) | Some(422) => false,
        Some(code) => policy.on_status.contains(&code),
    }
}

fn cooldown_seconds(policy: &FallbackPolicy, status: Option<u16>, retry_after: Option<u64>) -> u64 {
    match status {
        Some(401 | 402 | 403) => policy.cooldown_402_sec,
        Some(429) => retry_after.map(|s| s.clamp(5, 3600)).unwrap_or(policy.cooldown_429_sec),
        _ => policy.cooldown_5xx_sec,
    }
}

#[derive(Clone)]
pub struct ResolvedProfile {
    pub name: String,
    pub gateway: String,
    pub key: String,
}

type ProfileResolver = Arc<dyn Fn(&str) -> Option<ResolvedProfile> + Send + Sync>;

struct InnerState {
    routes: HashMap<String, RouteConfig>,
    cooldowns: HashMap<(String, String), CooldownEntry>,
    pins: HashMap<String, String>,
    active: HashMap<String, RouteOutcomeEvent>,
    events: Vec<RouteOutcomeEvent>,
    port: Option<u16>,
    client_token: String,
}

#[derive(Clone)]
pub struct RouteProxy {
    inner: Arc<Mutex<InnerState>>,
}

impl Default for RouteProxy {
    fn default() -> Self {
        Self::new()
    }
}

impl RouteProxy {
    pub fn new() -> Self {
        let token = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
        Self {
            inner: Arc::new(Mutex::new(InnerState {
                routes: HashMap::new(),
                cooldowns: HashMap::new(),
                pins: HashMap::new(),
                active: HashMap::new(),
                events: Vec::new(),
                port: None,
                client_token: token,
            })),
        }
    }

    pub fn sync_routes(&self, routes: Vec<RouteConfig>) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.routes = routes.into_iter().map(|r| (r.id.clone(), r)).collect();
        }
    }

    pub fn pin_node(&self, route_id: &str, node_id: Option<String>) -> RouteRuntimeStatus {
        if let Ok(mut guard) = self.inner.lock() {
            if let Some(nid) = node_id.filter(|s| !s.trim().is_empty()) {
                guard.cooldowns.remove(&(route_id.to_string(), nid.clone()));
                guard.pins.insert(route_id.to_string(), nid);
            } else {
                guard.pins.remove(route_id);
            }
        }
        self.status_snapshot(Some(route_id))
    }

    pub fn reset_cooldowns(&self, route_id: Option<&str>) -> RouteRuntimeStatus {
        if let Ok(mut guard) = self.inner.lock() {
            if let Some(rid) = route_id {
                guard.cooldowns.retain(|(k, _), _| k != rid);
            } else {
                guard.cooldowns.clear();
            }
        }
        self.status_snapshot(route_id)
    }

    pub fn status_snapshot(&self, route_id: Option<&str>) -> RouteRuntimeStatus {
        let now = Instant::now();
        let Ok(mut guard) = self.inner.lock() else {
            return RouteRuntimeStatus { active: HashMap::new(), pins: HashMap::new(), cooldowns: HashMap::new(), events: Vec::new() };
        };
        guard.cooldowns.retain(|_, v| v.until > now);
        let mut cooldowns: HashMap<String, HashMap<String, CooldownStatus>> = HashMap::new();
        for ((rid, nid), entry) in &guard.cooldowns {
            if route_id.is_some_and(|filter| filter != rid) { continue; }
            let rem = entry.until.saturating_duration_since(now).as_secs();
            if rem > 0 {
                cooldowns.entry(rid.clone()).or_default().insert(nid.clone(), CooldownStatus {
                    remaining_sec: rem,
                    reason: entry.reason.clone(),
                });
            }
        }
        let active = guard.active.iter()
            .filter(|(k, _)| route_id.is_none_or(|filter| filter == k.as_str()))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let pins = guard.pins.iter()
            .filter(|(k, _)| route_id.is_none_or(|filter| filter == k.as_str()))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let events = guard.events.iter()
            .filter(|e| route_id.is_none_or(|filter| filter == e.route_id))
            .rev().take(20).cloned().collect::<Vec<_>>().into_iter().rev().collect();
        RouteRuntimeStatus { active, pins, cooldowns, events }
    }

    pub fn ensure_started(&self, resolver: ProfileResolver) -> Result<(u16, String), String> {
        let mut guard = self.inner.lock().map_err(|_| "路由代理锁异常")?;
        if let Some(port) = guard.port {
            return Ok((port, guard.client_token.clone()));
        }
        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("启动本地路由端口失败：{e}"))?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let token = guard.client_token.clone();
        guard.port = Some(port);
        drop(guard);

        let proxy = self.clone();
        let client = Client::builder().build().map_err(|e| e.to_string())?;
        thread::spawn(move || {
            for incoming in listener.incoming().flatten() {
                let p = proxy.clone();
                let r = resolver.clone();
                let c = client.clone();
                thread::spawn(move || {
                    let _ = handle_connection(incoming, p, r, c);
                });
            }
        });
        Ok((port, token))
    }

    fn ordered_candidates(&self, route: &RouteConfig, rule: &RouteRule, requested: &str) -> Vec<RouteNode> {
        let eligible: Vec<RouteNode> = rule.nodes.iter().filter(|n| node_supports_model(n, requested)).cloned().collect();
        if eligible.is_empty() { return Vec::new(); }
        let now = Instant::now();
        let Ok(mut guard) = self.inner.lock() else { return eligible };
        guard.cooldowns.retain(|_, v| v.until > now);
        let pinned = guard.pins.get(&route.id).cloned();
        let mut healthy = Vec::new();
        let mut cooling: Vec<(Instant, RouteNode)> = Vec::new();
        for node in eligible {
            if pinned.as_deref() == Some(node.id.as_str()) {
                healthy.insert(0, node);
                continue;
            }
            if let Some(cd) = guard.cooldowns.get(&(route.id.clone(), node.id.clone())) {
                cooling.push((cd.until, node));
            } else {
                healthy.push(node);
            }
        }
        if !healthy.is_empty() { return healthy; }
        cooling.sort_by_key(|(until, _)| *until);
        cooling.into_iter().map(|(_, n)| n).collect()
    }

    fn record_cooldown(&self, route_id: &str, node_id: &str, seconds: u64, reason: String) {
        if seconds == 0 { return; }
        if let Ok(mut guard) = self.inner.lock() {
            guard.cooldowns.insert((route_id.to_string(), node_id.to_string()), CooldownEntry {
                until: Instant::now() + Duration::from_secs(seconds),
                reason,
            });
        }
    }

    fn record_outcome(&self, event: RouteOutcomeEvent) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.active.insert(event.route_id.clone(), event.clone());
            guard.events.push(event);
            if guard.events.len() > 50 {
                let start = guard.events.len() - 50;
                guard.events.drain(0..start);
            }
        }
    }
}

fn read_http_request(stream: &TcpStream) -> Option<(String, String, HashMap<String, String>, Vec<u8>)> {
    let mut reader = BufReader::new(stream);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).ok()? == 0 { return None; }
    let mut parts = request_line.split_whitespace();
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();
    let mut headers = HashMap::new();
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).ok()? == 0 { break; }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() { break; }
        if let Some((k, v)) = trimmed.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    let mut body = Vec::new();
    if headers.get("transfer-encoding").is_some_and(|v| v.to_ascii_lowercase().contains("chunked")) {
        loop {
            let mut size_line = String::new();
            if reader.read_line(&mut size_line).ok()? == 0 { break; }
            let hex = size_line.split(';').next().unwrap_or("").trim();
            let size = usize::from_str_radix(hex, 16).ok()?;
            if size == 0 {
                let mut trailer = String::new();
                while reader.read_line(&mut trailer).ok().unwrap_or(0) > 0 {
                    if trailer.trim().is_empty() { break; }
                    trailer.clear();
                }
                break;
            }
            let mut chunk = vec![0u8; size];
            reader.read_exact(&mut chunk).ok()?;
            body.extend_from_slice(&chunk);
            let mut crlf = [0u8; 2];
            let _ = reader.read_exact(&mut crlf);
        }
    } else if let Some(len) = headers.get("content-length").and_then(|v| v.parse::<usize>().ok()) {
        if len > 0 && len <= 64 * 1024 * 1024 {
            body.resize(len, 0);
            reader.read_exact(&mut body).ok()?;
        }
    }
    Some((method, target, headers, body))
}

fn write_json_response(stream: &mut TcpStream, status: u16, reason: &str, value: &Value) {
    let body = value.to_string();
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    if a.len() != b.len() { return false; }
    let mut diff = 0u8;
    for (x, y) in a.bytes().zip(b.bytes()) { diff |= x ^ y; }
    diff == 0
}

fn upstream_base(gateway: &str, protocol: &str) -> String {
    let clean = gateway.trim_end_matches('/');
    if protocol == "anthropic" {
        clean.strip_suffix("/v1").unwrap_or(clean).to_string()
    } else if clean.ends_with("/v1") || clean.ends_with("/openai") {
        clean.to_string()
    } else {
        format!("{clean}/v1")
    }
}

fn join_upstream(base: &str, subpath: &str, query: Option<&str>) -> String {
    let base_clean = base.trim_end_matches('/');
    let mut rel = format!("/{}", subpath.trim_start_matches('/'));
    if base_clean.ends_with("/v1") {
        if let Some(stripped) = rel.strip_prefix("/v1/") {
            rel = format!("/{stripped}");
        } else if rel == "/v1" {
            rel.clear();
        }
    }
    match query {
        Some(q) if !q.is_empty() => format!("{base_clean}{rel}?{q}"),
        _ => format!("{base_clean}{rel}"),
    }
}

fn handle_connection(mut stream: TcpStream, proxy: RouteProxy, resolver: ProfileResolver, client: Client) -> Result<(), ()> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(60)));
    let Some((method, target, headers, body)) = read_http_request(&stream) else { return Ok(()); };
    let expected_token = proxy.inner.lock().map(|g| g.client_token.clone()).unwrap_or_default();
    let bearer = headers.get("authorization")
        .and_then(|v| v.strip_prefix("Bearer ").or_else(|| v.strip_prefix("bearer ")))
        .map(str::trim)
        .unwrap_or("");
    let x_key = headers.get("x-api-key").or_else(|| headers.get("api-key")).map(String::as_str).unwrap_or("").trim();
    if !(constant_time_eq(bearer, &expected_token) || constant_time_eq(x_key, &expected_token)) {
        write_json_response(&mut stream, 401, "Unauthorized", &json!({"error":{"message":"Unauthorized local workbench route token"}}));
        return Ok(());
    }
    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (target.as_str(), None),
    };
    let Some(rest) = path.strip_prefix("/r/") else {
        write_json_response(&mut stream, 404, "Not Found", &json!({"error":{"message":"Route path not found"}}));
        return Ok(());
    };
    let (route_id, subpath) = match rest.split_once('/') {
        Some((r, s)) => (r, s),
        None => (rest, ""),
    };
    let route = proxy.inner.lock().ok().and_then(|g| g.routes.get(route_id).cloned());
    let Some(route) = route else {
        write_json_response(&mut stream, 404, "Not Found", &json!({"error":{"message":format!("Unknown route: {route_id}")}}));
        return Ok(());
    };

    let mut json_body: Option<Value> = None;
    let mut requested_model = String::new();
    if !body.is_empty() && headers.get("content-type").is_some_and(|v| v.to_ascii_lowercase().contains("json")) {
        if let Ok(val) = serde_json::from_slice::<Value>(&body) {
            if let Some(m) = val.get("model").and_then(Value::as_str) {
                requested_model = m.to_string();
            }
            json_body = Some(val);
        }
    }

    let Some(rule) = select_rule(&route, &requested_model) else {
        write_json_response(&mut stream, 503, "Service Unavailable", &json!({"error":{"message":"路由方案没有可用规则"}}));
        return Ok(());
    };
    let candidates = proxy.ordered_candidates(&route, rule, &requested_model);
    if candidates.is_empty() {
        write_json_response(&mut stream, 503, "Service Unavailable", &json!({"error":{"message":"没有支持该模型的已启用上游节点"}}));
        return Ok(());
    }

    let req_method = reqwest::Method::from_bytes(method.as_bytes()).unwrap_or(reqwest::Method::POST);
    let mut failovers: Vec<RouteFailoverHop> = Vec::new();
    let mut last_err: Option<(u16, String, Vec<u8>)> = None;

    tauri::async_runtime::block_on(async {
        for (idx, node) in candidates.iter().enumerate() {
            let Some(profile) = resolver(&node.profile_id) else {
                failovers.push(RouteFailoverHop {
                    node_id: node.id.clone(),
                    profile_name: node.profile_id.clone(),
                    status: None,
                    reason: "missing_profile_or_key".into(),
                    cooldown_sec: 0,
                });
                continue;
            };
            let upstream_model = resolve_upstream_model(node, &requested_model);
            let outbound_body = if let Some(ref orig) = json_body {
                if !upstream_model.is_empty() && upstream_model != requested_model {
                    let mut patched = orig.clone();
                    if let Some(map) = patched.as_object_mut() {
                        map.insert("model".into(), Value::String(upstream_model.clone()));
                    }
                    serde_json::to_vec(&patched).unwrap_or_else(|_| body.clone())
                } else {
                    body.clone()
                }
            } else {
                body.clone()
            };

            let url = join_upstream(&upstream_base(&profile.gateway, &route.protocol), subpath, query);
            let mut req = client.request(req_method.clone(), &url).timeout(Duration::from_secs(node.timeout_sec));
            for (k, v) in &headers {
                if matches!(k.as_str(),
                    "connection" | "keep-alive" | "transfer-encoding" | "upgrade" | "host" | "content-length"
                    | "authorization" | "x-api-key" | "api-key") {
                    continue;
                }
                req = req.header(k.as_str(), v.as_str());
            }
            if route.protocol == "anthropic" {
                req = req.header("x-api-key", &profile.key).header("authorization", format!("Bearer {}", profile.key));
            } else {
                req = req.header("authorization", format!("Bearer {}", profile.key));
            }
            if !outbound_body.is_empty() {
                req = req.body(outbound_body);
            }

            let started = Instant::now();
            match req.send().await {
                Ok(mut resp) => {
                    let status = resp.status().as_u16();
                    let ttfb_ms = started.elapsed().as_millis() as u64;
                    if status >= 400 && should_failover(&node.fallback, Some(status), false, false) {
                        let retry_after = resp.headers().get("retry-after")
                            .and_then(|h| h.to_str().ok())
                            .and_then(|s| s.trim().parse::<u64>().ok());
                        let cd = cooldown_seconds(&node.fallback, Some(status), retry_after);
                        proxy.record_cooldown(&route.id, &node.id, cd, format!("HTTP {status}"));
                        if idx < candidates.len() - 1 {
                            let ct = resp.headers().get("content-type")
                                .and_then(|h| h.to_str().ok()).unwrap_or("application/json").to_string();
                            let bytes = resp.bytes().await.map(|b| b.to_vec()).unwrap_or_default();
                            last_err = Some((status, ct, bytes));
                            failovers.push(RouteFailoverHop {
                                node_id: node.id.clone(),
                                profile_name: profile.name.clone(),
                                status: Some(status),
                                reason: format!("HTTP {status}"),
                                cooldown_sec: cd,
                            });
                            continue;
                        }
                    }

                    let ts = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
                    proxy.record_outcome(RouteOutcomeEvent {
                        timestamp: ts,
                        route_id: route.id.clone(),
                        node_id: node.id.clone(),
                        profile_id: node.profile_id.clone(),
                        profile_name: profile.name.clone(),
                        requested_model: requested_model.clone(),
                        upstream_model,
                        status,
                        ttfb_ms,
                        failovers: failovers.clone(),
                    });

                    // Stream response back chunk-by-chunk over HTTP/1.1 chunked encoding.
                    let reason = resp.status().canonical_reason().unwrap_or("OK");
                    let mut head = format!("HTTP/1.1 {status} {reason}\r\n");
                    for (k, v) in resp.headers() {
                        let name = k.as_str();
                        if matches!(name.to_ascii_lowercase().as_str(),
                            "connection" | "keep-alive" | "transfer-encoding" | "content-length") {
                            continue;
                        }
                        if let Ok(val) = v.to_str() {
                            head.push_str(&format!("{name}: {val}\r\n"));
                        }
                    }
                    head.push_str("Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n");
                    if stream.write_all(head.as_bytes()).is_err() { return; }
                    let _ = stream.flush();
                    while let Ok(Some(chunk)) = resp.chunk().await {
                        if chunk.is_empty() { continue; }
                        let size = format!("{:x}\r\n", chunk.len());
                        if stream.write_all(size.as_bytes()).is_err()
                            || stream.write_all(&chunk).is_err()
                            || stream.write_all(b"\r\n").is_err()
                            || stream.flush().is_err() {
                            return;
                        }
                    }
                    let _ = stream.write_all(b"0\r\n\r\n");
                    let _ = stream.flush();
                    return;
                }
                Err(err) => {
                    let is_timeout = err.is_timeout();
                    let cd = cooldown_seconds(&node.fallback, None, None);
                    if should_failover(&node.fallback, None, is_timeout, !is_timeout) {
                        let label = if is_timeout { "timeout" } else { "network" };
                        proxy.record_cooldown(&route.id, &node.id, cd, label.into());
                        failovers.push(RouteFailoverHop {
                            node_id: node.id.clone(),
                            profile_name: profile.name.clone(),
                            status: None,
                            reason: label.into(),
                            cooldown_sec: cd,
                        });
                        if idx < candidates.len() - 1 { continue; }
                    }
                    let code = if is_timeout { 504 } else { 502 };
                    write_json_response(&mut stream, code, "Bad Gateway", &json!({"error":{"message":format!("上游 {} 不可用", profile.name)}}));
                    return;
                }
            }
        }
        if let Some((status, ct, bytes)) = last_err {
            let head = format!(
                "HTTP/1.1 {status} Error\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                bytes.len()
            );
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(&bytes);
            let _ = stream.flush();
        } else {
            write_json_response(&mut stream, 503, "Service Unavailable", &json!({"error":{"message":"所有上游节点均不可用"}}));
        }
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn spawn_mock(responder: impl Fn(usize, &str) -> (u16, String) + Send + Sync + 'static) -> (String, Arc<AtomicUsize>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let count = Arc::new(AtomicUsize::new(0));
        let counter = count.clone();
        let responder = Arc::new(responder);
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let n = counter.fetch_add(1, Ordering::SeqCst) + 1;
                let r = responder.clone();
                thread::spawn(move || {
                    let mut s = stream;
                    if let Some((_, _, _, body)) = read_http_request(&s) {
                        let text = String::from_utf8_lossy(&body).to_string();
                        let (status, resp_body) = r(n, &text);
                        let head = format!(
                            "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            resp_body.len()
                        );
                        let _ = s.write_all(head.as_bytes());
                        let _ = s.write_all(resp_body.as_bytes());
                        let _ = s.flush();
                    }
                });
            }
        });
        (format!("http://127.0.0.1:{port}"), count)
    }

    #[test]
    fn route_persistence_sanitizes_400_and_aggregates_virtual_models() {
        let root = std::env::temp_dir().join(format!("route-test-{}", Uuid::new_v4()));
        let saved = upsert_route(&root, RouteConfig {
            id: String::new(),
            name: "Claude 主备".into(),
            protocol: "anthropic".into(),
            sticky: true,
            recover_mode: "cooldown".into(),
            default_model: "claude-opus-4-6".into(),
            rules: vec![RouteRule {
                id: "r1".into(),
                label: "默认".into(),
                match_pattern: "*".into(),
                nodes: vec![
                    RouteNode {
                        id: "n1".into(),
                        profile_id: "p1".into(),
                        allowed_models: vec!["claude-opus-4-6".into()],
                        model_map: HashMap::new(),
                        timeout_sec: 15,
                        enabled: true,
                        guardrail: "none".into(),
                        fallback: FallbackPolicy { on_status: vec![400, 402, 429], ..Default::default() },
                    },
                    RouteNode {
                        id: "n2".into(),
                        profile_id: "p2".into(),
                        allowed_models: vec![],
                        model_map: HashMap::from([("claude-sonnet-4-6".into(), "anthropic/sonnet".into())]),
                        timeout_sec: 20,
                        enabled: true,
                        guardrail: "none".into(),
                        fallback: FallbackPolicy::default(),
                    },
                ],
            }],
        }).unwrap();
        assert!(saved.id.starts_with("route-"));
        assert!(!saved.rules[0].nodes[0].fallback.on_status.contains(&400));
        let models = virtual_models_for_route(&saved, &HashMap::new());
        assert_eq!(models, vec!["claude-opus-4-6", "claude-sonnet-4-6"]);
        assert_eq!(load_routes(&root).len(), 1);
        assert!(delete_route(&root, &saved.id).unwrap());
        assert!(load_routes(&root).is_empty());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn live_proxy_fails_over_on_402_applies_cooldown_rewrites_model_and_never_retries_400() {
        let (u1_url, u1_calls) = spawn_mock(|n, body| {
            if n == 1 { return (402, r#"{"error":"payment required"}"#.into()); }
            if body.contains("bad_req") { return (400, r#"{"error":"bad request"}"#.into()); }
            (200, r#"{"upstream":"u1"}"#.into())
        });
        let (u2_url, u2_calls) = spawn_mock(|_n, body| {
            let parsed: Value = serde_json::from_str(body).unwrap_or_default();
            (200, json!({"upstream":"u2","model":parsed["model"]}).to_string())
        });

        let route = normalize_route(RouteConfig {
            id: "route-live1".into(),
            name: "测试路由".into(),
            protocol: "anthropic".into(),
            sticky: true,
            recover_mode: "cooldown".into(),
            default_model: "claude-opus-4-6".into(),
            rules: vec![RouteRule {
                id: "r1".into(),
                label: "默认".into(),
                match_pattern: "*".into(),
                nodes: vec![
                    RouteNode {
                        id: "n1".into(),
                        profile_id: "p1".into(),
                        allowed_models: vec!["claude-opus-4-6".into()],
                        model_map: HashMap::new(),
                        timeout_sec: 10,
                        enabled: true,
                        guardrail: "none".into(),
                        fallback: FallbackPolicy::default(),
                    },
                    RouteNode {
                        id: "n2".into(),
                        profile_id: "p2".into(),
                        allowed_models: vec![],
                        model_map: HashMap::from([("claude-opus-4-6".into(), "anthropic/opus".into())]),
                        timeout_sec: 10,
                        enabled: true,
                        guardrail: "none".into(),
                        fallback: FallbackPolicy::default(),
                    },
                ],
            }],
        }).unwrap();

        let proxy = RouteProxy::new();
        proxy.sync_routes(vec![route]);
        let resolver: ProfileResolver = Arc::new(move |id| match id {
            "p1" => Some(ResolvedProfile { name: "主力".into(), gateway: u1_url.clone(), key: "key-1".into() }),
            "p2" => Some(ResolvedProfile { name: "备用".into(), gateway: u2_url.clone(), key: "key-2".into() }),
            _ => None,
        });
        let (port, token) = proxy.ensure_started(resolver).unwrap();
        let client = Client::new();

        tauri::async_runtime::block_on(async {
            // 1) Wrong token rejected
            let unauth = client.post(format!("http://127.0.0.1:{port}/r/route-live1/v1/messages"))
                .header("x-api-key", "wrong")
                .json(&json!({"model":"claude-opus-4-6"}))
                .send().await.unwrap();
            assert_eq!(unauth.status().as_u16(), 401);

            // 2) First call hits u1 (402) -> fails over to u2 with rewritten model
            let first = client.post(format!("http://127.0.0.1:{port}/r/route-live1/v1/messages"))
                .header("x-api-key", &token)
                .json(&json!({"model":"claude-opus-4-6"}))
                .send().await.unwrap();
            assert_eq!(first.status().as_u16(), 200);
            let body: Value = first.json().await.unwrap();
            assert_eq!(body["upstream"], "u2");
            assert_eq!(body["model"], "anthropic/opus");
            assert_eq!(u1_calls.load(Ordering::SeqCst), 1);
            assert_eq!(u2_calls.load(Ordering::SeqCst), 1);

            // 3) Second call skips u1 due to cooldown
            let second = client.post(format!("http://127.0.0.1:{port}/r/route-live1/v1/messages"))
                .header("x-api-key", &token)
                .json(&json!({"model":"claude-opus-4-6"}))
                .send().await.unwrap();
            assert_eq!(second.status().as_u16(), 200);
            assert_eq!(u1_calls.load(Ordering::SeqCst), 1);
            assert_eq!(u2_calls.load(Ordering::SeqCst), 2);

            // 4) Hot-pin u1 -> 400 passes through without failing over to u2
            proxy.pin_node("route-live1", Some("n1".into()));
            let bad = client.post(format!("http://127.0.0.1:{port}/r/route-live1/v1/messages"))
                .header("x-api-key", &token)
                .json(&json!({"model":"claude-opus-4-6","bad_req":true}))
                .send().await.unwrap();
            assert_eq!(bad.status().as_u16(), 400);
            assert_eq!(u1_calls.load(Ordering::SeqCst), 2);
            assert_eq!(u2_calls.load(Ordering::SeqCst), 2);

            // 5) Healthy call goes straight to pinned u1
            let third = client.post(format!("http://127.0.0.1:{port}/r/route-live1/v1/messages"))
                .header("x-api-key", &token)
                .json(&json!({"model":"claude-opus-4-6"}))
                .send().await.unwrap();
            assert_eq!(third.status().as_u16(), 200);
            let b3: Value = third.json().await.unwrap();
            assert_eq!(b3["upstream"], "u1");
        });
    }
}
