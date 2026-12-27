use std::ffi::c_int;
use std::mem::align_of;
use std::mem::offset_of;
use std::mem::size_of;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;

use metacodes_tui::app::startup::RECOVERED_ENV;
use metacodes_tui::app::startup::SANDBOX_UNUSED_ENV;
use metacodes_tui::app::startup::SESSIONS_ROOT_ENV;
use metacodes_tui::app::startup::take_sandbox_unused_from_process;
use metacodes_tui::app::startup::take_sessions_root_from_process;
use metacodes_tui::c_entry::MetacodesTuiLaunchOptions;
use metacodes_tui::c_entry::MetacodesTuiSlice;
use metacodes_tui::c_entry::catch_boundary;
use metacodes_tui::c_entry::catch_boundary_with;
use metacodes_tui::c_entry::decode_launch_options;
use metacodes_tui::c_entry::metacodes_tui_main;
use metacodes_tui::kernel::INVOKED_COMMAND_ENV;
use metacodes_tui::term::newline::Fallback;
use metacodes_tui::term::newline::NEWLINE_ENV;
use metacodes_tui::term::newline::Newline;
use metacodes_tui::term::newline::Reason;

static ENV_LOCK: Mutex<()> = Mutex::new(());

struct EnvRestore(Vec<(&'static str, Option<std::ffi::OsString>)>);

impl EnvRestore {
    fn capture(keys: &[&'static str]) -> Self {
        Self(keys.iter().map(|k| (*k, std::env::var_os(k))).collect())
    }
}

impl Drop for EnvRestore {
    fn drop(&mut self) {
        for (key, value) in &self.0 {
            unsafe {
                match value {
                    Some(v) => std::env::set_var(key, v),
                    None => std::env::remove_var(key),
                }
            }
        }
    }
}

struct TempHome {
    _restore: EnvRestore,
    dir: tempfile::TempDir,
}

impl TempHome {
    fn enter() -> Self {
        let restore = EnvRestore::capture(&["HOME", "METACODES_HOME"]);
        let dir = tempfile::tempdir().expect("temp home");
        unsafe {
            std::env::set_var("HOME", dir.path());
            std::env::set_var("METACODES_HOME", dir.path().join(".metacodes"));
        }
        Self {
            _restore: restore,
            dir,
        }
    }

    fn assert_untouched(&self) {
        let entries: Vec<_> = std::fs::read_dir(self.dir.path())
            .expect("read temp home")
            .map(|entry| entry.expect("temp home entry").file_name())
            .collect();
        assert!(entries.is_empty(), "{entries:?}");
    }
}

extern "C" fn panic_with_static_str() -> c_int {
    catch_boundary(|| panic!("static payload boom"))
}

extern "C" fn panic_with_formatted_string() -> c_int {
    let code = 42usize;
    catch_boundary(|| panic!("formatted payload boom {code}"))
}

extern "C" fn panic_with_non_string_payload() -> c_int {
    catch_boundary(|| std::panic::panic_any(99u32))
}

struct PanicOnDrop;

impl Drop for PanicOnDrop {
    fn drop(&mut self) {
        panic!("drop payload boom");
    }
}

extern "C" fn panic_with_panicking_drop_payload() -> c_int {
    catch_boundary(|| std::panic::panic_any(PanicOnDrop))
}

extern "C" fn return_exit_code_ok() -> c_int {
    catch_boundary(|| 0)
}

extern "C" fn return_exit_code_one() -> c_int {
    catch_boundary(|| 1)
}

#[test]
fn c_entry_catches_panics_without_unwinding_across_ffi_boundary() {
    let cases: [extern "C" fn() -> c_int; 4] = [
        panic_with_static_str,
        panic_with_formatted_string,
        panic_with_non_string_payload,
        panic_with_panicking_drop_payload,
    ];
    for entry in cases {
        assert_eq!(entry(), 2);
    }
    let ok_fn: extern "C" fn() -> c_int = return_exit_code_ok;
    let one_fn: extern "C" fn() -> c_int = return_exit_code_one;
    assert_eq!(ok_fn(), 0);
    assert_eq!(one_fn(), 1);
}

static RESTORE_RAN: AtomicBool = AtomicBool::new(false);
static REPORT_RAN: AtomicBool = AtomicBool::new(false);

extern "C" fn panic_with_panicking_drop_and_panicking_cleanup() -> c_int {
    catch_boundary_with(
        || std::panic::panic_any(PanicOnDrop),
        || {
            RESTORE_RAN.store(true, Ordering::SeqCst);
            panic!("restore boom");
        },
        |_| {
            REPORT_RAN.store(true, Ordering::SeqCst);
            panic!("report boom");
        },
    )
}

#[test]
fn c_entry_isolates_panicking_restore_report_and_payload_drop() {
    RESTORE_RAN.store(false, Ordering::SeqCst);
    REPORT_RAN.store(false, Ordering::SeqCst);
    let entry: extern "C" fn() -> c_int = panic_with_panicking_drop_and_panicking_cleanup;
    assert_eq!(entry(), 2);
    assert!(RESTORE_RAN.load(Ordering::SeqCst));
    assert!(REPORT_RAN.load(Ordering::SeqCst));
}

#[test]
fn c_entry_rejects_short_buffer_without_out_of_bounds_reference() {
    let entry: unsafe extern "C" fn(*const MetacodesTuiLaunchOptions) -> c_int = metacodes_tui_main;
    let short: [usize; 1] = [size_of::<usize>()];
    let ptr = short.as_ptr().cast::<MetacodesTuiLaunchOptions>();
    assert_eq!(unsafe { entry(ptr) }, 2);
}

#[test]
fn c_entry_launch_options_layout_starts_with_struct_size() {
    assert_eq!(offset_of!(MetacodesTuiSlice, ptr), 0);
    assert_eq!(offset_of!(MetacodesTuiSlice, len), size_of::<usize>());
    assert_eq!(size_of::<MetacodesTuiSlice>(), 2 * size_of::<usize>());
    assert_eq!(align_of::<MetacodesTuiSlice>(), align_of::<usize>());

    assert_eq!(offset_of!(MetacodesTuiLaunchOptions, struct_size), 0);
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, args_ptr),
        size_of::<usize>()
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, args_len),
        2 * size_of::<usize>()
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, invoked_command),
        3 * size_of::<usize>()
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, newline),
        5 * size_of::<usize>()
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, recovered_state),
        7 * size_of::<usize>()
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, has_invoked_command),
        9 * size_of::<usize>()
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, has_newline),
        9 * size_of::<usize>() + 1
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, has_recovered_state),
        9 * size_of::<usize>() + 2
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, has_sessions_root),
        9 * size_of::<usize>() + 3
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, sandbox_unused),
        9 * size_of::<usize>() + 4
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, _reserved),
        9 * size_of::<usize>() + 5
    );
    assert_eq!(
        offset_of!(MetacodesTuiLaunchOptions, sessions_root),
        9 * size_of::<usize>() + 8
    );
    let expected_size = if size_of::<usize>() == 8 { 96 } else { 52 };
    assert_eq!(size_of::<MetacodesTuiLaunchOptions>(), expected_size);
    assert_eq!(align_of::<MetacodesTuiLaunchOptions>(), align_of::<usize>());
    assert_eq!(
        MetacodesTuiLaunchOptions::empty().struct_size,
        size_of::<MetacodesTuiLaunchOptions>()
    );
}

