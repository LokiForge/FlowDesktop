mod proxy;
// Windows OS integration. Only the short-lived TUN worker requests elevation.
// Both ends authenticate their peer before any profile data is transmitted.
use crate::{
    engine::Engine,
    model::{Library, Result},
};
use serde_json::{json, Value};
use std::{
    ffi::OsStr,
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    mem::size_of,
    os::windows::{
        ffi::OsStrExt,
        fs::OpenOptionsExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::PathBuf,
    ptr::{null, null_mut},
    time::{Duration, Instant},
};
use uuid::Uuid;
use windows_sys::Win32::{
    Foundation::*,
    Security::{Authorization::*, Cryptography::*, *},
    Storage::FileSystem::*,
    System::{JobObjects::*, Pipes::*, Registry::*, Threading::*},
    UI::Shell::*,
};
const PIPE: &str = "无法验证本地 TUN 进程，请重试。";
const FILE: &str = "无法访问当前 Windows 账户的 VeyKite 数据。";
const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
// Keep the existing Run value so re-enabling login replaces the old executable.
const NAME: &str = "Flow (cn.astation.mihomo)";
fn wide(s: impl AsRef<OsStr>) -> Vec<u16> {
    s.as_ref().encode_wide().chain([0]).collect()
}
fn path() -> Result<PathBuf> {
    std::env::current_exe().map_err(|_| FILE.into())
}
fn base() -> Result<PathBuf> {
    Ok(
        PathBuf::from(std::env::var_os("LOCALAPPDATA").ok_or(FILE)?)
            .join("cn.astation.mihomo/Flow"),
    )
}
fn dpapi(mut bytes: Vec<u8>, protect: bool) -> Result<Vec<u8>> {
    let input = CRYPT_INTEGER_BLOB {
        cbData: bytes.len().try_into().map_err(|_| FILE)?,
        pbData: bytes.as_mut_ptr(),
    };
    let mut output = CRYPT_INTEGER_BLOB::default();
    unsafe {
        let ok = if protect {
            CryptProtectData(
                &input,
                null(),
                null(),
                null(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        } else {
            CryptUnprotectData(
                &input,
                null_mut(),
                null(),
                null(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 || output.pbData.is_null() {
            return Err(FILE.into());
        }
        let data = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        LocalFree(output.pbData.cast());
        Ok(data)
    }
}
fn load() -> Result<Value> {
    let dir = base()?;
    for file in ["library-v2.dat", "library.dat"] {
        let p = dir.join(file);
        if !p.try_exists().map_err(|_| FILE)? {
            continue;
        }
        let data = dpapi(fs::read(p).map_err(|_| FILE)?, false)?;
        let mut v: Value = serde_json::from_slice(&data).map_err(|_| FILE)?;
        if file == "library-v2.dat" {
            return Ok(v);
        }
        // v1 stored PascalCase fields and nested Feed records.
        let mut entries = vec![];
        for e in v["Entries"].as_array().ok_or(FILE)? {
            let f = &e["Feed"];
            let t = e["Updated"]
                .as_str()
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                .map_or(0, |t| t.timestamp());
            entries.push(json!({"name":f["Name"],"url":f["Url"],"agent":f["Agent"],"data":e["Data"],"count":e["Count"],"updated":t}));
        }
        let mut pages = vec![];
        for p in v["Pages"].as_array().ok_or(FILE)? {
            let rules = p["Rules"]
                .as_array()
                .ok_or(FILE)?
                .iter()
                .map(|r| json!({"value":r["Value"],"decision":r["Decision"]}))
                .collect::<Vec<_>>();
            pages.push(json!({"name":p["Name"],"mode":p["Mode"],"rules":rules}));
        }
        let mut l = json!(Library::default());
        for (k, target) in [
            ("ActivePage", "activePage"),
            ("Hours", "hours"),
            ("Nodes", "nodes"),
            ("Selection", "selection"),
            ("TestUrl", "testUrl"),
            ("TestUrls", "testUrls"),
        ] {
            if !v[k].is_null() {
                l[target] = v[k].take()
            }
        }
        l["entries"] = entries.into();
        l["pages"] = pages.into();
        return Ok(l);
    }
    Ok(Value::Null)
}
fn reg(key: &str, name: &str, flags: u32) -> Vec<u16> {
    let mut buf = vec![0u16; 4096];
    let mut n = 8192u32;
    if unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            wide(key).as_ptr(),
            wide(name).as_ptr(),
            flags,
            null_mut(),
            buf.as_mut_ptr().cast(),
            &mut n,
        )
    } != 0
    {
        return vec![];
    }
    buf.truncate(n as usize / 2);
    buf
}
fn login_cmd() -> Result<Vec<u16>> {
    Ok(wide(format!("\"{}\" --login", path()?.display())))
}
fn login(on: bool) -> Result<()> {
    let cmd = login_cmd()?;
    let k = wide(RUN);
    let n = wide(NAME);
    let status = unsafe {
        if on {
            RegSetKeyValueW(
                HKEY_CURRENT_USER,
                k.as_ptr(),
                n.as_ptr(),
                REG_SZ,
                cmd.as_ptr().cast(),
                (cmd.len() * 2) as u32,
            )
        } else {
            RegDeleteKeyValueW(HKEY_CURRENT_USER, k.as_ptr(), n.as_ptr())
        }
    };
    if status != 0 {
        return Err("无法更改登录启动设置。".into());
    }
    Ok(())
}
pub fn runtime(tun: bool) -> Result<tempfile::TempDir> {
    if !tun {
        fs::create_dir_all(base()?).map_err(|_| FILE)?;
        return tempfile::Builder::new()
            .prefix("veykite-")
            .tempdir_in(base()?)
            .map_err(|_| FILE.into());
    }
    // Stage verified binaries in a fresh administrator-only directory.
    unsafe {
        let mut p = null_mut();
        if SHGetKnownFolderPath(&FOLDERID_ProgramFiles, 0, null_mut(), &mut p) != 0 {
            return Err(FILE.into());
        }
        let mut len = 0;
        while *p.add(len) != 0 {
            len += 1
        }
        let dir = String::from_utf16_lossy(std::slice::from_raw_parts(p, len));
        windows_sys::Win32::System::Com::CoTaskMemFree(p.cast());
        let tmp = tempfile::Builder::new()
            .prefix("VeyKiteTun-")
            .tempdir_in(dir)
            .map_err(|_| FILE)?;
        let mut sd = null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            wide("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)").as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            null_mut(),
        ) == 0
        {
            return Err(FILE.into());
        }
        let ok = SetFileSecurityW(
            wide(tmp.path()).as_ptr(),
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            sd,
        );
        LocalFree(sd);
        if ok == 0 {
            return Err(FILE.into());
        }
        Ok(tmp)
    }
}
pub fn job(child: &std::process::Child) -> Result<OwnedHandle> {
    unsafe {
        let h = CreateJobObjectW(null(), null());
        if h.is_null() {
            return Err(PIPE.into());
        }
        let job = OwnedHandle::from_raw_handle(h);
        let mut lim = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if SetInformationJobObject(
            h,
            JobObjectExtendedLimitInformation,
            (&lim as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        ) == 0
            || AssignProcessToJobObject(h, child.as_raw_handle()) == 0
        {
            return Err(PIPE.into());
        }
        Ok(job)
    }
}
pub fn adapter_up() -> bool {
    use windows_sys::Win32::NetworkManagement::{IpHelper::*, Ndis::IfOperStatusUp};
    unsafe {
        let mut size = 0;
        GetAdaptersAddresses(2, 0, null(), null_mut(), &mut size);
        if size == 0 || size > 16 * 1024 * 1024 {
            return false;
        }
        let mut buf = vec![0u64; (size as usize + 7) / 8];
        let mut it = buf.as_mut_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
        if GetAdaptersAddresses(2, 0, null(), it, &mut size) != 0 {
            return false;
        }
        while let Some(n) = it.as_ref() {
            if n.OperStatus == IfOperStatusUp
                && !n.FriendlyName.is_null()
                && wide("VeyKite")
                    .iter()
                    .enumerate()
                    .all(|(i, c)| *n.FriendlyName.add(i) == *c)
            {
                let mut ip = n.FirstUnicastAddress;
                while let Some(u) = ip.as_ref() {
                    if !u.Address.lpSockaddr.is_null()
                        && u.Address.iSockaddrLength >= 8
                        && std::slice::from_raw_parts(u.Address.lpSockaddr.cast::<u8>().add(4), 4)
                            == [198, 18, 0, 1]
                    {
                        return true;
                    }
                    ip = u.Next;
                }
            }
            it = n.Next;
        }
        false
    }
}
fn pipe_name(id: Uuid) -> String {
    format!(r"\\.\pipe\cn.astation.VeyKite-{}", id.simple())
}
fn start() -> Result<File> {
    let id = Uuid::new_v4();
    let name = wide(pipe_name(id));
    let exe = wide(path()?);
    let verb = wide("runas");
    let args = wide(format!("--tunnel {id} {}", std::process::id()));
    unsafe {
        let h = CreateNamedPipeW(
            name.as_ptr(),
            PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS | PIPE_NOWAIT,
            1,
            65536,
            65536,
            0,
            null(),
        );
        if h == INVALID_HANDLE_VALUE {
            return Err(PIPE.into());
        }
        let pipe = File::from_raw_handle(h);
        let mut info = SHELLEXECUTEINFOW::default();
        info.cbSize = size_of::<SHELLEXECUTEINFOW>() as u32;
        info.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC;
        info.lpVerb = verb.as_ptr();
        info.lpFile = exe.as_ptr();
        info.lpParameters = args.as_ptr();
        if ShellExecuteExW(&mut info) == 0 || info.hProcess.is_null() {
            return Err("未获得管理员授权，TUN 未启动。".into());
        }
        let proc = OwnedHandle::from_raw_handle(info.hProcess);
        let deadline = Instant::now() + Duration::from_secs(12);
        loop {
            if ConnectNamedPipe(h, null_mut()) == 0 && GetLastError() == ERROR_PIPE_CONNECTED {
                break;
            }
            if WaitForSingleObject(proc.as_raw_handle(), 40) != WAIT_TIMEOUT
                || Instant::now() > deadline
            {
                return Err(PIPE.into());
            }
        }
        let mut pid = 0;
        if GetNamedPipeClientProcessId(h, &mut pid) == 0
            || pid == 0
            || pid != GetProcessId(proc.as_raw_handle())
            || SetNamedPipeHandleState(h, &PIPE_WAIT, null(), null()) == 0
        {
            return Err(PIPE.into());
        }
        Ok(pipe)
    }
}
fn receive(pipe: &mut File) -> Result<Value> {
    let mut len = [0; 4];
    pipe.read_exact(&mut len).map_err(|_| PIPE)?;
    let n = u32::from_le_bytes(len) as usize;
    if n == 0 || n > 34 * 1024 * 1024 {
        return Err(PIPE.into());
    }
    let mut bytes = vec![0; n];
    pipe.read_exact(&mut bytes).map_err(|_| PIPE)?;
    serde_json::from_slice(&bytes).map_err(|_| PIPE.into())
}
fn send(pipe: &mut File, msg: &Value) -> Result<()> {
    let bytes = serde_json::to_vec(msg).map_err(|_| PIPE)?;
    if bytes.len() > 34 * 1024 * 1024 {
        return Err(PIPE.into());
    }
    pipe.write_all(&(bytes.len() as u32).to_le_bytes())
        .and_then(|_| pipe.write_all(&bytes))
        .map_err(|_| PIPE.into())
}
pub fn helper(args: &[String]) -> Result<()> {
    if args.len() != 4 || unsafe { IsUserAnAdmin() } == 0 {
        return Err(PIPE.into());
    }
    let id = Uuid::parse_str(&args[2]).map_err(|_| PIPE)?;
    let owner = args[3].parse::<u32>().map_err(|_| PIPE)?;
    let mut pipe = OpenOptions::new()
        .read(true)
        .write(true)
        .security_qos_flags(SECURITY_IDENTIFICATION | SECURITY_SQOS_PRESENT)
        .open(pipe_name(id))
        .map_err(|_| PIPE)?;
    let mut pid = 0;
    if unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut pid) } == 0
        || owner == 0
        || owner != pid
    {
        return Err(PIPE.into());
    }
    let mut core: Option<Engine> = None;
    while let Ok(msg) = receive(&mut pipe) {
        let data = &msg["data"];
        let method = msg["method"].as_str().unwrap_or("");
        let r = (|| -> Result<Value> {
            match method {
                "start" => {
                    if let Some(e) = core.as_mut() {
                        e.reload(data)
                    } else {
                        let (e, r) = Engine::launch(true, data)?;
                        core = Some(e);
                        Ok(r)
                    }
                }
                "select" => {
                    core.as_ref()
                        .ok_or(PIPE)?
                        .select(data.as_str().ok_or(PIPE)?)?;
                    Ok(true.into())
                }
                "sample" => core.as_ref().ok_or(PIPE)?.sample(),
                "test" => core
                    .as_ref()
                    .ok_or(PIPE)?
                    .test(data["url"].as_str().ok_or(PIPE)?),
                "stop" => {
                    drop(core.take());
                    Ok(true.into())
                }
                _ => Err(PIPE.into()),
            }
        })();
        let answer = match r {
            Ok(v) => json!({"data":v}),
            Err(e) => json!({"error":e}),
        };
        send(&mut pipe, &answer)?;
        if method == "stop" {
            break;
        }
    }
    Ok(())
}
pub struct Host {
    pipe: Option<File>,
}
impl Host {
    pub fn new() -> Result<Self> {
        Ok(Self { pipe: None })
    }
    pub fn call(&mut self, method: &str, data: Value) -> Result<Value> {
        match method {
            "proxy-on" | "proxy-check" => {
                let port = data
                    .as_u64()
                    .and_then(|p| u16::try_from(p).ok())
                    .filter(|p| *p >= 1024)
                    .ok_or(PIPE)?;
                if method == "proxy-check" {
                    return proxy::active(port).map(Value::Bool);
                }
                proxy::start(port)?;
                return Ok(true.into());
            }
            "proxy-off" => {
                proxy::restore()?;
                return Ok(true.into());
            }
            "load" => return load(),
            "save" => {
                let mut f = tempfile::NamedTempFile::new_in(base()?).map_err(|_| FILE)?;
                f.write_all(&dpapi(data.to_string().into_bytes(), true)?)
                    .map_err(|_| FILE)?;
                f.persist(base()?.join("library-v2.dat"))
                    .map_err(|_| FILE)?;
                return Ok(true.into());
            }
            "system" => {
                let internet = r"Software\Microsoft\Windows\CurrentVersion\Internet Settings";
                let proxy = reg(internet, "ProxyEnable", RRF_RT_REG_DWORD).first() == Some(&1)
                    || reg(internet, "AutoConfigURL", RRF_RT_REG_SZ).len() > 1;
                return Ok(
                    json!({"installed":false,"current":true,"login":reg(RUN,NAME,RRF_RT_REG_SZ)==login_cmd()?,"proxy":proxy}),
                );
            }
            "login" => {
                login(data == true)?;
                return Ok(true.into());
            }
            "start" if self.pipe.is_none() => self.pipe = Some(start()?),
            "stop" if self.pipe.is_none() => return Ok(true.into()),
            _ => {}
        }
        let p = self.pipe.as_mut().ok_or(PIPE)?;
        let response = send(p, &json!({"method":method,"data":data})).and_then(|_| receive(p));
        if method == "stop" || response.is_err() {
            self.pipe = None
        }
        let mut r = response?;
        if let Some(error) = r["error"].as_str() {
            if method == "start" && data.is_object() && !adapter_up() {
                self.pipe = None
            }
            return Err(error.into());
        }
        Ok(r["data"].take())
    }
}
