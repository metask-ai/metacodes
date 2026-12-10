#![cfg(unix)]

#[path = "common/runnable.rs"]
mod runnable;

use std::path::Path;
use std::process::Command;

const THREADS: usize = 4;
const ROUNDS: usize = 25;

#[test]
fn a_copied_program_starts_while_other_threads_fork() {
    let workers: Vec<_> = (0..THREADS)
        .map(|_| {
            std::thread::spawn(|| {
                let dir = tempfile::tempdir().unwrap();
                for round in 0..ROUNDS {
                    let program = dir.path().join(format!("copy-{round}"));
                    std::fs::write(
                        dir.path().join(format!("copy-{round}.body")),
                        format!("echo {round} \"$1\"\n"),
                    )
                    .unwrap();
                    runnable::copy(Path::new(runnable::SCRIPT), &program);
                    let out = Command::new(&program)
                        .arg("ran")
                        .output()
                        .unwrap_or_else(|err| panic!("{}: {err}", program.display()));
                    assert_eq!(out.stdout, format!("{round} ran\n").as_bytes());
                }
            })
        })
        .collect();
    for worker in workers {
        worker.join().unwrap();
    }
}

#[test]
fn a_script_starts_while_other_threads_fork() {
    let workers: Vec<_> = (0..THREADS)
        .map(|_| {
            std::thread::spawn(|| {
                let dir = tempfile::tempdir().unwrap();
                for round in 0..ROUNDS {
                    let program = dir.path().join(format!("script-{round}"));
                    runnable::script(&program, &format!("echo {round} \"$1\"\n"));
                    let out = Command::new(&program)
                        .arg("ran")
                        .output()
                        .unwrap_or_else(|err| panic!("{}: {err}", program.display()));
                    assert_eq!(out.stdout, format!("{round} ran\n").as_bytes());
                }
            })
        })
        .collect();
    for worker in workers {
        worker.join().unwrap();
    }
}
