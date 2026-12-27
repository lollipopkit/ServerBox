//! HTTP clients that reach this machine directly.
//!
//! reqwest takes the system's proxy, and on macOS it reads the proxy without
//! its exceptions (hyper-util's `Matcher::from_system`): a request to
//! 127.0.0.1 went to the proxy, which answered for the service itself — a 503
//! once it was busy. A service on this machine is never one to reach through
//! a proxy, so each client is built twice and the address picks.
//!
//! TODO: remove the cause once hyper-util reads macOS's bypass list
//! (`kSCPropNetProxiesExceptionsList`, as it reads Windows' `ProxyOverride`);
//! until then the rest of that list (LAN addresses, `*.local`) still goes to
//! the proxy.

use reqwest::{Client, ClientBuilder, Method, NoProxy, Proxy, RequestBuilder};
use rustls::crypto::{CryptoProvider, aws_lc_rs};

/// Shared rustls crypto provider (aws-lc-rs).
pub fn crypto_provider() -> CryptoProvider {
    aws_lc_rs::default_provider()
}

/// reqwest is built without a crypto provider; aws-lc-rs is installed as the
/// process default before any client is built (two rustls providers cannot
/// both be). An error says it is installed already.
pub fn install_crypto() {
    let _ = crypto_provider().install_default();
}

/// [builder] with the proxy `.env` names, if it names one.
///
/// reqwest finds a proxy in the process environment, where `.env` is not put:
/// the address may hold a password, and every child process would get it. A
/// variable set in both is the process's, as everywhere (`config::env_var`).
pub fn through_env_proxy(builder: ClientBuilder) -> ClientBuilder {
    use crate::core::config::dotenv_var;
    env_proxies(|name| std::env::var(name).ok(), |name| dotenv_var(name).map(str::to_owned))
        .into_iter()
        .fold(builder, ClientBuilder::proxy)
}

/// The proxies of [process] and [dotenv] together, by the names and in the order
/// reqwest reads them. None when [dotenv] adds nothing: reqwest then reads the
/// rest itself, the system's settings included.
fn env_proxies(process: impl Fn(&str) -> Option<String>, dotenv: impl Fn(&str) -> Option<String>) -> Vec<Proxy> {
    let find = |names: [&str; 2]| {
        let first = |read: &dyn Fn(&str) -> Option<String>| names.iter().find_map(|n| read(n));
        if let Some(v) = first(&process) {
            // An explicit process env var (even empty, disabling proxies) wins over .env.
            return Some((v, false));
        }
        first(&dotenv).filter(|v| !v.is_empty()).map(|v| (v, true))
    };
    let [http, https, all, no] = [["http_proxy", "HTTP_PROXY"], ["https_proxy", "HTTPS_PROXY"], ["all_proxy", "ALL_PROXY"], ["no_proxy", "NO_PROXY"]].map(find);
    if ![&http, &https, &all, &no].into_iter().flatten().any(|(_, added)| *added) {
        return Vec::new();
    }
    let no = no.and_then(|(list, _)| NoProxy::from_string(&list));
    let named = [
        (http, Proxy::http as fn(String) -> reqwest::Result<Proxy>),
        (https, Proxy::https),
        // What the two before it do not name.
        (all, Proxy::all),
    ];
    named
        .into_iter()
        .filter_map(|(value, proxy)| {
            let (value, _) = value.filter(|(v, _)| !v.is_empty())?;
            // Without the address, which may hold a password.
            proxy(value).inspect_err(|_| tracing::warn!("a proxy in .env is no address; ignored")).ok()
        })
        .map(|proxy| proxy.no_proxy(no.clone()))
        .collect()
}

/// Whether [url] names this machine: `localhost`, a loopback address, or the
/// unspecified one (`0.0.0.0`, `::`), which a connection takes for this host.
pub fn is_loopback(url: &url::Url) -> bool {
    match url.host() {
        Some(url::Host::Domain(d)) => d.eq_ignore_ascii_case("localhost"),
        Some(url::Host::Ipv4(ip)) => ip.is_loopback() || ip.is_unspecified(),
        Some(url::Host::Ipv6(ip)) => {
            crate::core::trusted_proxies::is_loopback_ip(std::net::IpAddr::V6(ip))
                || ip.is_unspecified()
                || ip.to_ipv4_mapped().is_some_and(|v4| v4.is_unspecified())
        }
        None => false,
    }
}

/// One client recipe, built for this machine (no proxy) and for the rest.
#[derive(Clone)]
pub struct Clients {
    local: Client,
    remote: Client,
}

impl Clients {
    pub fn build(recipe: impl Fn() -> ClientBuilder) -> reqwest::Result<Self> {
        install_crypto();
        Ok(Self { local: recipe().no_proxy().build()?, remote: through_env_proxy(recipe()).build()? })
    }

