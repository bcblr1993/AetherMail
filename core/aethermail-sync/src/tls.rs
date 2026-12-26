use std::io;
use std::pin::Pin;
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use aethermail_types::{CoreError, CoreResult, TlsMode};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use rustls::pki_types::ServerName;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader, ReadBuf};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
static CACHED_TLS_CONNECTOR: OnceLock<Result<TlsConnector, String>> = OnceLock::new();
static CACHED_SCUTIL_PROXY: std::sync::Mutex<Option<(Instant, ProxyConfig)>> =
    std::sync::Mutex::new(None);

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ProxyConfig {
    pub http_or_https: Option<ProxyEndpoint>,
    pub socks5: Option<ProxyEndpoint>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProxyEndpoint {
    pub host: String,
    pub port: u16,
    pub username: Option<String>,
    pub password: Option<String>,
}

pub enum TransportStream {
    Plain(TcpStream),
    Tls(Box<TlsStream<TcpStream>>),
}

impl AsyncRead for TransportStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_read(cx, buf),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for TransportStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_write(cx, buf),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_flush(cx),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Self::Plain(s) => Pin::new(s).poll_shutdown(cx),
            Self::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
        }
    }
}

/// Installs the process-wide default `rustls` crypto provider if none has been installed yet.
pub fn ensure_tls_provider_installed() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
}

/// Returns the cached `TlsConnector` backed by macOS system root certificates and `aws-lc-rs`.
pub fn build_tls_connector() -> CoreResult<TlsConnector> {
    let cached = CACHED_TLS_CONNECTOR.get_or_init(|| {
        ensure_tls_provider_installed();
        let mut root_store = rustls::RootCertStore::empty();
        let certs = rustls_native_certs::load_native_certs();
        for cert in certs.certs {
            let _ = root_store.add(cert);
        }
        if root_store.is_empty() {
            return Err("TLS initialization failed: no native root certificates loaded".to_string());
        }
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let config = rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("TLS protocol version setup failed: {e}"))?
            .with_root_certificates(root_store)
            .with_no_client_auth();
        Ok(TlsConnector::from(Arc::new(config)))
    });
    cached
        .as_ref()
        .cloned()
        .map_err(|msg| CoreError::Sync(msg.clone()))
}

pub async fn upgrade_tls(stream: TcpStream, host: &str) -> CoreResult<TransportStream> {
    let connector = build_tls_connector()?;
    let server_name = ServerName::try_from(host.to_string())
        .map_err(|e| CoreError::Sync(format!("invalid TLS server name {host}: {e}")))?;
    let tls_stream = tokio::time::timeout(CONNECT_TIMEOUT, connector.connect(server_name, stream))
        .await
        .map_err(|_| CoreError::Sync(format!("TLS handshake with {host} timed out")))?
        .map_err(|e| CoreError::Sync(format!("TLS handshake with {host} failed: {e}")))?;
    Ok(TransportStream::Tls(Box::new(tls_stream)))
}

fn is_loopback_host(host: &str) -> bool {
    let lower = host.trim().to_ascii_lowercase();
    lower == "localhost"
        || lower == "127.0.0.1"
        || lower == "::1"
        || lower == "[::1]"
        || lower.ends_with(".local")
}

fn parse_proxy_url(raw: &str, expected_socks: bool) -> Option<ProxyEndpoint> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let normalized = if trimmed.contains("://") {
        trimmed.to_string()
    } else if expected_socks {
        format!("socks5://{trimmed}")
    } else {
        format!("http://{trimmed}")
    };
    let parsed = url::Url::parse(&normalized).ok()?;
    let scheme = parsed.scheme().to_ascii_lowercase();
    let is_socks = scheme.starts_with("socks");
    if is_socks != expected_socks && !(scheme == "http" || scheme == "https" || is_socks) {
        return None;
    }
    let host = parsed.host_str()?.to_string();
    let default_port = if is_socks { 1080 } else { 8080 };
    let port = parsed.port().unwrap_or(default_port);
    let username = if parsed.username().is_empty() {
        None
    } else {
        Some(parsed.username().to_string())
    };
    let password = parsed.password().map(ToString::to_string);
    Some(ProxyEndpoint {
        host,
        port,
        username,
        password,
    })
}

