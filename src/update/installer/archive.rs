// The portable ZIP owns a fixed set of files, not the user's whole directory.
// Install the executable last, and roll back in reverse order on any failure.
use super::{ResultOf, ACCESS, CHANGED, INVALID, RECOVER, ROLLBACK};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs::{self, File},
    io::{self, Cursor, Read},
    path::Path,
};
use tempfile::TempDir;
use zip::ZipArchive;

const ROOT: &str = "VeyKite-Windows-x64/";
const EXE: &str = "VeyKite.exe";
const FILES: [&str; 11] = [
    "core/mihomo.exe",
    "core/NOTICE.txt",
    "core/Mihomo-LICENSE",
    "core/rules/cn-domain.mrs",
    "core/rules/cn-ip.mrs",
    "core/rules/private-domain.mrs",
    "core/rules/private-ip.mrs",
    "core/rules/LICENSE",
    "core/rules/NOTICE.txt",
    "README.txt",
    EXE,
];
const DIRS: [&str; 3] = ["", "core", "core/rules"];
const MAX: u64 = 192 * 1024 * 1024;

fn ordinary(path: &Path, dir: bool) -> bool {
    let Ok(m) = path.symlink_metadata() else {
        return false;
    };
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if m.file_attributes()
            & windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT
            != 0
        {
            return false;
        }
    }
    if dir {
        m.is_dir()
    } else {
        m.is_file()
    }
}
fn digest(path: &Path) -> ResultOf<[u8; 32]> {
    if !ordinary(path, false) {
        return Err(INVALID);
    }
    let mut sha = Sha256::new();
    let n = io::copy(
        &mut File::open(path).map_err(|_| ACCESS)?.take(MAX + 1),
        &mut sha,
    )
    .map_err(|_| ACCESS)?;
    if n == 0 || n > MAX {
        return Err(INVALID);
    }
    Ok(sha.finalize().into())
}

