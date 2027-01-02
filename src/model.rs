use base64::{engine::general_purpose::STANDARD as B64, Engine};
use reqwest::{blocking::Client, redirect};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::HashSet, io::Read, net::IpAddr, time::Duration};
use url::Url;
pub type Result<T> = std::result::Result<T, String>;
#[derive(Serialize, Deserialize, Default, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum ConnectionMode {
    #[default]
    Off,
    System,
    Tun,
}
impl ConnectionMode {
    pub fn label(self) -> &'static str {
        match self {
            Self::System => "系统代理",
            Self::Tun => "TUN",
            Self::Off => "关闭",
        }
    }
    pub fn from_label(value: &str) -> Result<Self> {
        match value {
            "系统代理" => Ok(Self::System),
            "TUN" => Ok(Self::Tun),
            "关闭" => Ok(Self::Off),
            _ => Err("未知的连接方式。".into()),
        }
    }
    pub fn resume(self, windows: bool, current: bool) -> bool {
        self == Self::System || (self == Self::Tun && !windows && current)
    }
}
pub const MODES: [&str; 3] = ["绕过大陆", "全局", "直连"];
#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(default)]
pub struct Feed {
    pub name: String,
    pub url: String,
    pub agent: String,
    pub updated: i64,
    pub count: usize,
    pub changed: bool,
    pub data: String,
}
#[derive(Serialize, Deserialize, Clone)]
pub struct Manual {
    pub name: String,
    pub link: String,
}
#[derive(Serialize, Deserialize, Clone, PartialEq)]
pub struct Rule {
    pub value: String,
    pub decision: String,
}
#[derive(Serialize, Deserialize, Clone, PartialEq)]
pub struct Page {
    pub name: String,
    pub mode: String,
    pub rules: Vec<Rule>,
}
#[derive(Serialize, Deserialize, Clone)]
#[serde(default, rename_all = "camelCase")]
pub struct Library {
    pub connection_mode: ConnectionMode,
    pub entries: Vec<Feed>,
    pub manual_nodes: Vec<Manual>,
    pub pages: Vec<Page>,
    pub active_page: String,
    pub selection: String,
    pub nodes: Vec<String>,
    pub hours: i64,
    pub test_url: String,
    pub test_urls: Vec<String>,
}
impl Default for Library {
    fn default() -> Self {
        let test_url = "https://www.gstatic.com/generate_204".to_string();
        Self {
            connection_mode: ConnectionMode::Off,
            entries: vec![],
            manual_nodes: vec![],
            pages: MODES
                .iter()
                .map(|&m| Page {
                    name: m.into(),
                    mode: m.into(),
                    rules: vec![],
                })
                .collect(),
            active_page: MODES[0].into(),
            selection: String::new(),
            nodes: vec![],
            hours: 0,
            test_urls: vec![
                test_url.clone(),
                "https://cp.cloudflare.com/generate_204".into(),
            ],
            test_url,
        }
    }
}
fn safe(text: &str) -> bool {
    !text
        .chars()
        .any(|c| c.is_control() || ['\u{2028}', '\u{2029}'].contains(&c))
}
pub fn address(input: &str, feed: bool) -> Result<String> {
    let s = input.trim();
    let error = if feed {
        "请输入 HTTPS 订阅链接。"
    } else {
        "请输入有效的 HTTP 或 HTTPS 测试链接。"
    };
    if s.is_empty()
        || s.contains('\\')
        || s.chars().any(char::is_whitespace)
        || !safe(s)
        || s.len() > if feed { 16384 } else { 2048 }
    {
        return Err(error.into());
    }
    let raw = if !feed && !s.contains("://") {
        format!("https://{s}")
    } else {
        s.into()
    };
    let url = Url::parse(&raw).map_err(|_| error)?;
    if !url.has_host()
        || url.port() == Some(0)
        || !(url.scheme() == "https" || (!feed && url.scheme() == "http"))
        || !url.username().is_empty()
        || url.password().is_some()
        || raw.split_once("://").map_or(true, |(_, x)| {
            x.starts_with('/') || x.split(['/', '?', '#']).next().unwrap_or("").contains('@')
        })
    {
        return Err(error.into());
    }
    Ok(raw.split('#').next().unwrap_or("").to_string())
}
pub fn target(s: &str) -> Result<String> {
    let bad = "请输入域名、网址、IP 或 CIDR 网段。";
    let mut t = s.trim().to_lowercase();
    if t.starts_with("https://") || t.starts_with("http://") {
        let u = Url::parse(&address(&t, false)?).map_err(|_| bad)?;
        t = u.host_str().ok_or(bad)?.to_owned();
    }
    let t = t.strip_suffix('.').unwrap_or(&t);
    let t = if t.starts_with('[') && t.ends_with(']') && t.contains(':') {
        &t[1..t.len() - 1]
    } else {
        t
    };
    if let Ok(ip) = t.parse::<IpAddr>() {
        return Ok(ip.to_string());
    }
    if let Ok(net) = t.parse::<ipnet::IpNet>() {
        return Ok(if net.prefix_len() == net.max_prefix_len() {
            net.addr().to_string()
        } else {
            net.trunc().to_string()
        });
    }
    if t.contains(['/', ':', '?', '#', '%', '@', '\\'])
        || !safe(t)
        || !t.contains('.') && t != "localhost"
    {
        return Err(bad.into());
    }
    let url = Url::parse(&format!("https://{t}")).map_err(|_| bad)?;
    let domain = url.host_str().ok_or(bad)?;
    if domain.len() > 253
        || domain.parse::<IpAddr>().is_ok()
        || domain.split('.').any(|p| {
            p.is_empty()
                || p.len() > 63
                || p.starts_with('-')
                || p.ends_with('-')
                || !p.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
    {
        return Err(bad.into());
    }
    Ok(domain.into())
}
pub fn node(raw: &str, alias: &str) -> Result<Manual> {
    let invalid = "请粘贴一条有效的节点分享链接。";
    let text = raw.trim();
    if text.len() > 16384
        || !safe(text)
        || ["%00", "%0a", "%0d"]
            .iter()
            .any(|k| text.to_lowercase().contains(k))
    {
        return Err(invalid.into());
    }
    let (scheme, body) = text.split_once("://").ok_or(invalid)?;
    let scheme = scheme.to_lowercase();
    let (body, frag) = body.split_once('#').unwrap_or((body, ""));
    if !matches!(
        scheme.as_str(),
        "vless"
            | "vmess"
            | "ss"
            | "trojan"
            | "hysteria"
            | "hysteria2"
            | "hy2"
            | "tuic"
            | "socks"
            | "socks5"
    ) || body.is_empty()
        || body.chars().any(char::is_whitespace)
    {
        return Err(invalid.into());
    }
    let label = |orig: &str| -> Result<String> {
        let n = if alias.trim().is_empty() { orig } else { alias };
        if !safe(n) || n.contains("://") || n.len() > 256 {
            return Err("请使用简短的节点名称。".into());
        }
        Ok(if n.trim().is_empty() {
            scheme.to_uppercase()
        } else {
            n.trim().into()
        })
    };
    let link = if scheme == "vmess" && !body.contains('@') {
        let mut bytes = body.replace('-', "+").replace('_', "/");
        while bytes.len() % 4 != 0 {
            bytes.push('=')
        }
        let mut fields: Value = serde_json::from_slice(&B64.decode(bytes).map_err(|_| invalid)?)
            .map_err(|_| invalid)?;
        if !fields.is_object() {
            return Err(invalid.into());
        }
        fields["ps"] = label(fields["ps"].as_str().unwrap_or(""))?.into();
        format!("vmess://{}", B64.encode(fields.to_string()))
    } else {
        let name = label(&percent_encoding::percent_decode_str(frag).decode_utf8_lossy())?;
        format!(
            "{scheme}://{body}#{}",
            percent_encoding::utf8_percent_encode(&name, percent_encoding::NON_ALPHANUMERIC)
        )
    };
    Ok(Manual {
        name: String::new(),
        link,
    })
}
impl Feed {
    pub fn new(name: &str, url: &str, agent: &str) -> Result<Self> {
        let url = address(url, true)?;
        if agent.len() > 512 || !agent.bytes().all(|b| (32..=126).contains(&b)) {
            return Err("User-Agent 含无效字符。".into());
        }
        let name = if name.trim().is_empty() || name.contains("://") || !safe(name) {
            Url::parse(&url)
                .ok()
                .and_then(|u| u.host_str().map(str::to_owned))
                .unwrap_or("订阅".into())
        } else {
            name.trim().into()
        };
        Ok(Self {
            name,
            url,
            agent: agent.trim().into(),
            ..Default::default()
        })
    }
    pub fn refresh(&mut self) -> Result<()> {
        let err = "无法连接订阅服务器，请检查网络。";
        let client = Client::builder()
            .https_only(true)
            .gzip(true)
            .redirect(redirect::Policy::none())
            .timeout(Duration::from_secs(30))
            .build()
            .map_err(|_| err)?;
        let mut url = Url::parse(&address(&self.url, true)?).map_err(|_| err)?;
        for _ in 0..=5 {
            let response = client
                .get(url.clone())
                .header(
                    "User-Agent",
                    if self.agent.is_empty() {
                        "mihomo"
                    } else {
                        &self.agent
                    },
                )
                .send()
                .map_err(|_| err)?;
            if response.status().is_redirection() {
                let loc = response
                    .headers()
                    .get("location")
                    .and_then(|v| v.to_str().ok())
                    .ok_or(err)?;
                url = url.join(loc).map_err(|_| err)?;
                address(url.as_str(), true)?;
                continue;
            }
            if response.status().as_u16() != 200 {
                return Err(format!(
                    "订阅服务器返回 HTTP {}。",
                    response.status().as_u16()
                ));
            }
            let mut data = vec![];
            response
                .take(8388609)
                .read_to_end(&mut data)
                .map_err(|_| err)?;
            if data.len() > 8388608
                || data.contains(&0)
                || matches!(data.iter().find(|&&b| b > 32), None | Some(b'<'))
            {
                return Err("订阅为空、格式不正确或超过 8 MB。".into());
            }
            self.data = B64.encode(data);
            self.changed = false;
            self.updated = chrono::Utc::now().timestamp();
            return Ok(());
        }
        Err("订阅重定向次数过多。".into())
    }
}
impl Library {
    pub fn page(&self, name: &str) -> Result<&Page> {
        self.pages
            .iter()
            .find(|p| p.name == name)
            .ok_or("找不到该方案。".into())
    }
    pub fn check(&mut self) -> Result<()> {
        let mut names = HashSet::new();
        for page in &mut self.pages {
            if page.name.trim().is_empty()
                || page.name.trim() != page.name
                || !safe(&page.name)
                || !names.insert(page.name.to_lowercase())
                || !MODES.contains(&page.mode.as_str())
            {
                return Err("方案名无效、重复或模式错误。".into());
            }
            if page.rules.len() > 2000
                || matches!(page.name.as_str(), "全局" | "直连") && !page.rules.is_empty()
            {
                return Err("内置全局和直连只读，每页最多 2000 条规则。".into());
            }
            let mut unique = HashSet::new();
            for rule in &mut page.rules {
                rule.value = target(&rule.value)?;
                if !unique.insert(rule.value.clone())
                    || !matches!(rule.decision.as_str(), "direct" | "proxy")
                {
                    return Err("规则重复或策略无效。".into());
                }
            }
        }
        for m in MODES {
            if self.page(m)?.mode != m {
                return Err("请保留三个内置方案。".into());
            }
        }
        self.page(&self.active_page)?;
        if self.entries.len() > 32
            || self.entries.iter().map(|e| e.data.len()).sum::<usize>() > 28_000_000
        {
            return Err("订阅数量或总大小超出限制。".into());
        }
        Ok(())
    }
    pub fn plan(&self) -> Result<Value> {
        let mut sources: Vec<_> = self
            .entries
            .iter()
            .filter(|e| !e.data.is_empty())
            .map(|e| e.data.clone())
            .collect();
        if !self.manual_nodes.is_empty() {
            sources.push(
                B64.encode(
                    self.manual_nodes
                        .iter()
                        .map(|n| n.link.as_str())
                        .collect::<Vec<_>>()
                        .join("\n"),
                ),
            )
        }
        if sources.len() > 32 {
            return Err("订阅和手动节点组最多 32 个。".into());
        }
        Ok(
            json!({"sources":sources,"selection":self.selection,"page":self.page(&self.active_page)?}),
        )
    }
    pub fn accept(&mut self, result: &Value) -> Result<()> {
        let invalid = "内核返回的节点列表不完整，已保留原配置。";
        let counts: Vec<usize> =
            serde_json::from_value(result["counts"].clone()).map_err(|_| invalid)?;
        let nodes: Vec<String> =
            serde_json::from_value(result["nodes"].clone()).map_err(|_| invalid)?;
        let selected = result["selection"].as_str().ok_or(invalid)?;
        let mut active = self
            .entries
            .iter_mut()
            .filter(|e| !e.data.is_empty())
            .collect::<Vec<_>>();
        let n = self.manual_nodes.len();
        if counts.len() != active.len() + usize::from(n != 0)
            || counts.iter().sum::<usize>() != nodes.len()
            || n > 0 && counts.last() != Some(&n)
            || !nodes.iter().any(|v| v == selected)
            || nodes.iter().any(|v| !safe(v) || v.contains("://"))
        {
            return Err(invalid.into());
        }
        for (e, c) in active.iter_mut().zip(counts) {
            e.count = c
        }
        for (m, name) in self.manual_nodes.iter_mut().zip(&nodes[nodes.len() - n..]) {
            m.name = name.clone()
        }
        self.nodes = nodes;
        self.selection = selected.into();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn canonical_rules() {
        assert_eq!(
            target("  HTTPS://Example.ORG.:443/page?q=key ").unwrap(),
            "example.org"
        );
        assert_eq!(target("10.1.255.255/17").unwrap(), "10.1.128.0/17");
        assert_eq!(target("2001:db8::f/64").unwrap(), "2001:db8::/64");
        for s in [
            "",
            "::1/129",
            "a..b",
            "a.example,PROXY",
            "127.1",
            "https://user@example.org",
            "https://user:pw@example.org",
        ] {
            assert!(target(s).is_err(), "{s}")
        }
    }
    #[test]
    fn pending_feeds_and_manual() {
        let mut l = Library::default();
        l.entries
            .push(Feed::new("A", "https://example.org/private?secret=1", "").unwrap());
        assert_eq!(l.plan().unwrap()["sources"], json!([]));
        l.manual_nodes
            .push(node("trojan://demo@127.0.0.1:1234#Old", "New").unwrap());
        assert!(!l.plan().unwrap().to_string().contains("secret"));
        assert!(l
            .accept(&json!({"selection":"bad","nodes":[],"counts":[0]}))
            .is_err());
        l.accept(&json!({"selection":"New","nodes":["New"],"counts":[1]}))
            .unwrap();
        assert_eq!(l.manual_nodes[0].name, "New");
        assert_eq!(l.entries[0].count, 0);
    }
    #[test]
    fn reject_multiple_or_invalid_links() {
        for s in [
            "ss://",
            "https://example.org",
            "vmess://broken",
            "trojan://a@b\nss://a",
            "trojan://x%0Ay",
        ] {
            assert!(node(s, "").is_err())
        }
        assert!(address("http://example.org", true).is_err());
        assert_eq!(
            address("example.org?a=1&b=2#example", false).unwrap(),
            "https://example.org?a=1&b=2"
        )
    }
    #[test]
    fn builtins_are_immutable() {
        let mut l = Library::default();
        l.pages[1].rules.push(Rule {
            value: "example.org".into(),
            decision: "proxy".into(),
        });
        assert!(l.check().is_err());
    }
}

#[cfg(test)]
mod connection_tests {
    use super::*;
    #[test]
    fn existing_profiles_start_off_without_overriding_rules() {
        let mut l: Library = serde_json::from_value(json!({"activePage":"直连"})).unwrap();
        assert_eq!(l.connection_mode, ConnectionMode::Off);
        for mode in [
            ConnectionMode::System,
            ConnectionMode::Tun,
            ConnectionMode::Off,
        ] {
            assert_eq!(ConnectionMode::from_label(mode.label()).unwrap(), mode);
            l.connection_mode = mode;
            let copy: Library = serde_json::from_value(json!(&l)).unwrap();
            assert_eq!(copy.connection_mode, mode);
            assert_eq!(copy.active_page, "直连");
        }
        assert!(ConnectionMode::from_label("直连").is_err());
    }
    #[test]
    fn off_never_reconnects_and_windows_never_prompts_at_startup() {
        for windows in [true, false] {
            for current in [true, false] {
                assert!(!ConnectionMode::Off.resume(windows, current));
                assert!(ConnectionMode::System.resume(windows, current));
                assert_eq!(
                    ConnectionMode::Tun.resume(windows, current),
                    current && !windows
                );
            }
        }
    }
}
