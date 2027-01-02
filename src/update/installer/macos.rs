//! Same-volume atomic swap of a verified, installed VeyKite.app.
use super::{package, ACCESS, CHANGED, CURRENT, INVALID, RECOVER, ROLLBACK};
use std::{
    ffi::CString,
    fs,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
    process::Command,
};
use tempfile::TempDir;

const EXECUTABLE: &str = "Contents/MacOS/VeyKite";
const MANUAL: &str = "请把 VeyKite 拖到可写的「应用程序」目录后再更新，或从发布页手动安装。";

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct ImageId {
    volume: u64,
    directory: u64,
    executable: u64,
}

fn installed_bundle() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let bundle = exe.ancestors().nth(3)?;
    if !exe.is_absolute()
        || bundle.extension()? != "app"
        || bundle.join(EXECUTABLE) != exe
        || bundle.iter().any(|name| name == "AppTranslocation")
    {
        return None;
    }
    Some(bundle.to_owned())
}

impl ImageId {
    pub fn current() -> Option<Self> {
        Self::read(&installed_bundle()?)
    }

    fn read(bundle: &Path) -> Option<Self> {
        // Never exchange a link or follow a substituted Contents directory.
        let folder = bundle.symlink_metadata().ok()?;
        let exe = bundle.join(EXECUTABLE);
        let file = exe.symlink_metadata().ok()?;
        if !folder.is_dir()
            || !file.is_file()
            || folder.dev() != file.dev()
            || exe.canonicalize().ok()? != bundle.canonicalize().ok()?.join(EXECUTABLE)
        {
            return None;
        }
        Some(Self {
            volume: folder.dev(),
            directory: folder.ino(),
            executable: file.ino(),
        })
    }
}

fn checked_bundle(path: &Path, version: &str) -> Result<CString, &'static str> {
    let plist = path.join("Contents/Info.plist");
    for (name, want) in [
        ("CFBundleIdentifier", "cn.astation.mihomo.flow"),
        ("CFBundleExecutable", "VeyKite"),
        ("CFBundlePackageType", "APPL"),
        ("CFBundleShortVersionString", version),
    ] {
        let out = Command::new("/usr/bin/plutil")
            .args(["-extract", name, "raw", "-o", "-"])
            .arg(&plist)
            .output()
            .map_err(|_| INVALID)?;
        if !out.status.success()
            || out.stdout.strip_suffix(b"\n").unwrap_or(&out.stdout) != want.as_bytes()
        {
            return Err(INVALID);
        }
    }
    if !Command::new("/usr/bin/codesign")
        .args(["--verify", "--deep", "--strict"])
        .arg(path)
        .output()
        .is_ok_and(|r| r.status.success())
    {
        return Err("Mac 应用签名校验失败，未安装。");
    }
    CString::new(path.as_os_str().as_bytes()).map_err(|_| MANUAL)
}

fn exchange(a: &CString, b: &CString) -> bool {
    // SAFETY: both names are NUL-terminated absolute paths on the same
    // volume. RENAME_SWAP leaves both paths in place if the operation fails.
    unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_SWAP) == 0 }
}

pub struct Package {
    folder: TempDir,
    installed: PathBuf,
    original: ImageId,
    replacement: ImageId,
    version: String,
}

