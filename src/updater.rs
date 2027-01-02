// The UI owns the release selection. Only an explicit click downloads it.
// Progress arrives on the Slint timer, independently of network management.
use crate::{
    app::Request,
    update::{
        self,
        installer::{ImageId, Staged},
        Check, Release,
    },
    VeyKiteWindow,
};
use slint::ComponentHandle;
use std::{
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

enum Event {
    Checked(Result<Check, ()>),
    Progress(String),
    Staged(Result<Staged, &'static str>),
}
pub struct Updater {
    tx: mpsc::Sender<Event>,
    events: mpsc::Receiver<Event>,
    original: Option<ImageId>,
    next: Instant,
    release: Option<Release>,
    ready: Option<Staged>,
}
impl Updater {
    pub fn new() -> Self {
        let (tx, events) = mpsc::channel();
        Self {
            tx,
            events,
            original: ImageId::current(),
            next: Instant::now() + Duration::from_secs(5),
            release: None,
            ready: None,
        }
    }
    fn check(&mut self, w: &VeyKiteWindow) {
        if w.get_update_busy() {
            return;
        }
        w.set_update_busy(true);
        w.set_update_text("正在检查 GitHub 最新版本…".into());
        w.set_update_action("检查中…".into());
        self.next = Instant::now() + Duration::from_secs(86400);
        let tx = self.tx.clone();
        thread::spawn(move || {
            let _ = tx.send(Event::Checked(update::check()));
        });
    }
    fn open_page(&self, w: &VeyKiteWindow) {
        let url = self
            .release
            .as_ref()
            .map_or_else(|| update::LATEST.to_owned(), Release::page);
        if !update::allowed_link(&url) {
            return;
        }
        #[cfg(windows)]
        let mut cmd = std::process::Command::new("explorer.exe");
        #[cfg(target_os = "macos")]
        let mut cmd = std::process::Command::new("/usr/bin/open");
        if cmd.arg(url).spawn().is_err() {
            w.set_update_text("无法打开浏览器，请从 GitHub 下载。".into());
        }
    }
    pub fn click(&mut self, w: &VeyKiteWindow, action: &str) {
        if w.get_update_busy() {
            return;
        }
        if action == "release-page" {
            self.open_page(w);
            return;
        }
        let Some(release) = self.release.clone().filter(|_| action == "update") else {
            return self.check(w);
        };
        if release.digest.is_none() {
            self.open_page(w);
            return;
        }
        w.set_update_busy(true);
        w.set_update_text(format!("正在下载 {}…", release.version).into());
        w.set_update_action("下载中…".into());
        let tx = self.tx.clone();
        let original = self.original;
        thread::spawn(move || {
            let staged = Staged::download(&release, original, |s| {
                let _ = tx.send(Event::Progress(s));
            });
            let _ = tx.send(Event::Staged(staged));
        });
    }
    fn checked(&mut self, w: &VeyKiteWindow, result: Result<Check, ()>) {
        w.set_update_busy(false);
        w.set_update_fallback(false);
        self.release = None;
        let text = match result {
            Ok(Check::Available(mut release)) => {
                if self.original.is_none() {
                    release.digest = None
                }
                let msg = if release.digest.is_some() {
                    format!("发现新版本 {}，更新时会短暂断开连接", release.version)
                } else {
                    format!("发现新版本 {}，当前位置需要手动安装", release.version)
                };
                self.release = Some(release);
                msg
            }
            Ok(Check::Current) => "已是最新版本".into(),
            Ok(Check::PendingAsset) => {
                self.next = Instant::now() + Duration::from_secs(300);
                w.set_update_fallback(true);
                "当前平台的安装包或校验信息尚未就绪".into()
            }
            Err(()) => {
                self.next = Instant::now() + Duration::from_secs(3600);
                w.set_update_fallback(true);
                "未能读取 GitHub 版本信息，请稍后重试。".into()
            }
        };
        w.set_update_text(text.into());
        w.set_update_available(self.release.is_some());
        w.set_update_action(
            self.release
                .as_ref()
                .map_or("检查更新", Release::label)
                .into(),
        );
    }
    pub fn failed(&mut self, w: &VeyKiteWindow, error: &str) {
        self.ready = None;
        w.set_updating(false);
        w.set_update_busy(false);
        w.set_update_text(error.into());
        w.set_update_fallback(true);
        w.set_update_action(
            if self.release.as_ref().is_some_and(|r| r.digest.is_some()) {
                "重试更新"
            } else {
                "检查更新"
            }
            .into(),
        );
    }
    pub fn poll(&mut self, w: &VeyKiteWindow, worker: &mpsc::Sender<Request>) {
        while let Ok(ev) = self.events.try_recv() {
            match ev {
                Event::Checked(r) => self.checked(w, r),
                Event::Progress(s) => w.set_update_text(s.into()),
                Event::Staged(Err(e)) => self.failed(w, e),
                Event::Staged(Ok(pkg)) => {
                    w.set_update_text("已校验，等待当前操作结束…".into());
                    w.set_update_action("准备重启".into());
                    self.ready = Some(pkg)
                }
            }
        }
        if w.get_updating() {
            return;
        }
        if !w.get_busy() && w.get_dialog().is_empty() {
            if let Some(pkg) = self.ready.take() {
                w.set_updating(true);
                if worker.send(Request::Install(pkg)).is_err() {
                    self.failed(w, "本地服务不可用，请重新启动。")
                }
                return;
            }
        }
        if w.window().is_visible() && Instant::now() >= self.next && !w.get_update_busy() {
            self.check(w)
        }
    }
}
