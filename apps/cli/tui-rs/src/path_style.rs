#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PathStyle {
    windows: bool,
}

impl PathStyle {
    pub const HOST: PathStyle = PathStyle {
        windows: cfg!(windows),
    };

    pub const fn new(windows: bool) -> Self {
        PathStyle { windows }
    }

    pub fn is_windows(self) -> bool {
        self.windows
    }

    pub fn is_separator(self, c: char) -> bool {
        c == '/' || (self.windows && c == '\\')
    }

    pub fn trim_trailing(self, path: &str) -> &str {
        let trimmed = path.trim_end_matches(|c: char| self.is_separator(c));
        if trimmed.is_empty() {
            return if path.is_empty() { "/" } else { &path[..1] };
        }
        if self.windows && is_drive(trimmed) && trimmed.len() < path.len() {
            return &path[..3];
        }
        trimmed
    }

    pub fn is_root(self, path: &str) -> bool {
        match path.as_bytes() {
            [c] => self.is_separator(*c as char),
            [d, b':', c] => {
                self.windows && d.is_ascii_alphabetic() && self.is_separator(*c as char)
            }
            _ => false,
        }
    }

    pub fn file_name(self, path: &str) -> &str {
        path.rsplit(|c: char| self.is_separator(c))
            .next()
            .unwrap_or(path)
    }

    pub fn windows_tilde_rest(self, path: &str) -> Option<&str> {
        path.strip_prefix("~\\").filter(|_| self.windows)
    }

    pub fn last_separator(self, path: &str) -> Option<usize> {
        path.rfind(|c: char| self.is_separator(c))
    }
}

fn is_drive(path: &str) -> bool {
    matches!(path.as_bytes(), [d, b':'] if d.is_ascii_alphabetic())
}
