use metacodes_tui::app::run::HintShell;
use metacodes_tui::app::run::resume_command;

const ECHO_OUT: &str = "METACODES_TEST_ECHO_ARGS_TO";

const CASES: &[(&str, &[&str])] = &[
    ("修复构建脚本", &["--resume", "修复构建脚本"]),
    ("fix the build", &["--resume", "fix the build"]),
    ("it's broken", &["--resume", "it's broken"]),
    ("100% done", &["--resume"]),
    ("-leading-dash", &["--resume=-leading-dash"]),
];

fn main() {
    if let Some(out) = std::env::var_os(ECHO_OUT) {
        let args: Vec<String> = std::env::args().skip(1).collect();
        std::fs::write(out, serde_json::to_string(&args).expect("encode args"))
            .expect("write args");
        return;
    }
    if !cfg!(windows) {
        println!("windows_shell_resume_hint: skipped (Windows only)");
        return;
    }
    let exe = std::env::current_exe().expect("current exe");
    let dir = tempfile::tempdir().expect("tempdir");
    let mut ran = 0;
    for (label, expected) in CASES {
        let hint = resume_command(HintShell::Windows, label, None, None).expect("hint");
        let rest = hint
            .command
            .strip_prefix("metacodes")
            .expect("hint starts with metacodes");
        for shell in ["cmd", "powershell"] {
            let out = dir.path().join(format!("args-{ran}.json"));
            let status = match shell {
                "cmd" => {
                    let script = dir.path().join(format!("hint-{ran}.bat"));
                    std::fs::write(
                        &script,
                        format!(
                            "@echo off\r\nchcp 65001 >nul\r\n\"{}\"{rest}\r\n",
                            exe.display()
                        ),
                    )
                    .expect("write .bat");
                    std::process::Command::new("cmd.exe")
                        .arg("/d")
                        .arg("/c")
                        .arg(&script)
                        .env(ECHO_OUT, &out)
                        .status()
                }
                _ => {
                    let script = dir.path().join(format!("hint-{ran}.ps1"));
                    let mut bytes = vec![0xEF, 0xBB, 0xBF];
                    bytes.extend(format!("& \"{}\"{rest}\r\n", exe.display()).into_bytes());
                    std::fs::write(&script, bytes).expect("write .ps1");
                    std::process::Command::new("powershell.exe")
                        .args([
                            "-NoProfile",
                            "-NonInteractive",
                            "-ExecutionPolicy",
                            "Bypass",
                            "-File",
                        ])
                        .arg(&script)
                        .env(ECHO_OUT, &out)
                        .status()
                }
            }
            .unwrap_or_else(|e| panic!("{shell} did not start: {e}"));
            assert!(status.success(), "{shell} {label:?}: {status}");
            let got: Vec<String> = serde_json::from_str(
                &std::fs::read_to_string(&out)
                    .unwrap_or_else(|e| panic!("{shell} {label:?} ran no receiver: {e}")),
            )
            .expect("decode args");
            assert_eq!(got, *expected, "{shell} read `{}` as {got:?}", hint.command);
            println!("{shell}: `{}` -> {got:?}", hint.command);
            ran += 1;
        }
    }
    assert_eq!(ran, CASES.len() * 2);
    println!("windows_shell_resume_hint: {ran} shell runs passed");
}
