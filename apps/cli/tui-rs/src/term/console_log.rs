use std::fmt;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;

pub const ENV: &str = "METACODES_TUI_DEBUG_CONSOLE";

struct Sink {
    path: PathBuf,
    started: Instant,
}

static SINK: OnceLock<Option<Sink>> = OnceLock::new();

fn sink_for(value: Option<std::ffi::OsString>) -> Option<PathBuf> {
    value.filter(|v| !v.is_empty()).map(PathBuf::from)
}

fn sink() -> Option<&'static Sink> {
    SINK.get_or_init(|| {
        sink_for(std::env::var_os(ENV)).map(|path| Sink {
            path,
            started: Instant::now(),
        })
    })
    .as_ref()
}

pub fn enabled() -> bool {
    sink().is_some()
}

pub fn mode(mode: Option<u32>) -> String {
    match mode {
        Some(mode) => format!("0x{mode:04x}"),
        None => "unknown".to_owned(),
    }
}

fn line(elapsed: Duration, pid: u32, thread: &str, what: fmt::Arguments) -> String {
    format!(
        "{}.{:03} pid={pid} thread={thread} {what}\n",
        elapsed.as_secs(),
        elapsed.subsec_millis()
    )
}

fn append(path: &Path, text: &str) -> std::io::Result<()> {
    let mut file = OpenOptions::new().create(true).append(true).open(path)?;
    file.write_all(text.as_bytes())
}

pub fn record(what: fmt::Arguments) {
    let Some(sink) = sink() else {
        return;
    };
    let current = std::thread::current();
    let thread = match current.name() {
        Some(name) => name.to_owned(),
        None => format!("{:?}", current.id()),
    };
    let text = line(sink.started.elapsed(), std::process::id(), &thread, what);
    let _ = append(&sink.path, &text);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_named_file_turns_the_log_on() {
        assert_eq!(sink_for(None), None);
        assert_eq!(sink_for(Some("".into())), None);
        assert_eq!(
            sink_for(Some("C:\\tmp\\console.log".into())),
            Some(PathBuf::from("C:\\tmp\\console.log"))
        );
    }

    #[test]
    fn each_event_is_one_line_with_time_process_and_thread() {
        let text = line(
            Duration::from_millis(1234),
            42,
            "main",
            format_args!("ctrl_event kind=0 mode={} owned=true", mode(Some(0x1f7))),
        );
        assert_eq!(
            text,
            "1.234 pid=42 thread=main ctrl_event kind=0 mode=0x01f7 owned=true\n"
        );
        assert_eq!(mode(None), "unknown");
    }

    #[test]
    fn events_are_appended_not_overwritten() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("console.log");
        append(&path, "first\n").expect("first");
        append(&path, "second\n").expect("second");
        assert_eq!(
            std::fs::read_to_string(&path).expect("read"),
            "first\nsecond\n"
        );
    }
}
