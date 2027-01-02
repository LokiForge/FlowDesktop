// Lifetime of the unprivileged proxy is bound to the parent pipe. This lets
// us undo system preferences even when the UI exits without sending "stop".
use crate::{engine::Engine, host::Host, model::Result};
use serde_json::{json, Value};
use std::io::{BufRead, Write};

#[derive(Default)]
struct Session {
    engine: Option<Engine>,
    applied: bool,
}
impl Session {
    fn handle(&mut self, host: &mut Host, key: &str, data: &Value) -> Result<Value> {
        if key == "stop" {
            self.restore(host)?;
            self.engine = None;
            return Ok(true.into());
        }
        if key == "start" && self.engine.is_none() {
            let (core, reply) = Engine::system(data)?;
            let port = core.port().ok_or("本地代理未启动。")?;
            self.engine = Some(core);
            self.applied = true;
            host.call("proxy-on", port.into())?;
            if host.call("proxy-check", port.into())? != true {
                return Err("系统代理设置没有生效。".into());
            }
            return Ok(reply);
        }
        let core = self.engine.as_mut().ok_or("系统代理未启动。")?;
        match key {
            "start" => core.reload(data),
            "select" => {
                core.select(data.as_str().ok_or("请选择节点。")?)?;
                Ok(true.into())
            }
            "test" => core.test(data["url"].as_str().ok_or("测试链接无效。")?),
            "sample" => {
                if host.call("proxy-check", json!(core.port()))? != true {
                    return Err("系统代理设置已更改。".into());
                }
                core.sample()
            }
            _ => Err("未知代理操作。".into()),
        }
    }
    fn restore(&mut self, host: &mut Host) -> Result<()> {
        if self.applied {
            host.call("proxy-off", Value::Null)?;
            self.applied = false;
        }
        Ok(())
    }
}
pub fn worker() -> Result<()> {
    #[cfg(target_os = "macos")]
    unsafe {
        libc::umask(0o077);
    }
    let mut host = Host::new()?;
    let mut session = Session::default();
    let mut out = std::io::stdout().lock();
    for line in std::io::stdin().lock().lines().map_while(|r| r.ok()) {
        let Ok(msg) = serde_json::from_str::<Value>(&line) else {
            break;
        };
        let key = msg["method"].as_str().unwrap_or("");
        let reply = session.handle(&mut host, key, &msg["data"]);
        let done = key == "stop" && reply.is_ok();
        let response = match reply {
            Ok(v) => json!({"data":v}),
            Err(e) => json!({"error":e}),
        };
        if writeln!(out, "{response}")
            .and_then(|_| out.flush())
            .is_err()
            || done
        {
            break;
        }
    }
    session.restore(&mut host)
}
