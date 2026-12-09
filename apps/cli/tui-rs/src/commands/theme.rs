use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::view::theme::Theme;
use crate::view::theme::Variant;

pub const COMMAND: Command = Command {
    name: "theme",
    description: "Show or switch the color theme",
    takes_args: true,
    run,
    during_reply: super::now,
};

pub const AVAILABLE: &str = "auto, dark, light, mono";

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        state.push_result(&format!(
            "Theme: {}\nAvailable: {AVAILABLE} · /theme <name> to switch",
            state.theme.variant.name()
        ));
        return vec![Effect::Redraw];
    }
    let Some(variant) = Variant::parse(args) else {
        state.push_result(&format!("Unknown theme '{args}'. Available: {AVAILABLE}"));
        return vec![Effect::Redraw];
    };
    state.theme = Theme::new(variant, crate::view::color::capability());
    state.push_result(&format!("Theme set to {}", variant.name()));
    let mut fx = vec![Effect::ClearAndRedraw];
    if let Some(root) = state.state_root.clone() {
        fx.push(Effect::SaveTheme { root, variant });
    }
    fx
}
