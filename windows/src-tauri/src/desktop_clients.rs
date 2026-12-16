//! Private per-user binaries. Package URLs and hashes come only from the built-in catalog.
use semver::Version;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha512};
use std::{
    collections::HashMap,
    env, fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
use uuid::Uuid;

const CLIENTS: [&str; 3] = ["codex", "claude", "agy"];
const LIMIT: usize = 512 * 1024 * 1024;
type Result<T> = std::result::Result<T, String>;

#[derive(Deserialize)]
struct Package {
    url: String,
    version: String,
    sha512: String,
}

fn catalog() -> Result<HashMap<String, Package>> {
    let mut data: HashMap<String, HashMap<String, Package>> =
        serde_json::from_str(include_str!("../../../shared/desktop-clients.json"))
            .map_err(|_| "无法读取客户端清单")?;
    data.remove("win32-x64")
        .ok_or_else(|| "缺少 Windows 安装包".into())
}

fn root(id: &str) -> Result<PathBuf> {
    if !CLIENTS.contains(&id) {
        return Err("未知客户端".into());
    }
    env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("com.cassette.agentworkbench/clients").join(id))
        .ok_or_else(|| "无法定位本地应用目录".into())
}

fn binary(dir: &Path, id: &str) -> PathBuf {
    match id {
        "codex" => dir.join("package/vendor/x86_64-pc-windows-msvc/bin/codex.exe"),
        "claude" => dir.join("package/claude.exe"),
        _ => dir.join("agy.exe"),
    }
}

fn active(base: &Path, id: &str) -> Option<PathBuf> {
    let tag = fs::read_to_string(base.join("current")).ok()?;
    let dir = base.join(Uuid::parse_str(&tag).ok()?.to_string());
    let file = binary(&dir, id);
    file.is_file().then_some(file)
}

pub(super) fn managed(id: &str) -> Option<PathBuf> {
    active(&root(id).ok()?, id)
}

pub(super) fn directories() -> Vec<PathBuf> {
    let mut dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default())
        .filter(|p| p.is_absolute())
        .collect();
    for (var, sub) in [
        ("USERPROFILE", ".local/bin"),
        ("APPDATA", "npm"),
        ("LOCALAPPDATA", "agy/bin"),
    ] {
        if let Some(path) = env::var_os(var)
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
        {
            dirs.push(path.join(sub));
        }
    }
    dirs
}

pub(super) fn resolve(id: &str) -> Result<PathBuf> {
    if !CLIENTS.contains(&id) {
        return Err("未知客户端".into());
    }
    if let Some(file) = managed(id) {
        return Ok(file);
    }
    find_in(id, directories())
}

pub(super) fn find_in(id: &str, dirs: impl IntoIterator<Item = PathBuf>) -> Result<PathBuf> {
    for dir in dirs.into_iter().filter(|p| p.is_absolute()) {
        for ext in ["exe", "cmd", "ps1"] {
            let path = dir.join(format!("{id}.{ext}"));
            if path.is_file() {
                return Ok(path);
            }
        }
    }
    Err(format!("请在「更新与客户端」安装 {id}。"))
}

fn background(path: &Path) -> Command {
    #[cfg_attr(not(windows), allow(unused_mut))]
    let mut cmd = Command::new(path);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    cmd
}

