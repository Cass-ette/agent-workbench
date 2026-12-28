//! Zero-knowledge End-to-End Encrypted (E2EE) Multi-Device Vault Sync.
//!
//! Wire format `awb-vault-v1`:
//! - KDF: PBKDF2-HMAC-SHA256 (600,000 iterations, 16-byte random salt, 32-byte key)
//! - Cipher: AES-256-GCM (12-byte random nonce, AAD = "awb-vault-v1")
//! - Byte-for-byte interoperable with macOS (CommonCrypto + CryptoKit) and Android (javax.crypto).
//!
//! Syncs API profiles (including API keys) and Scratch-style route orchestrations (`routes.json`).
//! Never uploads sync passphrases, conversation histories, terminal logs, or local directory paths.

use base64::{Engine as _, engine::general_purpose::{STANDARD as B64, URL_SAFE_NO_PAD as B64URL}};
use reqwest::{Client, Url};
use ring::{
    aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey},
    pbkdf2,
    rand::{SecureRandom, SystemRandom},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs,
    net::IpAddr,
    num::NonZeroU32,
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tauri::State;
use uuid::Uuid;

use crate::{AppState, KeyProfile, key_entry, normalize_gateway, normalize_model_catalog_url, router, write_config};

pub const VAULT_FORMAT: &str = "awb-vault-v1";
pub const VAULT_KDF: &str = "pbkdf2-hmac-sha256";
pub const VAULT_CIPHER: &str = "aes-256-gcm";
pub const VAULT_DEFAULT_ITERATIONS: u32 = 600_000;
const VAULT_MIN_ITERATIONS: u32 = 1_000;
const VAULT_MAX_ITERATIONS: u32 = 2_000_000;
pub const GIST_FILENAME: &str = "agent-workbench-vault.json";
pub const PAIRING_PREFIX: &str = "awb-sync://v1/";
const GITHUB_API_BASE: &str = "https://api.github.com";

const SECRET_GITHUB_TOKEN: &str = "sync:github_token";
const SECRET_WEBDAV_PASSWORD: &str = "sync:webdav_password";
const SECRET_PASSPHRASE: &str = "sync:passphrase";

