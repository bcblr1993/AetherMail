use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use aethermail_types::{CoreError, CoreResult, TlsMode};
use rustls::pki_types::ServerName;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;
use tokio_rustls::client::TlsStream;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

/// Installs the process-wide default `rustls` crypto provider if none has been installed yet.
pub fn ensure_tls_provider_installed() {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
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

/// Builds a TLS connector backed by macOS system root certificates and `aws-lc-rs`.
pub fn build_tls_connector() -> CoreResult<TlsConnector> {
    ensure_tls_provider_installed();
    let mut root_store = rustls::RootCertStore::empty();
    let certs = rustls_native_certs::load_native_certs();
    for cert in certs.certs {
        let _ = root_store.add(cert);
    }
    if root_store.is_empty() {
        return Err(CoreError::Sync(
            "TLS initialization failed: no native root certificates loaded".into(),
        ));
    }
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| CoreError::Sync(format!("TLS protocol version setup failed: {e}")))?
        .with_root_certificates(root_store)
        .with_no_client_auth();
    Ok(TlsConnector::from(Arc::new(config)))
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

pub async fn connect_transport(
    host: &str,
    port: u16,
    tls_mode: TlsMode,
) -> CoreResult<TransportStream> {
    let tcp = tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect((host, port)))
        .await
        .map_err(|_| CoreError::Sync(format!("TCP connect {host}:{port} timed out")))?
        .map_err(|e| CoreError::Sync(format!("TCP connect {host}:{port} failed: {e}")))?;
    match tls_mode {
        TlsMode::ImplicitTls => upgrade_tls(tcp, host).await,
        TlsMode::StartTls | TlsMode::Plaintext => Ok(TransportStream::Plain(tcp)),
    }
}