fn check_pe(path: &Path, version: Option<&str>) -> ResultOf<()> {
    let bytes = fs::read(path).map_err(|_| INVALID)?;
    let off = u32::from_le_bytes(bytes.get(60..64).ok_or(INVALID)?.try_into().unwrap()) as usize;
    if !bytes.starts_with(b"MZ")
        || bytes.get(off..off + 6) != Some(b"PE\0\0\x64\x86")
        || bytes.get(off + 24..off + 26) != Some(&[11, 2])
    {
        return Err(INVALID);
    }
    if let Some(version) = version {
        let marker =
            format!(r#"<assemblyIdentity version="{version}.0" name="cn.astation.VeyKite"/>"#);
        if bytes.get(off + 92..off + 94) != Some(&[2, 0])
            || !bytes.windows(marker.len()).any(|w| w == marker.as_bytes())
        {
            return Err(INVALID);
        }
    }
    Ok(())
}

fn unpack(bytes: &[u8], output: &Path, version: &str) -> ResultOf<()> {
    let mut archive = ZipArchive::new(Cursor::new(bytes)).map_err(|_| INVALID)?;
    if archive.len() > FILES.len() + DIRS.len() {
        return Err(INVALID);
    }
    fs::create_dir(output).map_err(|_| ACCESS)?;
    fs::create_dir_all(output.join("core/rules")).map_err(|_| ACCESS)?;
    let mut remaining = MAX;
    let mut seen = HashSet::new();
    for i in 0..archive.len() {
        let entry = archive.by_index(i).map_err(|_| INVALID)?;
        let name = std::str::from_utf8(entry.name_raw())
            .map_err(|_| INVALID)?
            .strip_prefix(ROOT)
            .ok_or(INVALID)?;
        if entry.encrypted() || entry.is_symlink() {
            return Err(INVALID);
        }
        if entry.is_dir() {
            if !matches!(name, "" | "core/" | "core/rules/") || entry.size() != 0 {
                return Err(INVALID);
            }
            continue;
        }
        let name = *FILES.iter().find(|&&s| s == name).ok_or(INVALID)?;
        let size = entry.size();
        if !entry.is_file() || size == 0 || size > remaining || !seen.insert(name) {
            return Err(INVALID);
        }
        remaining -= size;
        let mut dest = File::create_new(output.join(name)).map_err(|_| ACCESS)?;
        if io::copy(&mut entry.take(size + 1), &mut dest).map_err(|_| INVALID)? != size {
            return Err(INVALID);
        }
        dest.sync_all().map_err(|_| ACCESS)?;
    }
    if seen.len() != FILES.len() {
        return Err(INVALID);
    }
    check_pe(&output.join(EXE), Some(version))?;
    check_pe(&output.join("core/mihomo.exe"), None)
}

pub(super) struct Portable {
    folder: TempDir,
    hashes: Vec<([u8; 32], [u8; 32])>,
}

impl Portable {
    pub(super) fn prepare(bytes: &[u8], root: &Path, version: &str) -> ResultOf<Self> {
        if !DIRS.iter().all(|p| ordinary(&root.join(p), true)) {
            return Err(ACCESS);
        }
        let folder = tempfile::Builder::new()
            .prefix("VeyKite-backup-")
            .tempdir_in(root)
            .map_err(|_| ACCESS)?;
        let next = folder.path().join("next");
        unpack(bytes, &next, version)?;
        fs::create_dir_all(folder.path().join("previous/core/rules")).map_err(|_| ACCESS)?;
        let mut hashes = Vec::new();
        for name in FILES {
            hashes.push((digest(&root.join(name))?, digest(&next.join(name))?));
        }
        Ok(Self { folder, hashes })
    }
    pub(super) fn apply(
        self,
        root: &Path,
        mut replace: impl FnMut(&Path, &Path, &Path) -> io::Result<()>,
        launch: impl FnOnce(&Path) -> bool,
    ) -> ResultOf<()> {
        let next = self.folder.path().join("next");
        let previous = self.folder.path().join("previous");
        for base in [root, next.as_path(), previous.as_path()] {
            if !DIRS.iter().all(|d| ordinary(&base.join(d), true)) {
                return Err(CHANGED);
            }
        }
        for (i, name) in FILES.iter().enumerate() {
            if digest(&root.join(name))? != self.hashes[i].0 {
                return Err(CHANGED);
            }
            if digest(&next.join(name))? != self.hashes[i].1 {
                return Err(INVALID);
            }
        }
        let mut changed = vec![];
        let result = (|| {
            for (i, &name) in FILES.iter().enumerate() {
                if name != EXE && self.hashes[i].0 == self.hashes[i].1 {
                    // Keep the already verified identical file as part of a usable backup.
                    fs::rename(next.join(name), previous.join(name)).map_err(|_| ACCESS)?;
                    continue;
                }
                let backup = previous.join(name);
                let file = root.join(name);
                let result = replace(&file, &next.join(name), &backup);
                // ReplaceFileW can fail after making the backup.
                if backup.exists() {
                    changed.push(i)
                }
                if result.is_err() || !backup.exists() {
                    return Err(ACCESS);
                }
            }
            for (i, name) in FILES.iter().enumerate() {
                if digest(&root.join(name))? != self.hashes[i].1 {
                    return Err(INVALID);
                }
            }
            // Match CodexPanes: hold the verified image against writes and renames through launch.
            #[cfg(windows)]
            let _guard = {
                use std::os::windows::fs::OpenOptionsExt;
                use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
                let file = File::options()
                    .read(true)
                    .share_mode(FILE_SHARE_READ)
                    .open(root.join(EXE))
                    .map_err(|_| ACCESS)?;
                if digest(&root.join(EXE))? != self.hashes[FILES.len() - 1].1 {
                    return Err(INVALID);
                }
                file
            };
            if !launch(&root.join(EXE)) {
                return Err(ROLLBACK);
            }
            Ok(())
        })();
        if result.is_ok() {
            // The previous EXE may still be mapped until the UI process exits.
            let _ = self.folder.keep();
            return Ok(());
        }
        let mut recovered = true;
        for i in changed.into_iter().rev() {
            let name = FILES[i];
            let old = previous.join(name);
            let file = root.join(name);
            if digest(&old) != Ok(self.hashes[i].0) {
                recovered = false;
                continue;
            }
            if file.exists() {
                if digest(&file) != Ok(self.hashes[i].1)
                    || replace(&file, &old, &next.join(name)).is_err()
                {
                    recovered = false;
                }
            } else if fs::rename(&old, &file).is_err() {
                recovered = false
            }
        }
        if !recovered
            || FILES
                .iter()
                .enumerate()
                .any(|(i, n)| digest(&root.join(n)) != Ok(self.hashes[i].0))
        {
            let _ = self.folder.keep();
            return Err(RECOVER);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    fn fixture(invalid: Option<&str>) -> Vec<u8> {
        let mut zip = zip::ZipWriter::new(Cursor::new(vec![]));
        for name in FILES.into_iter().chain(invalid) {
            zip.start_file(
                format!("{ROOT}{name}"),
                zip::write::SimpleFileOptions::default(),
            )
            .unwrap();
            let mut data = vec![0; 180];
            data[..2].copy_from_slice(b"MZ");
            data[60] = 72;
            data[72..78].copy_from_slice(b"PE\0\0\x64\x86");
            data[96..98].copy_from_slice(&[11, 2]);
            data[164] = 2;
            data.extend_from_slice(
                br#"<assemblyIdentity version="9.0.0.0" name="cn.astation.VeyKite"/>"#,
            );
            zip.write_all(&data).unwrap()
        }
        zip.finish().unwrap().into_inner()
    }
    fn home() -> TempDir {
        let root = tempfile::tempdir().unwrap();
        fs::create_dir_all(root.path().join("core/rules")).unwrap();
        for name in FILES {
            fs::write(root.path().join(name), "old").unwrap()
        }
        fs::write(root.path().join("personal.txt"), "untouched").unwrap();
        root
    }
    fn swap(target: &Path, new: &Path, backup: &Path) -> io::Result<()> {
        fs::rename(target, backup)?;
        fs::rename(new, target)
    }
    #[test]
    fn complete_package_or_rollback() {
        for fail in [Some(0), Some(3), Some(10), Some(11), None] {
            let dir = home();
            let root = dir.path();
            let stage = Portable::prepare(&fixture(None), root, "9.0.0").unwrap();
            let mut count = 0;
            let result = stage.apply(
                root,
                |a, b, c| {
                    let i = count;
                    count += 1;
                    if i < FILES.len() && Some(i) == fail {
                        return Err(io::Error::other("locked"));
                    }
                    swap(a, b, c)
                },
                |_| fail != Some(FILES.len()),
            );
            assert_eq!(result.is_ok(), fail.is_none());
            for f in FILES {
                assert_eq!(fs::read(root.join(f)).unwrap() == b"old", fail.is_some())
            }
            assert_eq!(fs::read(root.join("personal.txt")).unwrap(), b"untouched")
        }
    }
    #[test]
    fn blocked_rollback_keeps_original_backup() {
        let dir = home();
        let root = dir.path();
        let stage = Portable::prepare(&fixture(None), root, "9.0.0").unwrap();
        let previous = stage.folder.path().join("previous");
        let result = stage.apply(
            root,
            |a, b, c| {
                if b == previous.join(EXE) {
                    return Err(io::Error::other("locked backup"));
                }
                swap(a, b, c)
            },
            |_| false,
        );
        assert_eq!(result, Err(RECOVER));
        assert_eq!(fs::read(previous.join(EXE)).unwrap(), b"old");
        assert_eq!(fs::read(root.join("core/mihomo.exe")).unwrap(), b"old");
    }

    #[test]
    fn rejects_paths_and_wrong_version() {
        for name in [
            "../outside",
            "C:/temp",
            "core/extra.dll",
            "core/../VeyKite.exe",
            "other",
        ] {
            let dir = home();
            assert!(Portable::prepare(&fixture(Some(name)), dir.path(), "9.0.0").is_err());
            assert!(!dir.path().join("outside").exists())
        }
        let dir = home();
        assert!(Portable::prepare(&fixture(None), dir.path(), "9.0.1").is_err());
    }
    #[test]
    fn rejects_changes_after_download() {
        for live in [true, false] {
            let dir = home();
            let p = Portable::prepare(&fixture(None), dir.path(), "9.0.0").unwrap();
            let file = if live {
                dir.path().join(EXE)
            } else {
                p.folder.path().join("next").join(EXE)
            };
            fs::write(file, b"changed").unwrap();
            assert!(p.apply(dir.path(), swap, |_| panic!()).is_err());
            assert_eq!(
                fs::read(dir.path().join(EXE)).unwrap(),
                if live { &b"changed"[..] } else { &b"old"[..] }
            );
        }
    }
    #[test]
    #[ignore = "requires the cross-compiled Windows ZIP"]
    fn real_zip() {
        let dir = home();
        let root = dir.path();
        let bytes = fs::read(std::env::var_os("VEYKITE_TEST_WINDOWS_PACKAGE").unwrap()).unwrap();
        let p = Portable::prepare(&bytes, root, env!("CARGO_PKG_VERSION")).unwrap();
        p.apply(root, swap, |_| true).unwrap();
        assert_eq!(
            fs::read(root.join(EXE)).unwrap(),
            fs::read(
                std::path::PathBuf::from(
                    std::env::var_os("CARGO_TARGET_DIR").unwrap_or_else(|| "target".into())
                )
                .join("x86_64-pc-windows-gnu/release/VeyKite.exe")
            )
            .unwrap()
        );
    }
}
