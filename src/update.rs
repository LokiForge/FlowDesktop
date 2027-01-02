// Manual, anonymous GitHub release checks. Never pass profile data to this client.
use reqwest::{blocking::Client, redirect};
use semver::Version;
use serde::Deserialize;
use std::{io::Read, time::Duration};
pub const CURRENT: &str = env!("CARGO_PKG_VERSION");
pub const LATEST: &str = "https://github.com/LokiForge/VeyKite/releases/latest";
const REPO: &str = "/LokiForge/VeyKite/releases";
const API: &str = "https://api.github.com/repos/LokiForge/VeyKite/releases/latest";
pub const FILE: &str = if cfg!(windows) {
    "VeyKite-Windows-x64.zip"
} else {
    "VeyKite-macOS-arm64.dmg"
};
#[derive(Deserialize)]
struct Asset {
    name: String,
    state: String,
    size: u64,
    digest: Option<String>,
    browser_download_url: String,
}
#[derive(Deserialize)]
struct Release {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    assets: Vec<Asset>,
}
fn stable(tag: &str) -> Option<Version> {
    let v = Version::parse(tag.strip_prefix('v')?).ok()?;
    (tag.len() <= 32 && v.pre.is_empty() && v.build.is_empty()).then_some(v)
}
fn digest(s: &str) -> bool {
    s.strip_prefix("sha256:")
        .is_some_and(|h| h.len() == 64 && h.bytes().all(|x| x.is_ascii_hexdigit()))
}
fn asset(v: &Version) -> String {
    format!("{REPO}/download/v{v}/{FILE}")
}
fn api(data: &str) -> Option<(Version, bool)> {
    let r: Release = serde_json::from_str(data).ok()?;
    if r.prerelease || r.draft {
        return None;
    }
    let v = stable(&r.tag_name)?;
    let ok = r.assets.iter().any(|a| {
        a.state == "uploaded"
            && a.name == FILE
            && a.size > 0
            && a.browser_download_url == format!("https://github.com{}", asset(&v))
            && a.digest.as_deref().is_some_and(digest)
    });
    Some((v, ok))
}
fn get(client: &Client, url: &str) -> Option<String> {
    let mut text = String::new();
    client
        .get(url)
        .send()
        .ok()?
        .error_for_status()
        .ok()?
        .take(524289)
        .read_to_string(&mut text)
        .ok()?;
    (text.len() <= 524288).then_some(text)
}
fn page(client: &Client) -> Option<(Version, bool)> {
    let resp = client.get(LATEST).send().ok()?;
    if !resp.status().is_redirection() {
        return None;
    }
    let url = resp.headers().get("location")?.to_str().ok()?;
    let v = stable(url.strip_prefix(&format!("https://github.com{REPO}/tag/"))?)?;
    let html = get(
        client,
        &format!("https://github.com{REPO}/expanded_assets/v{v}"),
    )?;
    let ok = html.split("</li>").any(|row| {
        row.contains(&format!("href=\"{}\"", asset(&v)))
            && row
                .split("<clipboard-copy")
                .skip(1)
                .filter_map(|s| s.split_once('>'))
                .any(|(attrs, _)| {
                    attrs.contains(&format!(
                        "aria-label=\"Copy to clipboard digest for {FILE}\""
                    )) && attrs
                        .split_once("value=\"")
                        .and_then(|(_, x)| x.split('"').next())
                        .is_some_and(digest)
                })
    });
    Some((v, ok))
}
pub fn check() -> Option<(Version, bool)> {
    let c = Client::builder()
        .user_agent("VeyKite")
        .https_only(true)
        .redirect(redirect::Policy::none())
        .timeout(Duration::from_secs(9))
        .connect_timeout(Duration::from_secs(5))
        .build()
        .ok()?;
    get(&c, API)
        .and_then(|text| api(&text))
        .or_else(|| page(&c))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn renamed_release_paths() {
        let file = if cfg!(windows) {
            "VeyKite-Windows-x64.zip"
        } else {
            "VeyKite-macOS-arm64.dmg"
        };
        let path = format!("/LokiForge/VeyKite/releases/download/v{CURRENT}/{file}");
        assert_eq!(asset(&Version::parse(CURRENT).unwrap()), path);
        assert_eq!(API, format!("https://api.github.com/repos{REPO}/latest"));
        assert_eq!(LATEST, format!("https://github.com{REPO}/latest"));
    }
    #[test]
    fn only_complete_platform_release() {
        let mut r = serde_json::json!({"tag_name":"v1.5.0","draft":false,"prerelease":false,"assets":[{"name":FILE,"state":"uploaded","size":1,"digest":format!("sha256:{}","b".repeat(64)),"browser_download_url":format!("https://github.com{REPO}/download/v1.5.0/{FILE}")}]});
        assert!(api(&r.to_string()).unwrap().1);
        r["assets"][0]["digest"] = "sha256:1".into();
        assert!(!api(&r.to_string()).unwrap().1);
        r["draft"] = true.into();
        assert!(api(&r.to_string()).is_none());
        assert!(stable("v1.4.0-alpha").is_none());
        assert!(stable("v1.4.0/../foo").is_none());
    }
}
