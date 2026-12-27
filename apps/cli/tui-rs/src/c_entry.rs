use std::ffi::c_int;
use std::mem::size_of;
use std::panic::AssertUnwindSafe;
use std::panic::catch_unwind;

use crate::app::startup::normalize_recovered;
use crate::entry::EXIT_USAGE;
use crate::entry::LaunchHandoff;
use crate::entry::run_args;
use crate::entry::write_stderr;
use crate::term::newline::Newline;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MetacodesTuiSlice {
    pub ptr: *const u8,
    pub len: usize,
}

impl MetacodesTuiSlice {
    pub const EMPTY: Self = Self {
        ptr: std::ptr::null(),
        len: 0,
    };

    pub fn from_bytes(bytes: &[u8]) -> Self {
        Self {
            ptr: bytes.as_ptr(),
            len: bytes.len(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct MetacodesTuiLaunchOptions {
    pub struct_size: usize,
    pub args_ptr: *const MetacodesTuiSlice,
    pub args_len: usize,
    pub invoked_command: MetacodesTuiSlice,
    pub newline: MetacodesTuiSlice,
    pub recovered_state: MetacodesTuiSlice,
    pub has_invoked_command: u8,
    pub has_newline: u8,
    pub has_recovered_state: u8,
    pub has_sessions_root: u8,
    pub sandbox_unused: u8,
    pub _reserved: [u8; 3],
    pub sessions_root: MetacodesTuiSlice,
}

const _: () = assert!(
    std::mem::offset_of!(MetacodesTuiLaunchOptions, has_sessions_root)
        == 9 * size_of::<usize>() + 3
);
const _: () = assert!(
    std::mem::offset_of!(MetacodesTuiLaunchOptions, sessions_root) == 9 * size_of::<usize>() + 8
);
const _: () = assert!(size_of::<MetacodesTuiLaunchOptions>() == 11 * size_of::<usize>() + 8);

impl MetacodesTuiLaunchOptions {
    pub const fn empty() -> Self {
        Self {
            struct_size: size_of::<Self>(),
            args_ptr: std::ptr::null(),
            args_len: 0,
            invoked_command: MetacodesTuiSlice::EMPTY,
            newline: MetacodesTuiSlice::EMPTY,
            recovered_state: MetacodesTuiSlice::EMPTY,
            has_invoked_command: 0,
            has_newline: 0,
            has_recovered_state: 0,
            has_sessions_root: 0,
            sandbox_unused: 0,
            _reserved: [0; 3],
            sessions_root: MetacodesTuiSlice::EMPTY,
        }
    }
}

fn run_cleanup_step<F>(step: F)
where
    F: FnOnce(),
{
    if let Err(nested) = catch_unwind(AssertUnwindSafe(step)) {
        std::mem::forget(nested);
    }
}

pub fn catch_boundary_with<F, R, E>(body: F, restore: R, report: E) -> c_int
where
    F: FnOnce() -> c_int,
    R: FnOnce(),
    E: FnOnce(&str),
{
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(code) => code,
        Err(payload) => {
            run_cleanup_step(restore);
            run_cleanup_step(|| report("error: metacodes-tui panicked\n"));
            run_cleanup_step(move || drop(payload));
            EXIT_USAGE
        }
    }
}

pub fn catch_boundary<F>(body: F) -> c_int
where
    F: FnOnce() -> c_int,
{
    catch_boundary_with(body, crate::term::restore, write_stderr)
}

unsafe fn decode_utf8(slice: MetacodesTuiSlice, field: &str) -> Result<String, String> {
    if slice.len == 0 {
        return Ok(String::new());
    }
    if slice.ptr.is_null() {
        return Err(format!("null pointer for {field}"));
    }
    if slice.len > isize::MAX as usize {
        return Err(format!("length overflow for {field}"));
    }
    let bytes = unsafe { std::slice::from_raw_parts(slice.ptr, slice.len) };
    std::str::from_utf8(bytes)
        .map(str::to_string)
        .map_err(|_| format!("invalid UTF-8 for {field}"))
}

fn decode_flag(value: u8, field: &str) -> Result<bool, String> {
    match value {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(format!("invalid flag value for {field}")),
    }
}

fn ensure_empty_slice(slice: MetacodesTuiSlice, field: &str) -> Result<(), String> {
    if !slice.ptr.is_null() || slice.len != 0 {
        return Err(format!("non-empty slice for disabled {field}"));
    }
    Ok(())
}

unsafe fn decode_options(
    options: *const MetacodesTuiLaunchOptions,
) -> Result<(Vec<String>, LaunchHandoff), String> {
    if options.is_null() {
        return Err("null launch options pointer".to_string());
    }
    if !options.is_aligned() {
        return Err("unaligned launch options pointer".to_string());
    }
    let raw_size = unsafe { std::ptr::addr_of!((*options).struct_size).read_unaligned() };
    if raw_size != size_of::<MetacodesTuiLaunchOptions>() {
        return Err(format!("unexpected launch options size {raw_size}"));
    }
    let opts = unsafe { &*options };
    if opts._reserved != [0; 3] {
        return Err("non-zero reserved bytes in launch options".to_string());
    }
    let has_invoked_command = decode_flag(opts.has_invoked_command, "has_invoked_command")?;
    let has_newline = decode_flag(opts.has_newline, "has_newline")?;
    let has_recovered_state = decode_flag(opts.has_recovered_state, "has_recovered_state")?;
    let has_sessions_root = decode_flag(opts.has_sessions_root, "has_sessions_root")?;
    let sandbox_unused = decode_flag(opts.sandbox_unused, "sandbox_unused")?;
    let mut args = Vec::with_capacity(if opts.args_len > 0 && !opts.args_ptr.is_null() {
        opts.args_len.min(1024)
    } else {
        0
    });
    if opts.args_len > 0 {
        if opts.args_ptr.is_null() {
            return Err("null args pointer with non-zero args length".to_string());
        }
        if !opts.args_ptr.is_aligned() {
            return Err("unaligned args pointer".to_string());
        }
        if opts.args_len > isize::MAX as usize / size_of::<MetacodesTuiSlice>() {
            return Err("args length overflow".to_string());
        }
        let raw_args = unsafe { std::slice::from_raw_parts(opts.args_ptr, opts.args_len) };
        for (index, item) in raw_args.iter().enumerate() {
            args.push(unsafe { decode_utf8(*item, &format!("args[{index}]"))? });
        }
    }
    let invoked_command = if has_invoked_command {
        Some(unsafe { decode_utf8(opts.invoked_command, "invoked_command")? })
    } else {
        ensure_empty_slice(opts.invoked_command, "invoked_command")?;
        None
    };
    let newline = if has_newline {
        let text = unsafe { decode_utf8(opts.newline, "newline")? };
        Some(Newline::parse(&text).ok_or_else(|| format!("invalid value '{text}' for newline"))?)
    } else {
        ensure_empty_slice(opts.newline, "newline")?;
        None
    };
    let recovered = if has_recovered_state {
        let text = unsafe { decode_utf8(opts.recovered_state, "recovered_state")? };
        normalize_recovered(&text)
    } else {
        ensure_empty_slice(opts.recovered_state, "recovered_state")?;
        None
    };
    let sessions_root = if has_sessions_root {
        Some(unsafe { decode_utf8(opts.sessions_root, "sessions_root")? }).filter(|s| !s.is_empty())
    } else {
        ensure_empty_slice(opts.sessions_root, "sessions_root")?;
        None
    };
    Ok((
        args,
        LaunchHandoff {
            invoked_command,
            newline,
            recovered,
            sessions_root,
            sandbox_unused,
        },
    ))
}

#[allow(clippy::missing_safety_doc)]
pub unsafe fn decode_launch_options(
    options: *const MetacodesTuiLaunchOptions,
) -> Result<(Vec<String>, LaunchHandoff), String> {
    unsafe { decode_options(options) }
}

#[unsafe(no_mangle)]
#[allow(clippy::missing_safety_doc)]
pub unsafe extern "C" fn metacodes_tui_main(options: *const MetacodesTuiLaunchOptions) -> c_int {
    catch_boundary(|| match unsafe { decode_options(options) } {
        Ok((args, handoff)) => run_args(args, handoff),
        Err(err) => {
            write_stderr(&format!("error: {err}\n"));
            EXIT_USAGE
        }
    })
}