    pub fn local(&self) -> &Client {
        &self.local
    }

    pub fn remote(&self) -> &Client {
        &self.remote
    }

    pub fn for_url(&self, url: &url::Url) -> &Client {
        if is_loopback(url) { &self.local } else { &self.remote }
    }

    /// A request to [url]; one that does not parse fails when sent.
    pub fn request(&self, method: Method, url: impl AsRef<str>) -> RequestBuilder {
        let url = url.as_ref();
        let client = match url::Url::parse(url) {
            Ok(u) => self.for_url(&u),
            Err(_) => &self.remote,
        };
        client.request(method, url)
    }

    pub fn get(&self, url: impl AsRef<str>) -> RequestBuilder {
        self.request(Method::GET, url)
    }

    pub fn post(&self, url: impl AsRef<str>) -> RequestBuilder {
        self.request(Method::POST, url)
    }

    pub fn put(&self, url: impl AsRef<str>) -> RequestBuilder {
        self.request(Method::PUT, url)
    }

    pub fn patch(&self, url: impl AsRef<str>) -> RequestBuilder {
        self.request(Method::PATCH, url)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_machine_is_named_by_localhost_or_a_loopback_address() {
        let loopback = |s: &str| is_loopback(&url::Url::parse(s).unwrap());
        for url in ["http://localhost:1/", "http://LOCALHOST/", "http://127.0.0.1:8080/", "http://127.9.9.9/", "http://[::1]:3/", "http://0.0.0.0:8080/"] {
            assert!(loopback(url), "{url}");
        }
        for url in ["http://localhost.example/", "http://10.0.0.1/", "https://example.com/", "http://[::2]/"] {
            assert!(!loopback(url), "{url}");
        }
    }

    async fn answer(status: &'static str) -> String {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = l.accept().await {
                let mut buf = [0; 1024];
                let _ = s.read(&mut buf).await;
                let _ = s.write_all(format!("HTTP/1.1 {status}\r\ncontent-length: 0\r\n\r\n").as_bytes()).await;
            }
        });
        format!("http://{addr}/")
    }

    #[tokio::test]
    async fn a_proxy_named_in_the_env_file_is_used() {
        install_crypto();
        let (process, dotenv) = (answer("502 Bad Gateway").await, answer("503 Service Unavailable").await);
        let asked = |process: Vec<(&'static str, String)>, dotenv: Vec<(&'static str, String)>| async move {
            let read = |vars: Vec<(&'static str, String)>| move |name: &str| vars.iter().find(|(n, _)| *n == name).map(|(_, v)| v.clone());
            let proxies = env_proxies(read(process), read(dotenv));
            if proxies.is_empty() {
                return None;
            }
            let client = proxies.into_iter().fold(Client::builder(), ClientBuilder::proxy).build().unwrap();
            Some(client.get("http://example.invalid/").send().await.map(|r| r.status().as_u16()).unwrap_or(0))
        };
        assert_eq!(asked(vec![], vec![("HTTP_PROXY", dotenv.clone())]).await, Some(503));
        assert_eq!(asked(vec![], vec![("all_proxy", dotenv.clone())]).await, Some(503));
        // The process's comes first, also where the file adds another.
        assert_eq!(asked(vec![("http_proxy", process.clone())], vec![("HTTP_PROXY", dotenv.clone()), ("NO_PROXY", "example.org".into())]).await, Some(502));
        assert_eq!(asked(vec![], vec![("HTTP_PROXY", dotenv.clone()), ("NO_PROXY", "example.invalid".into())]).await, Some(0), "reached directly");
        // Nothing the file adds: reqwest's to find.
        assert_eq!(asked(vec![("HTTP_PROXY", process)], vec![("HTTP_PROXY", dotenv)]).await, None);
        assert_eq!(asked(vec![], vec![]).await, None);
        assert!(env_proxies(|_| None, |n| (n == "HTTP_PROXY").then(|| "http://[".into())).is_empty());
    }

    #[tokio::test]
    async fn a_proxy_never_answers_for_this_machine() {
        // A "proxy" that answers 503 to anything, and a service that answers
        // 200: the recipe names the proxy, as the system's would.
        let proxy = answer("503 Service Unavailable").await;
        let service = answer("200 OK").await;
        let clients = Clients::build(|| Client::builder().proxy(reqwest::Proxy::all(&proxy).unwrap())).unwrap();
        assert_eq!(clients.get(&service).send().await.unwrap().status(), 200);
        // Elsewhere, the proxy is what is reached.
        assert_eq!(clients.get("http://example.invalid/").send().await.unwrap().status(), 503);
    }
}
