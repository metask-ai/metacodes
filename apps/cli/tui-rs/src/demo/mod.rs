use crate::transcript::CellKind;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Push(CellKind, String),
    Stream(String),
    Stderr(String),
    Panic,
}

#[derive(Debug, Clone)]
pub struct Script {
    steps: Vec<Step>,
    next: usize,
    cycle: bool,
}

impl Script {
    pub fn parse(source: &str) -> Result<Self, String> {
        let mut steps = Vec::new();
        for (no, raw) in source.lines().enumerate() {
            let line = raw.trim_end_matches('\r');
            if line.trim().is_empty() || line.starts_with('#') {
                continue;
            }
            let (word, rest) = line.split_once(' ').unwrap_or((line, ""));
            let text = unescape(rest);
            let step = match word {
                "user" => Step::Push(CellKind::User, text),
                "assistant" => Step::Push(CellKind::Assistant, text),
                "code" => Step::Push(CellKind::Code, text),
                "table" => Step::Push(CellKind::Table, text),
                "notice" => Step::Push(CellKind::Notice, text),
                "stream" => Step::Stream(text),
                "stderr" => Step::Stderr(text),
                "panic" => Step::Panic,
                other => return Err(format!("line {}: unknown step `{other}`", no + 1)),
            };
            steps.push(step);
        }
        Ok(Self {
            steps,
            next: 0,
            cycle: false,
        })
    }

    pub fn builtin() -> Self {
        let mut script = Self::parse(BUILTIN).unwrap_or_else(|_| Self::empty());
        script.cycle = true;
        script
    }

    pub fn empty() -> Self {
        Self {
            steps: Vec::new(),
            next: 0,
            cycle: false,
        }
    }

    pub fn advance(&mut self) -> Option<Step> {
        if self.next >= self.steps.len() {
            if !self.cycle || self.steps.is_empty() {
                return None;
            }
            self.next = 0;
        }
        let step = self.steps[self.next].clone();
        self.next += 1;
        Some(step)
    }

    pub fn len(&self) -> usize {
        self.steps.len()
    }

    pub fn is_empty(&self) -> bool {
        self.steps.is_empty()
    }
}

fn unescape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars();
    while let Some(ch) = chars.next() {
        if ch != '\\' {
            out.push(ch);
            continue;
        }
        match chars.next() {
            Some('n') => out.push('\n'),
            Some('t') => out.push('\t'),
            Some('s') => out.push(' '),
            Some('\\') => out.push('\\'),
            Some(other) => {
                out.push('\\');
                out.push(other);
            }
            None => out.push('\\'),
        }
    }
    out
}

const BUILTIN: &str = r"# built-in demo, one step per tick
user 给我讲讲这个仓库的终端界面是怎么画的
assistant 终端界面分成三块：
stream 上面是对话区，下面是多行输入框，
stream 最下面一行是状态行。\n对话区会跟着新内容往下走；
stream 你按 PgUp 翻上去以后，它就停在你看的那一行，
stream 新内容继续在后面追加，不会把你带跑。
assistant Mixed 中英混排 line: the renderer wraps 中文 by display width, keeps URLs like https://example.com/a/very/long/path/that/should/not/break intact, and treats 全角标点，句号。as wide glyphs while English words stay whole.
code fn main() {\n    println!(\x22你好, world\x22);\n    let v: Vec<u32> = (0..10).collect();\n}
table ┌────────┬──────────┬────────┐\n│ 名字   │ 状态     │ 用时   │\n├────────┼──────────┼────────┤\n│ build  │ 通过 ✅  │ 12.3s  │\n│ test   │ 失败 ❌  │ 4.0s   │\n└────────┴──────────┴────────┘
assistant 表情行：👨‍👩‍👧‍👦 家庭 · 🏳️‍🌈 彩虹旗 · 🇨🇳 🇺🇸 🇯🇵 国旗 · 👍🏽 肤色 · 🧑‍💻 程序员
notice (demo) streaming continues…
";
