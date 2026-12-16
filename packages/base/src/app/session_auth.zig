const Slug = @import("model_offers.zig").Slug;
const Effort = @import("../util/reasoning_effort.zig").ReasoningEffort;

pub const Session = struct {
    ctx: *anyopaque,
    state_root: []const u8,
    key_overrides: @import("provider_keys.zig").Overrides,
    refresh_listing: *const fn (*anyopaque, Listing) anyerror!void,
    signed_in: *const fn (*anyopaque, Login) Adoption,
    bind_metask: *const fn (*anyopaque, MetaskChoice) anyerror!void,
    finish_metask: *const fn (*anyopaque, bool) []const u8,
    on_metask_sign_in: *const fn (*anyopaque) bool,
    stored_sign_in: *const fn (*anyopaque) StoredSignIn,
    metask_signed_out: *const fn (*anyopaque, bool) anyerror!MetaskChange,
    provider_signed_out: *const fn (*anyopaque, []const u8, Removed) anyerror!ProviderChange,
};

pub const Listing = struct {
    background: bool,
    label: []const u8,
    downloading: *const fn ([]const u8) void,
};

pub const Login = union(enum) { provider: []const u8, metask };
pub const Adoption = enum { kept, rebound, other_gateway };

pub const MetaskChoice = struct {
    gateway: []const u8,
    model: []const u8,
    effort: ?Effort,
    models_json: []const u8,
};

pub const StoredSignIn = union(enum) {
    missing_credential,
    inactive,
    active: struct { model: []const u8, effort: ?Effort },
};

pub const Removed = struct { key: bool, sign_in: bool };

pub const ProviderChange = struct {
    unbound: bool = false,
    local_variable: ?[]const u8 = null,
    shell_variable: ?[]const u8 = null,
};

pub const MetaskChange = struct {
    key_in_shell: bool,
    key_in_local_config: bool,
    session: union(enum) {
        kept,
        unbound,
        missing_key: MissingKey,
        switched: struct {
            preset: ?[]const u8,
            name: []const u8,
            origin: ?[]const u8,
            model: []const u8,
        },
    },
};

pub const MissingKey = struct {
    preset: ?[]const u8,
    name: []const u8,
    provider: Slug,
    variable: ?[]const u8,
    login: bool,
};
