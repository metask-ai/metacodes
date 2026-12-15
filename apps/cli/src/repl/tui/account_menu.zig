const catalog = @import("metacodes-base").app.account_catalog;
const complete = @import("../complete.zig");

pub fn Page(comptime Row: type) type {
    return struct {
        total: usize,
        loading: bool,
        selected: usize,
        window: complete.MenuWindow,
        rows: [complete.MODEL_MENU_MAX_ROWS]Row = undefined,

        pub fn read(source: catalog.Source, selected: usize) @This() {
            const keys = Row == catalog.Key;
            const status = source.status(source.ctx, if (keys) .keys else .models);
            const index = @min(selected, status.count -| 1);
            var page: @This() = .{
                .total = status.count,
                .loading = status.count == 0 and status.loading,
                .selected = index,
                .window = complete.menuWindow(status.count, index, complete.MODEL_MENU_MAX_ROWS),
            };
            const row = if (keys) source.key else source.model;
            for (page.window.top..page.window.end, 0..) |item, i| page.rows[i] = row(source.ctx, item);
            return page;
        }
    };
}
