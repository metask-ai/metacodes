#[path = "../../agentcore-sys/src/link_mode.rs"]
mod link_mode;

use std::env::VarError;
use std::ffi::OsString;

use link_mode::LinkMode;
use link_mode::parse_link_mode;

#[test]
fn link_mode_defaults_to_static_when_unset_empty_or_static() {
    assert_eq!(
        parse_link_mode(Err(VarError::NotPresent)),
        Ok(LinkMode::Static)
    );
    assert_eq!(parse_link_mode(Ok(String::new())), Ok(LinkMode::Static));
    assert_eq!(
        parse_link_mode(Ok("static".to_string())),
        Ok(LinkMode::Static)
    );
}

#[test]
fn link_mode_accepts_external() {
    assert_eq!(
        parse_link_mode(Ok("external".to_string())),
        Ok(LinkMode::External)
    );
}

#[test]
fn link_mode_rejects_unknown_and_non_utf8_values() {
    let bogus = parse_link_mode(Ok("bogus".to_string())).unwrap_err();
    assert!(bogus.contains("invalid METASK_AGENTCORE_LINK value 'bogus'"));
    let non_utf8 = parse_link_mode(Err(VarError::NotUnicode(OsString::from("bad")))).unwrap_err();
    assert!(non_utf8.contains("invalid non-UTF-8 METASK_AGENTCORE_LINK value"));
}
