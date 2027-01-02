//! Mount the verified release DMG privately. Stage only signed bundle files,
//! never the Applications link, Finder artwork or volume metadata.
use std::{
    fs::{self, File},
    io::{self, Read},
    path::Path,
};

const INVALID: &str = "Mac 更新包的内容或架构不正确，未安装。";
const WRITE: &str = "无法写入 Mac 更新文件，请检查磁盘空间和目录权限。";
const APP: &str = "VeyKite.app";
const EXECUTABLE: &str = "Contents/MacOS/VeyKite";
const PROGRAMS: [&str; 4] = [
    EXECUTABLE,
    "Contents/MacOS/VeyKiteHost",
    "Contents/Resources/Service/FlowService",
    "Contents/Resources/Service/mihomo",
];
const FILES: [&str; 16] = [
    EXECUTABLE,
    "Contents/Info.plist",
    "Contents/Resources/VeyKite.icns",
    "Contents/_CodeSignature/CodeResources",
    PROGRAMS[1],
    PROGRAMS[2],
    PROGRAMS[3],
    "Contents/Resources/Mihomo-LICENSE",
    "Contents/Resources/NOTICE.txt",
    "Contents/Resources/Service/SHA256SUMS",
    "Contents/Resources/Service/rules/LICENSE",
    "Contents/Resources/Service/rules/NOTICE.txt",
    "Contents/Resources/Service/rules/cn-domain.mrs",
    "Contents/Resources/Service/rules/cn-ip.mrs",
    "Contents/Resources/Service/rules/private-domain.mrs",
    "Contents/Resources/Service/rules/private-ip.mrs",
];
const LIMIT: u64 = 128 * 1024 * 1024;

#[cfg(target_os = "macos")]
mod dmg {
    use super::*;
    use std::{
        os::unix::fs::{MetadataExt, PermissionsExt},
        path::PathBuf,
        process::{Command, Stdio},
    };

    const ATTACH: &str = "无法打开 Mac 更新映像，未安装。";
    const DETACH: &str = "无法推出 Mac 更新映像，未安装。请稍后重试。";

    // Never recursively remove a directory which could still be a mount.
    struct Image {
        root: PathBuf,
        volume: PathBuf,
    }

    impl Image {
        fn mounted(&self) -> bool {
            match (self.root.symlink_metadata(), self.volume.symlink_metadata()) {
                (Ok(root), Ok(volume)) => volume.is_dir() && volume.dev() != root.dev(),
                _ => false,
            }
        }

        fn detach(&self) -> Result<(), &'static str> {
            if self.mounted()
                && !hdiutil()
                    .arg("detach")
                    .arg(&self.volume)
                    .status()
                    .is_ok_and(|status| status.success())
            {
                return Err(DETACH);
            }
            Ok(())
        }
    }

    impl Drop for Image {
        fn drop(&mut self) {
            // Also handles partial attaches, copy failures and unwinding.
            if self.detach().is_ok() {
                let _ = fs::remove_dir(&self.volume);
                let _ = fs::remove_file(self.root.join("update.dmg"));
                let _ = fs::remove_dir(&self.root);
            }
        }
    }

    fn hdiutil() -> Command {
        let mut cmd = Command::new("/usr/bin/hdiutil");
        cmd.stdin(Stdio::null()).stdout(Stdio::null());
        cmd
    }

    pub(crate) fn unpack(bytes: &[u8], output: &Path) -> Result<(), &'static str> {
        let folder = tempfile::Builder::new()
            .prefix("VeyKite-update-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir()
            .map_err(|_| WRITE)?;
        let dmg = folder.path().join("update.dmg");
        let volume = folder.path().join("volume");
        fs::write(&dmg, bytes).map_err(|_| WRITE)?;
        fs::create_dir(&volume).map_err(|_| WRITE)?;
        let image = Image {
            root: folder.keep(),
            volume,
        };
        if !hdiutil()
            .args([
                "attach",
                "-readonly",
                "-nobrowse",
                "-noautoopen",
                "-mountpoint",
            ])
            .arg(&image.volume)
            .arg(dmg)
            .status()
            .is_ok_and(|status| status.success())
            || !image.mounted()
        {
            return Err(ATTACH);
        }
        let result = stage_bundle(&image.volume, output);
        image.detach()?;
        result
    }
}

#[cfg(target_os = "macos")]
pub(super) use dmg::unpack;