fn assert_rejected(options: *const MetacodesTuiLaunchOptions, reason: &str) {
    let decoded = unsafe { decode_launch_options(options) };
    assert_eq!(decoded.err().as_deref(), Some(reason));
    let entry: unsafe extern "C" fn(*const MetacodesTuiLaunchOptions) -> c_int = metacodes_tui_main;
    assert_eq!(unsafe { entry(options) }, 2);
}

#[test]
fn c_entry_rejects_malformed_launch_options_with_exit_code_two() {
    let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let home = TempHome::enter();
    assert_rejected(std::ptr::null(), "null launch options pointer");

    let buf =
        [0u8; size_of::<MetacodesTuiLaunchOptions>() + align_of::<MetacodesTuiLaunchOptions>()];
    let unaligned = unsafe { buf.as_ptr().add(1) } as *const MetacodesTuiLaunchOptions;
    assert_rejected(unaligned, "unaligned launch options pointer");

    for bad_size in [
        0usize,
        size_of::<MetacodesTuiLaunchOptions>() - 1,
        size_of::<MetacodesTuiLaunchOptions>() + 1,
    ] {
        let mut opts = MetacodesTuiLaunchOptions::empty();
        opts.struct_size = bad_size;
        assert_rejected(&opts, &format!("unexpected launch options size {bad_size}"));
    }

    let mut reserved = MetacodesTuiLaunchOptions::empty();
    reserved._reserved[0] = 1;
    assert_rejected(&reserved, "non-zero reserved bytes in launch options");

    let mut bad_invoked_flag = MetacodesTuiLaunchOptions::empty();
    bad_invoked_flag.has_invoked_command = 2;
    assert_rejected(
        &bad_invoked_flag,
        "invalid flag value for has_invoked_command",
    );

    let mut bad_newline_flag = MetacodesTuiLaunchOptions::empty();
    bad_newline_flag.has_newline = 2;
    assert_rejected(&bad_newline_flag, "invalid flag value for has_newline");

    let mut bad_recovered_flag = MetacodesTuiLaunchOptions::empty();
    bad_recovered_flag.has_recovered_state = 2;
    assert_rejected(
        &bad_recovered_flag,
        "invalid flag value for has_recovered_state",
    );

    let mut bad_sessions_root_flag = MetacodesTuiLaunchOptions::empty();
    bad_sessions_root_flag.has_sessions_root = 2;
    assert_rejected(
        &bad_sessions_root_flag,
        "invalid flag value for has_sessions_root",
    );

    let mut null_args = MetacodesTuiLaunchOptions::empty();
    null_args.args_len = 1;
    assert_rejected(&null_args, "null args pointer with non-zero args length");

    let raw_slice_buf = [0u8; size_of::<MetacodesTuiSlice>() + align_of::<MetacodesTuiSlice>()];
    let mut unaligned_args = MetacodesTuiLaunchOptions::empty();
    unaligned_args.args_ptr = unsafe { raw_slice_buf.as_ptr().add(1) } as *const MetacodesTuiSlice;
    unaligned_args.args_len = 1;
    assert_rejected(&unaligned_args, "unaligned args pointer");

    let sentinel = MetacodesTuiSlice::EMPTY;
    let mut overflow_args = MetacodesTuiLaunchOptions::empty();
    overflow_args.args_ptr = &sentinel;
    overflow_args.args_len = usize::MAX;
    assert_rejected(&overflow_args, "args length overflow");

    let null_item = [MetacodesTuiSlice {
        ptr: std::ptr::null(),
        len: 4,
    }];
    let mut null_arg_item = MetacodesTuiLaunchOptions::empty();
    null_arg_item.args_ptr = null_item.as_ptr();
    null_arg_item.args_len = null_item.len();
    assert_rejected(&null_arg_item, "null pointer for args[0]");

    let byte = *b"a";
    let huge_item = [MetacodesTuiSlice {
        ptr: byte.as_ptr(),
        len: usize::MAX,
    }];
    let mut huge_arg_item = MetacodesTuiLaunchOptions::empty();
    huge_arg_item.args_ptr = huge_item.as_ptr();
    huge_arg_item.args_len = huge_item.len();
    assert_rejected(&huge_arg_item, "length overflow for args[0]");

    let bad_utf8: &[u8] = &[0xff, 0xfe];
    let bad_arg = [MetacodesTuiSlice::from_bytes(bad_utf8)];
    let mut opts_bad_arg = MetacodesTuiLaunchOptions::empty();
    opts_bad_arg.args_ptr = bad_arg.as_ptr();
    opts_bad_arg.args_len = bad_arg.len();
    assert_rejected(&opts_bad_arg, "invalid UTF-8 for args[0]");

    let mut opts_bad_invoked = MetacodesTuiLaunchOptions::empty();
    opts_bad_invoked.has_invoked_command = 1;
    opts_bad_invoked.invoked_command = MetacodesTuiSlice::from_bytes(bad_utf8);
    assert_rejected(&opts_bad_invoked, "invalid UTF-8 for invoked_command");

    let mut opts_bad_newline = MetacodesTuiLaunchOptions::empty();
    opts_bad_newline.has_newline = 1;
    opts_bad_newline.newline = MetacodesTuiSlice::from_bytes(bad_utf8);
    assert_rejected(&opts_bad_newline, "invalid UTF-8 for newline");

    let mut opts_bad_recovered = MetacodesTuiLaunchOptions::empty();
    opts_bad_recovered.has_recovered_state = 1;
    opts_bad_recovered.recovered_state = MetacodesTuiSlice::from_bytes(bad_utf8);
    assert_rejected(&opts_bad_recovered, "invalid UTF-8 for recovered_state");

    let mut opts_bad_sessions_root = MetacodesTuiLaunchOptions::empty();
    opts_bad_sessions_root.has_sessions_root = 1;
    opts_bad_sessions_root.sessions_root = MetacodesTuiSlice::from_bytes(bad_utf8);
    assert_rejected(&opts_bad_sessions_root, "invalid UTF-8 for sessions_root");

    for invalid_newline in ["", "bogus", "ctrl-k:tmux"] {
        let mut opts_invalid_newline = MetacodesTuiLaunchOptions::empty();
        opts_invalid_newline.has_newline = 1;
        opts_invalid_newline.newline = MetacodesTuiSlice::from_bytes(invalid_newline.as_bytes());
        assert_rejected(
            &opts_invalid_newline,
            &format!("invalid value '{invalid_newline}' for newline"),
        );
    }

    let sample = b"x";
    let nonempty_slices = [
        MetacodesTuiSlice::from_bytes(sample),
        MetacodesTuiSlice {
            ptr: sample.as_ptr(),
            len: 0,
        },
        MetacodesTuiSlice {
            ptr: std::ptr::null(),
            len: 1,
        },
    ];
    for slice in nonempty_slices {
        let mut bad_invoked = MetacodesTuiLaunchOptions::empty();
        bad_invoked.has_invoked_command = 0;
        bad_invoked.invoked_command = slice;
        assert_rejected(&bad_invoked, "non-empty slice for disabled invoked_command");

        let mut bad_nl = MetacodesTuiLaunchOptions::empty();
        bad_nl.has_newline = 0;
        bad_nl.newline = slice;
        assert_rejected(&bad_nl, "non-empty slice for disabled newline");

        let mut bad_rec = MetacodesTuiLaunchOptions::empty();
        bad_rec.has_recovered_state = 0;
        bad_rec.recovered_state = slice;
        assert_rejected(&bad_rec, "non-empty slice for disabled recovered_state");

        let mut bad_root = MetacodesTuiLaunchOptions::empty();
        bad_root.has_sessions_root = 0;
        bad_root.sessions_root = slice;
        assert_rejected(&bad_root, "non-empty slice for disabled sessions_root");
    }
    home.assert_untouched();
}

