use crate::{
    agent::{Agent, Log},
    host::Host,
    model::*,
};
use chrono::Utc;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::mpsc,
    time::{Duration, Instant},
};
pub const HOURS: [i64; 5] = [0, 1, 6, 12, 24];
#[derive(Default, Clone)]
pub struct View {
    pub l: Library,
    pub mode: ConnectionMode,
    pub sys: Value,
    pub delays: HashMap<String, i32>,
    pub logs: Option<Vec<Log>>,
    pub speed: String,
    pub msg: String,
    pub failed: bool,
    pub completed: bool,
    pub restarted: Option<Result<()>>,
    pub viewed: String,
}
pub enum Request {
    Command(Action),
    Install(crate::update::installer::Staged),
}
pub struct Action(
    pub String,
    pub String,
    pub String,
    pub String,
    pub String,
    pub String,
);
pub struct App {
    host: Host,
    agent: Agent,
    l: Library,
    view: View,
    system: Option<crate::bridge::Host>,
    paused: bool,
    retry: i64,
    refresh_after: i64,
    misses: usize,
    prev: Option<(Instant, [u64; 2])>,
    log_version: u64,
}
impl App {
    fn call(&mut self, key: &str, v: Value) -> Result<Value> {
        if key == "validate" {
            return crate::engine::Engine::launch(false, &v).map(|(_, result)| result);
        }
        if key == "test" && self.view.mode == ConnectionMode::Off {
            let (core, _) = crate::engine::Engine::launch(false, &v["plan"])?;
            return core.test(v["url"].as_str().ok_or("测试链接无效")?);
        }
        let data = if key == "test" {
            json!({"url":v["url"]})
        } else {
            v
        };
        if matches!(key, "start" | "select" | "sample" | "test") {
            if let Some(worker) = &mut self.system {
                return worker.call(key, data);
            }
        }
        self.host.call(key, data)
    }
    fn sync(&mut self) -> Result<()> {
        self.view.sys = self.call("system", Value::Null)?;
        Ok(())
    }
    pub fn load(path: PathBuf) -> Result<Self> {
        let mut host = Host::new()?;
        let data = host.call("load", Value::Null)?;
        let mut l: Library = if data.is_null() {
            Library::default()
        } else {
            serde_json::from_value(data).map_err(|_| "旧版配置读取失败，原始数据已保留。")?
        };
        l.check()?;
        if !l.test_urls.contains(&l.test_url) {
            l.test_urls.push(l.test_url.clone());
        }
        let mut agent = Agent::open(path)?;
        agent.event("VeyKite 已启动", false);
        let mut app = Self {
            l,
            host,
            agent,
            view: View {
                msg: "就绪".into(),
                ..Default::default()
            },
            system: None,
            paused: false,
            retry: 0,
            refresh_after: 0,
            misses: 0,
            prev: None,
            log_version: 0,
        };
        if let Err(e) = app.host.call("proxy-off", Value::Null) {
            app.paused = true;
            app.message(Err(e));
        }
        app.sync()?;
        app.config();
        app.publish(true);
        Ok(app)
    }
    fn publish(&mut self, running: bool) {
        if let Err(e) = self
            .agent
            .publish(&self.l, self.view.mode, running, &self.view.delays)
        {
            self.view.msg = e;
            self.view.failed = true
        }
    }
    fn config(&mut self) {
        let applied = (|| -> Result<()> {
            if let Some((h, next)) = self.agent.pending(&self.l)? {
                if next.pages != self.l.pages
                    || next.active_page != self.l.active_page
                    || next.selection != self.l.selection
                {
                    self.commit(next, false)?;
                    self.message(Ok("已应用文件配置".into()));
                }
                self.agent.accept(h, &self.l);
                self.publish(true);
            }
            Ok(())
        })();
        if let Err(e) = applied {
            self.agent.reject(&e);
            self.message(Err(e));
            self.publish(true)
        }
    }
    fn message(&mut self, r: Result<String>) {
        self.view.failed = r.is_err();
        self.view.msg = r.unwrap_or_else(|e| e);
        self.agent.event(&self.view.msg, self.view.failed);
    }
    fn stop(&mut self) -> Result<()> {
        if let Some(mut worker) = self.system.take() {
            if let Err(e) = worker.call("stop", Value::Null) {
                if worker.alive() {
                    // Don't strand a system proxy on a dead port if the OS refused restoration.
                    self.system = Some(worker);
                    return Err(e);
                }
                self.view.mode = ConnectionMode::Off;
                self.host.call("proxy-off", Value::Null)?;
            }
            drop(worker);
        } else if self.view.mode == ConnectionMode::Tun {
            self.host.call("stop", Value::Null)?;
        } else {
            self.host.call("proxy-off", Value::Null)?;
        }
        self.view.mode = ConnectionMode::Off;
        self.prev = None;
        self.misses = 0;
        self.view.speed.clear();
        Ok(())
    }