pub fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn device_name() -> String {
    for key in ["COMPUTERNAME", "HOSTNAME"] {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return trimmed.chars().take(64).collect();
            }
        }
    }
    "Windows".into()
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct VaultEnvelope {
    pub format: String,
    pub kdf: String,
    pub iterations: u32,
    pub salt: String,
    pub cipher: String,
    pub nonce: String,
    pub aad: String,
    pub ciphertext: String,
    #[serde(default)]
    pub updated_at: u64,
    #[serde(default)]
    pub device_name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct SyncedProfile {
    pub id: String,
    pub name: String,
    pub gateway: String,
    #[serde(default)]
    pub model_catalog_url: String,
    #[serde(default)]
    pub api_key: String,
    #[serde(default)]
    pub updated_at: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct VaultPayload {
    pub schema: u32,
    #[serde(default)]
    pub updated_at: u64,
    #[serde(default)]
    pub profiles: Vec<SyncedProfile>,
    #[serde(default)]
    pub routes: Vec<Value>,
    #[serde(default)]
    pub deleted_profiles: HashMap<String, u64>,
    #[serde(default)]
    pub deleted_routes: HashMap<String, u64>,
}

impl Default for VaultPayload {
    fn default() -> Self {
        Self {
            schema: 1,
            updated_at: 0,
            profiles: Vec::new(),
            routes: Vec::new(),
            deleted_profiles: HashMap::new(),
            deleted_routes: HashMap::new(),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct SyncSettings {
    pub provider: String, // "" | "github_gist" | "webdav"
    pub github_login: String,
    pub gist_id: String,
    pub webdav_url: String,
    pub webdav_user: String,
    pub allow_insecure_lan: bool,
    pub last_synced_at: u64,
    pub last_sync_summary: String,
    pub profile_timestamps: HashMap<String, u64>,
    pub route_timestamps: HashMap<String, u64>,
    pub deleted_profiles: HashMap<String, u64>,
    pub deleted_routes: HashMap<String, u64>,
}

#[derive(Clone, Debug, Serialize)]
pub struct VaultSyncStatus {
    pub connected: bool,
    pub provider: String,
    pub github_login: String,
    pub gist_id: String,
    pub webdav_url: String,
    pub webdav_user: String,
    pub allow_insecure_lan: bool,
    pub has_passphrase: bool,
    pub last_synced_at: u64,
    pub last_sync_summary: String,
    pub local_profile_count: usize,
    pub local_route_count: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SyncDirection {
    Merge,
    Push,
    Pull,
}

impl SyncDirection {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "merge" => Ok(Self::Merge),
            "push" => Ok(Self::Push),
            "pull" => Ok(Self::Pull),
            _ => Err("不支持的同步方向，请选择 merge、push 或 pull".into()),
        }
    }
}

#[derive(Clone, Debug, Serialize, Default, PartialEq, Eq)]
pub struct SyncDiffSummary {
    pub added_profiles: usize,
    pub updated_profiles: usize,
    pub removed_profiles: usize,
    pub added_routes: usize,
    pub updated_routes: usize,
    pub removed_routes: usize,
    pub total_profiles: usize,
    pub total_routes: usize,
}

impl SyncDiffSummary {
    pub fn format_zh(&self, direction: SyncDirection) -> String {
        let verb = match direction {
            SyncDirection::Merge => "已完成双向合并同步",
            SyncDirection::Push => "已加密推送到远端",
            SyncDirection::Pull => "已从远端拉取覆盖",
        };
        format!(
            "{verb}：共 {} 个调用配置（+{} / ~{} / -{}），{} 个路由方案（+{} / ~{} / -{}）",
            self.total_profiles,
            self.added_profiles,
            self.updated_profiles,
            self.removed_profiles,
            self.total_routes,
            self.added_routes,
            self.updated_routes,
            self.removed_routes,
        )
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct SyncActionResult {
    pub status: VaultSyncStatus,
    pub summary: SyncDiffSummary,
    pub message: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct PairingBundle {
    pub v: u32,
    pub provider: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub github_token: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub gist_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub webdav_url: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub webdav_user: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub webdav_password: String,
    #[serde(default)]
    pub allow_insecure_lan: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub passphrase: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct PairingCodeResponse {
    pub code: String,
    pub has_passphrase: bool,
}

// ---------------------------------------------------------------------------
// Core E2EE Crypto (PBKDF2-HMAC-SHA256 + AES-256-GCM + AAD "awb-vault-v1")
// ---------------------------------------------------------------------------

pub fn derive_vault_key(passphrase: &str, salt: &[u8], iterations: u32) -> Result<[u8; 32], String> {
    if passphrase.trim().is_empty() {
        return Err("请填写同步口令".into());
    }
    if !(VAULT_MIN_ITERATIONS..=VAULT_MAX_ITERATIONS).contains(&iterations) {
        return Err("保险库加密迭代次数超出允许范围".into());
    }
    let count = NonZeroU32::new(iterations).ok_or("迭代次数无效")?;
    let mut key = [0u8; 32];
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        count,
        salt,
        passphrase.as_bytes(),
        &mut key,
    );
    Ok(key)
}

pub fn encrypt_bytes_with_params(
    plaintext: &[u8],
    passphrase: &str,
    salt: &[u8; 16],
    nonce: &[u8; 12],
    iterations: u32,
    updated_at: u64,
    device: &str,
) -> Result<VaultEnvelope, String> {
    let key_bytes = derive_vault_key(passphrase, salt, iterations)?;
    let unbound = UnboundKey::new(&AES_256_GCM, &key_bytes).map_err(|_| "无法初始化 AES-256-GCM 密钥")?;
    let key = LessSafeKey::new(unbound);
    let mut in_out = plaintext.to_vec();
    key.seal_in_place_append_tag(
        Nonce::assume_unique_for_key(*nonce),
        Aad::from(VAULT_FORMAT.as_bytes()),
        &mut in_out,
    )
    .map_err(|_| "加密保险库数据失败")?;

    Ok(VaultEnvelope {
        format: VAULT_FORMAT.into(),
        kdf: VAULT_KDF.into(),
        iterations,
        salt: B64.encode(salt),
        cipher: VAULT_CIPHER.into(),
        nonce: B64.encode(nonce),
        aad: VAULT_FORMAT.into(),
        ciphertext: B64.encode(in_out),
        updated_at,
        device_name: device.into(),
    })
}

pub fn encrypt_payload(
    payload: &VaultPayload,
    passphrase: &str,
    device: &str,
) -> Result<VaultEnvelope, String> {
    let rng = SystemRandom::new();
    let mut salt = [0u8; 16];
    let mut nonce = [0u8; 12];
    rng.fill(&mut salt).map_err(|_| "生成随机盐失败")?;
    rng.fill(&mut nonce).map_err(|_| "生成随机 Nonce 失败")?;
    let json_bytes = serde_json::to_vec(payload).map_err(|e| format!("序列化保险库失败：{e}"))?;
    encrypt_bytes_with_params(
        &json_bytes,
        passphrase,
        &salt,
        &nonce,
        VAULT_DEFAULT_ITERATIONS,
        payload.updated_at.max(now_unix()),
        device,
    )
}

pub fn decrypt_bytes(envelope: &VaultEnvelope, passphrase: &str) -> Result<Vec<u8>, String> {
    if envelope.format != VAULT_FORMAT {
        return Err(format!("不支持的保险库格式：{}", envelope.format));
    }
    if envelope.kdf != VAULT_KDF || envelope.cipher != VAULT_CIPHER || envelope.aad != VAULT_FORMAT {
        return Err("保险库加密算法声明与预期不符，已拒绝解密".into());
    }
    let salt = B64.decode(envelope.salt.trim()).map_err(|_| "保险库 salt 编码无效")?;
    let nonce_bytes = B64.decode(envelope.nonce.trim()).map_err(|_| "保险库 nonce 编码无效")?;
    let mut ct = B64.decode(envelope.ciphertext.trim()).map_err(|_| "保险库密文编码无效")?;
    if salt.len() != 16 || nonce_bytes.len() != 12 || ct.len() < 16 {
        return Err("保险库加密参数长度无效".into());
    }
    let key_bytes = derive_vault_key(passphrase, &salt, envelope.iterations)?;
    let unbound = UnboundKey::new(&AES_256_GCM, &key_bytes).map_err(|_| "无法初始化 AES-256-GCM 密钥")?;
    let key = LessSafeKey::new(unbound);
    let mut nonce_arr = [0u8; 12];
    nonce_arr.copy_from_slice(&nonce_bytes);
    let plaintext = key
        .open_in_place(
            Nonce::assume_unique_for_key(nonce_arr),
            Aad::from(VAULT_FORMAT.as_bytes()),
            &mut ct,
        )
        .map_err(|_| "同步口令不正确，或远端保险库数据已被修改".to_string())?;
    Ok(plaintext.to_vec())
}

pub fn decrypt_payload(envelope: &VaultEnvelope, passphrase: &str) -> Result<VaultPayload, String> {
    let bytes = decrypt_bytes(envelope, passphrase)?;
    let payload: VaultPayload = serde_json::from_slice(&bytes)
        .map_err(|_| "解密后的保险库 JSON 格式损坏".to_string())?;
    if payload.schema != 1 {
        return Err(format!("暂不支持保险库数据结构版本 {}", payload.schema));
    }
    Ok(payload)
}

// ---------------------------------------------------------------------------
// Pairing Code (`awb-sync://v1/<base64url>`)
// ---------------------------------------------------------------------------

pub fn encode_pairing_code(bundle: &PairingBundle) -> Result<String, String> {
    let bytes = serde_json::to_vec(bundle).map_err(|e| format!("生成同步码失败：{e}"))?;
    Ok(format!("{PAIRING_PREFIX}{}", B64URL.encode(bytes)))
}

pub fn decode_pairing_code(raw: &str) -> Result<PairingBundle, String> {
    let trimmed = raw.trim();
    let encoded = trimmed
        .strip_prefix(PAIRING_PREFIX)
        .ok_or("同步码格式无效，应以 awb-sync://v1/ 开头")?;
    let bytes = B64URL
        .decode(encoded.trim())
        .map_err(|_| "同步码解码失败，请确认粘贴完整")?;
    let bundle: PairingBundle =
        serde_json::from_slice(&bytes).map_err(|_| "同步码内容无效")?;
    if bundle.v != 1 || !matches!(bundle.provider.as_str(), "github_gist" | "webdav") {
        return Err("不支持的同步码版本或存储后端".into());
    }
    Ok(bundle)
}

// ---------------------------------------------------------------------------
// Deterministic Safe Merge Engine (identical semantics across macOS/Win/Android)
// ---------------------------------------------------------------------------

fn profile_dedup_key(profile: &SyncedProfile) -> (String, String) {
    (
        profile.name.trim().to_ascii_lowercase(),
        profile.gateway.trim().trim_end_matches('/').to_ascii_lowercase(),
    )
}

fn route_id_and_ts(route: &Value) -> Option<(String, u64)> {
    let id = route.get("id")?.as_str()?.trim();
    if id.is_empty() {
        return None;
    }
    let ts = route.get("updated_at").and_then(Value::as_u64).unwrap_or(0);
    Some((id.to_string(), ts))
}

fn remap_route_profile_ids(route: &mut Value, remap: &HashMap<String, String>) {
    if remap.is_empty() {
        return;
    }
    let Some(rules) = route.get_mut("rules").and_then(Value::as_array_mut) else { return };
    for rule in rules {
        let Some(nodes) = rule.get_mut("nodes").and_then(Value::as_array_mut) else { continue };
        for node in nodes {
            if let Some(pid) = node.get("profile_id").and_then(Value::as_str).map(str::to_string) {
                if let Some(target) = remap.get(&pid) {
                    node["profile_id"] = json!(target);
                }
            }
        }
    }
}

pub fn merge_vaults(
    local: &VaultPayload,
    remote: &VaultPayload,
    direction: SyncDirection,
) -> (VaultPayload, SyncDiffSummary) {
    let local_profile_map: HashMap<&str, &SyncedProfile> =
        local.profiles.iter().map(|p| (p.id.as_str(), p)).collect();
    let local_route_map: HashMap<String, &Value> = local
        .routes
        .iter()
        .filter_map(|r| route_id_and_ts(r).map(|(id, _)| (id, r)))
        .collect();

    let mut merged = match direction {
        SyncDirection::Push => local.clone(),
        SyncDirection::Pull => remote.clone(),
        SyncDirection::Merge => {
            let mut del_profiles = local.deleted_profiles.clone();
            for (id, &ts) in &remote.deleted_profiles {
                del_profiles
                    .entry(id.clone())
                    .and_modify(|cur| *cur = (*cur).max(ts))
                    .or_insert(ts);
            }
            let mut del_routes = local.deleted_routes.clone();
            for (id, &ts) in &remote.deleted_routes {
                del_routes
                    .entry(id.clone())
                    .and_modify(|cur| *cur = (*cur).max(ts))
                    .or_insert(ts);
            }

            let mut by_id: HashMap<String, SyncedProfile> = HashMap::new();
            for p in &local.profiles {
                if del_profiles.get(&p.id).copied().unwrap_or(0) > p.updated_at {
                    continue;
                }
                by_id.insert(p.id.clone(), p.clone());
            }

            let mut id_remap: HashMap<String, String> = HashMap::new();
            for rp in &remote.profiles {
                if del_profiles.get(&rp.id).copied().unwrap_or(0) > rp.updated_at {
                    continue;
                }
                if let Some(existing) = by_id.get_mut(&rp.id) {
                    if rp.updated_at > existing.updated_at
                        || (existing.api_key.is_empty() && !rp.api_key.is_empty())
                    {
                        *existing = rp.clone();
                    }
                    continue;
                }
                // Deduplicate identical (name, gateway) created independently before sync.
                let rkey = profile_dedup_key(rp);
                let matching_local_id = by_id
                    .iter()
                    .find(|(_, existing)| profile_dedup_key(existing) == rkey)
                    .map(|(id, _)| id.clone());
                if let Some(local_id) = matching_local_id {
                    let existing = by_id.get(&local_id).cloned().unwrap();
                    if rp.updated_at > existing.updated_at {
                        by_id.remove(&local_id);
                        id_remap.insert(local_id, rp.id.clone());
                        by_id.insert(rp.id.clone(), rp.clone());
                    } else {
                        id_remap.insert(rp.id.clone(), local_id);
                    }
                } else {
                    by_id.insert(rp.id.clone(), rp.clone());
                }
            }

            let mut profiles: Vec<SyncedProfile> = by_id.into_values().collect();
            profiles.sort_by(|a, b| {
                a.name
                    .to_ascii_lowercase()
                    .cmp(&b.name.to_ascii_lowercase())
                    .then_with(|| a.id.cmp(&b.id))
            });

            let mut routes_by_id: HashMap<String, (u64, Value)> = HashMap::new();
            for r in &local.routes {
                let Some((id, ts)) = route_id_and_ts(r) else { continue };
                if del_routes.get(&id).copied().unwrap_or(0) > ts {
                    continue;
                }
                let mut cloned = r.clone();
                remap_route_profile_ids(&mut cloned, &id_remap);
                routes_by_id.insert(id, (ts, cloned));
            }
            for rr in &remote.routes {
                let Some((id, ts)) = route_id_and_ts(rr) else { continue };
                if del_routes.get(&id).copied().unwrap_or(0) > ts {
                    continue;
                }
                let mut cloned = rr.clone();
                remap_route_profile_ids(&mut cloned, &id_remap);
                match routes_by_id.get(&id) {
                    Some((local_ts, _)) if *local_ts >= ts => {}
                    _ => {
                        routes_by_id.insert(id, (ts, cloned));
                    }
                }
            }

            let mut routes: Vec<Value> = routes_by_id.into_values().map(|(_, v)| v).collect();
            routes.sort_by(|a, b| {
                let na = a.get("name").and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
                let nb = b.get("name").and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
                let ia = a.get("id").and_then(Value::as_str).unwrap_or("");
                let ib = b.get("id").and_then(Value::as_str).unwrap_or("");
                na.cmp(&nb).then_with(|| ia.cmp(ib))
            });

            VaultPayload {
                schema: 1,
                updated_at: now_unix().max(local.updated_at).max(remote.updated_at),
                profiles,
                routes,
                deleted_profiles: del_profiles,
                deleted_routes: del_routes,
            }
        }
    };

    if merged.updated_at == 0 {
        merged.updated_at = now_unix();
    }

    let mut summary = SyncDiffSummary {
        total_profiles: merged.profiles.len(),
        total_routes: merged.routes.len(),
        ..Default::default()
    };

    let merged_profile_ids: HashSet<&str> = merged.profiles.iter().map(|p| p.id.as_str()).collect();
    for p in &merged.profiles {
        match local_profile_map.get(p.id.as_str()) {
            None => summary.added_profiles += 1,
            Some(old)
                if old.name != p.name
                    || old.gateway != p.gateway
                    || old.model_catalog_url != p.model_catalog_url
                    || old.api_key != p.api_key =>
            {
                summary.updated_profiles += 1;
            }
            _ => {}
        }
    }
    for id in local_profile_map.keys() {
        if !merged_profile_ids.contains(id) {
            summary.removed_profiles += 1;
        }
    }

    let merged_route_ids: HashSet<String> = merged
        .routes
        .iter()
        .filter_map(|r| route_id_and_ts(r).map(|(id, _)| id))
        .collect();
    for r in &merged.routes {
        let Some((id, _)) = route_id_and_ts(r) else { continue };
        match local_route_map.get(&id) {
            None => summary.added_routes += 1,
            Some(old) if **old != *r => summary.updated_routes += 1,
            _ => {}
        }
    }
    for id in local_route_map.keys() {
        if !merged_route_ids.contains(id) {
            summary.removed_routes += 1;
        }
    }

    (merged, summary)
}

// ---------------------------------------------------------------------------
// Sync Metadata Storage & Keyring Helpers
// ---------------------------------------------------------------------------

pub fn sync_path(root: &Path) -> PathBuf {
    root.join("sync.json")
}

pub fn load_sync_settings(root: &Path) -> SyncSettings {
    let path = sync_path(root);
    if path.is_symlink() || !path.is_file() {
        return SyncSettings::default();
    }
    fs::read_to_string(&path)
        .ok()
        .and_then(|text| serde_json::from_str::<SyncSettings>(&text).ok())
        .unwrap_or_default()
}

pub fn save_sync_settings(root: &Path, settings: &SyncSettings) -> Result<(), String> {
    let path = sync_path(root);
    if path.is_symlink() || root.is_symlink() {
        return Err("同步配置文件路径无效".into());
    }
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    let text = serde_json::to_string_pretty(settings).map_err(|e| e.to_string())?;
    let tmp = root.join(format!("sync.{}.tmp", Uuid::new_v4().simple()));
    fs::write(&tmp, text).map_err(|e| e.to_string())?;
    fs::rename(&tmp, &path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        e.to_string()
    })
}

pub fn note_profile_changed(root: &Path, profile_id: &str) {
    let mut settings = load_sync_settings(root);
    let ts = now_unix();
    settings.profile_timestamps.insert(profile_id.to_string(), ts);
    settings.deleted_profiles.remove(profile_id);
    let _ = save_sync_settings(root, &settings);
}

pub fn note_profile_deleted(root: &Path, profile_id: &str) {
    let mut settings = load_sync_settings(root);
    let ts = now_unix();
    settings.profile_timestamps.remove(profile_id);
    settings.deleted_profiles.insert(profile_id.to_string(), ts);
    let _ = save_sync_settings(root, &settings);
}

pub fn note_route_changed(root: &Path, route_id: &str) {
    let mut settings = load_sync_settings(root);
    let ts = now_unix();
    settings.route_timestamps.insert(route_id.to_string(), ts);
    settings.deleted_routes.remove(route_id);
    let _ = save_sync_settings(root, &settings);
}

pub fn note_route_deleted(root: &Path, route_id: &str) {
    let mut settings = load_sync_settings(root);
    let ts = now_unix();
    settings.route_timestamps.remove(route_id);
    settings.deleted_routes.insert(route_id.to_string(), ts);
    let _ = save_sync_settings(root, &settings);
}

fn read_secret(key: &str) -> Option<String> {
    key_entry(key)
        .ok()
        .and_then(|entry| entry.get_password().ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn write_secret(key: &str, value: &str) -> Result<(), String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        clear_secret(key);
        return Ok(());
    }
    key_entry(key)?
        .set_password(trimmed)
        .map_err(|e| format!("保存同步凭据到系统凭据管理器失败：{e}"))
}

fn clear_secret(key: &str) {
    if let Ok(entry) = key_entry(key) {
        let _ = entry.delete_credential();
    }
}

// ---------------------------------------------------------------------------
// HTTP Transports (GitHub Private Gist & WebDAV / HTTPS Single-File)
// ---------------------------------------------------------------------------

fn sync_http_client(endpoint: &str) -> Result<Client, String> {
    let url = Url::parse(endpoint).map_err(|_| "同步地址格式无效")?;
    let is_loopback = url
        .host_str()
        .is_some_and(|h| h.eq_ignore_ascii_case("localhost") || h.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback()));
    let mut builder = Client::builder()
        .user_agent("agent-workbench/1.2")
        .timeout(Duration::from_secs(25));
    if is_loopback {
        builder = builder.no_proxy();
    } else if let Some(proxy_val) = ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
        .into_iter()
        .find_map(|k| std::env::var(k).ok().filter(|v| !v.is_empty()))
    {
        let proxy = reqwest::Proxy::all(proxy_val).map_err(|_| "同步代理地址无效，请检查 HTTPS_PROXY 或 ALL_PROXY")?;
        builder = builder.proxy(proxy.no_proxy(reqwest::NoProxy::from_env()));
    }
    builder.build().map_err(|_| "无法创建同步 HTTP 客户端".to_string())
}

fn is_lan_or_loopback_host(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") || host.ends_with(".local") || host.ends_with(".lan") {
        return true;
    }
    let clean = host.trim_matches(|c| c == '[' || c == ']');
    match clean.parse::<IpAddr>() {
        Ok(IpAddr::V4(v4)) => v4.is_loopback() || v4.is_private() || v4.is_link_local(),
        Ok(IpAddr::V6(v6)) => v6.is_loopback() || ((v6.segments()[0] & 0xfe00) == 0xfc00),
        Err(_) => false,
    }
}

pub fn validate_webdav_url(raw: &str, allow_insecure_lan: bool) -> Result<String, String> {
    let trimmed = raw.trim();
    let url = Url::parse(trimmed).map_err(|_| "WebDAV 同步地址必须是完整的 http(s):// URL")?;
    if !matches!(url.scheme(), "https" | "http") || url.host_str().is_none() {
        return Err("WebDAV 同步地址仅支持 HTTPS（或本机/可信局域网 HTTP）".into());
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err("请勿将账号密码写在 URL 中，请填写在下方凭据栏".into());
    }
    if url.scheme() == "http" {
        let host = url.host_str().unwrap_or("");
        let loopback = host.eq_ignore_ascii_case("localhost")
            || host.trim_matches(|c| c == '[' || c == ']').parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback());
        if !loopback && !(allow_insecure_lan && is_lan_or_loopback_host(host)) {
            return Err("远程 WebDAV 地址必须使用 HTTPS；如为可信局域网请勾选允许局域网 HTTP".into());
        }
    }
    Ok(trimmed.to_string())
}

pub async fn verify_github_token(api_base: &str, token: &str) -> Result<String, String> {
    let token = token.trim();
    if token.is_empty() || token.chars().any(char::is_whitespace) {
        return Err("请粘贴有效的 GitHub Token（需包含 gist 权限）".into());
    }
    let base = api_base.trim_end_matches('/');
    let url = format!("{base}/user");
    let client = sync_http_client(&url)?;
    let resp = client
        .get(&url)
        .header("Authorization", format!("Bearer {token}"))
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .send()
        .await
        .map_err(|_| "连接 GitHub 失败，请检查网络或代理设置".to_string())?;
    let status = resp.status();
    if status.as_u16() == 401 {
        return Err("GitHub Token 无效或已过期，请重新生成".into());
    }
    if !status.is_success() {
        return Err(format!("验证 GitHub 身份失败：HTTP {}", status.as_u16()));
    }
    // Classic PATs include X-OAuth-Scopes; reject early if missing `gist`.
    if let Some(scopes) = resp.headers().get("x-oauth-scopes").and_then(|v| v.to_str().ok()) {
        let has_gist = scopes
            .split(',')
            .map(str::trim)
            .any(|scope| scope == "gist");
        if !scopes.trim().is_empty() && !has_gist {
            return Err("该 GitHub Token 缺少 gist 权限，请勾选 gist 后重新生成".into());
        }
    }
    let body: Value = resp.json().await.map_err(|_| "GitHub 用户响应解析失败")?;
    let login = body["login"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or("无法读取 GitHub 用户名")?;
    Ok(login.to_string())
}

pub async fn github_pull(
    api_base: &str,
    token: &str,
    gist_id: Option<&str>,
) -> Result<(Option<String>, Option<VaultEnvelope>), String> {
    let base = api_base.trim_end_matches('/');
    let client = sync_http_client(base)?;

    let mut target_id = gist_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    if target_id.is_none() {
        let list_url = format!("{base}/gists?per_page=100");
        let resp = client
            .get(&list_url)
            .header("Authorization", format!("Bearer {token}"))
            .header("Accept", "application/vnd.github+json")
            .header("X-GitHub-Api-Version", "2022-11-28")
            .send()
            .await
            .map_err(|_| "读取 GitHub Gist 列表失败".to_string())?;
        if resp.status().as_u16() == 401 || resp.status().as_u16() == 403 {
            return Err("GitHub Token 无权访问 Gist，请确认已勾选 gist 权限".into());
        }
        if !resp.status().is_success() {
            return Err(format!("查询 GitHub Gist 失败：HTTP {}", resp.status().as_u16()));
        }
        let rows: Vec<Value> = resp.json().await.map_err(|_| "GitHub Gist 列表格式无效")?;
        for row in rows {
            if row["files"].get(GIST_FILENAME).is_some() {
                if row["public"].as_bool() == Some(true) {
                    return Err("检测到同名公开 Gist，为防数据暴露已拒绝使用；请删除该公开 Gist 后重试".into());
                }
                if let Some(id) = row["id"].as_str() {
                    target_id = Some(id.to_string());
                    break;
                }
            }
        }
    }

    let Some(id) = target_id else {
        return Ok((None, None));
    };

    let get_url = format!("{base}/gists/{id}");
    let resp = client
        .get(&get_url)
        .header("Authorization", format!("Bearer {token}"))
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .send()
        .await
        .map_err(|_| "读取 GitHub 保险库 Gist 失败".to_string())?;
    if resp.status().as_u16() == 404 {
        return Ok((None, None));
    }
    if !resp.status().is_success() {
        return Err(format!("读取 GitHub Gist 失败：HTTP {}", resp.status().as_u16()));
    }
    let gist: Value = resp.json().await.map_err(|_| "GitHub Gist 响应格式无效")?;
    if gist["public"].as_bool() == Some(true) {
        return Err("目标 Gist 为公开状态，已拒绝同步；请仅使用私有 Secret Gist".into());
    }
    let Some(file_obj) = gist["files"].get(GIST_FILENAME) else {
        return Ok((Some(id), None));
    };
    let content = if file_obj["truncated"].as_bool() == Some(true) {
        let raw_url = file_obj["raw_url"].as_str().ok_or("远端保险库文件被截断且缺少 raw_url")?;
        let raw_resp = client
            .get(raw_url)
            .header("Authorization", format!("Bearer {token}"))
            .send()
            .await
            .map_err(|_| "下载完整保险库密文失败".to_string())?;
        if !raw_resp.status().is_success() {
            return Err(format!("下载完整保险库失败：HTTP {}", raw_resp.status().as_u16()));
        }
        raw_resp.text().await.map_err(|_| "读取完整保险库失败")?
    } else {
        file_obj["content"].as_str().unwrap_or("").to_string()
    };
    if content.trim().is_empty() {
        return Ok((Some(id), None));
    }
    let envelope: VaultEnvelope =
        serde_json::from_str(&content).map_err(|_| "远端 Gist 中的保险库 JSON 格式损坏")?;
    Ok((Some(id), Some(envelope)))
}

pub async fn github_push(
    api_base: &str,
    token: &str,
    gist_id: Option<&str>,
    envelope: &VaultEnvelope,
) -> Result<String, String> {
    let base = api_base.trim_end_matches('/');
    let client = sync_http_client(base)?;
    let content = serde_json::to_string_pretty(envelope).map_err(|e| format!("编码保险库失败：{e}"))?;

    let (method_is_patch, url, body) = match gist_id.map(str::trim).filter(|s| !s.is_empty()) {
        Some(id) => (
            true,
            format!("{base}/gists/{id}"),
            json!({
                "description": "Agent Workbench Encrypted Vault (E2EE)",
                "files": { GIST_FILENAME: { "content": content } }
            }),
        ),
        None => (
            false,
            format!("{base}/gists"),
            json!({
                "description": "Agent Workbench Encrypted Vault (E2EE)",
                "public": false,
                "files": { GIST_FILENAME: { "content": content } }
            }),
        ),
    };

    let req = if method_is_patch {
        client.patch(&url)
    } else {
        client.post(&url)
    };
    let resp = req
        .header("Authorization", format!("Bearer {token}"))
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .json(&body)
        .send()
        .await
        .map_err(|_| "上传加密保险库到 GitHub 失败".to_string())?;
    let status = resp.status();
    if status.as_u16() == 401 || status.as_u16() == 403 {
        return Err("GitHub Token 无权写入 Gist，请确认已勾选 gist 权限".into());
    }
    if !status.is_success() {
        return Err(format!("写入 GitHub Gist 失败：HTTP {}", status.as_u16()));
    }
    let saved: Value = resp.json().await.map_err(|_| "GitHub 返回的 Gist 响应无效")?;
    if saved["public"].as_bool() == Some(true) {
        return Err("安全校验失败：远端 Gist 必须为私有".into());
    }
    let id = saved["id"]
        .as_str()
        .map(str::to_string)
        .or_else(|| gist_id.map(str::to_string))
        .ok_or("未收到远端 Gist ID")?;
    Ok(id)
}

fn apply_webdav_auth(req: reqwest::RequestBuilder, user: &str, password: &str) -> reqwest::RequestBuilder {
    let u = user.trim();
    let p = password.trim();
    if !u.is_empty() {
        req.basic_auth(u, Some(p))
    } else if !p.is_empty() {
        req.bearer_auth(p)
    } else {
        req
    }
}

pub async fn webdav_pull(
    url: &str,
    user: &str,
    password: &str,
    allow_insecure_lan: bool,
) -> Result<Option<VaultEnvelope>, String> {
    let valid = validate_webdav_url(url, allow_insecure_lan)?;
    let client = sync_http_client(&valid)?;
    let resp = apply_webdav_auth(client.get(&valid), user, password)
        .send()
        .await
        .map_err(|_| "连接 WebDAV 同步地址失败，请检查网络与地址".to_string())?;
    let status = resp.status();
    if status.as_u16() == 404 {
        return Ok(None);
    }
    if status.as_u16() == 401 || status.as_u16() == 403 {
        return Err("WebDAV 认证失败，请检查用户名或密码/Token".into());
    }
    if !status.is_success() {
        return Err(format!("读取 WebDAV 保险库失败：HTTP {}", status.as_u16()));
    }
    let text = resp.text().await.map_err(|_| "读取 WebDAV 响应失败")?;
    if text.trim().is_empty() {
        return Ok(None);
    }
    let envelope: VaultEnvelope =
        serde_json::from_str(&text).map_err(|_| "WebDAV 保险库文件格式无效")?;
    Ok(Some(envelope))
}

pub async fn webdav_push(
    url: &str,
    user: &str,
    password: &str,
    allow_insecure_lan: bool,
    envelope: &VaultEnvelope,
) -> Result<(), String> {
    let valid = validate_webdav_url(url, allow_insecure_lan)?;
    let client = sync_http_client(&valid)?;
    let body = serde_json::to_string_pretty(envelope).map_err(|e| format!("序列化保险库失败：{e}"))?;
    let resp = apply_webdav_auth(client.put(&valid), user, password)
        .header("Content-Type", "application/json; charset=utf-8")
        .body(body)
        .send()
        .await
        .map_err(|_| "上传保险库到 WebDAV 失败".to_string())?;
    let status = resp.status();
    if status.as_u16() == 401 || status.as_u16() == 403 {
        return Err("WebDAV 写入被拒绝，请检查权限与凭据".into());
    }
    if !status.is_success() {
        return Err(format!("写入 WebDAV 保险库失败：HTTP {}", status.as_u16()));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Local State Snapshot <-> Apply
// ---------------------------------------------------------------------------

fn config_root(state: &AppState) -> Result<PathBuf, String> {
    state
        .config_path
        .parent()
        .map(Path::to_path_buf)
        .ok_or_else(|| "配置目录无效".to_string())
}

fn collect_local_payload(state: &AppState, settings: &SyncSettings) -> Result<VaultPayload, String> {
    let root = config_root(state)?;
    let now = now_unix();
    let config = state.config.lock().map_err(|_| "配置锁异常")?.clone();
    let mut profiles = Vec::new();
    for p in &config.profiles {
        let api_key = key_entry(&p.id)
            .ok()
            .and_then(|e| e.get_password().ok())
            .map(|k| k.trim().to_string())
            .unwrap_or_default();
        let ts = settings.profile_timestamps.get(&p.id).copied().unwrap_or(now);
        profiles.push(SyncedProfile {
            id: p.id.clone(),
            name: p.name.clone(),
            gateway: p.gateway.clone(),
            model_catalog_url: p.model_catalog_url.clone(),
            api_key,
            updated_at: ts,
        });
    }
    let routes_raw = router::load_routes(&root);
    let mut routes = Vec::new();
    for r in routes_raw {
        let ts = settings.route_timestamps.get(&r.id).copied().unwrap_or(now);
        if let Ok(mut val) = serde_json::to_value(&r) {
            if let Some(obj) = val.as_object_mut() {
                obj.insert("updated_at".into(), json!(ts));
            }
            routes.push(val);
        }
    }
    Ok(VaultPayload {
        schema: 1,
        updated_at: now,
        profiles,
        routes,
        deleted_profiles: settings.deleted_profiles.clone(),
        deleted_routes: settings.deleted_routes.clone(),
    })
}

fn apply_merged_payload(
    state: &AppState,
    merged: &VaultPayload,
    settings: &mut SyncSettings,
) -> Result<(), String> {
    let root = config_root(state)?;
    let now = now_unix();

    let mut next_profiles = Vec::new();
    let mut next_profile_ts = HashMap::new();
    let mut kept_ids = HashSet::new();

    for sp in &merged.profiles {
        let name = sp.name.trim();
        if name.is_empty() || sp.id.trim().is_empty() {
            continue;
        }
        let Ok(gateway) = normalize_gateway(&sp.gateway) else { continue };
        let model_catalog_url = normalize_model_catalog_url(&sp.model_catalog_url).unwrap_or_default();
        let id = sp.id.trim().to_string();
        if !sp.api_key.trim().is_empty() {
            key_entry(&id)?
                .set_password(sp.api_key.trim())
                .map_err(|e| format!("写入同步后的 Key 到 Windows 凭据管理器失败：{e}"))?;
        }
        kept_ids.insert(id.clone());
        next_profile_ts.insert(id.clone(), if sp.updated_at > 0 { sp.updated_at } else { now });
        next_profiles.push(KeyProfile {
            id,
            name: name.to_string(),
            gateway,
            model_catalog_url,
        });
    }

    // Remove deleted credentials & update AppConfig atomically.
    {
        let mut config = state.config.lock().map_err(|_| "配置锁异常")?;
        let removed_ids: Vec<String> = config
            .profiles
            .iter()
            .filter(|p| !kept_ids.contains(&p.id))
            .map(|p| p.id.clone())
            .collect();
        let original = config.clone();
        config.profiles = next_profiles;
        if !config.selected_profile_id.starts_with("route-")
            && !config.profiles.iter().any(|p| p.id == config.selected_profile_id)
        {
            config.selected_profile_id = config
                .profiles
                .first()
                .map(|p| p.id.clone())
                .unwrap_or_default();
        }
        if let Err(err) = write_config(&state.config_path, &config) {
            *config = original;
            return Err(err);
        }
        for rid in removed_ids {
            if let Ok(entry) = key_entry(&rid) {
                let _ = entry.delete_credential();
            }
        }
    }

    // Apply routes cleanly through normalize_route + live proxy sync.
    let mut valid_routes = Vec::new();
    let mut next_route_ts = HashMap::new();
    for val in &merged.routes {
        let ts = val.get("updated_at").and_then(Value::as_u64).unwrap_or(now);
        if let Ok(raw_route) = serde_json::from_value::<router::RouteConfig>(val.clone()) {
            if let Ok(clean) = router::normalize_route(raw_route) {
                next_route_ts.insert(clean.id.clone(), if ts > 0 { ts } else { now });
                valid_routes.push(clean);
            }
        }
    }
    router::save_routes(&root, &valid_routes)?;
    state.router.sync_routes(valid_routes);

    settings.profile_timestamps = next_profile_ts;
    settings.route_timestamps = next_route_ts;
    settings.deleted_profiles = merged.deleted_profiles.clone();
    settings.deleted_routes = merged.deleted_routes.clone();
    Ok(())
}

fn build_status(state: &AppState, settings: &SyncSettings) -> Result<VaultSyncStatus, String> {
    let root = config_root(state)?;
    let local_profile_count = state.config.lock().map_err(|_| "配置锁异常")?.profiles.len();
    let local_route_count = router::load_routes(&root).len();
    let connected = match settings.provider.as_str() {
        "github_gist" => !settings.github_login.is_empty() && read_secret(SECRET_GITHUB_TOKEN).is_some(),
        "webdav" => !settings.webdav_url.is_empty(),
        _ => false,
    };
    Ok(VaultSyncStatus {
        connected,
        provider: settings.provider.clone(),
        github_login: settings.github_login.clone(),
        gist_id: settings.gist_id.clone(),
        webdav_url: settings.webdav_url.clone(),
        webdav_user: settings.webdav_user.clone(),
        allow_insecure_lan: settings.allow_insecure_lan,
        has_passphrase: read_secret(SECRET_PASSPHRASE).is_some(),
        last_synced_at: settings.last_synced_at,
        last_sync_summary: settings.last_sync_summary.clone(),
        local_profile_count,
        local_route_count,
    })
}

async fn execute_sync(
    state: &AppState,
    direction: SyncDirection,
    passphrase_override: Option<&str>,
) -> Result<SyncActionResult, String> {
    let root = config_root(state)?;
    let mut settings = load_sync_settings(&root);
    let passphrase = passphrase_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| read_secret(SECRET_PASSPHRASE))
        .ok_or("请先输入端到端同步口令")?;

    let local = collect_local_payload(state, &settings)?;
    let remote_envelope = match settings.provider.as_str() {
        "github_gist" => {
            let token = read_secret(SECRET_GITHUB_TOKEN)
                .ok_or("未找到 GitHub 登录凭据，请重新登录")?;
            let (discovered_id, env) =
                github_pull(GITHUB_API_BASE, &token, Some(&settings.gist_id)).await?;
            if let Some(id) = discovered_id {
                settings.gist_id = id;
            }
            env
        }
        "webdav" => {
            let password = read_secret(SECRET_WEBDAV_PASSWORD).unwrap_or_default();
            webdav_pull(&settings.webdav_url, &settings.webdav_user, &password, settings.allow_insecure_lan).await?
        }
        _ => return Err("尚未配置多端同步，请先登录 GitHub 或配置 WebDAV".into()),
    };

    let remote_payload = match remote_envelope {
        Some(env) => decrypt_payload(&env, &passphrase)?,
        None => {
            if direction == SyncDirection::Pull {
                return Err("远端保险库为空，尚未推送过配置".into());
            }
            VaultPayload::default()
        }
    };

    let (merged, summary) = merge_vaults(&local, &remote_payload, direction);
    apply_merged_payload(state, &merged, &mut settings)?;

    if direction != SyncDirection::Pull {
        let encrypted = encrypt_payload(&merged, &passphrase, &device_name())?;
        match settings.provider.as_str() {
            "github_gist" => {
                let token = read_secret(SECRET_GITHUB_TOKEN)
                    .ok_or("未找到 GitHub 登录凭据")?;
                let id = github_push(
                    GITHUB_API_BASE,
                    &token,
                    (!settings.gist_id.is_empty()).then_some(settings.gist_id.as_str()),
                    &encrypted,
                )
                .await?;
                settings.gist_id = id;
            }
            "webdav" => {
                let password = read_secret(SECRET_WEBDAV_PASSWORD).unwrap_or_default();
                webdav_push(
                    &settings.webdav_url,
                    &settings.webdav_user,
                    &password,
                    settings.allow_insecure_lan,
                    &encrypted,
                )
                .await?;
            }
            _ => {}
        }
    }

    if let Some(p) = passphrase_override.map(str::trim).filter(|s| !s.is_empty()) {
        write_secret(SECRET_PASSPHRASE, p)?;
    }
    let message = summary.format_zh(direction);
    settings.last_synced_at = now_unix();
    settings.last_sync_summary = message.clone();
    save_sync_settings(&root, &settings)?;
    let status = build_status(state, &settings)?;
    Ok(SyncActionResult { status, summary, message })
}

// ---------------------------------------------------------------------------
// Tauri Commands
// ---------------------------------------------------------------------------

#[tauri::command]
pub fn vault_sync_status(state: State<'_, AppState>) -> Result<VaultSyncStatus, String> {
    let root = config_root(&state)?;
    let settings = load_sync_settings(&root);
    build_status(&state, &settings)
}

#[tauri::command]
pub fn vault_sync_read_gh_token() -> Result<String, String> {
    let output = Command::new("gh")
        .args(["auth", "token"])
        .output()
        .map_err(|_| "未检测到本机 GitHub CLI (gh)，请使用上方链接一键创建仅含 gist 权限的 Token".to_string())?;
    if !output.status.success() {
        return Err("本机 gh 尚未登录，请先运行 gh auth login 或粘贴 Token".into());
    }
    let token = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if token.is_empty() {
        return Err("未能从本机 gh 读取到 Token".into());
    }
    Ok(token)
}

#[derive(Deserialize)]
pub struct ConnectGitHubRequest {
    pub token: String,
    pub passphrase: String,
    #[serde(default)]
    pub gist_id: String,
}

#[tauri::command]
pub async fn vault_sync_connect_github(
    request: ConnectGitHubRequest,
    state: State<'_, AppState>,
) -> Result<SyncActionResult, String> {
    let token = request.token.trim();
    let passphrase = request.passphrase.trim();
    if passphrase.len() < 6 {
        return Err("端到端同步口令至少需要 6 位字符，用于本地加密 API Key".into());
    }
    let login = verify_github_token(GITHUB_API_BASE, token).await?;
    let root = config_root(&state)?;
    let mut settings = load_sync_settings(&root);
    settings.provider = "github_gist".into();
    settings.github_login = login;
    settings.gist_id = request.gist_id.trim().to_string();
    write_secret(SECRET_GITHUB_TOKEN, token)?;
    write_secret(SECRET_PASSPHRASE, passphrase)?;
    save_sync_settings(&root, &settings)?;
    execute_sync(&state, SyncDirection::Merge, Some(passphrase)).await
}

#[derive(Deserialize)]
pub struct ConnectWebDavRequest {
    pub url: String,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub password: String,
    pub passphrase: String,
    #[serde(default)]
    pub allow_insecure_lan: bool,
}

#[tauri::command]
pub async fn vault_sync_connect_webdav(
    request: ConnectWebDavRequest,
    state: State<'_, AppState>,
) -> Result<SyncActionResult, String> {
    let passphrase = request.passphrase.trim();
    if passphrase.len() < 6 {
        return Err("端到端同步口令至少需要 6 位字符，用于本地加密 API Key".into());
    }
    let url = validate_webdav_url(&request.url, request.allow_insecure_lan)?;
    let root = config_root(&state)?;
    let mut settings = load_sync_settings(&root);
    settings.provider = "webdav".into();
    settings.webdav_url = url;
    settings.webdav_user = request.username.trim().to_string();
    settings.allow_insecure_lan = request.allow_insecure_lan;
    write_secret(SECRET_WEBDAV_PASSWORD, request.password.trim())?;
    write_secret(SECRET_PASSPHRASE, passphrase)?;
    save_sync_settings(&root, &settings)?;
    execute_sync(&state, SyncDirection::Merge, Some(passphrase)).await
}

#[tauri::command]
pub fn vault_sync_disconnect(state: State<'_, AppState>) -> Result<VaultSyncStatus, String> {
    let root = config_root(&state)?;
    let mut settings = load_sync_settings(&root);
    settings.provider.clear();
    settings.github_login.clear();
    settings.gist_id.clear();
    settings.webdav_url.clear();
    settings.webdav_user.clear();
    settings.allow_insecure_lan = false;
    settings.last_sync_summary = "已退出多端同步（本机配置与 Key 完整保留）".into();
    clear_secret(SECRET_GITHUB_TOKEN);
    clear_secret(SECRET_WEBDAV_PASSWORD);
    clear_secret(SECRET_PASSPHRASE);
    save_sync_settings(&root, &settings)?;
    build_status(&state, &settings)
}

#[tauri::command]
pub async fn vault_sync_now(
    direction: Option<String>,
    passphrase: Option<String>,
    state: State<'_, AppState>,
) -> Result<SyncActionResult, String> {
    let dir = SyncDirection::parse(direction.as_deref().unwrap_or("merge"))?;
    execute_sync(&state, dir, passphrase.as_deref()).await
}

#[tauri::command]
pub fn vault_sync_pairing_code(
    include_passphrase: bool,
    state: State<'_, AppState>,
) -> Result<PairingCodeResponse, String> {
    let root = config_root(&state)?;
    let settings = load_sync_settings(&root);
    let passphrase = if include_passphrase {
        read_secret(SECRET_PASSPHRASE).unwrap_or_default()
    } else {
        String::new()
    };
    let bundle = match settings.provider.as_str() {
        "github_gist" => {
            let token = read_secret(SECRET_GITHUB_TOKEN)
                .ok_or("请先登录 GitHub 同步，再生成跨设备同步码")?;
            PairingBundle {
                v: 1,
                provider: "github_gist".into(),
                github_token: token,
                gist_id: settings.gist_id,
                webdav_url: String::new(),
                webdav_user: String::new(),
                webdav_password: String::new(),
                allow_insecure_lan: false,
                passphrase: passphrase.clone(),
            }
        }
        "webdav" => {
            let password = read_secret(SECRET_WEBDAV_PASSWORD).unwrap_or_default();
            PairingBundle {
                v: 1,
                provider: "webdav".into(),
                github_token: String::new(),
                gist_id: String::new(),
                webdav_url: settings.webdav_url,
                webdav_user: settings.webdav_user,
                webdav_password: password,
                allow_insecure_lan: settings.allow_insecure_lan,
                passphrase: passphrase.clone(),
            }
        }
        _ => return Err("尚未启用多端同步".into()),
    };
    Ok(PairingCodeResponse {
        code: encode_pairing_code(&bundle)?,
        has_passphrase: !passphrase.is_empty(),
    })
}

#[tauri::command]
pub async fn vault_sync_apply_pairing_code(
    code: String,
    passphrase: Option<String>,
    state: State<'_, AppState>,
) -> Result<SyncActionResult, String> {
    let bundle = decode_pairing_code(&code)?;
    let effective_pass = passphrase
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| (!bundle.passphrase.trim().is_empty()).then_some(bundle.passphrase.trim()))
        .ok_or("该同步码未包含口令，请同时输入你的端到端同步口令")?
        .to_string();
    match bundle.provider.as_str() {
        "github_gist" => {
            vault_sync_connect_github(
                ConnectGitHubRequest {
                    token: bundle.github_token,
                    passphrase: effective_pass,
                    gist_id: bundle.gist_id,
                },
                state,
            )
            .await
        }
        "webdav" => {
            vault_sync_connect_webdav(
                ConnectWebDavRequest {
                    url: bundle.webdav_url,
                    username: bundle.webdav_user,
                    password: bundle.webdav_password,
                    passphrase: effective_pass,
                    allow_insecure_lan: bundle.allow_insecure_lan,
                },
                state,
            )
            .await
        }
        _ => Err("不支持的同步后端".into()),
    }
}

#[tauri::command]
pub fn vault_sync_export_encrypted(
    passphrase: String,
    state: State<'_, AppState>,
) -> Result<String, String> {
    let pass = passphrase.trim();
    if pass.len() < 6 {
        return Err("导出备份口令至少需要 6 位字符".into());
    }
    let root = config_root(&state)?;
    let settings = load_sync_settings(&root);
    let payload = collect_local_payload(&state, &settings)?;
    let env = encrypt_payload(&payload, pass, &device_name())?;
    serde_json::to_string_pretty(&env).map_err(|e| format!("序列化加密备份失败：{e}"))
}

#[tauri::command]
pub fn vault_sync_import_encrypted(
    envelope_json: String,
    passphrase: String,
    mode: Option<String>,
    state: State<'_, AppState>,
) -> Result<SyncActionResult, String> {
    let direction = SyncDirection::parse(mode.as_deref().unwrap_or("merge"))?;
    let env: VaultEnvelope =
        serde_json::from_str(envelope_json.trim()).map_err(|_| "加密备份文件格式无效")?;
    let remote = decrypt_payload(&env, passphrase.trim())?;
    let root = config_root(&state)?;
    let mut settings = load_sync_settings(&root);
    let local = collect_local_payload(&state, &settings)?;
    let (merged, summary) = merge_vaults(&local, &remote, direction);
    apply_merged_payload(&state, &merged, &mut settings)?;
    let message = summary.format_zh(direction);
    settings.last_sync_summary = message.clone();
    save_sync_settings(&root, &settings)?;
    let status = build_status(&state, &settings)?;
    Ok(SyncActionResult { status, summary, message })
}

// ---------------------------------------------------------------------------
// Tests (including Cross-Platform Byte-for-Byte Interoperability Vector)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;

    #[test]
    fn matches_shared_cross_platform_e2ee_test_vector() {
        let salt: [u8; 16] = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff];
        let nonce: [u8; 12] = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c];
        let plaintext = br#"{"schema":1,"profiles":[{"id":"p-demo","name":"Demo","gateway":"https://api.example.com/v1","api_key":"sk-secret-123"}],"routes":[]}"#;

        let env = encrypt_bytes_with_params(
            plaintext,
            "workbench-test-pass",
            &salt,
            &nonce,
            1000,
            1798447200,
            "TestDevice",
        )
        .unwrap();

        assert_eq!(env.salt, "ABEiM0RVZneImaq7zN3u/w==");
        assert_eq!(env.nonce, "AQIDBAUGBwgJCgsM");
        assert_eq!(
            env.ciphertext,
            "x3O+mxMobzCzLXgvZgFJe5ZhF5I+/IdwT7sVtzTVXPpdPQ3M/rwFSwyGlNARYJmNeCswSZIUisHDC81EQQ4uTmPZvDwKa2iSOxiKqM+cgpyJxLZj8wqSp2IFrNoOgGvNJtgqbFJZv5pTh1ZEs3bYqZ1E0AfVDuUxw176jE17NAU5wHRWHHKRLXwY/dLGSLlTkam6AA=="
        );

        let decrypted = decrypt_bytes(&env, "workbench-test-pass").unwrap();
        assert_eq!(decrypted, plaintext);

        // Wrong passphrase must fail cleanly.
        assert!(decrypt_bytes(&env, "wrong-pass").is_err());

        // Tampered ciphertext must fail AEAD authentication.
        let mut tampered = env.clone();
        let mut bytes = B64.decode(&tampered.ciphertext).unwrap();
        bytes[0] ^= 0x01;
        tampered.ciphertext = B64.encode(bytes);
        assert!(decrypt_bytes(&tampered, "workbench-test-pass").is_err());

        // Wrong AAD must be rejected.
        let mut wrong_aad = env;
        wrong_aad.aad = "other-aad".into();
        assert!(decrypt_bytes(&wrong_aad, "workbench-test-pass").is_err());
    }

    #[test]
    fn merge_respects_timestamps_tombstones_and_deduplicates_profiles() {
        let local = VaultPayload {
            schema: 1,
            updated_at: 200,
            profiles: vec![
                SyncedProfile {
                    id: "local-dup".into(),
                    name: "AutoBits".into(),
                    gateway: "https://api.autobits.cc".into(),
                    model_catalog_url: String::new(),
                    api_key: "sk-old".into(),
                    updated_at: 100,
                },
                SyncedProfile {
                    id: "p-deleted".into(),
                    name: "OldOne".into(),
                    gateway: "https://old.example.com".into(),
                    model_catalog_url: String::new(),
                    api_key: "sk-del".into(),
                    updated_at: 100,
                },
                SyncedProfile {
                    id: "p-local-only".into(),
                    name: "LocalOnly".into(),
                    gateway: "https://local.example.com".into(),
                    model_catalog_url: String::new(),
                    api_key: "sk-local".into(),
                    updated_at: 180,
                },
            ],
            routes: vec![json!({
                "id": "route-1",
                "name": "主路由",
                "protocol": "anthropic",
                "updated_at": 150,
                "rules": [{ "id": "r1", "label": "默认", "match_pattern": "*", "nodes": [{ "id": "n1", "profile_id": "local-dup" }] }]
            })],
            deleted_profiles: HashMap::new(),
            deleted_routes: HashMap::new(),
        };

        let mut remote_del = HashMap::new();
        remote_del.insert("p-deleted".into(), 190);
        let remote = VaultPayload {
            schema: 1,
            updated_at: 210,
            profiles: vec![
                SyncedProfile {
                    id: "p-mac-123".into(),
                    name: "AutoBits".into(),
                    gateway: "https://api.autobits.cc/".into(),
                    model_catalog_url: String::new(),
                    api_key: "sk-newer".into(),
                    updated_at: 205,
                },
                SyncedProfile {
                    id: "p-remote-new".into(),
                    name: "RemoteNew".into(),
                    gateway: "https://remote.example.com".into(),
                    model_catalog_url: String::new(),
                    api_key: "sk-remote".into(),
                    updated_at: 200,
                },
            ],
            routes: vec![],
            deleted_profiles: remote_del,
            deleted_routes: HashMap::new(),
        };

        let (merged, summary) = merge_vaults(&local, &remote, SyncDirection::Merge);
        let ids: Vec<&str> = merged.profiles.iter().map(|p| p.id.as_str()).collect();
        assert_eq!(ids, vec!["p-mac-123", "p-local-only", "p-remote-new"]);
        assert_eq!(merged.profiles[0].api_key, "sk-newer");
        // Route referencing deduplicated local-dup must be remapped to p-mac-123.
        assert_eq!(merged.routes[0]["rules"][0]["nodes"][0]["profile_id"], "p-mac-123");
        assert_eq!(summary.total_profiles, 3);
        assert_eq!(summary.total_routes, 1);
    }

    #[test]
    fn pairing_code_roundtrips_with_and_without_passphrase() {
        let bundle = PairingBundle {
            v: 1,
            provider: "github_gist".into(),
            github_token: "ghp_demo123".into(),
            gist_id: "gist42".into(),
            webdav_url: String::new(),
            webdav_user: String::new(),
            webdav_password: String::new(),
            allow_insecure_lan: false,
            passphrase: "my-secret-pass".into(),
        };
        let code = encode_pairing_code(&bundle).unwrap();
        assert!(code.starts_with(PAIRING_PREFIX));
        assert_eq!(decode_pairing_code(&code).unwrap(), bundle);
        assert!(decode_pairing_code("https://evil.example.com").is_err());
    }

    #[test]
    fn webdav_rejects_remote_http_and_embedded_credentials() {
        assert!(validate_webdav_url("http://cloud.example.com/vault.json", false).is_err());
        assert!(validate_webdav_url("https://user:pass@cloud.example.com/vault.json", false).is_err());
        assert!(validate_webdav_url("https://cloud.example.com/vault.json", false).is_ok());
        assert!(validate_webdav_url("http://127.0.0.1:8080/vault.json", false).is_ok());
        assert!(validate_webdav_url("http://192.168.1.50:5244/dav/vault.json", false).is_err());
        assert!(validate_webdav_url("http://192.168.1.50:5244/dav/vault.json", true).is_ok());
    }

    #[test]
    fn mock_github_gist_and_webdav_roundtrip() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());

        let salt = [7u8; 16];
        let nonce = [9u8; 12];
        let env = encrypt_bytes_with_params(
            br#"{"schema":1,"updated_at":1,"profiles":[],"routes":[]}"#,
            "pass1234",
            &salt,
            &nonce,
            1000,
            1,
            "Win",
        )
        .unwrap();
        let env_json = serde_json::to_string(&env).unwrap();
        let env_json_clone = env_json.clone();

        let server = std::thread::spawn(move || {
            for step in 0..4 {
                let (mut stream, _) = listener.accept().unwrap();
                stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut first = String::new();
                reader.read_line(&mut first).unwrap();
                let mut content_len = 0usize;
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" {
                        break;
                    }
                    if let Some(rest) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        content_len = rest.trim().parse().unwrap_or(0);
                    }
                }
                let mut req_body = vec![0u8; content_len];
                if content_len > 0 {
                    reader.read_exact(&mut req_body).unwrap();
                }
                let (status, extra_hdr, resp_body) = match step {
                    0 => {
                        assert!(first.starts_with("GET /user "));
                        ("200 OK", "X-OAuth-Scopes: gist\r\n", r#"{"login":"cassette"}"#.to_string())
                    }
                    1 => {
                        assert!(first.starts_with("POST /gists "));
                        let parsed: Value = serde_json::from_slice(&req_body).unwrap();
                        assert_eq!(parsed["public"], json!(false));
                        ("201 Created", "", r#"{"id":"gist-99","public":false}"#.to_string())
                    }
                    2 => {
                        assert!(first.starts_with("GET /gists/gist-99 "));
                        let body = json!({
                            "id": "gist-99",
                            "public": false,
                            "files": { GIST_FILENAME: { "content": env_json_clone, "truncated": false } }
                        });
                        ("200 OK", "", body.to_string())
                    }
                    _ => {
                        assert!(first.starts_with("PUT /dav/vault.json "));
                        assert!(serde_json::from_slice::<VaultEnvelope>(&req_body).is_ok());
                        ("204 No Content", "", String::new())
                    }
                };
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\n{extra_hdr}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                    resp_body.len()
                )
                .unwrap();
            }
        });

        tauri::async_runtime::block_on(async {
            let login = verify_github_token(&base, "ghp_test").await.unwrap();
            assert_eq!(login, "cassette");
            let id = github_push(&base, "ghp_test", None, &env).await.unwrap();
            assert_eq!(id, "gist-99");
            let (found_id, pulled) = github_pull(&base, "ghp_test", Some("gist-99")).await.unwrap();
            assert_eq!(found_id.as_deref(), Some("gist-99"));
            assert_eq!(pulled.unwrap().ciphertext, env.ciphertext);
            webdav_push(&format!("{base}/dav/vault.json"), "alice", "secret", false, &env)
                .await
                .unwrap();
        });
        server.join().unwrap();
    }
}