#[test]
fn c_entry_decodes_struct_handoff_fields_without_reading_env() {
    let args = [MetacodesTuiSlice::from_bytes(b"--version")];
    let mut opts = MetacodesTuiLaunchOptions::empty();
    opts.args_ptr = args.as_ptr();
    opts.args_len = args.len();
    opts.has_invoked_command = 1;
    opts.invoked_command = MetacodesTuiSlice::from_bytes(b"metacodes-dev");
    opts.has_newline = 1;
    opts.newline = MetacodesTuiSlice::from_bytes(b"ctrl-j:setup-available");
    opts.has_recovered_state = 1;
    opts.recovered_state = MetacodesTuiSlice::from_bytes(b"recovered 3 sessions");

    let (decoded_args, handoff) = unsafe { decode_launch_options(&opts) }.expect("decode");
    assert_eq!(decoded_args, vec!["--version"]);
    assert_eq!(handoff.invoked_command.as_deref(), Some("metacodes-dev"));
    assert_eq!(
        handoff.newline,
        Some(Newline::Fallback(
            Fallback::CtrlJ,
            Some(Reason::SetupAvailable)
        ))
    );
    assert_eq!(handoff.recovered.as_deref(), Some("recovered 3 sessions"));
    assert_eq!(handoff.sessions_root, None);

    opts.has_sessions_root = 1;
    opts.sessions_root = MetacodesTuiSlice::from_bytes(b"/home/u/.metacodes");
    let (_, decided) = unsafe { decode_launch_options(&opts) }.expect("decode sessions root");
    assert_eq!(decided.sessions_root.as_deref(), Some("/home/u/.metacodes"));
    opts.has_sessions_root = 0;
    opts.sessions_root = MetacodesTuiSlice::EMPTY;

    opts.newline = MetacodesTuiSlice::from_bytes(b"ctrl-j:unknown");
    let (_, unknown_reason) =
        unsafe { decode_launch_options(&opts) }.expect("decode unknown reason");
    assert_eq!(
        unknown_reason.newline,
        Some(Newline::Fallback(Fallback::CtrlJ, None))
    );

    opts.has_invoked_command = 0;
    opts.invoked_command = MetacodesTuiSlice::EMPTY;
    opts.has_newline = 0;
    opts.newline = MetacodesTuiSlice::EMPTY;
    opts.has_recovered_state = 0;
    opts.recovered_state = MetacodesTuiSlice::EMPTY;
    let (_, absent) = unsafe { decode_launch_options(&opts) }.expect("decode absent");
    assert_eq!(absent.invoked_command, None);
    assert_eq!(absent.newline, None);
    assert_eq!(absent.recovered, None);

    opts.has_recovered_state = 1;
    opts.recovered_state = MetacodesTuiSlice::from_bytes(b"   ");
    let (_, blank) = unsafe { decode_launch_options(&opts) }.expect("decode blank");
    assert_eq!(blank.recovered, None);
}

