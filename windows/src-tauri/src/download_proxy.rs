//! HTTPS transport shared by the workbench updater and the CLI installers.
use reqwest::{Client, ClientBuilder, NoProxy, Proxy};

#[cfg(windows)]
fn internet_settings() -> Option<(String, String)> {
    let settings = windows_registry::CURRENT_USER
        .open(r"Software\Microsoft\Windows\CurrentVersion\Internet Settings")
        .ok()?;
    if settings.get_u32("ProxyEnable").ok()? == 0 {
        return None;
    }
    Some((
        settings.get_string("ProxyServer").ok()?,
        settings.get_string("ProxyOverride").unwrap_or_default(),
    ))
}

// hyper-util handles a single host:port, but treats a WinINet per-protocol
// list as one URI. The https= entry is usually a plain HTTP CONNECT proxy.
fn split_https(server: &str) -> Option<&str> {
    server.split(';').find_map(|entry| {
        let (scheme, address) = entry.split_once('=')?;
        (scheme.trim().eq_ignore_ascii_case("https") && !address.trim().is_empty())
            .then(|| address.trim())
    })
}

fn exclusions(no_proxy: &str, overrides: &str) -> String {
    let domains = overrides
        .split(';')
        .map(str::trim)
        .map(|s| s.strip_prefix("*.").unwrap_or(s))
        .collect::<Vec<_>>()
        .join(",");
    crate::local_network_bypass(Some(no_proxy), Some(&domains))
}

fn configured_builder(
    explicit: Option<&str>,
    server: &str,
    overrides: &str,
    no_proxy: &str,
) -> Result<ClientBuilder, String> {
    let builder = Client::builder().https_only(true);
    let Some(address) = explicit.or_else(|| split_https(server)) else {
        // Keep reqwest's native system discovery for ordinary proxy settings.
        return Ok(builder);
    };
    let proxy = Proxy::https(address)
        .map_err(|_| "下载代理地址无效，请检查 HTTPS_PROXY、ALL_PROXY 或 Windows 代理设置。")?
        .no_proxy(NoProxy::from_string(&exclusions(no_proxy, overrides)));
    Ok(builder.proxy(proxy))
}

pub(super) fn builder() -> Result<ClientBuilder, String> {
    #[cfg(windows)]
    let (server, overrides) = internet_settings().unwrap_or_default();
    #[cfg(not(windows))]
    let (server, overrides) = (String::new(), String::new());
    let no_proxy = std::env::var("NO_PROXY")
        .or_else(|_| std::env::var("no_proxy"))
        .unwrap_or_default();
    configured_builder(
        crate::explicit_https_proxy().as_deref(),
        &server,
        &overrides,
        &no_proxy,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;
    use std::time::Duration;

    #[test]
    fn only_selects_the_https_entry_from_protocol_lists() {
        assert_eq!(split_https("127.0.0.1:1234"), None);
        assert_eq!(split_https("http=localhost:80;socks=localhost:1080"), None);
        assert_eq!(
            split_https("http=a:1; HTTPS = [::1]:1234 ;ftp=b:3"),
            Some("[::1]:1234")
        );
        assert_eq!(
            exclusions("foo.test,bar.test", "*.corp.test; bar.test;"),
            "127.0.0.1,localhost,::1,foo.test,bar.test,corp.test"
        );
    }

    #[test]
    fn downloads_tunnel_through_the_https_entry_unless_overridden() {
        for explicit in [false, true] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let address = listener.local_addr().unwrap().to_string();
            let server = if explicit {
                "https=127.0.0.1:1".into()
            } else {
                format!("http=127.0.0.1:1;https={address}")
            };
            let client = configured_builder(explicit.then_some(address.as_str()), &server, "", "")
                .unwrap()
                .timeout(Duration::from_secs(3))
                .build()
                .unwrap();
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(3)))
                    .unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                stream
                    .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                    .unwrap();
                tx.send(line).unwrap();
            });
            let result = tauri::async_runtime::block_on(async {
                client.get("https://assets.test/file").send().await
            });
            assert!(result.is_err());
            assert!(
                rx.recv_timeout(Duration::from_secs(3))
                    .unwrap()
                    .starts_with("CONNECT assets.test:443 ")
            );
        }
    }
}
