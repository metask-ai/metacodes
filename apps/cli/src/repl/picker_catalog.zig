const offers = @import("metacodes-base").app.model_offers;

pub const model = @import("model_picker.zig").ModelPicker(offers);