// Validate each component on the read-only volume before opening any file.
// Directory traversal is bounded by the depth of the fixed file list.
fn check_tree(dir: &Path, relative: &Path) -> Result<(), &'static str> {
    if !dir.symlink_metadata().map_err(|_| INVALID)?.is_dir() {
        return Err(INVALID);
    }
    for entry in fs::read_dir(dir).map_err(|_| INVALID)? {
        let entry = entry.map_err(|_| INVALID)?;
        let kind = entry.file_type().map_err(|_| INVALID)?;
        let next = relative.join(entry.file_name());
        if kind.is_dir() && FILES.iter().any(|file| Path::new(file).starts_with(&next)) {
            check_tree(&entry.path(), &next)?;
        } else if !kind.is_file() || !FILES.iter().any(|file| Path::new(file) == next) {
            return Err(INVALID);
        }
    }
    Ok(())
}

fn stage_bundle(volume: &Path, output: &Path) -> Result<(), &'static str> {
    let source = volume.join(APP);
    check_tree(&source, Path::new(""))?;
    fs::create_dir(output).map_err(|_| WRITE)?;
    let mut remaining = LIMIT;
    for file in FILES {
        let input = File::open(source.join(file)).map_err(|_| INVALID)?;
        let metadata = input.metadata().map_err(|_| INVALID)?;
        let size = metadata.len();
        if !metadata.is_file() || size == 0 || size > remaining {
            return Err(INVALID);
        }
        remaining -= size;
        let path = output.join(file);
        fs::create_dir_all(path.parent().ok_or(INVALID)?).map_err(|_| WRITE)?;
        let mut dest = File::create_new(path).map_err(|_| WRITE)?;
        if io::copy(&mut input.take(size + 1), &mut dest).map_err(|_| WRITE)? != size {
            return Err(INVALID);
        }
        dest.sync_all().map_err(|_| WRITE)?;
    }

    // Thin, little-endian MH_MAGIC_64 / CPU_TYPE_ARM64 / MH_EXECUTE.
    for name in PROGRAMS {
        let executable = output.join(name);
        let mut header = [0u8; 32];
        File::open(&executable)
            .and_then(|mut f| f.read_exact(&mut header))
            .map_err(|_| INVALID)?;
        if header[..8] != [0xcf, 0xfa, 0xed, 0xfe, 12, 0, 0, 1] || header[12..16] != [2, 0, 0, 0] {
            return Err(INVALID);
        }
        #[cfg(target_os = "macos")]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(executable, fs::Permissions::from_mode(0o755))
                .map_err(|_| WRITE)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> tempfile::TempDir {
        let volume = tempfile::tempdir().unwrap();
        let mut header = [0u8; 32];
        header[..8].copy_from_slice(&[0xcf, 0xfa, 0xed, 0xfe, 12, 0, 0, 1]);
        header[12] = 2;
        for name in FILES {
            let file = volume.path().join(APP).join(name);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, header).unwrap();
        }
        volume
    }

    #[test]
    fn stages_only_the_expected_bundle_once() {
        let volume = fixture();
        fs::write(volume.path().join(".DS_Store"), "metadata").unwrap();
        fs::create_dir(volume.path().join("Applications")).unwrap();
        let home = tempfile::tempdir().unwrap();
        let output = home.path().join(APP);
        stage_bundle(volume.path(), &output).unwrap();
        assert!(FILES.iter().all(|f| output.join(f).is_file()));
        assert_eq!(fs::read_dir(&output).unwrap().count(), 1);
        assert!(stage_bundle(volume.path(), &output).is_err());
    }

    #[test]
    fn rejects_unexpected_missing_oversized_and_intel_files() {
        for case in 0..5 {
            let volume = fixture();
            let source = volume.path().join(APP);
            match case {
                0 => fs::write(source.join("Contents/unknown"), "unexpected").unwrap(),
                1 => fs::remove_file(source.join(FILES[3])).unwrap(),
                2 => File::create(source.join(FILES[1]))
                    .unwrap()
                    .set_len(LIMIT)
                    .unwrap(),
                3 => fs::write(source.join(FILES[2]), []).unwrap(),
                _ => {
                    let bin = source.join(EXECUTABLE);
                    let mut header = fs::read(&bin).unwrap();
                    header[4] = 7;
                    fs::write(bin, header).unwrap();
                }
            }
            let home = tempfile::tempdir().unwrap();
            assert_eq!(
                stage_bundle(volume.path(), &home.path().join(APP)),
                Err(INVALID)
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn rejects_links_to_other_bundles_directories_and_files() {
        for name in ["", "Contents/MacOS", EXECUTABLE] {
            let volume = fixture();
            let source = if name.is_empty() {
                volume.path().join(APP)
            } else {
                volume.path().join(APP).join(name)
            };
            let other = volume.path().join("other");
            fs::rename(&source, &other).unwrap();
            std::os::unix::fs::symlink(other, source).unwrap();
            let home = tempfile::tempdir().unwrap();
            assert_eq!(
                stage_bundle(volume.path(), &home.path().join(APP)),
                Err(INVALID)
            );
        }
    }
}