    fn start(&mut self, mode: ConnectionMode, library: &mut Library) -> Result<()> {
        if library.nodes.is_empty() {
            return Err("请先添加节点，或在订阅页更新订阅。".into());
        }
        let plan = library.plan()?;
        match mode {
            ConnectionMode::Off => return Err("请选择连接方式。".into()),
            ConnectionMode::System => self.system = Some(crate::bridge::Host::system_worker()?),
            ConnectionMode::Tun => {
                if self.view.sys["current"] != true {
                    return Err("请先安装或更新 TUN 服务。".into());
                }
            }
        }
        self.view.mode = mode;
        let res = self.call("start", plan).and_then(|v| library.accept(&v));
        if let Err(e) = res {
            self.stop()?;
            return Err(e);
        }
        self.misses = 0;
        Ok(())
    }

    fn change_mode(&mut self, mode: ConnectionMode) -> Result<String> {
        if mode == self.view.mode && mode != ConnectionMode::Off {
            return Ok(format!("{} 已连接", mode.label()));
        }
        if mode != ConnectionMode::Off && self.l.nodes.is_empty() {
            return Err("请先添加节点或更新订阅。".into());
        }
        self.paused = true;
        self.stop()?;
        if self.l.connection_mode != ConnectionMode::Off {
            let mut disabled = self.l.clone();
            disabled.connection_mode = ConnectionMode::Off;
            self.host.call("save", json!(&disabled))?;
            self.l = disabled;
        }
        self.sync()?;
        if mode == ConnectionMode::Off {
            return Ok("已关闭代理和 TUN".into());
        }
        let mut next = self.l.clone();
        self.start(mode, &mut next)?;
        next.connection_mode = mode;
        if let Err(e) = self.host.call("save", json!(&next)) {
            self.stop()?;
            return Err(e);
        }
        self.l = next;
        self.paused = false;
        Ok(format!("{} 已连接", mode.label()))
    }
    fn validate(&mut self, l: &mut Library) -> Result<()> {
        let plan = l.plan()?;
        if plan["sources"].as_array().unwrap().is_empty() {
            l.nodes.clear();
            l.selection.clear();
            return Ok(());
        }
        let old_manual = l
            .manual_nodes
            .iter()
            .position(|n| !n.name.is_empty() && n.name == l.selection);
        let mut offset = 0;
        let old = self
            .l
            .nodes
            .iter()
            .position(|n| *n == l.selection)
            .and_then(|idx| {
                for (i, f) in self
                    .l
                    .entries
                    .iter()
                    .filter(|f| !f.data.is_empty())
                    .enumerate()
                {
                    if idx < offset + f.count {
                        return Some((i, f.url.clone()));
                    }
                    offset += f.count
                }
                None
            });
        let selected = l.selection.clone();
        l.accept(&self.call("validate", plan)?)?;
        if let Some(i) = old_manual {
            l.selection = l.manual_nodes[i].name.clone()
        } else if let Some((i, url)) = old {
            if let Some(j) = l
                .entries
                .iter()
                .filter(|f| !f.data.is_empty())
                .position(|f| f.url == url)
            {
                let prefix = |n: usize| {
                    if n == 0 {
                        String::new()
                    } else {
                        format!("[{}] ", n + 1)
                    }
                };
                if let Some(rest) = selected.strip_prefix(&prefix(i)) {
                    let next = prefix(j) + rest;
                    if l.nodes.contains(&next) {
                        l.selection = next
                    }
                }
            }
        }
        Ok(())
    }
    fn commit(&mut self, mut next: Library, sources: bool) -> Result<()> {
        next.check()?;
        if sources {
            self.validate(&mut next)?
        }
        let reload = self.view.mode != ConnectionMode::Off
            && (sources || self.l.page(&self.l.active_page)? != next.page(&next.active_page)?);
        let select =
            self.view.mode != ConnectionMode::Off && !reload && self.l.selection != next.selection;
        let original_mode = self.view.mode;
        let result = (|| -> Result<()> {
            if reload {
                if next.nodes.is_empty() {
                    self.stop()?;
                    next.connection_mode = ConnectionMode::Off;
                } else {
                    let response = self.call("start", next.plan()?)?;
                    next.accept(&response)?
                }
            } else if select {
                self.call("select", json!(next.selection))?;
            }
            self.call("save", json!(&next))?;
            Ok(())
        })();
        if let Err(error) = result {
            if original_mode != ConnectionMode::Off && (reload || select) {
                let mut old = self.l.clone();
                let rollback = if self.view.mode == ConnectionMode::Off {
                    self.start(original_mode, &mut old)
                } else {
                    self.call("start", old.plan()?).and_then(|v| old.accept(&v))
                };
                if rollback.is_err() {
                    self.paused = true;
                    self.stop()?;
                    return Err("无法恢复原配置，已停止内核。".into());
                }
            }
            return Err(error);
        }
        if sources || self.l.test_url != next.test_url {
            self.view.delays.clear()
        }
        self.l = next;
        Ok(())
    }
    fn refresh(&mut self, id: &str, auto: bool) -> Result<String> {
        let now = Utc::now().timestamp();
        self.refresh_after = now + 900;
        let mut next = self.l.clone();
        let mut count = 0;
        let mut last = String::new();
        let mut changed = vec![];
        for (i, e) in next.entries.iter_mut().enumerate() {
            if !id.is_empty() && id != i.to_string() || auto && !due(e, self.l.hours, now) {
                continue;
            }
            match e.refresh() {
                Ok(()) => {
                    changed.push(i);
                    count += 1
                }
                Err(e) => last = e,
            }
        }
        if count == 0 {
            return Err(if last.is_empty() {
                "请先添加订阅。".into()
            } else {
                last
            });
        }
        if let Err(e) = self.commit(next.clone(), true) {
            if count == 1 {
                return Err(e);
            }
            let mut ok = self.l.clone();
            count = 0;
            for i in changed {
                let mut candidate = ok.clone();
                candidate.entries[i] = next.entries[i].clone();
                if self.validate(&mut candidate).is_ok() {
                    ok = candidate;
                    count += 1
                } else {
                    last = e.clone()
                }
            }
            if count == 0 {
                return Err(e);
            }
            self.commit(ok, true)?;
        }
        if last.is_empty() {
            self.refresh_after = 0;
            Ok(format!("已更新 {count} 个订阅"))
        } else {
            Ok(format!("已更新 {count} 个订阅，部分失败并保留旧节点"))
        }
    }
    fn exec(&mut self, Action(op, id, a, b, c, page): Action) -> Result<String> {
        let index = id.parse::<usize>().unwrap_or(usize::MAX);
        let missing = "列表已变化，请重新选择。";
        let mut next = self.l.clone();
        let mut sources = false;
        let mut msg = "已保存".to_string();
        match op.as_str() {
            "login" => {
                self.call("login", json!(self.view.sys["login"] != true))?;
                self.sync()?;
                return Ok("已更新登录设置".into());
            }
            "install" | "uninstall" | "install-tun" => {
                let install = op != "uninstall";
                if self.view.mode == ConnectionMode::Tun {
                    self.change_mode(ConnectionMode::Off)?;
                }
                let change = self.host.call("install", json!(install));
                self.sync()?;
                change?;
                if !install {
                    return Ok("已卸载 TUN 服务。".into());
                }
                if self.view.sys["current"] != true {
                    return Err("服务尚未就绪，请稍后重试。".into());
                }
                if op == "install-tun" {
                    return self.change_mode(ConnectionMode::Tun);
                }
                return Ok("TUN 服务已安装。".into());
            }
            "mode" => return self.change_mode(ConnectionMode::from_label(&id)?),
            "select" => {
                if !next.nodes.contains(&id) {
                    return Err(missing.into());
                }
                next.selection = id;
                msg = "已选择节点".into()
            }
            "test" => {
                if self.l.nodes.is_empty() {
                    return Err("请先添加节点。".into());
                }
                let result =
                    self.call("test", json!({"url":self.l.test_url,"plan":self.l.plan()?}))?;
                let map: HashMap<String, i32> =
                    serde_json::from_value(result).map_err(|_| "测速结果无效。")?;
                self.view.delays = self
                    .l
                    .nodes
                    .iter()
                    .map(|n| (n.clone(), *map.get(n).unwrap_or(&0)))
                    .collect();
                let ok = self.view.delays.values().filter(|&&d| d > 0).count();
                return Ok(if ok == 0 {
                    "全部测速超时，请更换测试链接或检查网络。".into()
                } else {
                    format!("测速完成，{ok} / {} 个节点可达", self.l.nodes.len())
                });
            }
            "node" => {
                let n = node(&a, &b)?;
                if next.manual_nodes.iter().any(|x| x.link == n.link) {
                    return Err("此节点已添加。".into());
                }
                next.manual_nodes.push(n);
                sources = true
            }
            "remove0" => {
                let i = next
                    .manual_nodes
                    .iter()
                    .position(|n| n.name == id)
                    .ok_or(missing)?;
                next.manual_nodes.remove(i);
                sources = true
            }
            "feed" => {
                let mut feed = Feed::new(&b, &a, &c)?;
                if next
                    .entries
                    .iter()
                    .enumerate()
                    .any(|(i, e)| i != index && e.url == feed.url)
                {
                    return Err("已有相同订阅。".into());
                }
                if id.is_empty() {
                    next.entries.push(feed)
                } else {
                    let old = next.entries.get_mut(index).ok_or(missing)?;
                    feed.changed = old.changed || old.url != feed.url || old.agent != feed.agent;
                    *old = Feed {
                        data: old.data.clone(),
                        updated: old.updated,
                        count: old.count,
                        ..feed
                    };
                }
                msg = "已保存，请点「更新」获取节点。".into()
            }
            "hours" => next.hours = *HOURS.get(index).ok_or(missing)?,
            "refresh" => return self.refresh(&id, false),
            "remove1" => {
                if index >= next.entries.len() {
                    return Err(missing.into());
                }
                sources = !next.entries.remove(index).data.is_empty()
            }
            "import" => {
                let err = "未能读取 v2rayN 订阅数据库。";
                let db = rusqlite::Connection::open_with_flags(
                    id,
                    rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
                )
                .map_err(|_| err)?;
                let mut stmt = db
                    .prepare(
                        "SELECT Remarks,Url,UserAgent FROM SubItem WHERE Enabled=1 ORDER BY Sort",
                    )
                    .map_err(|_| err)?;
                let mut n = 0;
                for (name, url, agent) in stmt
                    .query_map([], |r| {
                        Ok((
                            r.get::<_, String>(0).unwrap_or_default(),
                            r.get::<_, String>(1)?,
                            r.get::<_, String>(2).unwrap_or_default(),
                        ))
                    })
                    .map_err(|_| err)?
                    .flatten()
                {
                    if let Ok(f) = Feed::new(&name, &url, &agent) {
                        if !next.entries.iter().any(|e| e.url == f.url) {
                            next.entries.push(f);
                            n += 1
                        }
                    }
                }
                msg = format!("已导入 {n} 个新订阅，请手动更新。")
            }
            "activate" => next.active_page = id,
            "copy" | "rename" | "drop" => {
                let i = next
                    .pages
                    .iter()
                    .position(|p| p.name == id)
                    .ok_or(missing)?;
                let mut p = next.pages[i].clone();
                p.name = a.trim().into();
                if op == "copy" {
                    next.pages.push(p)
                } else if MODES.contains(&id.as_str()) {
                    return Err("内置方案不可修改。".into());
                } else if op == "rename" {
                    if next.active_page == id {
                        next.active_page = p.name.clone()
                    }
                    next.pages[i] = p
                } else if next.active_page != id {
                    next.pages.remove(i);
                } else {
                    return Err("请先启用其他方案。".into());
                }
            }
            "proxy" | "direct" | "flip" | "remove2" => {
                let p = next
                    .pages
                    .iter_mut()
                    .find(|p| p.name == page)
                    .ok_or(missing)?;
                if matches!(p.name.as_str(), "直连" | "全局") {
                    return Err("请先复制内置方案。".into());
                }
                let value = target(&id)?;
                let old = p.rules.iter().find(|r| r.value == value);
                let decision = if op == "flip" {
                    if old.ok_or(missing)?.decision == "proxy" {
                        "direct"
                    } else {
                        "proxy"
                    }
                } else {
                    &op
                };
                p.rules.retain(|r| r.value != value);
                if op != "remove2" {
                    p.rules.insert(
                        0,
                        Rule {
                            value,
                            decision: decision.into(),
                        },
                    )
                }
                msg = if next.active_page != page {
                    "已保存，启用后生效"
                } else if self.view.mode != ConnectionMode::Off {
                    "已应用分流规则"
                } else {
                    "已保存，连接时生效"
                }
                .into()
            }
            "link" => {
                let url = address(&a, false)?;
                if next.test_urls.iter().any(|s| *s == url && *s != id) {
                    return Err("已有相同链接。".into());
                }
                if id.is_empty() {
                    next.test_urls.push(url.clone())
                } else {
                    *next
                        .test_urls
                        .iter_mut()
                        .find(|s| **s == id)
                        .ok_or(missing)? = url.clone()
                }
                if id.is_empty() || id == next.test_url {
                    next.test_url = url
                }
            }
            "choose" => {
                if !next.test_urls.contains(&id) {
                    return Err(missing.into());
                }
                next.test_url = id
            }
            "remove4" => {
                if next.test_urls.len() < 2 {
                    return Err("请至少保留一个测试链接。".into());
                }
                next.test_urls.retain(|s| *s != id);
                if next.test_url == id {
                    next.test_url = next.test_urls[0].clone()
                }
            }
            "clear" => {
                self.agent.clear()?;
                return Ok("日志已清空".into());
            }
            _ => return Err("未知操作".into()),
        }
        self.commit(next, sources)?;
        if op == "copy" || op == "rename" {
            self.view.viewed = a.trim().into()
        }
        Ok(msg)
    }
    fn tick(&mut self) {
        self.config();
        let now = Utc::now().timestamp();
        if self.view.mode != ConnectionMode::Off {
            match self.call("sample", Value::Null) {
                Ok(s) => {
                    self.misses = 0;
                    self.agent.sample(&s);
                    let cur = [
                        s["download"].as_u64().unwrap_or(0),
                        s["upload"].as_u64().unwrap_or(0),
                    ];
                    if let Some((t, last)) = self.prev {
                        let secs = t.elapsed().as_secs_f64().max(0.1);
                        let speed =
                            |i: usize| format_speed(cur[i].saturating_sub(last[i]) as f64 / secs);
                        self.view.speed = format!("{} / {}", speed(0), speed(1))
                    }
                    self.prev = Some((Instant::now(), cur));
                }
                Err(_) => {
                    self.misses += 1;
                    if self.misses >= 3 {
                        let mode = self.view.mode;
                        if mode == ConnectionMode::System {
                            let result = self.change_mode(ConnectionMode::Off);
                            self.message(Err(result
                                .err()
                                .unwrap_or("本地代理中断或系统设置已更改，已停止接管。".into())));
                        } else {
                            let _ = self.stop();
                            self.view.mode = ConnectionMode::Off;
                            self.retry = now + 15;
                            self.message(Err(if cfg!(windows) {
                                "TUN 连接中断，请重新连接。"
                            } else {
                                "TUN 连接中断，稍后重试。"
                            }
                            .into()));
                        }
                        self.publish(true);
                    }
                }
            }
        } else if !self.paused
            && !self.l.nodes.is_empty()
            && now >= self.retry
            && self
                .l
                .connection_mode
                .resume(cfg!(windows), self.view.sys["current"] == true)
        {
            let mode = self.l.connection_mode;
            self.retry = now + 15;
            let mut next = self.l.clone();
            let r = self.start(mode, &mut next).map(|_| {
                self.l = next;
                format!("{} 已连接", mode.label())
            });
            if r.is_err() && mode == ConnectionMode::System {
                self.paused = true;
            }
            self.message(r);
            self.publish(true)
        }
        if now >= self.refresh_after && self.l.entries.iter().any(|e| due(e, self.l.hours, now)) {
            let r = self.refresh("", true);
            self.message(r);
            self.publish(true)
        }
    }
    fn send(&mut self, tx: &mpsc::Sender<View>) -> bool {
        let mut v = self.view.clone();
        v.l = Library {
            connection_mode: self.l.connection_mode,
            entries: self
                .l
                .entries
                .iter()
                .map(|e| Feed {
                    name: e.name.clone(),
                    url: e.url.clone(),
                    agent: e.agent.clone(),
                    updated: e.updated,
                    count: e.count,
                    changed: e.changed,
                    data: String::new(),
                })
                .collect(),
            manual_nodes: self
                .l
                .manual_nodes
                .iter()
                .map(|m| Manual {
                    name: m.name.clone(),
                    link: String::new(),
                })
                .collect(),
            pages: self.l.pages.clone(),
            active_page: self.l.active_page.clone(),
            selection: self.l.selection.clone(),
            nodes: self.l.nodes.clone(),
            hours: self.l.hours,
            test_url: self.l.test_url.clone(),
            test_urls: self.l.test_urls.clone(),
        };
        if self.log_version != self.agent.version {
            v.logs = Some(self.agent.logs.clone());
            self.log_version = self.agent.version
        }
        self.view.viewed.clear();
        self.view.completed = false;
        self.view.restarted = None;
        tx.send(v).is_ok()
    }
    fn install(&mut self, package: crate::update::installer::Staged) -> Result<()> {
        let mode = self.view.mode;
        if mode != ConnectionMode::Off {
            self.stop()?;
        }
        self.publish(false);
        if let Err(err) = package.restart() {
            if mode != ConnectionMode::Off
                && mode.resume(cfg!(windows), self.view.sys["current"] == true)
            {
                let mut previous = self.l.clone();
                if self.start(mode, &mut previous).is_err() {
                    return Err(format!("{err} 请手动重新连接。"));
                }
            }
            return Err(err.into());
        }
        Ok(())
    }
    pub fn run(mut self, rx: mpsc::Receiver<Request>, tx: mpsc::Sender<View>) {
        self.send(&tx);
        loop {
            match rx.recv_timeout(Duration::from_secs(1)) {
                Ok(Request::Command(action)) if action.0 == "quit" => break,
                Ok(Request::Install(package)) => {
                    // Serialized with all edits and agent imports. Preferences already
                    // persist at commit time. Never replace binaries under a live tunnel.
                    let result = self.install(package);
                    let success = result.is_ok();
                    if let Err(ref e) = result {
                        self.message(Err(e.clone()));
                        self.publish(true)
                    }
                    self.view.restarted = Some(result);
                    if success {
                        self.send(&tx);
                        return;
                    }
                }
                Ok(Request::Command(action)) => {
                    self.view.completed = true;
                    let clear = action.0 == "clear";
                    let r = self.exec(action);
                    if clear && r.is_ok() {
                        self.view.msg = "日志已清空".into();
                        self.view.failed = false
                    } else {
                        self.message(r)
                    }
                    self.publish(true);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => self.tick(),
                Err(_) => break,
            }
            if !self.send(&tx) {
                break;
            }
        }
        if self.view.mode != ConnectionMode::Off {
            let _ = self.stop();
        }
        self.publish(false)
    }
}
fn due(e: &Feed, hours: i64, now: i64) -> bool {
    hours > 0
        && !e.changed
        && !e.data.is_empty()
        && now.saturating_sub(e.updated) >= hours.saturating_mul(3600)
}
fn format_speed(v: f64) -> String {
    if v >= 1e6 {
        format!("{:.1} MB/s", v / 1e6)
    } else if v >= 1e3 {
        format!("{:.0} KB/s", v / 1e3)
    } else {
        format!("{v:.0} B/s")
    }
}
