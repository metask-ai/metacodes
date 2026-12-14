const catalog = @import("metacodes-runner").model_listing;
pub const model = @import("model_picker.zig").ModelPicker(catalog);

pub fn publish(picker: *model.Picker, listing: *const catalog.ModelListing) !void {
    const listed = listing.listed orelse return picker.markFailed();
    try picker.adopt(listed, listing.current);
    try picker.setReadiness(listing.ready.items, listing.notes.items);
}
