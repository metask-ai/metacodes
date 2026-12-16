use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::dialog::Dialog;
use metacodes_tui::app::dialog::DialogOutcome;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::AskOption;
use metacodes_tui::kernel::event::AskQuestion;

fn opt(label: &str, preview: &str) -> AskOption {
    AskOption {
        label: label.into(),
        description: String::new(),
        preview: preview.into(),
    }
}

fn question(multi: bool, labels: &[&str]) -> AskQuestion {
    AskQuestion {
        question: "Pick".into(),
        header: "Pick".into(),
        multi,
        options: labels.iter().map(|l| opt(l, "")).collect(),
    }
}

fn press(d: &mut Dialog, code: KeyCode) -> DialogOutcome {
    d.handle_key(KeyEvent::new(code, KeyModifiers::NONE), 100, 40)
}

fn type_text(d: &mut Dialog, text: &str) {
    for c in text.chars() {
        press(d, KeyCode::Char(c));
    }
}

fn answers(outcome: DialogOutcome) -> Vec<Vec<String>> {
    match outcome {
        DialogOutcome::Done(UiResponse::Answers(values)) => values,
        other => panic!("expected answers, got {other:?}"),
    }
}

#[test]
fn checked_options_survive_paging_to_submit() {
    let questions = vec![
        question(true, &["A", "B", "C"]),
        question(false, &["X", "Y"]),
    ];
    let mut d = Dialog::new(UiRequest::AskQuestion(questions), false);
    press(&mut d, KeyCode::Char(' '));
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Char(' '));
    press(&mut d, KeyCode::Right);
    press(&mut d, KeyCode::Enter);
    let out = press(&mut d, KeyCode::Enter);
    assert_eq!(
        answers(out),
        vec![
            vec!["A".to_string(), "C".to_string()],
            vec!["X".to_string()]
        ]
    );
}

#[test]
fn number_keys_check_options_for_the_answer_too() {
    let questions = vec![
        question(true, &["A", "B", "C"]),
        question(false, &["X", "Y"]),
    ];
    let mut d = Dialog::new(UiRequest::AskQuestion(questions), false);
    press(&mut d, KeyCode::Char('2'));
    press(&mut d, KeyCode::Right);
    press(&mut d, KeyCode::Enter);
    let out = press(&mut d, KeyCode::Enter);
    assert_eq!(
        answers(out),
        vec![vec!["B".to_string()], vec!["X".to_string()]]
    );
}

#[test]
fn multi_select_keeps_checked_options_and_typed_text_together() {
    let mut d = Dialog::new(
        UiRequest::AskQuestion(vec![question(true, &["A", "B"])]),
        false,
    );
    press(&mut d, KeyCode::Char(' '));
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Down);
    type_text(&mut d, "zz");
    let out = press(&mut d, KeyCode::Enter);
    assert_eq!(answers(out), vec![vec!["A".to_string(), "zz".to_string()]]);
}

#[test]
fn a_note_is_sent_with_the_chosen_option() {
    let questions = vec![AskQuestion {
        question: "Pick".into(),
        header: "Pick".into(),
        multi: false,
        options: vec![opt("A", "design a"), opt("B", "")],
    }];
    let mut d = Dialog::new(UiRequest::AskQuestion(questions), false);
    press(&mut d, KeyCode::Char('n'));
    type_text(&mut d, "hi");
    press(&mut d, KeyCode::Enter);
    let out = press(&mut d, KeyCode::Enter);
    assert_eq!(answers(out), vec![vec!["A\nNotes: hi".to_string()]]);
}

#[test]
fn a_typed_other_answer_is_kept_when_paging_away_without_enter() {
    let questions = vec![question(false, &["A", "B"]), question(false, &["A", "B"])];
    let mut d = Dialog::new(UiRequest::AskQuestion(questions), false);
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Down);
    type_text(&mut d, "zz");
    press(&mut d, KeyCode::Right);
    press(&mut d, KeyCode::Enter);
    let out = press(&mut d, KeyCode::Enter);
    assert_eq!(
        answers(out),
        vec![vec!["zz".to_string()], vec!["A".to_string()]]
    );
}

#[test]
fn typed_text_in_a_multi_select_counts_as_answered_without_enter() {
    let questions = vec![question(true, &["A", "B"]), question(false, &["X"])];
    let mut d = Dialog::new(UiRequest::AskQuestion(questions), false);
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Down);
    type_text(&mut d, "zz");
    press(&mut d, KeyCode::Right);
    press(&mut d, KeyCode::Enter);
    match &d {
        Dialog::Ask(ask) => assert!(ask.all_answered()),
        other => panic!("{other:?}"),
    }
}
