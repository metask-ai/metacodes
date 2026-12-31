#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Candidate<'a> {
    pub id: &'a str,
    pub supports_chat: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FullDate {
    pub year: u16,
    pub month: u8,
    pub day: u8,
}

impl FullDate {
    fn is_after(self, other: Self) -> bool {
        (self.year, self.month, self.day) > (other.year, other.month, other.day)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MonthDay {
    pub month: u8,
    pub day: u8,
}

impl MonthDay {
    fn is_newer_within_eight_months(self, retired: Self) -> bool {
        let end_total_month = retired.month + 8;
        if end_total_month <= 12 {
            let end = Self {
                month: end_total_month,
                day: retired.day.min(days_in_month_max(end_total_month)),
            };
            (self.month, self.day) > (retired.month, retired.day)
                && (self.month, self.day) <= (end.month, end.day)
        } else {
            let end_month = end_total_month - 12;
            let end = Self {
                month: end_month,
                day: retired.day.min(days_in_month_max(end_month)),
            };
            (self.month, self.day) > (retired.month, retired.day)
                || (self.month, self.day) <= (end.month, end.day)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SuffixKind {
    FullDate(FullDate),
    MonthDay(MonthDay),
    Undated,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Split<'a> {
    pub stem: &'a str,
    pub kind: SuffixKind,
}

fn parse_digits(bytes: &[u8]) -> Option<u16> {
    let mut acc: u16 = 0;
    for &byte in bytes {
        if !byte.is_ascii_digit() {
            return None;
        }
        acc = acc * 10 + u16::from(byte - b'0');
    }
    Some(acc)
}

fn is_valid_stem(stem: &str) -> bool {
    stem.as_bytes()
        .last()
        .is_some_and(u8::is_ascii_alphanumeric)
}

fn days_in_month(year: u16, month: u8) -> u8 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if year.is_multiple_of(4) && (!year.is_multiple_of(100) || year.is_multiple_of(400)) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

fn days_in_month_max(month: u8) -> u8 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => 29,
        _ => 0,
    }
}

pub fn split_family(id: &str) -> Split<'_> {
    let bytes = id.as_bytes();
    let len = bytes.len();
    if len > 11 && bytes[len - 11] == b'-' && bytes[len - 6] == b'-' && bytes[len - 3] == b'-' {
        let stem = &id[..len - 11];
        if is_valid_stem(stem)
            && let (Some(year), Some(month_u16), Some(day_u16)) = (
                parse_digits(&bytes[len - 10..len - 6]),
                parse_digits(&bytes[len - 5..len - 3]),
                parse_digits(&bytes[len - 2..]),
            )
            && (2020..=2099).contains(&year)
            && (1..=12).contains(&month_u16)
        {
            let month = month_u16 as u8;
            let max_day = days_in_month(year, month);
            if day_u16 >= 1 && day_u16 <= u16::from(max_day) {
                return Split {
                    stem,
                    kind: SuffixKind::FullDate(FullDate {
                        year,
                        month,
                        day: day_u16 as u8,
                    }),
                };
            }
        }
    }
    if len > 9 && bytes[len - 9] == b'-' {
        let stem = &id[..len - 9];
        if is_valid_stem(stem)
            && let (Some(year), Some(month_u16), Some(day_u16)) = (
                parse_digits(&bytes[len - 8..len - 4]),
                parse_digits(&bytes[len - 4..len - 2]),
                parse_digits(&bytes[len - 2..]),
            )
            && (2020..=2099).contains(&year)
            && (1..=12).contains(&month_u16)
        {
            let month = month_u16 as u8;
            let max_day = days_in_month(year, month);
            if day_u16 >= 1 && day_u16 <= u16::from(max_day) {
                return Split {
                    stem,
                    kind: SuffixKind::FullDate(FullDate {
                        year,
                        month,
                        day: day_u16 as u8,
                    }),
                };
            }
        }
    }
    if len > 5 && bytes[len - 5] == b'-' {
        let stem = &id[..len - 5];
        if is_valid_stem(stem)
            && let (Some(month_u16), Some(day_u16)) = (
                parse_digits(&bytes[len - 4..len - 2]),
                parse_digits(&bytes[len - 2..]),
            )
            && (1..=12).contains(&month_u16)
            && !(month_u16 == 10 && day_u16 == 24)
        {
            let month = month_u16 as u8;
            let max_day = days_in_month_max(month);
            if day_u16 >= 1 && day_u16 <= u16::from(max_day) {
                return Split {
                    stem,
                    kind: SuffixKind::MonthDay(MonthDay {
                        month,
                        day: day_u16 as u8,
                    }),
                };
            }
        }
    }
    Split {
        stem: id,
        kind: SuffixKind::Undated,
    }
}

pub fn is_listed(model_id: &str, candidates: &[Candidate<'_>]) -> bool {
    if model_id.is_empty() {
        return false;
    }
    candidates
        .iter()
        .any(|c| c.supports_chat && !c.id.is_empty() && c.id.eq_ignore_ascii_case(model_id))
}

pub fn match_same_family<'a>(retired_id: &str, candidates: &[Candidate<'a>]) -> Option<&'a str> {
    if retired_id.is_empty() || is_listed(retired_id, candidates) {
        return None;
    }
    let retired = split_family(retired_id);
    if matches!(retired.kind, SuffixKind::Undated) {
        return None;
    }
    let mut match_count: usize = 0;
    let mut sole_id: Option<&'a str> = None;
    let mut all_full_date = true;
    let mut best_date = FullDate {
        year: 0,
        month: 0,
        day: 0,
    };
    let mut best_id: Option<&'a str> = None;
    let mut best_tied = false;

