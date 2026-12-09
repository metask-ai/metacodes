const std = @import("std");
const builtin = @import("builtin");
const term = @import("term.zig");

const windows = std.os.windows;
const STD_OUTPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -11));
const ENABLE_PROCESSED_OUTPUT: windows.DWORD = 0x0001;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: windows.DWORD = 0x0004;
extern "kernel32" fn GetStdHandle(nStdHandle: windows.DWORD) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: windows.HANDLE, lpMode: *windows.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleMode(hConsoleHandle: windows.HANDLE, dwMode: windows.DWORD) callconv(.winapi) c_int;

pub fn detect(fd: c_int) term.ColorCapability {
    const tty = term.isatty(fd);
    return term.detectColor(term.ColorEnv.fromLookup(tty, term.processEnv, if (tty) processConsole() else null));
}

fn processConsole() ?term.WindowsConsole {
    if (builtin.os.tag != .windows) return null;
    return .{ .vt = turnOnVtOutput(), .build = windowsBuild() };
}

fn turnOnVtOutput() bool {
    const out = GetStdHandle(STD_OUTPUT_HANDLE);
    var mode: windows.DWORD = 0;
    if (GetConsoleMode(out, &mode) == 0) return false;
    const wanted = mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING;
    return mode == wanted or SetConsoleMode(out, wanted) != 0;
}

fn windowsBuild() ?u32 {
    var info: windows.RTL_OSVERSIONINFOW = undefined;
    info.dwOSVersionInfoSize = @sizeOf(windows.RTL_OSVERSIONINFOW);
    return if (windows.ntdll.RtlGetVersion(&info) == .SUCCESS) info.dwBuildNumber else null;
}
