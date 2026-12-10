from __future__ import annotations

import re
from datetime import datetime, timedelta, timezone, tzinfo
from typing import Any, Dict, List, Optional, Tuple
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

CLOCK_RE = re.compile(r"^(\d{2}):(\d{2})$")
OFFSET_RE = re.compile(r"^(?:UTC)?([+-])(\d{2}):?(\d{2})$")
ALL_DAYS = [0, 1, 2, 3, 4, 5, 6]
MAX_WINDOWS = 14
DEFAULT_WINDOW = {"days": list(ALL_DAYS), "start": "22:00", "end": "08:00"}
FIXED_IANA_OFFSETS = {
    "Etc/UTC": timedelta(0),
    "Etc/GMT": timedelta(0),
    "Asia/Shanghai": timedelta(hours=8),
    "Asia/Chongqing": timedelta(hours=8),
    "Asia/Hong_Kong": timedelta(hours=8),
    "Asia/Taipei": timedelta(hours=8),
    "Asia/Singapore": timedelta(hours=8),
    "Asia/Tokyo": timedelta(hours=9),
    "Asia/Seoul": timedelta(hours=9),
    "Asia/Bangkok": timedelta(hours=7),
    "Asia/Kolkata": timedelta(hours=5, minutes=30),
    "Asia/Dubai": timedelta(hours=4),
}


def default_schedule() -> Dict[str, Any]:
    return {
        "enabled": False,
        "timezone": "local",
        "windows": [dict(DEFAULT_WINDOW, days=list(ALL_DAYS))],
    }