fn version(file: &Path) -> Option<String> {
    // Never auto-execute arbitrary shell shims to probe a version.
    if file.extension()? != "exe" {
        return None;
    }
    let mut cmd = background(file);
    cmd.current_dir(file.parent()?)
        .env_clear()
        .env("DISABLE_AUTOUPDATER", "1");
    for key in [
        "SystemRoot",
        "WINDIR",
        "TEMP",
        "TMP",
        "PATH",
        "USERPROFILE",
        "APPDATA",
        "LOCALAPPDATA",
    ] {
        if let Some(value) = env::var_os(key) {
            cmd.env(key, value);
        }
    }
    let mut child = cmd
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .ok()?;
    let start = Instant::now();
    while child.try_wait().ok()?.is_none() {
        if start.elapsed() > Duration::from_secs(8) {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
        std::thread::sleep(Duration::from_millis(60));
    }
    let output = child.wait_with_output().ok()?;
    if !output.status.success() {
        return None;
    }
    let data = if output.stdout.is_empty() {
        &output.stderr
    } else {
        &output.stdout
    };
    let text = String::from_utf8_lossy(data);
    text.split(|c: char| !(c.is_ascii_digit() || c == '.'))
        .find(|s| Version::parse(s).is_ok())
        .map(str::to_string)
}

#[derive(Serialize, PartialEq)]
pub(super) struct Row {
    id: String,
    path: Option<PathBuf>,
    source: &'static str,
    version: Option<String>,
    target: String,
    newer: bool,
    installable: bool,
}

fn inspect(id: &str, package: &Package) -> Row {
    let path = resolve(id).ok();
    let source = if path.is_none() {
        "missing"
    } else if managed(id) == path {
        "managed"
    } else {
        "system"
    };
    let version = path.as_deref().and_then(version);
    let newer = version
        .as_deref()
        .and_then(|s| Version::parse(s).ok())
        .zip(Version::parse(&package.version).ok())
        .is_some_and(|(v, t)| v < t);
    Row {
        id: id.into(),
        path,
        source,
        version,
        target: package.version.clone(),
        newer,
        installable: source == "missing" || (source == "managed" && newer),
    }
}

#[tauri::command]
pub(super) async fn desktop_clients() -> Result<Vec<Row>> {
    tauri::async_runtime::spawn_blocking(|| {
        let packages = catalog()?;
        Ok(CLIENTS
            .iter()
            .map(|id| inspect(id, &packages[*id]))
            .collect())
    })
    .await
    .map_err(|_| "检查客户端失败")?
}

struct Staging(PathBuf);
impl Drop for Staging {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

async fn download(package: &Package, archive: &Path) -> Result<()> {
    let mut out = fs::File::create_new(archive).map_err(|_| "无法创建临时包")?;
    let client = reqwest::Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(20))
        .timeout(Duration::from_secs(900))
        .build()
        .map_err(|_| "无法创建下载连接")?;
    let mut response = client
        .get(&package.url)
        .send()
        .await
        .map_err(|_| "无法连接官方来源")?;
    if !response.status().is_success() {
        return Err(format!("下载失败（{}）", response.status()));
    }
    let mut hash = Sha512::new();
    let mut size = 0;
    while let Some(chunk) = response.chunk().await.map_err(|_| "下载中断，请重试")? {
        size += chunk.len();
        if size > LIMIT {
            return Err("客户端安装包过大".into());
        }
        hash.update(&chunk);
        out.write_all(&chunk)
            .map_err(|_| "保存失败，请检查磁盘空间")?;
    }
    if format!("{:x}", hash.finalize()) != package.sha512 {
        return Err("安装包 SHA-512 校验失败，原版本未改动。".into());
    }
    Ok(())
}

fn unpack(archive: &Path, dir: &Path, id: &str) -> Result<()> {
    fs::create_dir(dir).map_err(|_| "无法创建安装目录")?;
    if id == "agy" {
        return fs::rename(archive, binary(dir, id)).map_err(|_| "无法准备 Antigravity".into());
    }
    // The tarball has already matched a digest compiled into the executable.
    let tar = env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or("找不到系统目录")?
        .join("System32/tar.exe");
    let ok = background(&tar)
        .arg("-xzf")
        .arg(archive)
        .arg("-C")
        .arg(dir)
        .status()
        .map_err(|_| "需要 Windows 10 1803 或更高版本自带的 tar.exe")?;
    if !ok.success() {
        return Err("无法解压客户端".into());
    }
    Ok(())
}

#[tauri::command]
pub(super) async fn install_desktop_client(id: String) -> Result<Row> {
    let base = root(&id)?;
    let package = catalog()?.remove(&id).ok_or("没有匹配的安装包")?;
    fs::create_dir_all(&base).map_err(|_| "无法创建客户端目录")?;
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(base.join("install.lock"))
        .map_err(|_| "无法打开安装锁")?;
    lock.try_lock()
        .map_err(|_| "正在准备此客户端，请稍后再试")?;
    let (id, package, before) = tauri::async_runtime::spawn_blocking(move || {
        let before = inspect(&id, &package);
        (id, package, before)
    })
    .await
    .map_err(|_| "检查客户端失败")?;
    if !before.installable {
        return Err("客户端已安装，请刷新状态。".into());
    }
    let stage = base.join(format!(".prepare-{}", Uuid::new_v4()));
    fs::create_dir(&stage).map_err(|_| "无法创建下载目录")?;
    let stage = Staging(stage);
    let archive = stage.0.join("download");
    download(&package, &archive).await?;
    tauri::async_runtime::spawn_blocking(move || {
        let _lock = lock;
        let dir = stage.0.join("payload");
        unpack(&archive, &dir, &id)?;
        if version(&binary(&dir, &id)).as_ref() != Some(&package.version) {
            return Err("启动或版本验证失败，原版本未改动。".into());
        }
        if inspect(&id, &package) != before {
            return Err("本机安装已变化，请刷新后重试。".into());
        }
        let tag = Uuid::new_v4().to_string();
        let pointer = stage.0.join("next");
        fs::write(&pointer, &tag).map_err(|_| "无法保存版本号")?;
        fs::rename(dir, base.join(&tag)).map_err(|_| "无法保存客户端")?;
        fs::rename(pointer, base.join("current")).map_err(|_| "无法切换版本")?;
        Ok(inspect(&id, &package))
    })
    .await
    .map_err(|_| "安装客户端失败")?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn catalog_is_pinned_and_local_paths_are_bounded() {
        let packages = catalog().unwrap();
        for id in CLIENTS {
            let pkg = &packages[id];
            assert!(Version::parse(&pkg.version).is_ok());
            assert_eq!(pkg.sha512.len(), 128);
            assert!(
                pkg.url.starts_with("https://registry.npmjs.org/")
                    || pkg
                        .url
                        .starts_with("https://storage.googleapis.com/antigravity-public/")
            );
        }
        assert!(root("../unknown").is_err());
        let tmp = env::temp_dir().join(Uuid::new_v4().to_string());
        fs::create_dir(&tmp).unwrap();
        let _cleanup = Staging(tmp.clone());
        fs::write(tmp.join("current"), "../other").unwrap();
        assert!(active(&tmp, "codex").is_none());
        for id in CLIENTS {
            let tag = Uuid::new_v4().to_string();
            let bin = binary(&tmp.join(&tag), id);
            fs::write(tmp.join("current"), tag).unwrap();
            assert!(active(&tmp, id).is_none());
            fs::create_dir_all(bin.parent().unwrap()).unwrap();
            fs::write(&bin, []).unwrap();
            assert_eq!(active(&tmp, id), Some(bin));
        }
    }
}
