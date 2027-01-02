// WinINet default (LAN) connection, scoped to the signed-in user. Keep the
// bypass list and PAC URL intact; save the original flags and server via DPAPI.
use super::{base, dpapi, wide};
use crate::model::Result;
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Write,
    mem::size_of,
    ptr::{null, null_mut},
};
use windows_sys::Win32::{Foundation::GlobalFree, Networking::WinInet::*};

const ERROR: &str = "无法更改 Windows 系统代理，请检查系统策略与当前账户权限。";
#[derive(Serialize, Deserialize)]
struct Settings {
    flags: u32,
    server: String,
}
#[derive(Serialize, Deserialize)]
struct Backup {
    port: u16,
    original: Settings,
}
fn value(port: u16) -> String {
    format!("127.0.0.1:{port}")
}
fn options(flags: u32) -> [INTERNET_PER_CONN_OPTIONW; 2] {
    [flags, INTERNET_PER_CONN_PROXY_SERVER].map(|dw_option| INTERNET_PER_CONN_OPTIONW {
        dwOption: dw_option,
        ..Default::default()
    })
}
fn list(items: &mut [INTERNET_PER_CONN_OPTIONW]) -> INTERNET_PER_CONN_OPTION_LISTW {
    INTERNET_PER_CONN_OPTION_LISTW {
        dwSize: size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32,
        dwOptionCount: items.len() as u32,
        pOptions: items.as_mut_ptr(),
        ..Default::default()
    }
}
fn read() -> Result<Settings> {
    let mut entries = options(INTERNET_PER_CONN_FLAGS_UI);
    let mut settings = list(&mut entries);
    let mut len = settings.dwSize;
    unsafe {
        if InternetQueryOptionW(
            null(),
            INTERNET_OPTION_PER_CONNECTION_OPTION,
            (&mut settings as *mut INTERNET_PER_CONN_OPTION_LISTW).cast(),
            &mut len,
        ) == 0
        {
            return Err(ERROR.into());
        }
        let ptr = entries[1].Value.pszValue;
        let server = if ptr.is_null() {
            String::new()
        } else {
            let mut n = 0;
            while *ptr.add(n) != 0 {
                n += 1;
            }
            let text = String::from_utf16(std::slice::from_raw_parts(ptr, n));
            GlobalFree(ptr.cast());
            text.map_err(|_| ERROR)?
        };
        Ok(Settings {
            flags: entries[0].Value.dwValue,
            server,
        })
    }
}
fn write(s: &Settings) -> Result<()> {
    let mut server = wide(&s.server);
    let mut entries = options(INTERNET_PER_CONN_FLAGS);
    entries[0].Value.dwValue = s.flags;
    entries[1].Value.pszValue = server.as_mut_ptr();
    let settings = list(&mut entries);
    unsafe {
        if InternetSetOptionW(
            null(),
            INTERNET_OPTION_PER_CONNECTION_OPTION,
            (&settings as *const INTERNET_PER_CONN_OPTION_LISTW).cast(),
            settings.dwSize,
        ) == 0
        {
            return Err(ERROR.into());
        }
        InternetSetOptionW(null(), INTERNET_OPTION_SETTINGS_CHANGED, null_mut(), 0);
        InternetSetOptionW(null(), INTERNET_OPTION_REFRESH, null_mut(), 0);
    }
    Ok(())
}
pub fn active(port: u16) -> Result<bool> {
    let s = read()?;
    Ok(s.server == value(port) && s.flags & PROXY_TYPE_PROXY != 0)
}
pub fn start(port: u16) -> Result<()> {
    restore()?;
    let dir = base()?;
    let backup = Backup {
        port,
        original: read()?,
    };
    let mut file = tempfile::NamedTempFile::new_in(&dir).map_err(|_| ERROR)?;
    file.write_all(&dpapi(
        serde_json::to_vec(&backup).map_err(|_| ERROR)?,
        true,
    )?)
    .map_err(|_| ERROR)?;
    file.as_file().sync_all().map_err(|_| ERROR)?;
    file.persist_noclobber(dir.join("web-proxy-recovery.dat"))
        .map_err(|_| ERROR)?;
    write(&Settings {
        server: value(port),
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY,
    })?;
    if !active(port)? {
        return Err(ERROR.into());
    }
    Ok(())
}
pub fn restore() -> Result<()> {
    let path = base()?.join("web-proxy-recovery.dat");
    if !path.try_exists().map_err(|_| ERROR)? {
        return Ok(());
    }
    let b: Backup = serde_json::from_slice(&dpapi(fs::read(&path).map_err(|_| ERROR)?, false)?)
        .map_err(|_| ERROR)?;
    let current = read()?;
    if current.server == value(b.port) {
        let mut old = b.original;
        if current.flags != (PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY) {
            // Preserve any unrelated flag changes made after takeover.
            old.flags = (current.flags & !PROXY_TYPE_PROXY)
                | (old.flags & current.flags & PROXY_TYPE_PROXY);
        }
        write(&old)?;
        let restored = read()?;
        if restored.flags != old.flags || restored.server != old.server {
            return Err("系统代理未完全恢复，请检查 Windows 代理设置。".into());
        }
    }
    fs::remove_file(path).map_err(|_| ERROR.into())
}
