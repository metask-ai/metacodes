use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use serde_json::Value;

pub fn update_selected_model_if_matches(
    auth_path: &Path,
    expected_old: &str,
    new_model: &str,
    new_effort: Option<&str>,
) -> Result<bool, String> {
    let target = fs::canonicalize(auth_path).unwrap_or_else(|_| auth_path.to_path_buf());
    if !target.exists() {
        return Ok(false);
    }
    let _lock = super::config_store::acquire(&target)?;
    let raw = match fs::read_to_string(&target) {
        Ok(text) => text,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(format!("{:?}", err.kind())),
    };
    let mut doc = match serde_json::from_str::<Value>(&raw) {
        Ok(Value::Object(map)) => map,
        _ => return Err("InvalidDocument".into()),
    };
    if doc.get("selected_model").and_then(Value::as_str) != Some(expected_old) {
        return Ok(false);
    }
    doc.insert(
        "selected_model".into(),
        Value::String(new_model.to_string()),
    );
    match new_effort.filter(|s| !s.is_empty()) {
        Some(effort) => {
            doc.insert(
                "reasoning_effort".into(),
                Value::String(effort.to_string()),
            );
        }
        None => {
            doc.remove("reasoning_effort");
        }
    }
    let text = serde_json::to_string_pretty(&Value::Object(doc)).map_err(|e| e.to_string())?;
    super::config_store::write_private(&target, &format!("{text}\n"))
        .map_err(|e| format!("{:?}", e.kind()))?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn updates_selected_model_atomically_preserving_unknown_fields_and_cas() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("auth.json");
        let initial = json!({
            "selected_model": "DeepSeek-V4.1-Flash-1017",
            "reasoning_effort": "xhigh",
            "custom_flag": true,
            "extra_nested": { "keep": 42 }
        });
        fs::write(&path, serde_json::to_string_pretty(&initial).unwrap()).unwrap();

        let mismatch = update_selected_model_if_matches(
            &path,
            "some-other-model",
            "DeepSeek-V4.1-Flash-1214",
            Some("high"),
        )
        .expect("cas mismatch ok");
        assert!(!mismatch);
        let unchanged: Value =
            serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(unchanged["selected_model"], "DeepSeek-V4.1-Flash-1017");
        assert_eq!(unchanged["reasoning_effort"], "xhigh");

        let updated = update_selected_model_if_matches(
            &path,
            "DeepSeek-V4.1-Flash-1017",
            "DeepSeek-V4.1-Flash-1214",
            Some("medium"),
        )
        .expect("update ok");
        assert!(updated);
        let after: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(after["selected_model"], "DeepSeek-V4.1-Flash-1214");
        assert_eq!(after["reasoning_effort"], "medium");
        assert_eq!(after["custom_flag"], true);
        assert_eq!(after["extra_nested"]["keep"], 42);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        let cleared = update_selected_model_if_matches(
            &path,
            "DeepSeek-V4.1-Flash-1214",
            "DeepSeek-V4.1-Flash-0105",
            None,
        )
        .expect("clear effort ok");
        assert!(cleared);
        let after_clear: Value =
            serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(after_clear["selected_model"], "DeepSeek-V4.1-Flash-0105");
        assert!(after_clear.get("reasoning_effort").is_none());
        assert_eq!(after_clear["custom_flag"], true);
    }

    #[cfg(unix)]
    #[test]
    fn updates_through_symlink_without_replacing_the_link() {
        let dir = tempfile::tempdir().expect("tempdir");
        let real_path = dir.path().join("real-auth.json");
        let link_path = dir.path().join("auth.json");
        fs::write(
            &real_path,
            r#"{"selected_model":"claude-haiku-4-5-20251001","keep":1}"#,
        )
        .unwrap();
        std::os::unix::fs::symlink(&real_path, &link_path).unwrap();

        let updated = update_selected_model_if_matches(
            &link_path,
            "claude-haiku-4-5-20251001",
            "claude-haiku-4-5",
            None,
        )
        .expect("symlink update");
        assert!(updated);
        assert!(fs::symlink_metadata(&link_path).unwrap().file_type().is_symlink());
        let after: Value =
            serde_json::from_str(&fs::read_to_string(&real_path).unwrap()).unwrap();
        assert_eq!(after["selected_model"], "claude-haiku-4-5");
        assert_eq!(after["keep"], 1);
    }
}
