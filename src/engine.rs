// Shared controller for system proxy, offline validation, latency tests and Windows TUN.
// Every instance owns its own directory, controller secret, process and provider IDs.
use crate::model::*;
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use reqwest::{blocking::Client, redirect, Method};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    io::Read,
    net::{IpAddr, TcpListener},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;
use uuid::Uuid;
const RULES: [&str; 4] = ["cn-domain", "cn-ip", "private-domain", "private-ip"];
const INVALID: &str = "无法加载订阅或分流配置。";
const IO: &str = "无法准备内核文件，请检查安装目录与权限。";
fn bundled() -> Result<(PathBuf, PathBuf)> {
    let exe = std::env::current_exe().map_err(|_| IO)?;
    let dir = exe.parent().ok_or(IO)?;
    #[cfg(target_os = "macos")]
    let core = dir.parent().ok_or(IO)?.join("Resources/Service");
    #[cfg(windows)]
    let core = dir.join("core");
    Ok((
        core.join(if cfg!(windows) {
            "mihomo.exe"
        } else {
            "mihomo"
        }),
        core.join("rules"),
    ))
}
fn expression(r: &Rule) -> (usize, String) {
    let via = if r.decision == "proxy" {
        "PROXY"
    } else {
        "DIRECT"
    };
    if let Some(net) = network(&r.value) {
        let kind = if net.addr().is_ipv6() {
            "IP-CIDR6"
        } else {
            "IP-CIDR"
        };
        (
            net.prefix_len() as usize,
            format!("{kind},{net},{via},no-resolve"),
        )
    } else {
        (
            129 + r.value.len(),
            format!("DOMAIN-SUFFIX,{},{via}", r.value),
        )
    }
}
fn network(s: &str) -> Option<ipnet::IpNet> {
    s.parse()
        .ok()
        .or_else(|| s.parse::<IpAddr>().ok().map(Into::into))
}
fn ordered(p: &Page) -> Vec<String> {
    let mut a = p.rules.iter().map(expression).collect::<Vec<_>>();
    a.sort_by_key(|e| std::cmp::Reverse(e.0));
    let mut r = a.into_iter().map(|e| e.1).collect::<Vec<_>>();
    if p.mode == "绕过大陆" {
        r.extend(
            [
                "RULE-SET,private-domain,DIRECT",
                "DOMAIN-SUFFIX,cn,DIRECT",
                "RULE-SET,cn-domain,DIRECT",
                "RULE-SET,private-ip,DIRECT,no-resolve",
                "RULE-SET,cn-ip,DIRECT",
            ]
            .map(str::to_owned),
        )
    }
    r.push(
        if p.mode == "直连" {
            "MATCH,DIRECT"
        } else {
            "MATCH,PROXY"
        }
        .into(),
    );
    r
}
fn policy<'a>(p: &'a Page, host: &str, ip: Option<IpAddr>) -> &'a str {
    p.rules
        .iter()
        .filter(|r| {
            if let Some(net) = network(&r.value) {
                ip.is_some_and(|x| net.contains(&x))
            } else {
                host == r.value
                    || host
                        .strip_suffix(&r.value)
                        .is_some_and(|prefix| prefix.ends_with('.'))
            }
        })
        .max_by_key(|r| expression(r).0)
        .map(|r| r.decision.as_str())
        .unwrap_or(match p.mode.as_str() {
            "全局" => "proxy",
            "直连" => "direct",
            _ => "auto",
        })
}
struct Stage {
    _dir: TempDir,
    file: PathBuf,
    names: Vec<String>,
    page: Page,
    selected: String,
}
pub struct Engine {
    root: TempDir,
    rules: PathBuf,
    child: Option<Child>,
    http: Client,
    ctrl: String,
    secret: String,
    tun: bool,
    port: Option<u16>,
    current: Option<Stage>,
    #[cfg(windows)]
    _job: Option<std::os::windows::io::OwnedHandle>,
    failures: std::sync::mpsc::Receiver<Value>,
    sender: std::sync::mpsc::SyncSender<Value>,
}
impl Engine {
    pub fn launch(tun: bool, plan: &Value) -> Result<(Self, Value)> {
        let (binary, rules) = bundled()?;
        Self::spawn(
            if tun {
                ConnectionMode::Tun
            } else {
                ConnectionMode::Off
            },
            plan,
            &binary,
            &rules,
        )
    }
    pub fn system(plan: &Value) -> Result<(Self, Value)> {
        let (binary, rules) = bundled()?;
        Self::spawn(ConnectionMode::System, plan, &binary, &rules)
    }
    pub fn port(&self) -> Option<u16> {
        self.port
    }
    fn verify_http(&self) -> Result<()> {
        let Some(port) = self.port else { return Ok(()) };
        let fail = "本机 HTTP 代理未就绪，未接管系统代理。";
        let cfg = self.get("/configs")?;
        if cfg["port"] != port || cfg["allow-lan"] != false || cfg["tun"]["enable"] != false {
            return Err(fail.into());
        }
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        for _ in 0..20 {
            if std::net::TcpStream::connect_timeout(&addr, Duration::from_millis(100)).is_ok() {
                return Ok(());
            }
            thread::sleep(Duration::from_millis(50));
        }
        Err(fail.into())
    }
    fn spawn(
        mode: ConnectionMode,
        plan: &Value,
        binary: &Path,
        rules: &Path,
    ) -> Result<(Self, Value)> {
        let tun = mode == ConnectionMode::Tun;
        let expected = if cfg!(windows) {
            "c9fd94ddd922bbf0151d046f3b3db4f4be02da9f8bfc32cf288acde0cd507f27"
        } else {
            "059cdc6ea7b10b4fdbf61be6541160a833a095f53ba1618aec3363a8c37c0f05"
        };
        let bytes = fs::read(binary).map_err(|_| IO)?;
        if format!("{:x}", Sha256::digest(&bytes)) != expected {
            return Err("内核校验失败，请重新下载安装包。".into());
        }
        #[cfg(windows)]
        let root = crate::windows::runtime(tun)?;
        #[cfg(not(windows))]
        let root = tempfile::Builder::new()
            .prefix("veykite.")
            .tempdir_in("/private/tmp")
            .map_err(|_| IO)?;
        let exe = if tun {
            let copy = root.path().join("mihomo.exe");
            fs::write(&copy, bytes).map_err(|_| IO)?;
            copy
        } else {
            binary.to_path_buf()
        };
        // The privileged worker never loads mutable rule files from the extracted ZIP.
        let rules = if tun {
            let private = root.path().join("rules");
            fs::create_dir(&private).map_err(|_| IO)?;
            for (name, expected) in RULES.iter().zip([
                "0b8c7c4d9773471991dd65737fdb16f3bf1baf2512c8b764d4c235318f01b7c6",
                "fd433638fa52f50a68faa91e2899899f51c02cf31bb300a4720e976e2873147d",
                "df452ab1bfb572f366f00001fa4525f16f137dc670aed2c60af0100dc397d3ec",
                "65027bee3076ec49024935c0eb9e4b85a447687db384d4b8d2763b6c2566ec1f",
            ]) {
                let file = format!("{name}.mrs");
                let bytes = fs::read(rules.join(&file)).map_err(|_| IO)?;
                if format!("{:x}", Sha256::digest(&bytes)) != expected {
                    return Err("分流文件校验失败，请重新解压安装包。".into());
                }
                fs::write(private.join(file), bytes).map_err(|_| IO)?;
            }
            private
        } else {
            rules.to_path_buf()
        };
        let listener = TcpListener::bind("127.0.0.1:0").map_err(|_| IO)?;
        // Reserve a separate loopback port. Validation and TUN never open HTTP ingress.
        let reservation = if mode == ConnectionMode::System {
            Some(TcpListener::bind("127.0.0.1:0").map_err(|_| IO)?)
        } else {
            None
        };
        let port = reservation
            .as_ref()
            .map(|s| s.local_addr().map(|a| a.port()))
            .transpose()
            .map_err(|_| IO)?;
        let ctrl = listener.local_addr().map_err(|_| IO)?.to_string();
        let (sender, failures) = std::sync::mpsc::sync_channel(500);
        let mut e = Self {
            root,
            rules: rules.to_owned(),
            child: None,
            http: Client::builder()
                .no_proxy()
                .redirect(redirect::Policy::none())
                .timeout(Duration::from_secs(4))
                .build()
                .map_err(|_| IO)?,
            ctrl,
            secret: format!("{}{}", Uuid::new_v4(), Uuid::new_v4()),
            tun,
            port,
            current: None,
            #[cfg(windows)]
            _job: None,
            failures,
            sender,
        };
        let stage = e.stage(plan, true)?;
        let mut cmd = Command::new(exe);
        let root = e.root.path();
        cmd.current_dir(root)
            .arg("-d")
            .arg(root)
            .arg("-f")
            .arg(&stage.file)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        cmd.env_clear().env("HOME", root).env(
            "SAFE_PATHS",
            std::env::join_paths(RULES.map(|n| rules.join(format!("{n}.mrs")))).map_err(|_| IO)?,
        );
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
            for key in ["SystemRoot", "WINDIR", "SystemDrive"] {
                if let Some(v) = std::env::var_os(key) {
                    cmd.env(key, v);
                }
            }
            cmd.env("TEMP", root).env("TMP", root);
        }
        drop(listener);
        drop(reservation);
        let mut child = cmd.spawn().map_err(|_| "内核进程无法启动。")?;
        let pipe = child.stdout.take().unwrap();
        e.child = Some(child);
        #[cfg(windows)]
        {
            e._job = Some(crate::windows::job(e.child.as_ref().unwrap())?);
        }
        let tx = e.sender.clone();
        thread::spawn(move || {
            use std::io::{BufRead, BufReader};
            let mut reader = BufReader::new(pipe);
            let mut bytes = vec![];
            loop {
                bytes.clear();
                match (&mut reader).take(8193).read_until(10, &mut bytes) {
                    Ok(0) | Err(_) => break,
                    _ => {}
                }
                if bytes.len() <= 8192 {
                    if let Some(row) = direct_failure(&String::from_utf8_lossy(&bytes)) {
                        let _ = tx.try_send(row);
                    }
                }
            }
        });
        let start = Instant::now();
        loop {
            if e.child
                .as_mut()
                .unwrap()
                .try_wait()
                .ok()
                .flatten()
                .is_some()
                || start.elapsed() > Duration::from_secs(8)
            {
                return Err("内核启动失败，请检查订阅和分流文件。".into());
            }
            if e.get("/version").is_ok() {
                break;
            }
            thread::sleep(Duration::from_millis(70));
        }
        let result = e.inspect(&stage, true)?;
        e.verify_http()?;
        if tun {
            e.request(
                Method::PATCH,
                "/configs",
                json!({"tun":{"enable":true}}),
                10,
            )?;
            e.check_tun()?
        }
        e.current = Some(stage);
        Ok((e, result))
    }
    fn stage(&self, plan: &Value, initial: bool) -> Result<Stage> {
        let mut page: Page = serde_json::from_value(plan["page"].clone()).map_err(|_| INVALID)?;
        if !MODES.contains(&page.mode.as_str()) || page.rules.len() > 2000 {
            return Err(INVALID.into());
        }
        let mut seen = HashSet::new();
        for rule in &mut page.rules {
            rule.value = target(&rule.value)?;
            if !seen.insert(rule.value.clone())
                || !matches!(rule.decision.as_str(), "proxy" | "direct")
            {
                return Err(INVALID.into());
            }
        }
        let sources = plan["sources"].as_array().ok_or(INVALID)?;
        if !(1..=32).contains(&sources.len()) {
            return Err(INVALID.into());
        }
        let dir = tempfile::Builder::new()
            .prefix("gen-")
            .tempdir_in(self.root.path())
            .map_err(|_| IO)?;
        let generation = dir.path().file_name().unwrap().to_string_lossy();
        let mut total = 0;
        let mut providers = Map::new();
        let mut names = vec![];
        for (i, source) in sources.iter().enumerate() {
            let data = B64
                .decode(source.as_str().ok_or(INVALID)?)
                .map_err(|_| INVALID)?;
            total += data.len();
            if data.is_empty() || data.len() > 8388608 || total > 20971520 {
                return Err(INVALID.into());
            }
            let name = format!("feed-{i}-{generation}");
            let file = format!("feed-{i}.txt");
            fs::write(dir.path().join(&file), data).map_err(|_| IO)?;
            let mut p = json!({"type":"file","path":format!("./{generation}/{file}"),"health-check":{"enable":false},"interval":0});
            if i > 0 {
                p["override"] = json!({"additional-prefix":format!("[{}] ",i+1)})
            }
            providers.insert(name.clone(), p);
            names.push(name)
        }
        let mut sets = Map::new();
        if page.mode == "绕过大陆" {
            for n in RULES {
                let file = self.rules.join(format!("{n}.mrs"));
                if !file
                    .symlink_metadata()
                    .is_ok_and(|m| m.is_file() && m.len() > 0)
                {
                    return Err(format!("分流文件 {n}.mrs 不可用。"));
                }
                sets.insert(n.into(),json!({"type":"file","format":"mrs","path":file,"behavior":if n.ends_with("-ip"){"ipcidr"}else{"domain"}}));
            }
        }
        let servers = [
            "https://dns.alidns.com/dns-query",
            "https://doh.pub/dns-query",
        ];
        let mut config = json!({
        "mode":"rule","allow-lan":false,"ipv6":true,"log-level":"warning","find-process-mode":if self.tun{"always"}else{"strict"},
        "external-controller":self.ctrl,"secret":self.secret,"profile":{"store-selected":false},
        "proxy-providers":providers,"proxy-groups":[{"name":"PROXY","type":"select","use":names}],
        "rule-providers":sets,"rules":ordered(&page),
        "tun":{"enable":self.tun && !initial,"stack":"mixed","auto-route":true,"auto-detect-interface":true,"mtu":1500,"dns-hijack":["any:53","tcp://any:53"]},
        "dns":{"enable":self.tun,"ipv6":true,"enhanced-mode":"fake-ip","fake-ip-range":"198.18.0.1/16","fake-ip-filter":["+.local","+.lan","+.home.arpa","localhost","time.*.com"],"default-nameserver":["223.5.5.5","119.29.29.29"],"proxy-server-nameserver":servers,"nameserver":servers},
        "sniffer":{"enable":self.tun,"parse-pure-ip":true,"override-destination":false,"sniff":{"TLS":{"ports":[443,8443]},"HTTP":{"ports":[80,8080]},"QUIC":{"ports":[443,8443]}}}
        });
        if let Some(port) = self.port {
            config["port"] = port.into();
            config["bind-address"] = "127.0.0.1".into();
        }
        if cfg!(windows) {
            config["tun"]["device"] = "VeyKite".into()
        }
        let file = dir.path().join("config.json");
        fs::write(&file, config.to_string()).map_err(|_| IO)?;
        Ok(Stage {
            _dir: dir,
            file,
            names,
            page,
            selected: plan["selection"].as_str().unwrap_or("").to_owned(),
        })
    }
    fn request(&self, method: Method, path: &str, body: Value, timeout: u64) -> Result<Value> {
        let mut request = self
            .http
            .request(method, format!("http://{}{path}", self.ctrl))
            .bearer_auth(&self.secret)
            .timeout(Duration::from_secs(timeout));
        if !body.is_null() {
            request = request.json(&body)
        }
        let r = request.send().map_err(|e| {
            if e.is_timeout() {
                "本地内核响应超时。"
            } else {
                "无法连接本地内核，请重试。"
            }
        })?;
        if r.status().as_u16() == 504 && path.starts_with("/group/PROXY/delay?") {
            return Ok(json!({}));
        }
        if !r.status().is_success() {
            return Err(format!("内核请求失败（HTTP {}）。", r.status().as_u16()));
        }
        if r.status().as_u16() == 204 {
            return Ok(Value::Null);
        }
        r.json().map_err(|_| "内核返回了无效数据。".into())
    }
    fn get(&self, path: &str) -> Result<Value> {
        self.request(Method::GET, path, Value::Null, 4)
    }
    pub fn test(&self, url: &str) -> Result<Value> {
        let url = address(url, false)?;
        let path = format!(
            "/group/PROXY/delay?url={}&timeout=4500",
            percent_encoding::utf8_percent_encode(&url, percent_encoding::NON_ALPHANUMERIC)
        );
        self.request(Method::GET, &path, Value::Null, 28)
    }
    fn inspect(&self, stage: &Stage, cold: bool) -> Result<Value> {
        if stage.page.mode == "绕过大陆" {
            let start = Instant::now();
            loop {
                let sets = self.get("/providers/rules")?;
                if RULES
                    .iter()
                    .all(|k| sets["providers"][k]["ruleCount"].as_u64().unwrap_or(0) > 0)
                {
                    break;
                }
                if !cold || start.elapsed() >= Duration::from_secs(2) {
                    return Err("分流规则未加载。".into());
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
        let table = self.get("/rules")?;
        let rules = table["rules"].as_array().ok_or(INVALID)?;
        let expected = ordered(&stage.page);
        if rules.len() != expected.len()
            || !rules.iter().zip(expected).all(|(r, exp)| {
                let p = exp.split(',').collect::<Vec<_>>();
                let t = match p[0] {
                    "MATCH" => "Match",
                    "DOMAIN-SUFFIX" => "DomainSuffix",
                    "IP-CIDR" | "IP-CIDR6" => "IPCIDR",
                    "RULE-SET" => "RuleSet",
                    _ => return false,
                };
                r["type"] == t
                    && r["payload"] == if t == "Match" { "" } else { p[1] }
                    && r["proxy"] == if t == "Match" { p[1] } else { p[2] }
                    && r["extra"]["disabled"] != true
            })
        {
            return Err("内核未应用所选分流方案。".into());
        }
        let providers = self.get("/providers/proxies")?;
        let mut counts = vec![];
        for (i, n) in stage.names.iter().enumerate() {
            let count = providers["providers"][n]["proxies"]
                .as_array()
                .map_or(0, Vec::len);
            if count == 0 {
                return Err(format!("第 {} 个节点来源无有效节点。", i + 1));
            }
            counts.push(count)
        }
        let group = self.get("/proxies/PROXY")?;
        let nodes: Vec<String> =
            serde_json::from_value(group["all"].clone()).map_err(|_| INVALID)?;
        if nodes.len() != counts.iter().sum::<usize>()
            || nodes.iter().collect::<HashSet<_>>().len() != nodes.len()
            || nodes.iter().any(|n| {
                n.trim().is_empty()
                    || n.contains("://")
                    || n.chars().any(char::is_control)
                    || matches!(
                        n.as_str(),
                        "DIRECT" | "REJECT" | "PASS" | "GLOBAL" | "PROXY"
                    )
            })
        {
            return Err("节点名称无效或重复。".into());
        }
        let selected = if nodes.contains(&stage.selected) {
            &stage.selected
        } else {
            &nodes[0]
        };
        if group["now"] != *selected {
            self.select(selected)?
        }
        Ok(json!({"nodes":nodes,"selection":selected,"counts":counts}))
    }
    pub fn select(&self, n: &str) -> Result<()> {
        self.request(Method::PUT, "/proxies/PROXY", json!({"name":n}), 5)?;
        if self.get("/proxies/PROXY")?["now"] != n {
            return Err("节点未切换。".into());
        }
        Ok(())
    }
    fn check_tun(&self) -> Result<()> {
        if self.get("/configs")?["tun"]["enable"] == true {
            #[cfg(windows)]
            for _ in 0..60 {
                if crate::windows::adapter_up() {
                    return Ok(());
                }
                thread::sleep(Duration::from_millis(100));
            }
        }
        Err("VeyKite 虚拟网卡未就绪，请先断开其他 TUN 或 VPN。".into())
    }
    pub fn reload(&mut self, plan: &Value) -> Result<Value> {
        let stage = self.stage(plan, false)?;
        let started = chrono::Utc::now();
        self.request(
            Method::PUT,
            "/configs?force=true",
            json!({"path":stage.file}),
            10,
        )?;
        let result = self.inspect(&stage, false)?;
        self.verify_http()?;
        if self.tun {
            self.check_tun()?
        }
        if let Some(old) = self.current.replace(stage) {
            let new = &self.current.as_ref().unwrap().page;
            if old.page != *new {
                if let Ok(data) = self.get("/connections") {
                    let deadline = Instant::now() + Duration::from_secs(3);
                    for row in data["connections"].as_array().into_iter().flatten() {
                        if Instant::now() > deadline {
                            break;
                        }
                        let meta = &row["metadata"];
                        let host = meta["sniffHost"]
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .or_else(|| meta["host"].as_str())
                            .unwrap_or("")
                            .trim_end_matches('.')
                            .to_lowercase();
                        let ip = meta["destinationIP"].as_str().and_then(|s| s.parse().ok());
                        let before = policy(&old.page, &host, ip);
                        let after = policy(new, &host, ip);
                        if before == after
                            || (after == "auto"
                                && row["start"]
                                    .as_str()
                                    .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                                    .is_some_and(|t| t >= started))
                            || (after != "auto"
                                && (after == "direct") == (row["chains"][0] == "DIRECT"))
                        {
                            continue;
                        }
                        if let Some(id) = row["id"].as_str().and_then(|s| Uuid::parse_str(s).ok()) {
                            let _ = self.request(
                                Method::DELETE,
                                &format!("/connections/{id}"),
                                Value::Null,
                                1,
                            );
                        }
                    }
                }
            }
        }
        Ok(result)
    }
    pub fn sample(&self) -> Result<Value> {
        #[cfg(windows)]
        if self.tun && !crate::windows::adapter_up() {
            return Err("TUN 网卡已断开。".into());
        }
        let stats = self.get("/connections")?;
        let mut activity = vec![];
        for row in stats["connections"]
            .as_array()
            .into_iter()
            .flatten()
            .take(500)
        {
            let m = &row["metadata"];
            let process = m["process"]
                .as_str()
                .unwrap_or("")
                .rsplit(['/', '\\'])
                .next()
                .unwrap_or("");
            activity.push(json!({"id":row["id"],"host":m["host"],"ip":m["destinationIP"],"process":process,"via":row["chains"][0],"rule":row["rule"]}))
        }
        Ok(
            json!({"activity":activity,"failures":self.failures.try_iter().collect::<Vec<_>>(),"upload":stats["uploadTotal"],"download":stats["downloadTotal"]}),
        )
    }
}
impl Drop for Engine {
    fn drop(&mut self) {
        if self.tun {
            let _ = self.request(
                Method::PATCH,
                "/configs",
                json!({"tun":{"enable":false}}),
                2,
            );
        }
        if let Some(c) = self.child.as_mut() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }
}
fn direct_failure(line: &str) -> Option<Value> {
    let (_, s) = line
        .strip_prefix("time=")?
        .split_once(" level=warning msg=\"[")?;
    let (network, s) = s.split_once("] dial DIRECT ")?;
    if !matches!(network, "TCP" | "UDP") {
        return None;
    }
    let (_, s) = s.split_once(" --> ")?;
    let (dest, error) = s.split_once(" error: ")?;
    let (host, port) = dest.rsplit_once(':')?;
    if host.len() > 253
        || !host
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"[]:.-_".contains(&c))
    {
        return None;
    }
    let error = error.to_lowercase();
    let reason = if ["dns", "resolve", "lookup"]
        .iter()
        .any(|s| error.contains(s))
    {
        "DNS 解析失败"
    } else if error.contains("refused") {
        "连接被拒绝"
    } else if error.contains("timeout") || error.contains("timed out") {
        "连接超时"
    } else if error.contains("unreachable") {
        "网络不可达"
    } else {
        "直连失败"
    };
    Some(
        json!({"id":Uuid::new_v4(),"timestamp":chrono::Utc::now(),"host":host,"port":port.parse::<u16>().ok()?,"network":network,"reason":reason,"rule":"DIRECT"}),
    )
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn system_listener_routes_local_http_and_survives_reload() {
        use std::io::Write;
        let p = Path::new(env!("CARGO_MANIFEST_DIR"));
        let mut plan = json!({"selection":"Loop","sources":[B64.encode(br#"{"proxies":[{"name":"Loop","type":"direct"}]}"#)],"page":{"name":"全局","mode":"全局","rules":[]}});
        let (mut e, _) = Engine::spawn(
            ConnectionMode::System,
            &plan,
            &p.join(".vendor/mihomo"),
            &p.join("Resources/rules"),
        )
        .unwrap();
        let port = e.port().unwrap();
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        thread::spawn(move || {
            for conn in server.incoming().take(2) {
                let mut conn = conn.unwrap();
                let mut bytes = [0; 4096];
                let _ = conn.read(&mut bytes);
                let _ = conn.write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nkite",
                );
            }
        });
        for i in 0..2 {
            if i == 1 {
                plan["page"]["mode"] = "直连".into();
                e.reload(&plan).unwrap();
            }
            let mut c = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
            c.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
            write!(
                c,
                "GET http://{addr}/test HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n"
            )
            .unwrap();
            let mut body = String::new();
            c.read_to_string(&mut body).unwrap();
            assert!(
                body.starts_with("HTTP/1.1 200") && body.ends_with("kite"),
                "{body}"
            );
            assert_eq!(e.get("/configs").unwrap()["tun"]["enable"], false);
        }
        drop(e);
        assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_err());
    }
    #[test]
    fn offline_controller_and_failed_probes() {
        let p = Path::new(env!("CARGO_MANIFEST_DIR"));
        let mut plan = json!({"selection":"Loop","sources":[B64.encode(br#"{"proxies":[{"name":"Loop","type":"direct"}]}"#)],"page":{"name":"绕过大陆","mode":"绕过大陆","rules":[]}});
        let (mut core, r) = Engine::spawn(
            ConnectionMode::Off,
            &plan,
            &p.join(".vendor/mihomo"),
            &p.join("Resources/rules"),
        )
        .unwrap();
        assert_eq!(r["selection"], "Loop");
        let sock = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = sock.local_addr().unwrap();
        let worker = thread::spawn(move || {
            let (mut c, _) = sock.accept().unwrap();
            use std::io::Write;
            let mut b = [0; 2048];
            let _ = c.read(&mut b);
            c.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
                .unwrap()
        });
        let r = core.test(&format!("http://{addr}/")).unwrap();
        worker.join().unwrap();
        assert!(r["Loop"].is_number());
        let r = core.test(&format!("http://{addr}/")).unwrap();
        assert_eq!(r, json!({}));
        assert!(core.sample().is_ok());
        assert_eq!(core.get("/configs").unwrap()["tun"]["enable"], false);
        plan["page"]["rules"] = json!([{"value":"example.org","decision":"direct"}]);
        assert!(core.reload(&plan).is_ok());
    }
}

pub fn check_bundle() -> Result<()> {
    let mut library = Library::default();
    library
        .manual_nodes
        .push(node("trojan://synthetic@127.0.0.1:1#Loop", "")?);
    let (core, r) = Engine::launch(false, &library.plan()?)?;
    library.accept(&r)?;
    if library.selection != "Loop" || core.get("/configs")?["tun"]["enable"] != false {
        return Err(INVALID.into());
    }
    let failed = core.test("http://127.0.0.1:1/")?;
    if failed
        .as_object()
        .is_none_or(|d| d.values().any(|v| v.as_i64() != Some(0)))
    {
        return Err("模拟测速未得到预期结果。".into());
    }
    core.get("/version")?;
    Ok(())
}

#[cfg(test)]
mod routing_tests {
    use super::*;
    #[test]
    fn precedence() {
        let page = Page {
            name: "test".into(),
            mode: "直连".into(),
            rules: vec![
                Rule {
                    value: "10.0.0.0/8".into(),
                    decision: "proxy".into(),
                },
                Rule {
                    value: "example.org".into(),
                    decision: "direct".into(),
                },
                Rule {
                    value: "a.example.org".into(),
                    decision: "proxy".into(),
                },
            ],
        };
        let ip = Some("10.0.0.2".parse().unwrap());
        assert_eq!(policy(&page, "a.example.org", ip), "proxy");
        assert_eq!(policy(&page, "b.example.org", ip), "direct");
        assert_eq!(policy(&page, "otherexample.org", ip), "proxy");
        assert_eq!(ordered(&page)[0], "DOMAIN-SUFFIX,a.example.org,PROXY");
    }
    #[test]
    fn direct_failure_never_keeps_raw_messages() {
        let r=direct_failure(r#"time="test" level=warning msg="[TCP] dial DIRECT (match DomainSuffix/example) 198.18.0.1:1111 --> one.test:443 error: lookup one.test timeout token=secret""#).unwrap();
        assert_eq!(r["reason"], "DNS 解析失败");
        assert!(!r.to_string().contains("secret"));
    }
}
