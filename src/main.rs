#![cfg_attr(windows, windows_subsystem = "windows")]
mod agent;
mod app;
mod engine;
#[cfg(target_os = "macos")]
mod host;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
use windows as host;
mod model;
mod update;
use app::{Action, View};
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::{cell::RefCell, fs, path::PathBuf, rc::Rc, sync::mpsc, thread, time::Duration};
use tray_icon::{
    menu::{Menu, MenuEvent, MenuItem},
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
fn rows(w: &FlowWindow, v: &View) {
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
                e.subtitle = if log.detail.is_empty() {
                    log.level.as_str()
                } else {
                    &log.detail
                }
                .into();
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
    w.set_rows(list(items));
}
fn status(v: &View) -> &'static str {
    if v.online {
        "TUN 已连接"
    } else if v.l.nodes.is_empty() {
        "等待节点"
    } else if cfg!(windows) {
        "TUN 已断开"
    } else if v.sys["installed"] != true {
        "TUN 待授权"
    } else if v.sys["current"] != true {
        "TUN 待更新"
    } else {
        "TUN 已断开"
    }
}
fn render(w: &FlowWindow, v: &View) {
    let l = &v.l;
    w.set_message(v.msg.clone().into());
    w.set_failed(v.failed);
    w.set_online(v.online);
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
    w.set_speed(
        if v.speed.is_empty() {
            "0 B/s / 0 B/s"
        } else {
            &v.speed
        }
        .into(),
    );
    w.set_interval(
        app::HOURS
            .iter()
            .position(|h| *h == l.hours)
            .unwrap_or_default() as i32,
    );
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
fn close(w: &FlowWindow) {
    w.set_dialog("".into());
    w.set_item("".into());
    w.set_first("".into());
    w.set_second("".into());
    w.set_third("".into());
    w.set_issue("".into());
    w.set_mask(true)
}
fn dialog(w: &FlowWindow, v: &View, kind: &str, id: &str) {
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
        "install" => "授权安装或更新 TUN 服务并连接？",
        "uninstall" => "断开并卸载 TUN 服务？",
        "drop" => "删除这个分流方案？",
        "clear" => "清空全部本地日志？",
        "remove1" => "移除此订阅及其节点？",
        "remove0" => "移除此手动节点？",
        _ => "确认移除此项？",
    };
    w.set_heading(label.into());
}
fn check_update(w: &FlowWindow) {
    if w.get_update_action() == "查看发布页" {
        #[cfg(windows)]
        let mut cmd = std::process::Command::new("explorer.exe");
        #[cfg(target_os = "macos")]
        let mut cmd = std::process::Command::new("/usr/bin/open");
        let _ = cmd.arg(update::LATEST).spawn();
        return;
    }
    if w.get_update_action() == "检查中…" {
        return;
    }
    w.set_update_action("检查中…".into());
    w.set_update_text("正在查询 GitHub 发布信息…".into());
    let weak = w.as_weak();
    thread::spawn(move || {
        let r = update::check();
        let _ = weak.upgrade_in_event_loop(move |w| {
            let (text, button) = match r {
                Some((v, _)) if v <= semver::Version::parse(update::CURRENT).unwrap() => {
                    ("已是最新版本".into(), "检查更新")
                }
                Some((v, true)) => (
                    format!("发现新版本 {v}   ·   {}", update::FILE),
                    "查看发布页",
                ),
                Some((v, false)) => (format!("版本 {v} 的安装包尚未就绪"), "检查更新"),
                None => ("未能获取更新信息，请检查网络后重试。".into(), "检查更新"),
            };
            w.set_update_text(text.into());
            w.set_update_action(button.into())
        });
    });
}
fn dispatch(
    w: &FlowWindow,
    state: &RefCell<View>,
    tx: &mpsc::Sender<Action>,
    mut key: String,
    mut id: String,
) {
    if key == "quit" {
        let _ = slint::quit_event_loop();
        return;
    }
    if key == "update" {
        check_update(w);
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
    if key == "connect" && !w.get_online() {
        if state.borrow().l.nodes.is_empty() {
            w.set_tab(1);
            rows(w, &state.borrow());
            return;
        }
        if !w.get_current() {
            key = "open-install".into()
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
            "connect" => "正在切换 TUN 状态…",
            "refresh" => "正在更新订阅…",
            _ => "正在处理…",
        }
        .into(),
    );
    if key == "proxy" || key == "direct" {
        w.set_query("".into());
    }
    let _ = tx.send(Action(
        key,
        id,
        w.get_first().into(),
        w.get_second().into(),
        w.get_third().into(),
        w.get_viewed().into(),
    ));
}
fn tray() -> std::result::Result<tray_icon::TrayIcon, Box<dyn std::error::Error>> {
    let menu = Menu::new();
    for (id, title) in [
        ("show", "打开 Flow"),
        ("connect", "连接 / 断开 TUN"),
        ("refresh", "更新全部订阅"),
        ("settings", "设置与更新"),
        ("quit", "退出 Flow"),
    ] {
        menu.append(&MenuItem::with_id(id, title, true, None))?;
    }
    let mut rgba = vec![];
    for y in 0..32 {
        for x in 0..32 {
            let wave = ((x as f32 - 16.) / 5.).tanh() * 4.;
            let on =
                x > 4 && x < 28 && [12., 20.].iter().any(|h| (y as f32 - h + wave).abs() < 1.7);
            let d = (x as i32 - 16).abs().saturating_sub(9).max(0).pow(2)
                + (y as i32 - 16).abs().saturating_sub(9).max(0).pow(2);
            rgba.extend(if on {
                [255, 255, 255, 255]
            } else {
                [18, 123, 209, if d <= 45 { 255 } else { 0 }]
            });
        }
    }
    Ok(TrayIconBuilder::new()
        .with_menu(Box::new(menu))
        .with_tooltip("Flow")
        .with_icon(tray_icon::Icon::from_rgba(rgba, 32, 32)?)
        .build()?)
}
fn run() -> std::result::Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args().collect();
    #[cfg(windows)]
    if args.get(1).is_some_and(|s| s == "--tunnel") {
        return windows::helper(&args).map_err(Into::into);
    }
    if args.get(1).is_some_and(|s| s == "--check-offline") {
        engine::check_bundle()?;
        println!("PASS bundled Mihomo / offline / latency timeout");
        return Ok(());
    }
    if args.get(1).is_some_and(|s| s == "--check-update") {
        let r = update::check().ok_or("GitHub 不可访问")?;
        println!("{} {} {}", r.0, update::FILE, r.1);
        return Ok(());
    }
    let w = FlowWindow::new()?;
    w.set_version(update::CURRENT.into());
    w.set_session_tun(cfg!(windows));
    w.set_update_text("手动检查 GitHub 上的正式版本".into());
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
    #[cfg(windows)]
    let root = PathBuf::from(std::env::var_os("LOCALAPPDATA").ok_or("LOCALAPPDATA")?)
        .join("cn.astation.mihomo/Flow");
    fs::create_dir_all(&root)?;
    let lock = fs::File::create(root.join("desktop.lock"))?;
    lock.try_lock()
        .map_err(|_| "Flow 已运行，请从菜单栏或托盘打开。")?;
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
    let sender = tx.clone();
    w.on_act(move |k, id| {
        if let Some(w) = weak.upgrade() {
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
    let _tray = tray()?;
    let timer = slint::Timer::default();
    let weak = w.as_weak();
    timer.start(
        slint::TimerMode::Repeated,
        Duration::from_millis(80),
        move || {
            let Some(w) = weak.upgrade() else { return };
            while let Ok(mut v) = events.try_recv() {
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
                    || v.online != state.borrow().online
                    || v.msg != state.borrow().msg
                    || v.l.nodes != state.borrow().l.nodes
                    || v.l.pages != state.borrow().l.pages
                    || v.l.active_page != state.borrow().l.active_page
                    || v.l.selection != state.borrow().l.selection;
                *state.borrow_mut() = v;
                if !w.get_busy() {
                    let latest = state.borrow();
                    if changed {
                        render(&w, &latest)
                    } else {
                        if !latest.speed.is_empty() {
                            w.set_speed(latest.speed.clone().into());
                        }
                        if logs_changed && w.get_tab() == 3 {
                            rows(&w, &latest)
                        }
                    }
                }
            }
            while let Ok(ev) = MenuEvent::receiver().try_recv() {
                let key = ev.id.0;
                if key == "show" || key == "settings" || key == "connect" {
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
    let _ = tx.send(Action(
        "quit".into(),
        String::new(),
        String::new(),
        String::new(),
        String::new(),
        String::new(),
    ));
    let _ = worker.join();
    Ok(())
}
fn main() {
    if let Err(e) = run() {
        eprintln!("{e}");
        if std::env::args().len() == 1 {
            rfd::MessageDialog::new()
                .set_title("Flow")
                .set_description(e.to_string())
                .show();
        }
        std::process::exit(1)
    }
}
fn preview(w: FlowWindow, dest: &str) -> std::result::Result<(), Box<dyn std::error::Error>> {
    let mut v = View {
        online: true,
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
        for (tab, name) in [(0, "nodes"), (2, "rules"), (5, "settings")] {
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
