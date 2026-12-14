const std = @import("std");
const control_plane = @import("metacodes-internal").provider.control_plane;
const controls_mod = @import("metacodes-internal").provider.controls;
const selection_mod = @import("metacodes-internal").provider.selection;
const ids = @import("metacodes-internal").provider.ids;

const OfferSummary = control_plane.OfferSummary;
const Slug = ids.Slug;
const OfferId = ids.OfferId;
const Scope = selection_mod.Scope;

const ListPage = control_plane.ListPage;
/// Room for a provider's display name in its heading.
pub const MAX_PROVIDER_NAME: usize = 64;

/// Where a provider gets its credential, as the setup stage shows it (#488).
/// The host derives it from the provider's profile.
pub const Setup = struct {
    provider: Slug,
    /// The variable its key is read from (the canonical alias, else the
    /// first), borrowed from the provider registry. Null: it declares none.
    variable: ?[]const u8 = null,
    /// Signing in with `/login` is the way in (Metask).
    sign_in: bool = false,
};

/// What a provider's heading says, as the host found it when it judged the
/// offers ready: the provider's name and where the credential a commit would
/// use comes from. Copied: a catalog refresh may free what it was read from.
pub const ProviderNote = struct {
    provider: Slug,
    name_buffer: [MAX_PROVIDER_NAME]u8 = undefined,
    name_len: usize = 0,
    origin: Origin = .unknown,

    pub const Origin = enum {
        unknown,
        /// The provider's own sign-in (the Metask session, a provider OAuth).
        signed_in,
        /// A key signed in by other means (`METASK_API_KEY`, a key in
        /// `auth.json`).
        key,
        /// `<state root>/.env`.
        local_config,
        /// A variable exported in the shell.
        environment,
        /// A key `/login <provider>` stored.
        saved_key,
        /// `--api-key`.
        flag,
    };

    pub fn init(provider: Slug, display_name: []const u8, origin: Origin) ProviderNote {
        var note = ProviderNote{ .provider = provider, .origin = origin };
        const len = @min(display_name.len, MAX_PROVIDER_NAME);
        @memcpy(note.name_buffer[0..len], display_name[0..len]);
        note.name_len = len;
        return note;
    }

    pub fn name(self: *const ProviderNote) []const u8 {
        return self.name_buffer[0..self.name_len];
    }
};

pub const ListNote = struct {
    provider: Slug,
    name_buffer: [MAX_PROVIDER_NAME]u8 = undefined,
    name_len: usize = 0,
    state: State,

    pub const State = union(enum) {
        downloading: u64,
        failed: Failure,
    };

    pub const Failure = enum {
        connection,
        interrupted,
        refused,
        busy,
        server_error,
        not_a_list,
        too_large,
        stalled,
        other,
    };

    pub fn init(provider: Slug, display_name: []const u8, state: State) ListNote {
        var note = ListNote{ .provider = provider, .state = state };
        const len = @min(display_name.len, MAX_PROVIDER_NAME);
        @memcpy(note.name_buffer[0..len], display_name[0..len]);
        note.name_len = len;
        return note;
    }

    pub fn name(self: *const ListNote) []const u8 {
        return self.name_buffer[0..self.name_len];
    }
};

pub const Commit = struct {
    offer_id: OfferId,
    offer_revision: ids.OfferRevision,
    controls: controls_mod.ControlValues = .{},
    scope: Scope,

    pub fn init(id: []const u8, revision: ids.OfferRevision, scope: Scope) !Commit {
        return .{ .offer_id = try OfferId.parse(id), .offer_revision = revision, .scope = scope };
    }

    pub fn setControl(self: *Commit, id: []const u8, value: []const u8) !void {
        try self.controls.set(id, try controls_mod.Value.fromText(value));
    }
};

pub const CommitResult = union(enum) {
    committed: Applied,
    rejected: Refusal,
    conflict,

    pub const Applied = struct {
        scope: Scope,
        save_failure: ?SaveFailure = null,
    };

    pub const SaveFailure = struct {
        target: enum { session, default, resume_override },
        reason: anyerror,
    };

    pub const Refusal = enum { route_gone, no_match, policy, controls };
};

pub const ModelListing = struct {
    page: std.ArrayList(OfferSummary) = .empty,
    /// Borrows `page`. Null when the kernel could not list the catalog.
    listed: ?ListPage = null,
    current: ?OfferId = null,
    /// Per offer of `page`: a commit could bind it now (#488).
    ready: std.ArrayList(bool) = .empty,
    /// What each provider with a ready offer says in its heading: its
    /// name, and where the credential a commit would use comes from.
    notes: std.ArrayList(ProviderNote) = .empty,

    pub fn deinit(listing: *ModelListing, allocator: std.mem.Allocator) void {
        listing.page.deinit(allocator);
        listing.ready.deinit(allocator);
        listing.notes.deinit(allocator);
    }
};
