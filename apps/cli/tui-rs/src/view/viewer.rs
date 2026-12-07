use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::text::Line;

use super::theme;
use crate::app::viewer::FOOTER;
use crate::app::viewer::Viewer;

pub fn render(viewer: &Viewer, area: Rect, buf: &mut Buffer) {
    if area.height == 0 || area.width == 0 {
        return;
    }
    let rows = Viewer::view_rows(area.height);
    let top = viewer.top(area.width, area.height);
    let lines = viewer.doc.visual_lines(area.width);
    for (row, line) in lines.iter().skip(top).take(rows).enumerate() {
        let y = area.y + row as u16;
        let (x, _) = buf.set_stringn(
            area.x,
            y,
            &line.prefix,
            area.width as usize,
            line.prefix_style,
        );
        let used = (x - area.x) as usize;
        buf.set_line(
            x,
            y,
            &Line::from(line.spans.clone()),
            (area.width as usize).saturating_sub(used) as u16,
        );
    }
    if area.height >= 2 {
        let sep = area.bottom() - 2;
        buf.set_stringn(
            area.x,
            sep,
            "─".repeat(area.width as usize),
            area.width as usize,
            theme::dim(),
        );
    }
    buf.set_stringn(
        area.x,
        area.bottom() - 1,
        FOOTER,
        area.width as usize,
        theme::dim(),
    );
}
