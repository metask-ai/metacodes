pub const RELEASE_ENV: &str = "METACODES_TUI_RELEASE";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct AbiFeatures {
    pub sessions_dir: bool,
    pub auto_title: bool,
    pub rename_session: bool,
}

impl AbiFeatures {
    pub fn probe(raw_src: &str, lib_src: &str) -> Self {
        Self {
            sessions_dir: raw_src.contains("pub sessions_dir:"),
            auto_title: raw_src.contains("pub auto_title_code:")
                && raw_src.contains("METASK_AGENTCORE_AUTO_TITLE_ON"),
            rename_session: lib_src.matches("fn rename_session(").count() >= 2,
        }
    }

    pub fn release_gap(self) -> Option<String> {
        let mut missing = Vec::new();
        if !self.sessions_dir {
            missing.push("sessions_dir");
        }
        if !self.auto_title {
            missing.push("auto_title_code");
        }
        if !self.rename_session {
            missing.push("rename_session");
        }
        if missing.is_empty() {
            return None;
        }
        Some(format!(
            "a release build of metacodes-tui needs an AgentCore bundle with ABI revision 37 or newer; this bundle lacks {}",
            missing.join(", ")
        ))
    }
}