#[test]
fn c_entry_absent_invoked_command_ignores_env_var() {
    let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _restore = EnvRestore::capture(&[INVOKED_COMMAND_ENV]);
    unsafe {
        std::env::set_var(INVOKED_COMMAND_ENV, "env-leftover");
    }
    let opts = MetacodesTuiLaunchOptions::empty();
    let (_, handoff) = unsafe { decode_launch_options(&opts) }.expect("decode");
    assert_eq!(handoff.invoked_command, None);
}

#[test]
fn c_entry_does_not_remove_handoff_env_vars_when_called_with_struct_options() {
    let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _restore = EnvRestore::capture(&[
        INVOKED_COMMAND_ENV,
        NEWLINE_ENV,
        RECOVERED_ENV,
        SESSIONS_ROOT_ENV,
    ]);
    let home = TempHome::enter();

    unsafe {
        std::env::set_var(INVOKED_COMMAND_ENV, "env-cmd");
        std::env::set_var(NEWLINE_ENV, "shift-enter");
        std::env::set_var(RECOVERED_ENV, "env-recovered");
        std::env::set_var(SESSIONS_ROOT_ENV, "env-sessions");
    }

    let version_arg = [MetacodesTuiSlice::from_bytes(b"--version")];
    let mut opts = MetacodesTuiLaunchOptions::empty();
    opts.args_ptr = version_arg.as_ptr();
    opts.args_len = version_arg.len();
    opts.has_invoked_command = 1;
    opts.invoked_command = MetacodesTuiSlice::from_bytes(b"struct-cmd");
    opts.has_newline = 1;
    opts.newline = MetacodesTuiSlice::from_bytes(b"ctrl-j:setup-available");
    opts.has_recovered_state = 1;
    opts.recovered_state = MetacodesTuiSlice::from_bytes(b"struct-recovered");

    let entry: unsafe extern "C" fn(*const MetacodesTuiLaunchOptions) -> c_int = metacodes_tui_main;
    assert_eq!(unsafe { entry(&opts) }, 0);

    let help_arg = [MetacodesTuiSlice::from_bytes(b"--help")];
    opts.args_ptr = help_arg.as_ptr();
    opts.args_len = help_arg.len();
    assert_eq!(unsafe { entry(&opts) }, 0);

    let unknown_arg = [MetacodesTuiSlice::from_bytes(b"--definitely-unknown-flag")];
    opts.args_ptr = unknown_arg.as_ptr();
    opts.args_len = unknown_arg.len();
    assert_eq!(unsafe { entry(&opts) }, 2);

    assert_eq!(
        std::env::var(INVOKED_COMMAND_ENV).ok().as_deref(),
        Some("env-cmd")
    );
    assert_eq!(
        std::env::var(NEWLINE_ENV).ok().as_deref(),
        Some("shift-enter")
    );
    assert_eq!(
        std::env::var(RECOVERED_ENV).ok().as_deref(),
        Some("env-recovered")
    );
    assert_eq!(
        std::env::var(SESSIONS_ROOT_ENV).ok().as_deref(),
        Some("env-sessions")
    );
    home.assert_untouched();
}

