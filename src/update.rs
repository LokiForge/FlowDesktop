//! Adapted from LokiForge/CodexPanes v2.4.10. Release metadata is public. No local configuration, thread data or Git
//! credentials are needed. All HTTP work runs off the Slint thread.
use reqwest::{blocking::Client, header::LOCATION, redirect};
use semver::Version;
use serde::Deserialize;
use std::{io::Read, time::Duration};

pub mod installer;

pub const CURRENT: &str = env!("CARGO_PKG_VERSION");
pub const LATEST: &str = "https://github.com/LokiForge/VeyKite/releases/latest";
const RELEASES: &str = "https://github.com/LokiForge/VeyKite/releases";
const API: &str = "https://api.github.com/repos/LokiForge/VeyKite/releases/latest";
#[cfg(windows)]
pub const ASSET: &str = "VeyKite-Windows-x64.zip";
#[cfg(target_os = "macos")]
pub const ASSET: &str = "VeyKite-macOS-arm64.dmg";
const MAX_METADATA: u64 = 512 * 1024;

#[derive(Clone, Debug, PartialEq)]
pub struct Release {
    pub version: Version,
    pub digest: Option<String>,
}

#[derive(Debug, PartialEq)]
pub enum Check {
    Current,
    PendingAsset,
    Available(Release),
}

impl Release {
    // A release tag can precede either platform's upload. Both the API and
    // HTML paths must confirm this platform's asset before notifying the UI.
    fn for_installed(self, installed: &Version) -> Check {
        if self.version <= *installed {
            Check::Current
        } else if self.digest.is_none() {
            Check::PendingAsset
        } else {
            Check::Available(self)
        }
    }

    pub fn label(&self) -> &'static str {
        if self.digest.is_none() {
            return "查看发布页";
        }
        "更新并重启"
    }

    pub fn page(&self) -> String {
        format!("{RELEASES}/tag/v{}", self.version)
    }
}

#[derive(Deserialize)]
struct Metadata {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    state: String,
    size: u64,
    digest: Option<String>,
    browser_download_url: String,
}

fn stable(tag: &str) -> Option<Version> {
    let v = Version::parse(tag.strip_prefix('v')?).ok()?;
    (v.pre.is_empty() && v.build.is_empty() && tag.len() <= 32).then_some(v)
}

fn asset_url(v: &Version) -> String {
    format!("{RELEASES}/download/v{v}/{ASSET}")
}

pub(crate) fn allowed_link(url: &str) -> bool {
    url == LATEST || from_redirect(url).is_some()
}

fn sha256(value: &str) -> Option<String> {
    let hex = value.strip_prefix("sha256:")?;
    (hex.len() == 64 && hex.bytes().all(|c| c.is_ascii_hexdigit()))
        .then(|| hex.to_ascii_lowercase())
}

fn from_api(bytes: &[u8]) -> Option<Release> {
    let info: Metadata = serde_json::from_slice(bytes).ok()?;
    if info.draft || info.prerelease {
        return None;
    }
    let version = stable(&info.tag_name)?;
    let url = asset_url(&version);
    let mut matching = info.assets.iter().filter(|a| {
        a.name == ASSET && a.state == "uploaded" && a.size > 0 && a.browser_download_url == url
    });
    let digest = matching.next().and_then(|a| sha256(a.digest.as_deref()?));
    if matching.next().is_some() {
        return None;
    }
    Some(Release { version, digest })
}

fn from_redirect(url: &str) -> Option<Version> {
    stable(url.strip_prefix(&format!("{RELEASES}/tag/"))?)
}

// GitHub may rate-limit the public API on a shared IP. Its release page
// also lists the SHA-256 next to each asset. Only recognize the exact link
// and matching digest control in one list item. Unknown markup fails closed.
fn page_digest(html: &str, version: &Version) -> Option<String> {
    let path = format!("href=\"/LokiForge/VeyKite/releases/download/v{version}/{ASSET}\"");
    let label = format!("aria-label=\"Copy to clipboard digest for {ASSET}\"");
    let mut rows = html.split("</li>").filter(|s| s.contains(&path));
    let row = rows.next()?;
    if rows.next().is_some() {
        return None;
    }
    let button = row
        .split("<clipboard-copy")
        .skip(1)
        .filter_map(|s| s.split_once('>'))
        .map(|(attrs, _)| attrs)
        .find(|attrs| attrs.contains(&label))?;
    let (_, value) = button.split_once("value=\"")?;
    sha256(value.split_once('"')?.0)
}

fn client() -> Result<Client, ()> {
    Client::builder()
        .user_agent("VeyKite")
        .https_only(true)
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(10))
        .redirect(redirect::Policy::none())
        .build()
        .map_err(|_| ())
}

