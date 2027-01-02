use super::{archive::Portable, ResultOf, ACCESS, CHANGED};
use std::{
    fs::File,
    io,
    os::windows::{ffi::OsStrExt, fs::MetadataExt, io::AsRawHandle},
    path::{Component, Path, PathBuf, Prefix},
    ptr::null,
};
use windows_sys::Win32::Storage::FileSystem::{
    GetFileInformationByHandle, ReplaceFileW, BY_HANDLE_FILE_INFORMATION,
    FILE_ATTRIBUTE_REPARSE_POINT,
};
// A portable copy can be replaced manually while the old one is still running.
// Do not overwrite that newer installation with the old process's download.
#[derive(Clone, Copy, PartialEq)]
pub struct ImageId(u32, u32, u32);

impl ImageId {
    pub fn current() -> Option<Self> {
        Self::read(&std::env::current_exe().ok()?)
    }
    fn read(path: &Path) -> Option<Self> {
        if !ordinary_exe(path) {
            return None;
        }
        let file = File::open(path).ok()?;
        let mut info = BY_HANDLE_FILE_INFORMATION::default();
        // SAFETY: file remains open and info is writable through the call.
        if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0
            || (info.nFileIndexHigh == 0 && info.nFileIndexLow == 0)
        {
            return None;
        }
        Some(Self(
            info.dwVolumeSerialNumber,
            info.nFileIndexHigh,
            info.nFileIndexLow,
        ))
    }
}

fn ordinary_exe(path: &Path) -> bool {
    matches!(path.components().next(),Some(Component::Prefix(p)) if matches!(p.kind(),Prefix::Disk(_)|Prefix::VerbatimDisk(_)))
        && path.is_absolute()
        && path
            .file_name()
            .is_some_and(|name| name.eq_ignore_ascii_case("VeyKite.exe"))
        && path
            .symlink_metadata()
            .is_ok_and(|m| m.is_file() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0)
}

fn replace(target: &Path, source: &Path, backup: Option<&Path>) -> io::Result<()> {
    let wide = |p: &Path| p.as_os_str().encode_wide().chain([0]).collect::<Vec<_>>();
    let (target, source, backup) = (wide(target), wide(source), backup.map(wide));
    // SAFETY: the three independent paths live through the call. ReplaceFileW
    // keeps the destination ACL and never needs elevation or a shell.
    let ok = unsafe {
        ReplaceFileW(
            target.as_ptr(),
            source.as_ptr(),
            backup.as_ref().map_or(null(), |b| b.as_ptr()),
            0,
            null(),
            null(),
        )
    };
    if ok == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

pub struct Package {
    staged: Portable,
    exe: PathBuf,
    original: ImageId,
}
impl Package {
    pub fn stage(bytes: &[u8], original: ImageId, version: &str) -> ResultOf<Self> {
        let exe = std::env::current_exe().map_err(|_| ACCESS)?;
        if ImageId::read(&exe) != Some(original) {
            return Err(CHANGED);
        }
        let staged = Portable::prepare(bytes, exe.parent().ok_or(ACCESS)?, version)?;
        Ok(Self {
            staged,
            exe,
            original,
        })
    }
    pub fn apply(self, launch: impl FnOnce(&Path) -> bool) -> ResultOf<()> {
        if ImageId::read(&self.exe) != Some(self.original) {
            return Err(CHANGED);
        }
        self.staged.apply(
            self.exe.parent().ok_or(ACCESS)?,
            |a, b, c| replace(a, b, Some(c)),
            launch,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, process::Command};
    // Run from a disposable portable copy, never replace the actual test binary.
    #[test]
    fn replace_running_windows_image() {
        const KEY: &str = "VEYKITE_WINDOWS_FIXTURE";
        const CASE: &str = "update::installer::windows::tests::replace_running_windows_image";
        let here = std::env::current_exe().unwrap();
        if let Some(sandbox) = std::env::var_os(KEY) {
            let root = PathBuf::from(sandbox);
            assert!(root.starts_with(std::env::temp_dir()));
            assert_eq!(here, root.join("VeyKite.exe"));
            assert!(root.join("test-only").is_file());
            let staged = root.join("new.exe");
            fs::copy(&here, &staged).unwrap();
            let previous = ImageId::read(&here).unwrap();
            let backup = root.join("previous.exe");
            replace(&here, &staged, Some(&backup)).unwrap();
            assert!(ImageId::read(&here) != Some(previous));
            assert!(ImageId::read(&backup) == Some(previous));
            return;
        }
        let home = tempfile::tempdir().unwrap();
        fs::write(home.path().join("test-only"), []).unwrap();
        let copy = home.path().join("VeyKite.exe");
        fs::copy(here, &copy).unwrap();
        assert!(Command::new(copy)
            .env(KEY, home.path())
            .args(["--exact", CASE])
            .status()
            .unwrap()
            .success());
        assert!(home.path().join("previous.exe").is_file());
    }
}
