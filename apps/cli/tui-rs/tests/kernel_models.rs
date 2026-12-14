#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::model_picker::Picker;
use metacodes_tui::app::model_picker::parse_offers;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::view;

#[test]
fn the_picker_reads_the_catalog_through_list_offers() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("unused".into())]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let json = kernel.model_offers().expect("list_offers answers");
        let value: serde_json::Value = serde_json::from_str(&json).expect("json");
        assert!(value["offers"].is_array(), "{json}");
        let offers = parse_offers(&json);
        assert_eq!(offers.len(), value["offers"].as_array().unwrap().len());
        assert!(!offers.is_empty(), "the built-in catalog lists models");
        let walked = offers
            .iter()
            .find_map(|o| metacodes_tui::app::model_picker::first_enumeration(&o.controls))
            .expect("some offer has a reasoning control");
        assert_eq!(walked.id, "reasoning_effort");
        assert!(walked.values.iter().any(|v| v == "high"));
        let mut picker = Picker::open(None, None);
        picker.adopt(Ok(offers));
        let lines = view::model_picker::lines(&picker, 80, false);
        assert!(!lines.is_empty());
        for line in &lines {
            let text: String = line.spans.iter().map(|s| s.content.as_ref()).collect();
            assert!(
                unicode_width::UnicodeWidthStr::width(text.as_str()) <= 79,
                "{text}"
            );
            assert!(
                !text.contains(" routes") && !text.contains("billed to"),
                "{text}"
            );
        }
        let commit = metacodes_tui::app::model_picker::Commit {
            offer_id: "x".into(),
            revision: 0,
            display_name: "x".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: metacodes_tui::app::model_picker::Scope::Session,
            via: None,
        };
        assert_eq!(kernel.select_offer(&commit), Err("Unsupported".into()));
    });
}
