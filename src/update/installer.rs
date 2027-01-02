//! Only fetch the platform asset from an explicit, newer stable release.
//! Neither paths on this device nor launch arguments come from GitHub.
use super::{asset_url, client, stable, Release, CURRENT};
use reqwest::{blocking::Response, header::LOCATION, Url};
use std::time::Duration;

#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::ImageId;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub use macos::ImageId;
#[cfg(any(windows, test))]
mod archive;
#[cfg(target_os = "macos")]
mod package;
#[cfg(target_os = "macos")]
use macos as platform;
use sha2::{Digest, Sha256};
use std::{
    io::{Read, Write},
    path::Path,
    process::{Command, Stdio},
    sync::mpsc,
    thread,
};
#[cfg(windows)]
use windows as platform;
pub struct Staged {
    package: platform::Package,
    version: semver::Version,
}
type ResultOf<T> = Result<T, &'static str>;

const LIMIT: u64 = 96 * 1024 * 1024;
const INVALID: &str = "更新包校验失败，未安装。";
const NETWORK: &str = "从 GitHub 下载失败，当前版本未更改。";
const ACCESS: &str = "无法更新当前位置，请检查文件夹写入权限或手动安装。";
const CHANGED: &str = "磁盘上的 VeyKite 已更换，请退出后重新打开。";
const ROLLBACK: &str = "新版本启动失败，已恢复旧版。";
const RECOVER: &str = "未能自动恢复。请检查程序目录内 VeyKite-backup- 开头的备份文件夹。";

fn release_digest(release: &Release) -> Result<&str, &'static str> {
    if stable(&format!("v{}", release.version)).as_ref() != Some(&release.version)
        || release.version <= semver::Version::parse(CURRENT).map_err(|_| INVALID)?
    {
        return Err(INVALID);
    }
    release
        .digest
        .as_deref()
        .filter(|s| s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit()))
        .ok_or(INVALID)
}

fn allowed_download(url: &Url) -> bool {
    url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && url.port_or_known_default() == Some(443)
        && matches!(
            url.host_str(),
            Some(
                "github.com"
                    | "release-assets.githubusercontent.com"
                    | "objects.githubusercontent.com"
            )
        )
}

fn request(release: &Release) -> Result<Response, &'static str> {
    let client = client().map_err(|_| NETWORK)?;
    let mut url = Url::parse(&asset_url(&release.version)).map_err(|_| INVALID)?;
    for _ in 0..4 {
        if !allowed_download(&url) {
            return Err(INVALID);
        }
        let response = client
            .get(url.clone())
            .timeout(Duration::from_secs(180))
            .send()
            .map_err(|_| NETWORK)?;
        if response.status().is_redirection() {
            let to = response
                .headers()
                .get(LOCATION)
                .and_then(|v| v.to_str().ok())
                .ok_or(INVALID)?;
            url = url.join(to).map_err(|_| INVALID)?;
            continue;
        }
        if response.status() != reqwest::StatusCode::OK {
            return Err(NETWORK);
        }
        if response
            .content_length()
            .is_some_and(|n| n == 0 || n > LIMIT)
        {
            return Err(INVALID);
        }
        return Ok(response);
    }
    Err(NETWORK)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{self, Read};
    #[test]
    fn rejects_other_download_origins() {
        for invalid in [
            "http://github.com/file",
            "https://github.com:8443/file",
            "https://github.com.other.org/file",
            "https://example.org/file",
        ] {
            assert!(!allowed_download(&Url::parse(invalid).unwrap()));
        }
    }

    #[test]
    fn no_downgrade_or_reinstall() {
        for version in ["1.0.0", CURRENT] {
            let info = Release {
                version: semver::Version::parse(version).unwrap(),
                digest: Some("0".repeat(64)),
            };
            assert!(matches!(
                Staged::download(&info, None, |_| {}),
                Err(INVALID)
            ));
        }
    }

    #[test]
    #[ignore = "downloads a published release for a digest check only; no install"]
    fn published_binary_matches_release_checksum() {
        let release = super::super::latest(&client().unwrap()).unwrap();
        let mut response = request(&release).unwrap().take(LIMIT + 1);
        let mut sha = Sha256::new();
        let size = io::copy(&mut response, &mut sha).unwrap();
        assert!((1..=LIMIT).contains(&size));
        assert_eq!(format!("{:x}", sha.finalize()), release.digest.unwrap());
        println!("verified platform asset v{}, {size} bytes", release.version);
    }
}