fn metadata(client: &Client, url: &str) -> Option<Vec<u8>> {
    let response = client.get(url).send().ok()?;
    if !response.status().is_success()
        || response.content_length().is_some_and(|n| n > MAX_METADATA)
    {
        return None;
    }
    let mut bytes = Vec::new();
    response
        .take(MAX_METADATA + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (bytes.len() as u64 <= MAX_METADATA).then_some(bytes)
}

fn latest(client: &Client) -> Option<Release> {
    if let Some(release) = metadata(client, API).and_then(|b| from_api(&b)) {
        return Some(release);
    }
    let response = client.get(LATEST).send().ok()?;
    if !response.status().is_redirection() {
        return None;
    }
    let version = from_redirect(response.headers().get(LOCATION)?.to_str().ok()?)?;
    let url = format!("{RELEASES}/expanded_assets/v{version}");
    let bytes = metadata(client, &url)?;
    let digest = page_digest(std::str::from_utf8(&bytes).ok()?, &version);
    Some(Release { version, digest })
}

pub fn query() -> Result<Release, ()> {
    latest(&client()?).ok_or(())
}
pub fn check() -> Result<Check, ()> {
    let release = query()?;
    let installed = Version::parse(CURRENT).map_err(|_| ())?;
    Ok(release.for_installed(&installed))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn release() -> serde_json::Value {
        json!({
          "tag_name":"v2.10.0","draft":false,"prerelease":false,
          "assets":[{"name":ASSET,"state":"uploaded","size":1024,
              "digest":format!("sha256:{}", "a".repeat(64)),
              "browser_download_url":format!("{RELEASES}/download/v2.10.0/{ASSET}")}]
        })
    }

    #[test]
    fn compares_numeric_stable_versions_only() {
        assert!(stable("v2.10.0").unwrap() > stable("v2.9.9").unwrap());
        for tag in [
            "2.4.0",
            "v1",
            "v2.4.0-rc.1",
            "v2.4.0+test",
            "v2.4.0/?fake",
            "v01.2.3",
        ] {
            assert!(stable(tag).is_none());
        }
        for key in ["draft", "prerelease"] {
            let mut item = release();
            item[key] = json!(true);
            assert!(from_api(item.to_string().as_bytes()).is_none());
        }
    }

    #[test]
    fn only_exact_platform_asset_with_matching_url_and_digest_is_actionable() {
        assert!(from_api(release().to_string().as_bytes())
            .unwrap()
            .digest
            .is_some());
        for (k, v) in [
            ("state", json!("starter")),
            ("size", json!(0)),
            ("name", json!("Other.exe")),
            ("browser_download_url", json!("https://example.org/file")),
            ("digest", json!("sha256:broken")),
            ("digest", json!(null)),
        ] {
            let mut data = release();
            data["assets"][0][k] = v;
            let release = from_api(data.to_string().as_bytes()).unwrap();
            assert!(release.digest.is_none());
            assert_eq!(
                release.for_installed(&Version::new(2, 9, 0)),
                Check::PendingAsset
            );
        }
    }

    #[test]
    fn release_waits_for_the_local_platform_upload() {
        let mut data = release();
        let local = data["assets"][0].clone();
        let other = if cfg!(windows) {
            "VeyKite-macOS-arm64.dmg"
        } else {
            "VeyKite-Windows-x64.zip"
        };
        let check = |data: &serde_json::Value, installed: Version| {
            from_api(data.to_string().as_bytes())
                .unwrap()
                .for_installed(&installed)
        };
        let old = Version::new(2, 9, 0);
        data["assets"] = json!([]);
        assert_eq!(check(&data, old.clone()), Check::PendingAsset);
        data["assets"] = json!([{
            "name":other, "state":"uploaded", "size":1024,
            "digest":format!("sha256:{}", "b".repeat(64)),
            "browser_download_url":format!("{RELEASES}/download/v2.10.0/{other}")
        }]);
        assert_eq!(check(&data, old.clone()), Check::PendingAsset);
        assert_eq!(check(&data, Version::new(2, 10, 0)), Check::Current);
        assert_eq!(check(&data, Version::new(2, 11, 0)), Check::Current);
        data["assets"].as_array_mut().unwrap().push(local);
        let Check::Available(found) = check(&data, old) else {
            panic!("ready package was hidden")
        };
        assert_eq!(found.digest, Some("a".repeat(64)));
    }

    #[test]
    fn fallback_requires_exact_repo_and_corresponding_checksum() {
        let v = from_redirect(&format!("{RELEASES}/tag/v2.5.0")).unwrap();
        assert!(from_redirect("https://github.com/another/VeyKite/releases/tag/v2.5.0").is_none());
        let link =
            format!(r#"<li><a href="/LokiForge/VeyKite/releases/download/v{v}/{ASSET}">File</a>"#);
        let hash = "c".repeat(64);
        let checksum = format!(
            r#"<clipboard-copy aria-label="Copy to clipboard digest for {ASSET}" value="sha256:{hash}"></clipboard-copy></li>"#
        );
        assert_eq!(page_digest(&format!("{link}{checksum}"), &v), Some(hash));
        assert!(page_digest(&format!("{link}</li><li>{checksum}"), &v).is_none());
        assert!(
            page_digest(&format!("{link}{checksum}").replace(ASSET, "other.zip"), &v).is_none()
        );
        assert!(page_digest("Unknown layout", &v).is_none());
        let via_page = |html: &str| {
            Release {
                version: v.clone(),
                digest: page_digest(html, &v),
            }
            .for_installed(&Version::new(2, 4, 0))
        };
        assert_eq!(via_page(&format!("{link}</li>")), Check::PendingAsset);
        assert!(matches!(
            via_page(&format!("{link}{checksum}")),
            Check::Available(_)
        ));
    }

    #[test]
    fn release_links_are_restricted_to_this_repository() {
        assert!(allowed_link(LATEST));
        assert!(allowed_link(&format!("{RELEASES}/tag/v2.5.0")));
        assert!(!allowed_link(&format!("{RELEASES}/tag/v2.5.0#redirect")));
        assert!(!allowed_link(&format!(
            "{RELEASES}/download/v2.5.0/Other.zip"
        )));
        assert!(!allowed_link("file://host/file"));
        assert!(!allowed_link(
            "https://github.com.example.org/LokiForge/VeyKite/releases/latest"
        ));
    }

    #[test]
    #[ignore = "live check against the public project release, no download or install"]
    fn public_release_check() {
        let release = latest(&client().unwrap()).expect("could not check the project release");
        println!(
            "public stable v{}; platform package verified: {}",
            release.version,
            release.digest.is_some()
        );
        assert!(release.version.major > 0);
    }
}