impl Package {
    pub fn stage(bytes: &[u8], original: ImageId, version: &str) -> Result<Self, &'static str> {
        let installed = installed_bundle().ok_or(MANUAL)?;
        Self::prepare(bytes, original, version, installed)
    }
    fn prepare(
        bytes: &[u8],
        original: ImageId,
        version: &str,
        installed: PathBuf,
    ) -> Result<Self, &'static str> {
        if ImageId::read(&installed) != Some(original) {
            return Err(CHANGED);
        }
        checked_bundle(&installed, CURRENT)?;
        let folder = tempfile::Builder::new()
            .prefix("VeyKite-backup-")
            .tempdir_in(installed.parent().ok_or(MANUAL)?)
            .map_err(|_| MANUAL)?;
        let candidate = folder.path().join("VeyKite.app");
        package::unpack(bytes, &candidate)?;
        let version = version.to_string();
        checked_bundle(&candidate, &version)?;
        let replacement = ImageId::read(&candidate).ok_or(INVALID)?;
        Ok(Self {
            folder,
            installed,
            original,
            replacement,
            version,
        })
    }

    pub fn apply(self, launch: impl FnOnce(&Path) -> bool) -> Result<(), &'static str> {
        let handoff = self.swap()?;
        let launched = launch(&handoff.installed.join(EXECUTABLE));
        handoff.finish(launched)
    }

    fn swap(self) -> Result<Handoff, &'static str> {
        let candidate = self.folder.path().join("VeyKite.app");
        if ImageId::read(&self.installed) != Some(self.original)
            || ImageId::read(&candidate) != Some(self.replacement)
        {
            return Err(CHANGED);
        }
        let live = checked_bundle(&self.installed, CURRENT)?;
        let staged = checked_bundle(&candidate, &self.version)?;
        if !exchange(&live, &staged) {
            return Err(ACCESS);
        }
        // The temporary folder now contains the user's previous application.
        // Do not let a TempDir destructor delete it, even if launch fails.
        let _ = self.folder.keep();
        let handoff = Handoff {
            live,
            staged,
            installed: self.installed,
            candidate,
            original: self.original,
            replacement: self.replacement,
        };
        if !handoff.unchanged() {
            return Err(RECOVER);
        }
        Ok(handoff)
    }
}

struct Handoff {
    live: CString,
    staged: CString,
    installed: PathBuf,
    candidate: PathBuf,
    original: ImageId,
    replacement: ImageId,
}

impl Handoff {
    fn unchanged(&self) -> bool {
        ImageId::read(&self.installed) == Some(self.replacement)
            && ImageId::read(&self.candidate) == Some(self.original)
    }

    fn finish(self, launched: bool) -> Result<(), &'static str> {
        if !self.unchanged() {
            return Err(RECOVER);
        }
        if !launched && !exchange(&self.live, &self.staged) {
            return Err(RECOVER);
        }
        // Avoid registering a second selectable copy of the bundle.
        let suffix = if launched { "app.bak" } else { "app.failed" };
        let _ = fs::rename(&self.candidate, self.candidate.with_extension(suffix));
        if launched {
            Ok(())
        } else {
            Err(ROLLBACK)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Run on a Mac builder against two disposable copies of its freshly
    // signed package. Simulate both restart outcomes without opening it.
    #[test]
    #[ignore = "requires the macOS build DMG for this exact version"]
    fn verify_apple_update_transaction() {
        let bytes = fs::read(std::env::var_os("VEYKITE_TEST_MAC_PACKAGE").unwrap()).unwrap();
        for launched in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let installed = root.path().join("VeyKite.app");
            package::unpack(&bytes, &installed).unwrap();
            assert!(checked_bundle(&installed, "wrong-version").is_err());
            let original = ImageId::read(&installed).unwrap();
            let stage = Package::prepare(&bytes, original, CURRENT, installed.clone()).unwrap();
            let candidate = stage.folder.path().join("VeyKite.app");
            let replacement = stage.replacement;
            assert!(original != replacement);
            let handoff = stage.swap().unwrap();
            assert!(ImageId::read(&installed) == Some(replacement));
            let result = handoff.finish(launched);
            if launched {
                result.unwrap();
                assert!(ImageId::read(&candidate.with_extension("app.bak")) == Some(original));
                assert!(ImageId::read(&installed) == Some(replacement));
            } else {
                assert_eq!(result, Err(ROLLBACK));
                assert!(ImageId::read(&installed) == Some(original));
            }
            checked_bundle(&installed, CURRENT).unwrap();
        }
    }
}