#[test]
fn the_handed_sessions_root_is_taken_from_the_environment_once() {
    let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _restore = EnvRestore::capture(&[SESSIONS_ROOT_ENV]);
    unsafe { std::env::set_var(SESSIONS_ROOT_ENV, "/home/u/.metacodes") };
    assert_eq!(
        take_sessions_root_from_process().as_deref(),
        Some("/home/u/.metacodes")
    );
    assert!(std::env::var_os(SESSIONS_ROOT_ENV).is_none());
    assert_eq!(take_sessions_root_from_process(), None);
    unsafe { std::env::set_var(SESSIONS_ROOT_ENV, "") };
    assert_eq!(take_sessions_root_from_process(), None);
    assert!(std::env::var_os(SESSIONS_ROOT_ENV).is_none());
}

#[test]
fn a_sandbox_the_settings_turn_on_is_handed_over_once_and_in_the_options() {
    let _guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _restore = EnvRestore::capture(&[SANDBOX_UNUSED_ENV]);
    unsafe { std::env::set_var(SANDBOX_UNUSED_ENV, "1") };
    assert!(take_sandbox_unused_from_process());
    assert!(std::env::var_os(SANDBOX_UNUSED_ENV).is_none());
    assert!(!take_sandbox_unused_from_process());

    let mut opts = MetacodesTuiLaunchOptions::empty();
    for (flag, told) in [(0, Some(false)), (1, Some(true)), (2, None)] {
        opts.sandbox_unused = flag;
        let decoded = unsafe { metacodes_tui::c_entry::decode_launch_options(&opts) };
        assert_eq!(
            decoded.ok().map(|(_, handoff)| handoff.sandbox_unused),
            told
        );
    }
}