pub fn parse_scutil_proxy_output(output: &str) -> ProxyConfig {
    let mut http_enable = false;
    let mut http_host: Option<String> = None;
    let mut http_port: Option<u16> = None;
    let mut https_enable = false;
    let mut https_host: Option<String> = None;
    let mut https_port: Option<u16> = None;
    let mut socks_enable = false;
    let mut socks_host: Option<String> = None;
    let mut socks_port: Option<u16> = None;

    for raw_line in output.lines() {
        let Some((k, v)) = raw_line.split_once(':') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match key {
            "HTTPEnable" => http_enable = val == "1",
            "HTTPProxy" => http_host = Some(val.to_string()),
            "HTTPPort" => http_port = val.parse().ok(),
            "HTTPSEnable" => https_enable = val == "1",
            "HTTPSProxy" => https_host = Some(val.to_string()),
            "HTTPSPort" => https_port = val.parse().ok(),
            "SOCKSEnable" => socks_enable = val == "1",
            "SOCKSProxy" => socks_host = Some(val.to_string()),
            "SOCKSPort" => socks_port = val.parse().ok(),
            _ => {}
        }
    }

    let http_or_https = if https_enable {
        https_host.zip(https_port).map(|(host, port)| ProxyEndpoint {
            host,
            port,
            username: None,
            password: None,
        })
    } else if http_enable {
        http_host.zip(http_port).map(|(host, port)| ProxyEndpoint {
            host,
            port,
            username: None,
            password: None,
        })
    } else {
        None
    };

    let socks5 = if socks_enable {
        socks_host.zip(socks_port).map(|(host, port)| ProxyEndpoint {
            host,
            port,
            username: None,
            password: None,
        })
    } else {
        None
    };

    ProxyConfig {
        http_or_https,
        socks5,
    }
}

fn detect_system_proxy() -> ProxyConfig {
    let env_socks = std::env::var("ALL_PROXY")
        .or_else(|_| std::env::var("all_proxy"))
        .ok()
        .and_then(|v| {
            let trimmed = v.trim().to_string();
            if trimmed.to_ascii_lowercase().starts_with("http") {
                None
            } else {
                parse_proxy_url(&trimmed, true)
            }
        });

    let env_http = std::env::var("HTTPS_PROXY")
        .or_else(|_| std::env::var("https_proxy"))
        .or_else(|_| std::env::var("HTTP_PROXY"))
        .or_else(|_| std::env::var("http_proxy"))
        .or_else(|_| std::env::var("ALL_PROXY"))
        .or_else(|_| std::env::var("all_proxy"))
        .ok()
        .and_then(|v| {
            let lower = v.trim().to_ascii_lowercase();
            if lower.starts_with("socks") {
                None
            } else {
                parse_proxy_url(&v, false)
            }
        });

    if env_socks.is_some() || env_http.is_some() {
        return ProxyConfig {
            http_or_https: env_http,
            socks5: env_socks,
        };
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(mut guard) = CACHED_SCUTIL_PROXY.lock() {
            if let Some((captured_at, cfg)) = guard.as_ref() {
                if captured_at.elapsed() < Duration::from_secs(15) {
                    return cfg.clone();
                }
            }
            if let Ok(out) = std::process::Command::new("/usr/sbin/scutil")
                .arg("--proxy")
                .output()
            {
                let text = String::from_utf8_lossy(&out.stdout);
                let parsed = parse_scutil_proxy_output(&text);
                *guard = Some((Instant::now(), parsed.clone()));
                return parsed;
            }
        }
    }

    ProxyConfig::default()
}

