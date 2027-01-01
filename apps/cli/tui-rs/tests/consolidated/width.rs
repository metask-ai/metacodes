use unicode_width::UnicodeWidthChar;

const COMMON_SCRIPT_WIDTHS: [(u32, u32, usize); 43] = [
    (0x0020, 0x007E, 1),
    (0x0300, 0x036F, 0),
    (0x3041, 0x3096, 2),
    (0x30A1, 0x30FA, 2),
    (0x4E00, 0x9FFF, 2),
    (0xAC00, 0xD7A3, 2),
    (0xFF01, 0xFF60, 2),
    (0x1F300, 0x1F320, 2),
    (0x1F321, 0x1F32C, 1),
    (0x1F32D, 0x1F335, 2),
    (0x1F336, 0x1F336, 1),
    (0x1F337, 0x1F37C, 2),
    (0x1F37D, 0x1F37D, 1),
    (0x1F37E, 0x1F393, 2),
    (0x1F394, 0x1F39F, 1),
    (0x1F3A0, 0x1F3CA, 2),
    (0x1F3CB, 0x1F3CE, 1),
    (0x1F3CF, 0x1F3D3, 2),
    (0x1F3D4, 0x1F3DF, 1),
    (0x1F3E0, 0x1F3F0, 2),
    (0x1F3F1, 0x1F3F3, 1),
    (0x1F3F4, 0x1F3F4, 2),
    (0x1F3F5, 0x1F3F7, 1),
    (0x1F3F8, 0x1F43E, 2),
    (0x1F43F, 0x1F43F, 1),
    (0x1F440, 0x1F440, 2),
    (0x1F441, 0x1F441, 1),
    (0x1F442, 0x1F4FC, 2),
    (0x1F4FD, 0x1F4FE, 1),
    (0x1F4FF, 0x1F53D, 2),
    (0x1F53E, 0x1F54A, 1),
    (0x1F54B, 0x1F54E, 2),
    (0x1F54F, 0x1F54F, 1),
    (0x1F550, 0x1F567, 2),
    (0x1F568, 0x1F579, 1),
    (0x1F57A, 0x1F57A, 2),
    (0x1F57B, 0x1F594, 1),
    (0x1F595, 0x1F596, 2),
    (0x1F597, 0x1F5A3, 1),
    (0x1F5A4, 0x1F5A4, 2),
    (0x1F5A5, 0x1F5FA, 1),
    (0x1F5FB, 0x1F5FF, 2),
    (0x1F600, 0x1F64F, 2),
];

#[test]
fn char_widths_for_common_scripts_match_the_pinned_vectors() {
    let mut diffs = Vec::new();
    for &(lo, hi, want) in &COMMON_SCRIPT_WIDTHS {
        for cp in lo..=hi {
            let Some(c) = char::from_u32(cp) else {
                continue;
            };
            let got = c.width().unwrap_or(0);
            if got != want {
                diffs.push(format!("U+{cp:04X} rust={got} want={want}"));
            }
        }
    }
    assert!(diffs.is_empty(), "{diffs:#?}");
    for c in ['\u{0}', '\u{1b}', '\u{7f}'] {
        assert_eq!(c.width().unwrap_or(0), 0);
    }
}
