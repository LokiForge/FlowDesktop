#![cfg_attr(windows, windows_subsystem = "windows")]
mod agent;
mod app;
#[path = "host.rs"]
mod bridge;
mod engine;
#[cfg(target_os = "macos")]
use bridge as host;
mod system;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
use windows as host;
mod model;
mod update;
mod updater;
use app::{Action, Request, View};
use model::ConnectionMode;
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::{cell::RefCell, fs, path::PathBuf, rc::Rc, sync::mpsc, thread, time::Duration};
use tray_icon::{
    menu::{CheckMenuItem, Menu, MenuEvent, MenuItem, PredefinedMenuItem},
    TrayIconBuilder,
};
slint::include_modules!();
fn list<T: Clone + 'static>(v: Vec<T>) -> ModelRc<T> {
    Rc::new(VecModel::from(v)).into()
}
fn row(id: &str, title: &str) -> Entry {
    Entry {
        id: id.into(),
        title: title.into(),
        ..Default::default()
    }
}
fn rows(w: &VeyKiteWindow, v: &View) {
    let l = &v.l;
    let q = w.get_query().to_lowercase();
    let mut items = Vec::new();
    match w.get_tab() {
        0 => {
            let mut names = l
                .nodes
                .iter()
                .filter(|n| n.to_lowercase().contains(&q))
                .collect::<Vec<_>>();
            if w.get_sort() {
                names.sort_by_key(|n| {
                    v.delays
                        .get(*n)
                        .copied()
                        .filter(|d| *d > 0)
                        .unwrap_or(i32::MAX)
                })
            }
            for n in names {
                let mut e = row(n, n);
                e.active = n == &l.selection;
                e.local = l.manual_nodes.iter().any(|m| m.name == *n);
                if e.local {
                    e.subtitle = "手动节点".into()
                }
                e.tag = match v.delays.get(n) {
                    Some(d) if *d > 0 => format!("{d} ms").into(),
                    Some(_) => {
                        e.warn = true;
                        "超时".into()
                    }
                    None => "未测试".into(),
                };
                items.push(e)
            }
        }
        1 => {
            for (i, f) in l.entries.iter().enumerate() {
                let mut e = row(&i.to_string(), &f.name);
                e.subtitle = if f.updated == 0 || f.changed {
                    "已保存 · 待手动更新".into()
                } else {
                    let date = chrono::DateTime::from_timestamp(f.updated, 0)
                        .map(|x| {
                            x.with_timezone(&chrono::Local)
                                .format("%m-%d %H:%M")
                                .to_string()
                        })
                        .unwrap_or_default();
                    format!("{} 个节点   ·   更新于 {date}", f.count).into()
                };
                items.push(e)
            }
        }
        2 => {
            if let Ok(p) = l.page(&w.get_viewed()) {
                w.set_fallback(p.mode.clone().into());
                for r in &p.rules {
                    let mut e = row(&r.value, &r.value);
                    e.tag = if r.decision == "proxy" {
                        "代理"
                    } else {
                        "直连"
                    }
                    .into();
                    items.push(e)
                }
            }
        }
        3 => {
            for log in v.logs.iter().flatten() {
                if (w.get_filter() == 1 && log.level != "info")
                    || (w.get_filter() == 2 && log.level != "error")
                    || !format!("{} {}", log.text, log.detail)
                        .to_lowercase()
                        .contains(&q)
                {
                    continue;
                }
                let mut e = row(&log.target, &log.text);
                e.warn = log.level == "error";
                e.tag = log.time.clone().into();
                e.subtitle = log.detail.clone().into();
                items.push(e)
            }
        }
        4 => {
            for link in &l.test_urls {
                let mut e = row(link, link);
                e.active = *link == l.test_url;
                items.push(e)
            }
        }
        _ => {}
    }
    w.set_summary(
        if w.get_tab() == 3 {
            format!("{} 条日志", items.len())
        } else {
            format!("{}  ·  {} 个节点", l.active_page, l.nodes.len())
        }
        .into(),
    );
    if w.get_tab() == 2 {
        let (proxy, direct) = items.into_iter().partition(|r| r.tag == "代理");
        w.set_proxy_rows(list(proxy));
        w.set_direct_rows(list(direct));
    } else {
        w.set_rows(list(items));
    }
}
fn status(v: &View) -> &'static str {
    match v.mode {
        ConnectionMode::System => "系统代理已启用",
        ConnectionMode::Tun => "TUN 已连接",
        ConnectionMode::Off if v.l.nodes.is_empty() => "等待节点",
        ConnectionMode::Off => "已关闭",
    }
}
fn speed(w: &VeyKiteWindow, v: &View) {
    let (down, up) = v.speed.split_once(" / ").unwrap_or(("0 B/s", "0 B/s"));
    w.set_down(down.into());
    w.set_up(up.into())
}
fn render(w: &VeyKiteWindow, v: &View) {
    let l = &v.l;
    w.set_message(v.msg.clone().into());
    w.set_failed(v.failed);
    w.set_online(v.mode != ConnectionMode::Off);
    w.set_connection(v.mode.label().into());
    w.set_node_count(l.nodes.len() as i32);
    w.set_link_host(
        url::Url::parse(&l.test_url)
            .ok()
            .and_then(|u| u.host_str().map(SharedString::from))
            .unwrap_or_else(|| "测试链接".into()),
    );
    w.set_status(status(v).into());
    w.set_selected(
        if l.selection.is_empty() {
            "未选择节点"
        } else {
            &l.selection
        }
        .into(),
    );
    w.set_active(l.active_page.clone().into());
    speed(w, v);
    w.set_interval(
        app::HOURS
            .iter()
            .position(|h| *h == l.hours)
            .unwrap_or_default() as i32,
    );
    w.set_tabs(list(
        l.pages
            .iter()
            .take(4)
            .map(|p| SharedString::from(&p.name))
            .collect(),
    ));
    w.set_schemes(list(
        l.pages
            .iter()
            .map(|p| SharedString::from(&p.name))
            .collect(),
    ));
    if !v.viewed.is_empty() {
        w.set_viewed(v.viewed.clone().into())
    }
    if l.page(&w.get_viewed()).is_err() {
        w.set_viewed(w.get_active())
    }
    w.set_test_url(l.test_url.clone().into());
    w.set_installed(v.sys["installed"] == true);
    w.set_current(v.sys["current"] == true);
    w.set_proxy(v.sys["proxy"] == true);
    w.set_login(v.sys["login"] == true);
    rows(w, v);
}
fn close(w: &VeyKiteWindow) {
    w.set_dialog("".into());
    w.set_item("".into());
    w.set_first("".into());
    w.set_second("".into());
    w.set_third("".into());
    w.set_issue("".into());
    w.set_mask(true)
}
fn dialog(w: &VeyKiteWindow, v: &View, kind: &str, id: &str) {
    close(w);
    w.set_item(id.into());
    w.set_dialog(kind.into());
    let label = match kind {
        "node" => "添加节点",
        "feed" => {
            if let Some(f) = id.parse::<usize>().ok().and_then(|i| v.l.entries.get(i)) {
                w.set_first(f.url.clone().into());
                w.set_second(f.name.clone().into());
                w.set_third(f.agent.clone().into());
                "编辑订阅"
            } else {
                "添加订阅"
            }
        }
        "link" => {
            w.set_first(id.into());
            if id.is_empty() {
                "添加测试链接"
            } else {
                "编辑测试链接"
            }
        }
        "copy" => {
            w.set_first(format!("{id} 副本").into());
            "复制方案"
        }
        "rename" => {
            w.set_first(id.into());
            "重命名方案"
        }
        "install" => "授权安装或更新 TUN 服务？",
        "install-tun" => "授权安装或更新 TUN 服务并连接？",
        "uninstall" => "卸载 TUN 服务？",
        "drop" => "删除这个分流方案？",
        "clear" => "清空全部本地日志？",
        "remove1" => "移除此订阅及其节点？",
        "remove0" => "移除此手动节点？",
        _ => "确认移除此项？",
    };
    w.set_heading(label.into());
}
fn dispatch(
    w: &VeyKiteWindow,
    state: &RefCell<View>,
    tx: &mpsc::Sender<Request>,
    mut key: String,
    mut id: String,
) {
    if key == "quit" {
        let _ = slint::quit_event_loop();
        return;
    }
    let tab = w.get_tab();
    if key == "cancel" {
        close(w);
        return;
    }
    if key == "view" {
        w.set_viewed(id.into());
        w.set_query("".into());
        rows(w, &state.borrow());
        return;
    }
    if key == "tab" {
        if tab == 2 {
            w.set_viewed(w.get_active())
        }
        rows(w, &state.borrow());
        return;
    }
    if key == "copy-target" {
        if let Ok(mut cb) = arboard::Clipboard::new() {
            let _ = cb.set_text(id);
        }
        return;
    }
    if w.get_busy() {
        return;
    }
    if key == "row" {
        key = match tab {
            0 => "select",
            4 => "choose",
            _ => return,
        }
        .into()
    }
    if key == "mode" && id != "关闭" {
        if state.borrow().l.nodes.is_empty() {
            w.set_tab(1);
            rows(w, &state.borrow());
            return;
        }
        if id == "TUN" && !w.get_current() {
            id.clear();
            key = "open-install-tun".into()
        }
    }
    if let Some(kind) = key.strip_prefix("open-") {
        let kind = if kind == "remove" {
            format!("remove{tab}")
        } else {
            kind.to_string()
        };
        dialog(w, &state.borrow(), &kind, &id);
        return;
    }
    if key == "submit" {
        key = w.get_dialog().to_string();
        id = w.get_item().to_string();
        w.set_issue("".into())
    }
    if key == "import" {
        let Some(path) = rfd::FileDialog::new()
            .set_title("选择 v2rayN 的 guiNDB.db")
            .add_filter("SQLite", &["db"])
            .pick_file()
        else {
            return;
        };
        id = path.to_string_lossy().into_owned()
    }
    w.set_busy(true);
    w.set_failed(false);
    w.set_message(
        match key.as_str() {
            "test" => "正在测试延迟…",
            "mode" => "正在切换连接方式…",
            "refresh" => "正在更新订阅…",
            _ => "正在处理…",
        }
        .into(),
    );
    if key == "proxy" || key == "direct" {
        w.set_query("".into());
    }
    let _ = tx.send(Request::Command(Action(
        key,
        id,
        w.get_first().into(),
        w.get_second().into(),
        w.get_third().into(),
        w.get_viewed().into(),
    )));
}
struct Tray {
    _icon: tray_icon::TrayIcon,
    modes: Vec<(ConnectionMode, CheckMenuItem)>,
}
impl Tray {
    fn select(&self, mode: ConnectionMode) {
        for (key, item) in &self.modes {
            item.set_checked(*key == mode)
        }
    }
}
fn tray(window: &VeyKiteWindow) -> std::result::Result<Tray, Box<dyn std::error::Error>> {
    let menu = Menu::new();
    menu.append(&MenuItem::with_id("show", "打开 VeyKite", true, None))?;
    menu.append(&PredefinedMenuItem::separator())?;
    let mut modes = Vec::new();
    for mode in [
        ConnectionMode::System,
        ConnectionMode::Tun,
        ConnectionMode::Off,
    ] {
        let item = CheckMenuItem::with_id(
            mode.label(),
            mode.label(),
            true,
            mode == ConnectionMode::Off,
            None,
        );
        menu.append(&item)?;
        modes.push((mode, item))
    }
    menu.append(&PredefinedMenuItem::separator())?;
    for (id, title) in [
        ("refresh", "更新全部订阅"),
        ("settings", "设置与更新"),
        ("quit", "退出 VeyKite"),
    ] {
        menu.append(&MenuItem::with_id(id, title, true, None))?;
    }
    let kite = window
        .get_kite()
        .to_rgba8()
        .ok_or("无法读取 VeyKite 图标。")?;
    let icon = tray_icon::Icon::from_rgba(kite.as_bytes().to_vec(), kite.width(), kite.height())?;
    let icon = TrayIconBuilder::new()
        .with_menu(Box::new(menu))
        .with_tooltip("VeyKite")
        .with_icon(icon)
        .build()?;
    Ok(Tray { _icon: icon, modes })
}
fn run() -> std::result::Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args().collect();
    #[cfg(windows)]
    if args.get(1).is_some_and(|s| s == "--tunnel") {
        return windows::helper(&args).map_err(Into::into);
    }
    if args.len() == 2 && args[1] == "--system-worker" {
        return system::worker().map_err(Into::into);
    }
    if args.get(1).is_some_and(|s| s == "--check-offline") {
        engine::check_bundle()?;
        println!("PASS bundled Mihomo / offline / latency timeout");
        return Ok(());
    }
    if args.get(1).is_some_and(|s| s == "--check-update") {
        let r = update::query().map_err(|_| "未能读取 GitHub 版本信息")?;
        println!("{} {} {}", r.version, update::ASSET, r.digest.is_some());
        return Ok(());
    }
    slint::BackendSelector::new()
        .with_winit_window_attributes_hook(|attrs| {
            attrs.with_theme(Some(slint::winit_030::winit::window::Theme::Dark))
        })
        .select()?;
    let w = VeyKiteWindow::new()?;
    w.set_version(update::CURRENT.into());
    w.set_session_tun(cfg!(windows));
    w.set_update_text("自动检查 GitHub 正式版，确认后更新".into());
    w.set_update_action("检查更新".into());
    if args.len() == 3 && args[1] == "--preview" {
        return preview(w, &args[2]);
    }
    #[cfg(target_os = "macos")]
    let root = {
        unsafe {
            libc::umask(0o077);
        }
        PathBuf::from(std::env::var_os("HOME").ok_or("HOME")?)
            .join("Library/Application Support/cn.astation.mihomo")
    };
    // Retain the existing profile path and single-instance lock across upgrades.
    #[cfg(windows)]
    let root = PathBuf::from(std::env::var_os("LOCALAPPDATA").ok_or("LOCALAPPDATA")?)
        .join("cn.astation.mihomo/Flow");
    fs::create_dir_all(&root)?;
    let after_update = args.len() == 2 && args[1] == "--after-update";
    if after_update {
        // No user state or network settings until the previous process releases its lock.
        engine::check_bundle()?;
        update::installer::ready()?;
    }
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(root.join("desktop.lock"))?;
    let until = std::time::Instant::now() + Duration::from_secs(20);
    while lock.try_lock().is_err() {
        if !after_update || std::time::Instant::now() >= until {
            return Err("VeyKite 已运行，请从菜单栏或托盘打开。".into());
        }
        thread::sleep(Duration::from_millis(80));
    }
    let app = app::App::load(root.join("Agent"))?;
    let (tx, rx) = mpsc::channel();
    let (out, events) = mpsc::channel();
    let worker = thread::spawn(move || app.run(rx, out));
    let state = Rc::new(RefCell::new(events.recv()?));
    render(&w, &state.borrow());
    let weak = w.as_weak();
    let st = state.clone();
    w.on_refresh(move || {
        if let Some(w) = weak.upgrade() {
            rows(&w, &st.borrow())
        }
    });
    let weak = w.as_weak();
    let st = state.clone();
    let updates = Rc::new(RefCell::new(updater::Updater::new()));
    let update_click = updates.clone();
    let sender = tx.clone();
    w.on_act(move |k, id| {
        if let Some(w) = weak.upgrade() {
            if w.get_updating() {
                return;
            }
            if matches!(k.as_str(), "update" | "release-page" | "recheck") {
                update_click.borrow_mut().click(&w, k.as_str());
                return;
            }
            dispatch(&w, &st, &sender, k.into(), id.into())
        }
    });
    let weak = w.as_weak();
    w.window().on_close_requested(move || {
        if let Some(w) = weak.upgrade() {
            let _ = w.hide();
        }
        slint::CloseRequestResponse::KeepWindowShown
    });
    if !(args.iter().any(|a| a == "--login") && w.get_current()) {
        w.show()?
    }
    let tray = tray(&w)?;
    let work = tx.clone();
    let timer = slint::Timer::default();
    let weak = w.as_weak();
    timer.start(
        slint::TimerMode::Repeated,
        Duration::from_millis(80),
        move || {
            let Some(w) = weak.upgrade() else { return };
            while let Ok(mut v) = events.try_recv() {
                match v.restarted.take() {
                    Some(Ok(())) => {
                        let _ = slint::quit_event_loop();
                        return;
                    }
                    Some(Err(e)) => updates.borrow_mut().failed(&w, &e),
                    None => {}
                }
                let success = v.completed && !v.failed;
                if v.completed {
                    w.set_busy(false);
                    if !w.get_dialog().is_empty() {
                        if success {
                            close(&w)
                        } else {
                            w.set_issue(v.msg.clone().into())
                        }
                    }
                }
                let logs_changed = v.logs.is_some();
                if v.logs.is_none() {
                    v.logs = state.borrow_mut().logs.take()
                }
                // A throughput sample must not reset scrolling, search or open menus.
                let changed = v.completed
                    || v.mode != state.borrow().mode
                    || v.msg != state.borrow().msg
                    || v.l.nodes != state.borrow().l.nodes
                    || v.l.pages != state.borrow().l.pages
                    || v.l.active_page != state.borrow().l.active_page
                    || v.l.selection != state.borrow().l.selection;
                if v.mode != state.borrow().mode || v.completed {
                    tray.select(v.mode);
                }
                *state.borrow_mut() = v;
                if !w.get_busy() {
                    let latest = state.borrow();
                    if changed {
                        render(&w, &latest)
                    } else {
                        if !latest.speed.is_empty() {
                            speed(&w, &latest);
                        }
                        if logs_changed && w.get_tab() == 3 {
                            rows(&w, &latest)
                        }
                    }
                }
            }
            updates.borrow_mut().poll(&w, &work);
            while let Ok(ev) = MenuEvent::receiver().try_recv() {
                let key = ev.id.0;
                if let Ok(mode) = ConnectionMode::from_label(&key) {
                    tray.select(state.borrow().mode);
                    if w.get_dialog().is_empty() && !w.get_busy() {
                        if mode != ConnectionMode::Off
                            && (state.borrow().l.nodes.is_empty()
                                || (mode == ConnectionMode::Tun && !w.get_current()))
                        {
                            let _ = w.show();
                            w.window().set_minimized(false);
                        }
                        w.invoke_act("mode".into(), key.into());
                    }
                    continue;
                }
                if key == "show" || key == "settings" {
                    let _ = w.show();
                    w.window().set_minimized(false);
                    if key == "settings" {
                        w.set_tab(5);
                        rows(&w, &state.borrow())
                    }
                }
                if key != "show" && key != "settings" && w.get_dialog().is_empty() {
                    w.invoke_act(key.into(), "".into())
                }
            }
        },
    );
    slint::run_event_loop_until_quit()?;
    let _ = tx.send(Request::Command(Action(
        "quit".into(),
        String::new(),
        String::new(),
        String::new(),
        String::new(),
        String::new(),
    )));
    let _ = worker.join();
    Ok(())
}
fn main() {
    if let Err(e) = run() {
        eprintln!("{e}");
        if std::env::args().len() == 1 {
            rfd::MessageDialog::new()
                .set_title("VeyKite")
                .set_description(e.to_string())
                .show();
        }
        std::process::exit(1)
    }
}
fn preview(w: VeyKiteWindow, dest: &str) -> std::result::Result<(), Box<dyn std::error::Error>> {
    assert_eq!(w.get_kite().to_rgba8().unwrap().width(), 128);
    let mut v = View {
        mode: ConnectionMode::System,
        sys: serde_json::json!({"current":true,"installed":true}),
        speed: "3.8 MB/s / 81 KB/s".into(),
        msg: "已选择节点".into(),
        ..Default::default()
    };
    for (n, d) in [
        ("香港 · 01", 39),
        ("香港 · 02", 52),
        ("日本 · 东京", 61),
        ("日本 · 大阪", 57),
        ("新加坡 · 01", 93),
        ("美国 · 西雅图", 168),
        ("德国 · 法兰克福", 234),
        ("英国 · 伦敦", 215),
    ] {
        v.l.nodes.push(n.into());
        v.delays.insert(n.into(), d);
    }
    v.l.selection = v.l.nodes[0].clone();
    v.l.entries.push(model::Feed {
        name: "示例订阅".into(),
        count: 8,
        updated: 1800000000,
        ..Default::default()
    });
    v.logs = Some(vec![
        agent::Log {
            level: "info".into(),
            text: "www.example.org".into(),
            target: "www.example.org".into(),
            detail: "Browser  ·  香港 · 01   MATCH".into(),
            time: "12:04:28".into(),
        },
        agent::Log {
            level: "error".into(),
            text: "直连失败  example.net:443  连接超时".into(),
            target: "example.net".into(),
            detail: "Browser  ·  DIRECT".into(),
            time: "12:04:21".into(),
        },
        agent::Log {
            level: "info".into(),
            text: "系统代理已启用".into(),
            time: "12:03:09".into(),
            ..Default::default()
        },
    ]);
    v.l.test_urls.push("https://example.org/".into());
    for (s, d) in [
        ("photos.example.org", "proxy"),
        ("192.168.0.0/16", "direct"),
        ("office.example.cn", "direct"),
    ] {
        v.l.pages[0].rules.push(model::Rule {
            value: s.into(),
            decision: d.into(),
        })
    }
    render(&w, &v);
    w.show()?;
    let weak = w.as_weak();
    let dir = PathBuf::from(dest);
    fs::create_dir_all(&dir)?;
    slint::Timer::single_shot(Duration::from_millis(650), move || {
        let w = weak.unwrap();
        for (tab, name) in [
            (0, "nodes"),
            (1, "feeds"),
            (2, "rules"),
            (3, "logs"),
            (4, "links"),
            (5, "settings"),
        ] {
            w.set_tab(tab);
            render(&w, &v);
            let img = w.window().take_snapshot().unwrap();
            let mut enc = png::Encoder::new(
                fs::File::create(dir.join(format!("{name}.png"))).unwrap(),
                img.width(),
                img.height(),
            );
            enc.set_color(png::ColorType::Rgba);
            enc.set_depth(png::BitDepth::Eight);
            enc.write_header()
                .unwrap()
                .write_image_data(img.as_bytes())
                .unwrap();
        }
        slint::quit_event_loop().unwrap();
    });
    slint::run_event_loop_until_quit()?;
    Ok(())
}
