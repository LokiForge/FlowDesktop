use crate::model::Result;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdout, Command, Stdio};

pub struct Host {
    child: Child,
    out: BufReader<ChildStdout>,
}
impl Host {
    #[cfg(target_os = "macos")]
    pub fn new() -> Result<Self> {
        let err = "无法启动系统组件，请完整安装 VeyKite。";
        let path = std::env::current_exe()
            .map_err(|_| err)?
            .with_file_name("VeyKiteHost");
        Self::spawn(path, "--bridge")
    }
    pub fn system_worker() -> Result<Self> {
        Self::spawn(
            std::env::current_exe().map_err(|_| "无法定位 VeyKite。")?,
            "--system-worker",
        )
    }
    fn spawn(path: std::path::PathBuf, arg: &str) -> Result<Self> {
        let err = "无法启动本地组件。";
        let mut cmd = Command::new(path);
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }
        let mut child = cmd
            .arg(arg)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| err)?;
        let out = BufReader::new(child.stdout.take().ok_or(err)?);
        Ok(Self { child, out })
    }
    pub fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }
    pub fn call(&mut self, method: &str, data: Value) -> Result<Value> {
        let err = "本地服务通信中断，请重新启动 VeyKite。";
        let input = self.child.stdin.as_mut().ok_or(err)?;
        serde_json::to_writer(&mut *input, &json!({"method":method,"data":data}))
            .map_err(|_| err)?;
        input.write_all(b"\n").map_err(|_| err)?;
        let mut line = String::new();
        self.out.read_line(&mut line).map_err(|_| err)?;
        let mut v: Value = serde_json::from_str(&line).map_err(|_| err)?;
        if let Some(error) = v["error"].as_str() {
            return Err(error.into());
        }
        v.get_mut("data").map(Value::take).ok_or(err.into())
    }
}
impl Drop for Host {
    fn drop(&mut self) {
        drop(self.child.stdin.take());
        let _ = self.child.wait();
    }
}