    for (i, candidate) in candidates.iter().enumerate() {
        if !candidate.supports_chat || candidate.id.is_empty() {
            continue;
        }
        if candidates[..i]
            .iter()
            .any(|earlier| earlier.supports_chat && earlier.id.eq_ignore_ascii_case(candidate.id))
        {
            continue;
        }
        let split = split_family(candidate.id);
        if !split.stem.eq_ignore_ascii_case(retired.stem) {
            continue;
        }
        match (retired.kind, split.kind) {
            (SuffixKind::Undated, _) => unreachable!(),
            (SuffixKind::FullDate(retired_date), SuffixKind::FullDate(date)) => {
                if !date.is_after(retired_date) {
                    continue;
                }
            }
            (SuffixKind::FullDate(_), SuffixKind::Undated) => {}
            (SuffixKind::FullDate(_), SuffixKind::MonthDay(_)) => return None,
            (SuffixKind::MonthDay(retired_md), SuffixKind::MonthDay(md)) => {
                if !md.is_newer_within_eight_months(retired_md) {
                    continue;
                }
            }
            (SuffixKind::MonthDay(_), SuffixKind::Undated) => {}
            (SuffixKind::MonthDay(_), SuffixKind::FullDate(_)) => return None,
        }
        match_count += 1;
        if match_count == 1 {
            sole_id = Some(candidate.id);
        }
        match split.kind {
            SuffixKind::FullDate(date) => {
                if best_id.is_none() || date.is_after(best_date) {
                    best_date = date;
                    best_id = Some(candidate.id);
                    best_tied = false;
                } else if date == best_date {
                    best_tied = true;
                }
            }
            SuffixKind::MonthDay(_) | SuffixKind::Undated => {
                all_full_date = false;
            }
        }
    }
    if match_count == 0 {
        return None;
    }
    if match_count == 1 {
        return sole_id;
    }
    if all_full_date && !best_tied {
        return best_id;
    }
    None
}

pub fn resolve_effort<'a>(
    previous: Option<&str>,
    allowed: &'a [String],
    default_effort: Option<&str>,
) -> Option<&'a str> {
    let prev = previous.filter(|s| !s.is_empty())?;
    if let Some(matched) = allowed.iter().find(|v| v.eq_ignore_ascii_case(prev)) {
        return Some(matched.as_str());
    }
    let def = default_effort.filter(|s| !s.is_empty())?;
    allowed
        .iter()
        .find(|v| v.eq_ignore_ascii_case(def))
        .map(String::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn model_family_shared_fixture_matrix() {
        let raw = include_str!("../../../../../tests/fixtures/model_family_fallback.json");
        let root: Value = serde_json::from_str(raw).expect("valid fixture json");

        let match_cases = root["match_cases"].as_array().expect("match_cases array");
        assert!(match_cases.len() >= 20);
        for case in match_cases {
            let name = case["name"].as_str().unwrap_or("");
            let retired = case["retired"].as_str().expect("retired string");
            let cand_arr = case["candidates"].as_array().expect("candidates array");
            let candidates: Vec<Candidate<'_>> = cand_arr
                .iter()
                .map(|c| Candidate {
                    id: c["id"].as_str().expect("candidate id"),
                    supports_chat: c["supports_chat"].as_bool().unwrap_or(true),
                })
                .collect();
            let got = match_same_family(retired, &candidates);
            let expected = case["expected"].as_str();
            assert_eq!(got, expected, "match_case failed: {name}");
        }

        let effort_cases = root["effort_cases"].as_array().expect("effort_cases array");
        assert!(effort_cases.len() >= 5);
        for case in effort_cases {
            let name = case["name"].as_str().unwrap_or("");
            let previous = case["previous"].as_str();
            let allowed: Vec<String> = case["allowed"]
                .as_array()
                .expect("allowed array")
                .iter()
                .map(|v| v.as_str().expect("allowed string").to_string())
                .collect();
            let default_effort = case["default_effort"].as_str();
            let got = resolve_effort(previous, &allowed, default_effort);
            let expected = case["expected"].as_str();
            assert_eq!(got, expected, "effort_case failed: {name}");
        }
    }
}
