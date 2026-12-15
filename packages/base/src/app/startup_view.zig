pub const provider_variable = "METACODES_PROVIDER";
pub const preset_variable = "METACODES_PRESET";

pub const EnvState = enum {
    /// The host has no state root, so there is no file.
    no_state_root,
    absent,
    read,
    /// It exists but could not be opened or read.
    unreadable,
    /// A directory, a FIFO, a socket: never opened for reading.
    not_a_file,
    /// Larger than `max_file_bytes`.
    too_large,
};

pub const Choice = union(enum) {
    /// Neither `METACODES_PROVIDER` nor any provider's key.
    none,
    /// `METACODES_PROVIDER` (`named`), or the one provider whose key the file
    /// holds. `name` is a provider id or alias, as `--provider` takes.
    provider: struct { name: []const u8, named: bool },
    /// Keys of several providers and no `METACODES_PROVIDER`: their ids.
    several: []const []const u8,
};

/// How many levels there are; `login status` says "Level N of `levels`".
pub const levels: u8 = 7;

/// A preset a level names (#489), judged against config.json.
pub const Preset = union(enum) {
    /// The level names none.
    none,
    /// config.json defines it.
    found: Found,
    /// config.json does not define it, or cannot be read: the level decides
    /// nothing, and the start says so. The name.
    unknown: []const u8,

    pub const Found = struct {
        name: []const u8,
        /// Its route (`House relay · relay-model`) and that route's provider
        /// id, when it resolves; `login status` shows them. Null otherwise,
        /// and then the start reports why it does not resolve.
        label: ?[]const u8 = null,
        provider: ?[]const u8 = null,
    };
};

/// Level 4, judged before it is applied (#485).
pub const StoredDefault = union(enum) {
    /// No `global_selection` is stored.
    none,
    /// config.json cannot be read: the start says so when it consults it,
    /// and the levels below decide.
    unreadable,
    /// Stored, and its provider has a credential (or its route cannot be
    /// built, which the start reports as it always has). See `Usable`.
    usable: Usable,
    /// Stored, but its provider has no credential: passed over. Its name.
    lacks_credential: []const u8,
    unresolved: []const u8,
    unavailable: Unavailable,

    pub const Unavailable = struct {
        pin: []const u8,
        why: []const u8,
        sign_in_again: ?SignIn = null,
    };

    /// A `usable` default: its name (`DeepSeek · deepseek-v4-pro`) and the id
    /// of its provider, both null when its route cannot be built. The provider's key
    /// is its own credential, so `login status` does not list that key as a
    /// shell key that chooses no provider.
    pub const Usable = struct {
        label: ?[]const u8 = null,
        provider: ?[]const u8 = null,
    };

    /// Whether the start consults it (`applyStoredSelection`).
    pub fn consulted(self: StoredDefault) bool {
        return self == .usable or self == .unreadable or self == .unresolved;
    }
};

pub const SignIn = enum {
    metask,
    openrouter,

    pub fn slashCommand(self: SignIn) []const u8 {
        return switch (self) {
            .metask => "/login",
            .openrouter => "/login openrouter",
        };
    }

    pub fn loginArguments(self: SignIn) []const u8 {
        return switch (self) {
            .metask => "",
            .openrouter => " --provider openrouter",
        };
    }
};

pub const Facts = struct {
    /// Level 1: a provider or an offer named by a flag or the environment.
    named: bool,
    /// Level 2: `--preset`, else `METACODES_PRESET` in the environment.
    preset: Preset = .none,
    /// Level 3: the preset the working directory remembers.
    directory_preset: Preset = .none,
    /// Level 4; `.none` when a level above decides, which is not judged
    /// then.
    stored_default: StoredDefault,
    /// Level 5, the historical path: a key that signs Metask in, or a login
    /// stored in `auth.json` (one that cannot be read counts, so the start
    /// says why rather than quietly using another provider).
    metask_key: bool,
    /// Level 5: the historical path was asked for (`--api-key`, or
    /// `METASK_API_KEY` under `api_key_first`), by a variable that is set
    /// even if empty. The session is not used then; the file's provider is.
    metask_key_requested: bool,
    /// Level 5: the Metask session (`oauth/metask.json`), which the browser
    /// sign-in and the device code store.
    metask_session: bool,
    /// Level 6: `METACODES_PRESET` in `.env`, which comes before the
    /// provider the file configures.
    local_preset: Preset = .none,
    /// Level 6.
    local: Choice,
    global_default: bool = true,
    metask_key_handed: bool = false,

    /// Whether a level above the stored default decides: the start judges
    /// that default only otherwise.
    pub fn decidedAboveDefault(self: Facts) bool {
        return self.named or self.preset == .found or self.directory_preset == .found;
    }
};

pub const Decision = enum {
    named,
    preset,
    directory_preset,
    stored_default,
    metask_key,
    metask_session,
    local_preset,
    local_provider,
    /// The file holds keys of several providers and names none: nothing is
    /// chosen, and the start lists them.
    local_unchosen,
    nothing,
    directory_unchosen,

    /// The level that decided, 1 to `levels`. A file that names no provider
    /// among several decided nothing: the last level.
    pub fn level(self: Decision) u8 {
        return switch (self) {
            .named => 1,
            .preset => 2,
            .directory_preset => 3,
            .stored_default => 4,
            .metask_key, .metask_session => 5,
            .local_preset, .local_provider => 6,
            .local_unchosen, .nothing, .directory_unchosen => 7,
        };
    }

    /// Whether a preset decided (levels 2, 3, or `.env`'s at 6).
    pub fn byPreset(self: Decision) bool {
        return self == .preset or self == .directory_preset or self == .local_preset;
    }
};

pub const PinOutlook = union(enum) {
    kept: []const u8,
    looks_up: LookUp,
    unavailable,

    pub const LookUp = struct { metask: bool, openrouter: bool };
};

pub const KeyEnv = struct { name: []const u8, kind: []const u8, set: bool };

pub const KeySource = struct {
    name: []const u8,
    local: bool,
};

pub const KeySources = struct {
    id: []const u8,
    display_name: []const u8,
    key: struct { env: []const KeyEnv },
};

pub const Login = struct {
    session: bool,
    unreadable: bool,
    browser: bool,
    shell_key: bool,
    stored_key: bool,
};

pub const MetaskKey = enum { descriptor, unreadable, browser, shell, local, stored };

pub const Preview = struct {
    facts: Facts,
    decision: Decision,
    pin_outlook: ?PinOutlook,
    preset: ?Preset.Found,
    directory: []const u8,
    config_path: []const u8,
    unreadable: ?[]const u8,
    defined: []const []const u8,
    provider_profile: ?[]const u8,
    chosen_provider: ?[]const u8,
    model: ?[]const u8,
    oauth_first: bool,
    metask_key: ?MetaskKey,
    local_metask_key: bool,
    file_has_metask_key: bool,
    file_names_provider: bool,
    env_path: []const u8,
    env_state: EnvState,
    accepted: []const []const u8,
    ignored: []const []const u8,
};
