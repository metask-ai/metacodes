use std::path::Path;
use std::path::PathBuf;

pub fn describe(dir: &Path) -> String {
    let mut out = format!("{}\n  {}\n", dir.display(), saved_compaction(dir));
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_file())
        .collect();
    files.sort();
    for path in files {
        let name = path.file_name().unwrap_or_default().to_string_lossy();
        let size = match std::fs::metadata(&path) {
            Ok(meta) => format!("{} bytes", meta.len()),
            Err(why) => why.to_string(),
        };
        out.push_str(&format!("  {name}: {size}{}\n", use_by_others(&path)));
    }
    out
}

fn saved_compaction(dir: &Path) -> String {
    let read = std::fs::read_to_string(dir.join("meta.json"))
        .map_err(|why| why.to_string())
        .and_then(|text| {
            serde_json::from_str::<serde_json::Value>(&text).map_err(|why| why.to_string())
        });
    match read {
        Ok(meta) => format!(
            "meta.json says message_count {}, compact_boundary {}, a summary: {}",
            meta["message_count"],
            meta["compact_boundary"],
            meta["compact_summary"].is_string()
        ),
        Err(why) => format!("meta.json cannot be read: {why}"),
    }
}

#[cfg(not(windows))]
fn use_by_others(_path: &Path) -> String {
    String::new()
}

#[cfg(windows)]
fn use_by_others(path: &Path) -> String {
    use std::os::windows::fs::OpenOptionsExt;
    const DELETE: u32 = 0x0001_0000;
    const SHARE_ALL: u32 = 7;
    let replaceable = std::fs::OpenOptions::new()
        .access_mode(DELETE)
        .share_mode(SHARE_ALL)
        .open(path);
    let state = match replaceable {
        Ok(_) => "can be replaced".to_string(),
        Err(why) => format!("cannot be replaced: {why}"),
    };
    format!(
        ", {state}, open in {} (this test is process {})",
        restart_manager::users_of(path),
        std::process::id()
    )
}

#[cfg(windows)]
mod restart_manager {
    use std::os::windows::ffi::OsStrExt;
    use std::path::Path;

    const SESSION_KEY_CHARS: usize = 33;
    const MOST_USERS: usize = 32;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct ProcessInfo {
        pid: u32,
        started: [u32; 2],
        app_name: [u16; 256],
        service_name: [u16; 64],
        application_type: u32,
        app_status: u32,
        session: u32,
        restartable: i32,
    }

    #[link(name = "rstrtmgr")]
    unsafe extern "system" {
        fn RmStartSession(session: *mut u32, flags: u32, key: *mut u16) -> u32;
        fn RmRegisterResources(
            session: u32,
            file_count: u32,
            files: *const *const u16,
            process_count: u32,
            processes: *const core::ffi::c_void,
            service_count: u32,
            services: *const *const u16,
        ) -> u32;
        fn RmGetList(
            session: u32,
            needed: *mut u32,
            count: *mut u32,
            users: *mut ProcessInfo,
            reboot_reasons: *mut u32,
        ) -> u32;
        fn RmEndSession(session: u32) -> u32;
    }

    pub fn users_of(path: &Path) -> String {
        let file: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
        let mut session = 0;
        let mut key = [0u16; SESSION_KEY_CHARS];
        let started = unsafe { RmStartSession(&mut session, 0, key.as_mut_ptr()) };
        if started != 0 {
            return format!("unknown processes (error {started})");
        }
        let users = listed(session, &file);
        unsafe { RmEndSession(session) };
        users.unwrap_or_else(|error| format!("unknown processes (error {error})"))
    }

    fn listed(session: u32, file: &[u16]) -> Result<String, u32> {
        let files = [file.as_ptr()];
        let registered = unsafe {
            RmRegisterResources(
                session,
                1,
                files.as_ptr(),
                0,
                std::ptr::null(),
                0,
                std::ptr::null(),
            )
        };
        if registered != 0 {
            return Err(registered);
        }
        let mut users: Vec<ProcessInfo> = vec![unsafe { std::mem::zeroed() }; MOST_USERS];
        let (mut needed, mut count, mut reasons) = (0, MOST_USERS as u32, 0);
        let answer = unsafe {
            RmGetList(
                session,
                &mut needed,
                &mut count,
                users.as_mut_ptr(),
                &mut reasons,
            )
        };
        if answer != 0 {
            return Err(answer);
        }
        if count == 0 {
            return Ok("no process".to_string());
        }
        Ok(users[..count as usize]
            .iter()
            .map(|user| {
                let end = user
                    .app_name
                    .iter()
                    .position(|c| *c == 0)
                    .unwrap_or(user.app_name.len());
                format!(
                    "{} {}",
                    String::from_utf16_lossy(&user.app_name[..end]),
                    user.pid
                )
            })
            .collect::<Vec<_>>()
            .join(", "))
    }
}
