use crate::model::*;
use chrono::{Local, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashSet, VecDeque},
    fs,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
};
use uuid::Uuid;
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Config {
    active_page: String,
    pages: Vec<Page>,
    #[serde(skip_serializing_if = "Option::is_none")]
    selected_node: Option<String>,
}
impl Config {
    fn from(lib: &Library) -> Self {
        Self {
            active_page: lib.active_page.clone(),
            pages: lib.pages.clone(),
            selected_node: (!lib.selection.is_empty()).then(|| lib.selection.clone()),
        }
    }
    fn apply(self, lib: &Library) -> Result<Library> {
        let mut next = lib.clone();
        next.active_page = self.active_page;
        next.pages = self.pages;
        if let Some(n) = self.selected_node {
            if !lib.nodes.contains(&n) {
                return Err("找不到指定节点。".into());
            }
            next.selection = n;
        }
        next.check()?;
        Ok(next)
    }
}
#[derive(Clone, Default)]
pub struct Log {
    pub level: String,
    pub text: String,
    pub detail: String,
    pub time: String,
    pub target: String,
}
pub struct Agent {
    dir: PathBuf,
    seen: String,
    accepted: String,
    problem: Option<String>,
    published: String,
    rows: [VecDeque<Value>; 3],
    live: HashSet<String>,
    pub logs: Vec<Log>,
    pub version: u64,
}
const FILES: [&str; 3] = ["info.jsonl", "error.jsonl", "direct-failures.jsonl"];
fn hash(b: &[u8]) -> String {
    format!("{:x}", Sha256::digest(b))
}
fn write(path: &Path, bytes: &[u8]) -> Result<()> {
    let err = "无法写入 Agent 目录。";
    let mut tmp = tempfile::NamedTempFile::new_in(path.parent().unwrap()).map_err(|_| err)?;
    tmp.write_all(bytes).map_err(|_| err)?;
    tmp.persist(path).map_err(|_| err)?;
    Ok(())
}
fn field<'a>(v: &'a Value, k: &str) -> &'a str {
    v[k].as_str().unwrap_or("")
}
fn clean(s: &str) -> String {
    if s.contains("://") || s.contains("token=") || s.contains("password=") {
        "[已隐藏]".into()
    } else {
        s.chars().filter(|c| !c.is_control()).take(512).collect()
    }
}
impl Agent {
    pub fn open(dir: PathBuf) -> Result<Self> {
        fs::create_dir_all(&dir).map_err(|_| "无法创建 Agent 目录。")?;
        if dir.is_symlink() {
            return Err("Agent 目录不能是链接。".into());
        }
        let rows = FILES.map(|name| {
            let path = dir.join(name);
            let mut rows = VecDeque::new();
            if path
                .symlink_metadata()
                .is_ok_and(|m| m.is_file() && m.len() < 16 * 1024 * 1024)
            {
                if let Ok(f) = fs::File::open(path) {
                    for line in BufReader::new(f).lines().map_while(|l| l.ok()) {
                        if let Ok(row) = serde_json::from_str::<Value>(&line) {
                            rows.push_back(row);
                            if rows.len() > 500 {
                                rows.pop_front();
                            }
                        }
                    }
                }
            }
            rows
        });
        let mut a = Self {
            dir,
            seen: String::new(),
            accepted: String::new(),
            published: String::new(),
            problem: None,
            rows,
            live: HashSet::new(),
            logs: vec![],
            version: 0,
        };
        a.format();
        Ok(a)
    }
    fn read(&self) -> Result<Option<Vec<u8>>> {
        let path = self.dir.join("config.json");
        match path.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Ok(m) if m.is_file() && m.len() <= 4 * 1024 * 1024 => fs::read(path)
                .map(Some)
                .map_err(|_| "配置读取失败。".into()),
            _ => Err("config.json 必须是 4 MB 以内的普通文件。".into()),
        }
    }
    pub fn pending(&mut self, l: &Library) -> Result<Option<(String, Library)>> {
        let Some(data) = self.read()? else {
            return Ok(None);
        };
        let h = hash(&data);
        if h == self.seen {
            return Ok(None);
        }
        self.seen = h.clone();
        let config: Config =
            serde_json::from_slice(data.strip_prefix(&[239, 187, 191]).unwrap_or(&data))
                .map_err(|_| "config.json 格式错误。")?;
        Ok(Some((h, config.apply(l)?)))
    }
    pub fn accept(&mut self, h: String, l: &Library) {
        self.accepted = h;
        self.problem = None;
        self.published = hash(&serde_json::to_vec_pretty(&Config::from(l)).unwrap());
    }
    pub fn reject(&mut self, e: &str) {
        self.problem = Some(e.into())
    }
    pub fn publish(
        &mut self,
        l: &Library,
        mode: ConnectionMode,
        running: bool,
        delays: &std::collections::HashMap<String, i32>,
    ) -> Result<()> {
        let data = serde_json::to_vec_pretty(&Config::from(l)).unwrap();
        let next = hash(&data);
        let current = self.read()?;
        if current.is_none()
            || (self.published != next
                && current.as_ref().is_some_and(|x| hash(x) == self.accepted))
        {
            if self.read()? == current {
                write(&self.dir.join("config.json"), &data)?;
                self.seen = next.clone();
                self.accept(next, l);
            }
        }
        let nodes=l.nodes.iter().map(|name|json!({"name":name,"selected":name==&l.selection,"delayMS":delays.get(name)})).collect::<Vec<_>>();
        write(
            &self.dir.join("nodes.json"),
            json!(nodes).to_string().as_bytes(),
        )?;
        let status = json!({"timestamp":Utc::now(),"connected":mode!=ConnectionMode::Off,"connectionMode":mode,"running":running,"activePage":l.active_page,"selectedNode":l.selection,"appliedSHA256":self.accepted,"error":self.problem});
        write(&self.dir.join("status.json"), status.to_string().as_bytes())
    }
    fn store(&mut self, i: usize) {
        let r = &mut self.rows[i];
        while r.len() > 500 {
            r.pop_front();
        }
        let mut bytes = vec![];
        for row in r {
            let _ = serde_json::to_writer(&mut bytes, row);
            bytes.push(10);
        }
        let _ = write(&self.dir.join(FILES[i]), &bytes);
    }
    fn format(&mut self) {
        self.logs.clear();
        self.version += 1;
        let mut all = self.rows[0].iter().chain(&self.rows[1]).collect::<Vec<_>>();
        all.sort_by(|a, b| field(b, "timestamp").cmp(field(a, "timestamp")));
        for r in all {
            let time = chrono::DateTime::parse_from_rfc3339(field(r, "timestamp"))
                .map(|t| t.with_timezone(&Local).format("%H:%M:%S").to_string())
                .unwrap_or_default();
            let c = &r["connection"];
            let target = field(c, "host");
            let target = if target.is_empty() {
                field(c, "ip")
            } else {
                target
            };
            self.logs.push(Log {
                time,
                level: field(r, "level").into(),
                text: clean(field(r, "message")),
                detail: clean(field(r, "detail")),
                target: target.into(),
            });
        }
    }
    pub fn event(&mut self, text: &str, error: bool) {
        let i = usize::from(error);
        self.rows[i].push_back(json!({"id":Uuid::new_v4(),"timestamp":Utc::now(),"level":if error{"error"}else{"info"},"message":clean(text)}));
        self.store(i);
        self.format();
    }
    pub fn sample(&mut self, s: &Value) {
        let mut dirty = [false; 3];
        let mut active = HashSet::new();
        for (items, failure) in [("activity", false), ("failures", true)] {
            for row in s[items].as_array().into_iter().flatten() {
                let id = field(row, "id");
                if id.is_empty() {
                    continue;
                }
                if failure {
                    if self.rows[2].iter().any(|r| field(r, "id") == id) {
                        continue;
                    }
                    self.rows[2].push_back(row.clone());
                    dirty[2] = true;
                } else {
                    active.insert(id.to_owned());
                    if self.live.contains(id) {
                        continue;
                    }
                }
                let mut source = ["app", "process"]
                    .into_iter()
                    .map(|k| field(row, k))
                    .find(|v| !v.is_empty())
                    .unwrap_or("来源未知")
                    .to_string();
                if let Some(pid) = row["pid"].as_i64() {
                    source.push_str(&format!(" PID {pid}"))
                }
                let host = if field(row, "host").is_empty() {
                    field(row, "ip")
                } else {
                    field(row, "host")
                };
                let msg = if failure {
                    format!(
                        "直连失败  {}:{}  {}",
                        host,
                        row["port"],
                        field(row, "reason")
                    )
                } else {
                    host.into()
                };
                let detail = format!(
                    "{}  ·  {}  {}",
                    source,
                    field(row, "via"),
                    field(row, "rule")
                );
                let i = usize::from(failure);
                dirty[i] = true;
                self.rows[i].push_back(json!({"id":id,"timestamp":Utc::now(),"message":clean(&msg),"detail":clean(&detail),"connection":row,"level":if failure{"error"}else{"info"}}));
            }
        }
        self.live = active;
        for (i, b) in dirty.iter().enumerate() {
            if *b {
                self.store(i)
            }
        }
        if dirty.contains(&true) {
            self.format()
        }
    }
    pub fn clear(&mut self) -> Result<()> {
        for (i, name) in FILES.iter().enumerate() {
            write(&self.dir.join(name), &[])?;
            self.rows[i].clear()
        }
        self.format();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn invalid_external_edits_survive() {
        let root = tempfile::tempdir().unwrap();
        let mut a = Agent::open(root.path().to_owned()).unwrap();
        let l = Library::default();
        a.publish(&l, ConnectionMode::Off, true, &Default::default())
            .unwrap();
        let path = root.path().join("config.json");
        let bytes = fs::read(&path).unwrap();
        let status: Value =
            serde_json::from_slice(&fs::read(root.path().join("status.json")).unwrap()).unwrap();
        assert_eq!(status["appliedSHA256"], hash(&bytes));
        fs::write(&path, "bad").unwrap();
        assert!(a.pending(&l).is_err());
        a.publish(&l, ConnectionMode::Off, true, &Default::default())
            .unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"bad");
    }
    #[test]
    fn dedup_and_redact() {
        let root = tempfile::tempdir().unwrap();
        let mut a = Agent::open(root.path().to_owned()).unwrap();
        let s = json!({"activity":[{"id":"1","host":"example.test"}]});
        a.sample(&s);
        a.sample(&s);
        assert_eq!(a.logs.len(), 1);
        a.event("https://example.test/private", true);
        assert!(!a.logs.iter().any(|l| l.text.contains("private")));
        a.clear().unwrap();
        a.sample(&s);
        assert!(a.logs.is_empty());
    }
}