def default_state() -> Dict[str, Any]:
    return {
        "paused": False,
        "override_until": None,
        "schedule": default_schedule(),
    }


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def format_utc(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_utc(text: Any) -> Optional[datetime]:
    if not isinstance(text, str) or not text.strip():
        return None
    raw = text.strip()
    if raw.endswith("Z") or raw.endswith("z"):
        raw = raw[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(raw)
    except ValueError:
        return None
    if dt.tzinfo is None:
        return None
    return dt.astimezone(timezone.utc)


def parse_start_at(raw: Any) -> Optional[str]:
    if raw is None or raw == "":
        return None
    if not isinstance(raw, str):
        raise ValueError("预约开始时间必须是 ISO-8601 时间字符串")
    dt = parse_utc(raw)
    if dt is None:
        raise ValueError("预约开始时间格式无效或缺少时区偏移")
    return format_utc(dt)


def local_tzinfo() -> tzinfo:
    return datetime.now().astimezone().tzinfo or timezone.utc


def parse_timezone(name: Any) -> Tuple[tzinfo, str]:
    if name is None or name == "":
        return local_tzinfo(), "local"
    if not isinstance(name, str):
        raise ValueError("时区必须是字符串")
    text = name.strip()
    if not text or text == "local":
        return local_tzinfo(), "local"
    if text in ("UTC", "Z", "utc"):
        return timezone.utc, "UTC"
    match = OFFSET_RE.fullmatch(text)
    if match:
        sign, hh, mm = match.group(1), int(match.group(2)), int(match.group(3))
        if hh > 14 or mm >= 60 or (hh == 14 and mm > 0):
            raise ValueError("时区偏移超出范围：" + text)
        delta = timedelta(hours=hh, minutes=mm)
        if sign == "-":
            delta = -delta
        normalized = f"UTC{sign}{hh:02d}:{mm:02d}"
        return timezone(delta, normalized), normalized
    try:
        return ZoneInfo(text), text
    except ZoneInfoNotFoundError:
        fixed = FIXED_IANA_OFFSETS.get(text)
        if fixed is not None:
            return timezone(fixed, text), text
        raise ValueError("不支持的时区：" + text) from None
    except ValueError:
        raise ValueError("不支持的时区：" + text) from None


def resolved_timezone_label(tz_name: str, tz: tzinfo, at: datetime) -> str:
    if tz_name != "local":
        return tz_name
    local_dt = at.astimezone(tz)
    offset = local_dt.utcoffset()
    if offset is None:
        return "UTC"
    total_minutes = int(offset.total_seconds() // 60)
    sign = "+" if total_minutes >= 0 else "-"
    hh, mm = divmod(abs(total_minutes), 60)
    name = local_dt.tzname()
    suffix = f"UTC{sign}{hh:02d}:{mm:02d}"
    return f"{name} ({suffix})" if name and name != suffix else suffix


def parse_clock(text: Any, *, allow_24: bool = False) -> int:
    if not isinstance(text, str):
        raise ValueError("时间必须是 HH:MM 格式")
    match = CLOCK_RE.fullmatch(text.strip())
    if not match:
        raise ValueError("时间必须是 HH:MM 格式：" + text)
    hh, mm = int(match.group(1)), int(match.group(2))
    if hh == 24 and mm == 0 and allow_24:
        return 1440
    if hh > 23 or mm > 59:
        raise ValueError("时间超出范围：" + text)
    return hh * 60 + mm


def validate_window(raw: Any) -> Dict[str, Any]:
    if not isinstance(raw, dict) or set(raw) - {"days", "start", "end"}:
        raise ValueError("每个闲时窗口只接受 days、start、end")
    days_raw = raw.get("days", ALL_DAYS)
    if not isinstance(days_raw, list) or not days_raw:
        raise ValueError("闲时窗口至少要选择一天")
    days: List[int] = []
    for item in days_raw:
        if type(item) is not int or item < 0 or item > 6:
            raise ValueError("星期必须是 0（周一）到 6（周日）之间的整数")
        if item not in days:
            days.append(item)
    days.sort()
    start_min = parse_clock(raw.get("start"), allow_24=False)
    end_min = parse_clock(raw.get("end"), allow_24=True)
    if start_min == end_min:
        raise ValueError("闲时窗口的开始和结束时间不能相同（全天请用 00:00 到 24:00）")
    start_str = f"{start_min // 60:02d}:{start_min % 60:02d}"
    end_str = "24:00" if end_min == 1440 else f"{end_min // 60:02d}:{end_min % 60:02d}"
    return {"days": days, "start": start_str, "end": end_str}


def validate_schedule(raw: Any) -> Dict[str, Any]:
    if not isinstance(raw, dict) or set(raw) - {"enabled", "timezone", "windows"}:
        raise ValueError("闲时配置只接受 enabled、timezone、windows")
    enabled = raw.get("enabled")
    if not isinstance(enabled, bool):
        raise ValueError("enabled 必须是布尔值")
    _, tz_name = parse_timezone(raw.get("timezone", "local"))
    windows_raw = raw.get("windows")
    if windows_raw is None:
        windows_raw = []
    if not isinstance(windows_raw, list):
        raise ValueError("windows 必须是列表")
    if len(windows_raw) > MAX_WINDOWS:
        raise ValueError(f"闲时窗口最多配置 {MAX_WINDOWS} 个")
    windows = [validate_window(item) for item in windows_raw]
    if enabled and not windows:
        raise ValueError("开启闲时调度时至少需要一个运行时间段")
    return {"enabled": enabled, "timezone": tz_name, "windows": windows}


def normalize_state(raw: Any) -> Dict[str, Any]:
    base = default_state()
    if not isinstance(raw, dict):
        return base
    paused = bool(raw.get("paused"))
    override_dt = parse_utc(raw.get("override_until"))
    override_until = format_utc(override_dt) if override_dt is not None else None
    sched = base["schedule"]
    if isinstance(raw.get("schedule"), dict):
        try:
            sched = validate_schedule(raw["schedule"])
        except ValueError:
            pass
    return {"paused": paused, "override_until": override_until, "schedule": sched}


def in_window(local_dt: datetime, window: Dict[str, Any]) -> bool:
    cur = local_dt.hour * 60 + local_dt.minute
    start_min = parse_clock(window["start"], allow_24=False)
    end_min = parse_clock(window["end"], allow_24=True)
    days = window["days"]
    wd = local_dt.weekday()
    if start_min < end_min:
        return wd in days and start_min <= cur < end_min
    return (wd in days and cur >= start_min) or (((wd - 1) % 7) in days and cur < end_min)


def in_any_window(utc_dt: datetime, sched: Dict[str, Any]) -> bool:
    windows = sched.get("windows") or []
    if not windows:
        return False
    tz, _ = parse_timezone(sched.get("timezone", "local"))
    local_dt = utc_dt.astimezone(tz)
    return any(in_window(local_dt, w) for w in windows)


def _local_boundary_candidates(base_date, minutes: int, tz: tzinfo) -> List[datetime]:
    if minutes == 1440:
        d = base_date + timedelta(days=1)
        hour, minute = 0, 0
    else:
        d = base_date
        hour, minute = minutes // 60, minutes % 60
    return [
        datetime(d.year, d.month, d.day, hour, minute, tzinfo=tz, fold=fold).astimezone(timezone.utc)
        for fold in (0, 1)
    ]


def _dst_transitions(start_utc: datetime, end_utc: datetime, tz: tzinfo) -> List[datetime]:
    transitions: List[datetime] = []
    step = timedelta(hours=3)
    prev = start_utc.replace(microsecond=0)
    prev_off = prev.astimezone(tz).utcoffset()
    probe = prev + step
    while prev < end_utc:
        cur = min(probe, end_utc)
        cur_off = cur.astimezone(tz).utcoffset()
        if cur_off != prev_off:
            lo = prev
            hi = cur
            while int((hi - lo).total_seconds()) > 1:
                mid = lo + timedelta(seconds=int((hi - lo).total_seconds()) // 2)
                if mid.astimezone(tz).utcoffset() == prev_off:
                    lo = mid
                else:
                    hi = mid
            if hi > start_utc:
                transitions.append(hi)
        prev = cur
        prev_off = cur_off
        probe = prev + step
    return transitions


def next_transition(utc_dt: datetime, sched: Dict[str, Any]) -> Optional[str]:
    windows = sched.get("windows") or []
    if not windows:
        return None
    tz, _ = parse_timezone(sched.get("timezone", "local"))
    local_now = utc_dt.astimezone(tz)
    currently_in = any(in_window(local_now, w) for w in windows)
    base_date = local_now.date()
    candidates: List[datetime] = _dst_transitions(utc_dt, utc_dt + timedelta(days=9), tz)
    for offset in range(-1, 9):
        day = base_date + timedelta(days=offset)
        wd = day.weekday()
        for w in windows:
            if wd not in w["days"]:
                continue
            start_min = parse_clock(w["start"], allow_24=False)
            end_min = parse_clock(w["end"], allow_24=True)
            end_day = day if start_min < end_min else day + timedelta(days=1)
            for candidate in (
                *_local_boundary_candidates(day, start_min, tz),
                *_local_boundary_candidates(end_day, end_min, tz),
            ):
                if candidate > utc_dt:
                    candidates.append(candidate)
    for candidate in sorted(set(candidates)):
        if in_any_window(candidate, sched) != currently_in:
            return format_utc(candidate)
    return None


def evaluate(state: Dict[str, Any], at: Optional[datetime] = None) -> Dict[str, Any]:
    now_dt = (at or utc_now()).astimezone(timezone.utc)
    normalized = normalize_state(state)
    paused = normalized["paused"]
    sched = normalized["schedule"]
    enabled = sched["enabled"]
    tz, tz_name = parse_timezone(sched["timezone"])
    in_win = in_any_window(now_dt, sched) if enabled else True
    override_dt = parse_utc(normalized["override_until"])
    override_active = bool(enabled and not in_win and not paused and override_dt is not None and now_dt < override_dt)
    running_allowed = (not paused) and ((not enabled) or in_win or override_active)
    if paused:
        mode = "paused"
    elif not enabled:
        mode = "running"
    elif in_win:
        mode = "window_open"
    elif override_active:
        mode = "window_override"
    else:
        mode = "window_paused"
    next_change = next_transition(now_dt, sched) if enabled else None
    next_resume_at = next_change if (enabled and not in_win and not override_active) else None
    next_pause_at = next_change if (enabled and in_win) else None
    return {
        "paused": paused,
        "running_allowed": running_allowed,
        "mode": mode,
        "in_window": in_win,
        "override_until": format_utc(override_dt) if override_active else None,
        "next_resume_at": next_resume_at,
        "next_pause_at": next_pause_at,
        "now": format_utc(now_dt),
        "resolved_timezone": resolved_timezone_label(tz_name, tz, now_dt),
        "schedule": sched,
    }


def is_item_due(item: Dict[str, Any], at: Optional[datetime] = None) -> bool:
    start_at = item.get("start_at")
    if not start_at:
        return True
    due = parse_utc(start_at)
    if due is None:
        return True
    now_dt = (at or utc_now()).astimezone(timezone.utc)
    return now_dt >= due