fn verified_bytes(
    mut source: impl Read,
    expected: &str,
    total: Option<u64>,
    mut progress: impl FnMut(u64),
) -> ResultOf<Vec<u8>> {
    let mut bytes = Vec::new();
    let mut hash = Sha256::new();
    let mut buf = [0; 64 * 1024];
    let mut next = 0;
    loop {
        let n = source.read(&mut buf).map_err(|_| NETWORK)?;
        if n == 0 {
            break;
        }
        if bytes.len() as u64 + n as u64 > LIMIT {
            return Err(INVALID);
        }
        bytes.extend_from_slice(&buf[..n]);
        hash.update(&buf[..n]);
        if bytes.len() >= next {
            progress(bytes.len() as u64);
            next = bytes.len() + 512 * 1024;
        }
    }
    if bytes.is_empty()
        || total.is_some_and(|n| n != bytes.len() as u64)
        || format!("{:x}", hash.finalize()) != expected
    {
        return Err(INVALID);
    }
    Ok(bytes)
}
impl Staged {
    pub fn download(
        release: &Release,
        original: Option<ImageId>,
        mut report: impl FnMut(String),
    ) -> ResultOf<Self> {
        let digest = release_digest(release)?;
        let original = original.ok_or(ACCESS)?;
        if Some(original) != ImageId::current() {
            return Err(CHANGED);
        }
        let response = request(release)?;
        let total = response.content_length();
        let bytes = verified_bytes(response, digest, total, |n| {
            report(if let Some(size) = total {
                format!(
                    "正在下载 {}   ·   {}%",
                    release.version,
                    (n * 100 / size).min(100)
                )
            } else {
                format!(
                    "正在下载 {}   ·   {:.1} MB",
                    release.version,
                    n as f64 / 1048576.0
                )
            })
        })?;
        report("下载完成，正在验证安装包…".into());
        let version = release.version.clone();
        let package = platform::Package::stage(&bytes, original, &version.to_string())?;
        Ok(Self { package, version })
    }
    pub fn restart(self) -> ResultOf<()> {
        let version = self.version.to_string();
        self.package.apply(|exe| launch(exe, &version))
    }
}

// The replacement acknowledges its embedded version and completed startup
// checks before the old instance releases its single-instance lock.
fn launch(exe: &Path, version: &str) -> bool {
    let mut command = Command::new(exe);
    command
        .arg("--after-update")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if let Some(parent) = exe.parent() {
        command.current_dir(parent);
    }
    let Ok(mut child) = command.spawn() else {
        return false;
    };
    let mut pipe = child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel();
    let expected = format!("VeyKite-ready {version}\n").into_bytes();
    thread::spawn(move || {
        let mut buf = vec![0; expected.len()];
        let _ = tx.send(pipe.read_exact(&mut buf).is_ok() && buf == expected);
    });
    if rx.recv_timeout(Duration::from_secs(24)) == Ok(true) && matches!(child.try_wait(), Ok(None))
    {
        return true;
    }
    let _ = child.kill();
    let _ = child.wait();
    false
}
pub fn ready() -> std::io::Result<()> {
    let mut out = std::io::stdout().lock();
    writeln!(out, "VeyKite-ready {CURRENT}")?;
    out.flush()
}

#[cfg(test)]
mod integrity {
    use super::*;
    #[test]
    fn reject_truncated_and_wrong_bytes() {
        let original = b"update bytes";
        let digest = format!("{:x}", Sha256::digest(original));
        assert_eq!(
            verified_bytes(&original[..], &digest, None, |_| {}).unwrap(),
            original
        );
        assert_eq!(
            verified_bytes(&original[..], &digest, Some(1), |_| {}),
            Err(INVALID)
        );
        assert_eq!(
            verified_bytes(&original[..3], &digest, None, |_| {}),
            Err(INVALID)
        );
        assert_eq!(verified_bytes(&[][..], &digest, None, |_| {}), Err(INVALID));
    }
}