pub async fn connect_via_http_proxy(
    proxy: &ProxyEndpoint,
    target_host: &str,
    target_port: u16,
) -> CoreResult<TcpStream> {
    let stream = tokio::time::timeout(
        CONNECT_TIMEOUT,
        TcpStream::connect((proxy.host.as_str(), proxy.port)),
    )
    .await
    .map_err(|_| CoreError::Sync(format!("HTTP proxy {}:{} timed out", proxy.host, proxy.port)))?
    .map_err(|e| CoreError::Sync(format!("HTTP proxy {}:{} connect failed: {e}", proxy.host, proxy.port)))?;

    let mut reader = BufReader::new(stream);
    let mut req = format!("CONNECT {target_host}:{target_port} HTTP/1.1\r\nHost: {target_host}:{target_port}\r\n");
    if let Some(user) = &proxy.username {
        let pass = proxy.password.as_deref().unwrap_or("");
        let encoded = STANDARD.encode(format!("{user}:{pass}"));
        req.push_str(&format!("Proxy-Authorization: Basic {encoded}\r\n"));
    }
    req.push_str("\r\n");

    tokio::time::timeout(CONNECT_TIMEOUT, reader.get_mut().write_all(req.as_bytes()))
        .await
        .map_err(|_| CoreError::Sync("HTTP proxy CONNECT write timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("HTTP proxy CONNECT write failed: {e}")))?;

    let mut status_line = String::new();
    tokio::time::timeout(CONNECT_TIMEOUT, reader.read_line(&mut status_line))
        .await
        .map_err(|_| CoreError::Sync("HTTP proxy CONNECT response timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("HTTP proxy CONNECT read failed: {e}")))?;

    if !status_line.contains(" 200 ") {
        return Err(CoreError::Sync(format!(
            "HTTP proxy CONNECT rejected `{target_host}:{target_port}`: {}",
            status_line.trim()
        )));
    }

    loop {
        let mut hdr = String::new();
        let n = tokio::time::timeout(CONNECT_TIMEOUT, reader.read_line(&mut hdr))
            .await
            .map_err(|_| CoreError::Sync("HTTP proxy CONNECT header read timed out".into()))?
            .map_err(|e| CoreError::Sync(format!("HTTP proxy header read failed: {e}")))?;
        if n == 0 || hdr.trim().is_empty() {
            break;
        }
    }

    Ok(reader.into_inner())
}

pub async fn connect_via_socks5_proxy(
    proxy: &ProxyEndpoint,
    target_host: &str,
    target_port: u16,
) -> CoreResult<TcpStream> {
    let mut stream = tokio::time::timeout(
        CONNECT_TIMEOUT,
        TcpStream::connect((proxy.host.as_str(), proxy.port)),
    )
    .await
    .map_err(|_| CoreError::Sync(format!("SOCKS5 proxy {}:{} timed out", proxy.host, proxy.port)))?
    .map_err(|e| CoreError::Sync(format!("SOCKS5 proxy {}:{} connect failed: {e}", proxy.host, proxy.port)))?;

    let methods: Vec<u8> = if proxy.username.is_some() {
        vec![0x05, 0x02, 0x00, 0x02]
    } else {
        vec![0x05, 0x01, 0x00]
    };
    tokio::time::timeout(CONNECT_TIMEOUT, stream.write_all(&methods))
        .await
        .map_err(|_| CoreError::Sync("SOCKS5 greeting write timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("SOCKS5 greeting write failed: {e}")))?;

    let mut greeting_resp = [0u8; 2];
    tokio::time::timeout(CONNECT_TIMEOUT, stream.read_exact(&mut greeting_resp))
        .await
        .map_err(|_| CoreError::Sync("SOCKS5 greeting read timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("SOCKS5 greeting read failed: {e}")))?;
    if greeting_resp[0] != 0x05 {
        return Err(CoreError::Sync("invalid SOCKS5 version".into()));
    }
    if greeting_resp[1] == 0x02 {
        let user = proxy.username.as_deref().unwrap_or("").as_bytes();
        let pass = proxy.password.as_deref().unwrap_or("").as_bytes();
        let mut auth = Vec::with_capacity(3 + user.len() + pass.len());
        auth.push(0x01);
        auth.push(user.len().min(255) as u8);
        auth.extend_from_slice(&user[..user.len().min(255)]);
        auth.push(pass.len().min(255) as u8);
        auth.extend_from_slice(&pass[..pass.len().min(255)]);
        stream
            .write_all(&auth)
            .await
            .map_err(|e| CoreError::Sync(format!("SOCKS5 auth write failed: {e}")))?;
        let mut auth_resp = [0u8; 2];
        stream
            .read_exact(&mut auth_resp)
            .await
            .map_err(|e| CoreError::Sync(format!("SOCKS5 auth read failed: {e}")))?;
        if auth_resp[1] != 0x00 {
            return Err(CoreError::Auth("SOCKS5 proxy authentication failed".into()));
        }
    } else if greeting_resp[1] != 0x00 {
        return Err(CoreError::Sync("SOCKS5 proxy rejected auth method".into()));
    }

    let host_bytes = target_host.as_bytes();
    if host_bytes.len() > 255 {
        return Err(CoreError::Validation("target hostname exceeds 255 bytes".into()));
    }
    let mut connect_req = Vec::with_capacity(7 + host_bytes.len());
    connect_req.extend_from_slice(&[0x05, 0x01, 0x00, 0x03, host_bytes.len() as u8]);
    connect_req.extend_from_slice(host_bytes);
    connect_req.extend_from_slice(&target_port.to_be_bytes());
    stream
        .write_all(&connect_req)
        .await
        .map_err(|e| CoreError::Sync(format!("SOCKS5 CONNECT write failed: {e}")))?;

    let mut hdr = [0u8; 4];
    tokio::time::timeout(CONNECT_TIMEOUT, stream.read_exact(&mut hdr))
        .await
        .map_err(|_| CoreError::Sync("SOCKS5 CONNECT read timed out".into()))?
        .map_err(|e| CoreError::Sync(format!("SOCKS5 CONNECT read failed: {e}")))?;
    if hdr[0] != 0x05 || hdr[1] != 0x00 {
        return Err(CoreError::Sync(format!(
            "SOCKS5 proxy rejected `{target_host}:{target_port}` (reply code {})",
            hdr[1]
        )));
    }
    let skip_len = match hdr[3] {
        0x01 => 4 + 2,
        0x03 => {
            let mut len = [0u8; 1];
            stream
                .read_exact(&mut len)
                .await
                .map_err(|e| CoreError::Sync(format!("SOCKS5 domain len read failed: {e}")))?;
            len[0] as usize + 2
        }
        0x04 => 16 + 2,
        _ => return Err(CoreError::Sync("invalid SOCKS5 address type".into())),
    };
    let mut drain = vec![0u8; skip_len];
    stream
        .read_exact(&mut drain)
        .await
        .map_err(|e| CoreError::Sync(format!("SOCKS5 tail read failed: {e}")))?;

    Ok(stream)
}

pub async fn connect_transport(
    host: &str,
    port: u16,
    tls_mode: TlsMode,
) -> CoreResult<TransportStream> {
    let tcp = if !is_loopback_host(host) {
        let proxy = detect_system_proxy();
        if let Some(socks) = &proxy.socks5 {
            match connect_via_socks5_proxy(socks, host, port).await {
                Ok(s) => s,
                Err(_) => tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect((host, port)))
                    .await
                    .map_err(|_| CoreError::Sync(format!("TCP connect {host}:{port} timed out")))?
                    .map_err(|e| CoreError::Sync(format!("TCP connect {host}:{port} failed: {e}")))?,
            }
        } else if let Some(http) = &proxy.http_or_https {
            match connect_via_http_proxy(http, host, port).await {
                Ok(s) => s,
                Err(_) => tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect((host, port)))
                    .await
                    .map_err(|_| CoreError::Sync(format!("TCP connect {host}:{port} timed out")))?
                    .map_err(|e| CoreError::Sync(format!("TCP connect {host}:{port} failed: {e}")))?,
            }
        } else {
            tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect((host, port)))
                .await
                .map_err(|_| CoreError::Sync(format!("TCP connect {host}:{port} timed out")))?
                .map_err(|e| CoreError::Sync(format!("TCP connect {host}:{port} failed: {e}")))?
        }
    } else {
        tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect((host, port)))
            .await
            .map_err(|_| CoreError::Sync(format!("TCP connect {host}:{port} timed out")))?
            .map_err(|e| CoreError::Sync(format!("TCP connect {host}:{port} failed: {e}")))?
    };

    let _ = tcp.set_nodelay(true);
    let keepalive = socket2::TcpKeepalive::new()
        .with_time(Duration::from_secs(60))
        .with_interval(Duration::from_secs(15));
    let _ = socket2::SockRef::from(&tcp).set_tcp_keepalive(&keepalive);

    match tls_mode {
        TlsMode::ImplicitTls => upgrade_tls(tcp, host).await,
        TlsMode::StartTls | TlsMode::Plaintext => Ok(TransportStream::Plain(tcp)),
    }
}
