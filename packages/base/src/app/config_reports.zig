pub const Problems = struct {
    hooks: usize = 0,
    skills: usize = 0,
    agents: usize = 0,

    pub fn total(self: Problems) usize {
        return self.hooks + self.skills + self.agents;
    }
};

pub const Doctor = struct {
    problems: Problems,
    transcript: bool,
    background_jobs: bool,
    permission_rules: usize,
};

pub const Banner = struct {
    problems: Problems,
    model_line: []const u8,
    cwd: []const u8,
    kg_unavailable: ?[]const u8,
};

pub const Status = struct {
    model: []const u8,
    binding: ?Binding,
    skill_count: usize,

    pub const Binding = struct {
        provider: ?Provider,
        credential: []const u8,
        reasoning: ?[]const u8,
    };

    pub const Provider = struct {
        name: []const u8,
        channel: []const u8,
        protocol: []const u8,
        endpoint: []const u8,
    };
};

pub const Section = enum { hooks, skills, agents };
pub const Report = union(Section) {
    hooks: Hooks,
    skills: Skills,
    agents: Agents,
};

pub const Hooks = struct {
    pub const Command = struct {
        matcher: ?[]const u8,
        text: ?[]const u8,
        timeout_ms: ?u32 = null,
    };
    pub const Group = struct { name: []const u8, commands: []const Command };
    pub const Problem = struct { source: []const u8, location: []const u8, message: []const u8 };

    event_list: []const u8,
    groups: ?[]const Group,
    problems: []const Problem,
};

pub const Agents = struct {
    pub const Agent = struct {
        name: []const u8,
        origin: []const u8,
        description: []const u8,
        missing_description: bool,
        tools: []const []const u8,
        disallowed_tools: []const []const u8,
        model: []const u8,
        permission_mode: ?[]const u8,
        mode_disabled: bool,
        preload_skills: []const []const u8,
        source_path: []const u8,
    };
    pub const Failure = struct { path: []const u8, reason: []const u8 };

    entries: []const Agent,
    failures: []const Failure,
};

pub const Skills = struct {
    pub const Skill = struct {
        invocation_name: []const u8,
        source_scope: enum { enterprise, personal, project, plugin },
        disable_model_invocation: bool,
        user_invocable: bool,
        override: ?[]const u8,
        description: []const u8,
        description_source: enum { frontmatter, body_first_line, missing },
        blank_description: bool,
        blank_name: bool,
        directory: []const u8,
    };
    pub const Issue = struct { invocation_name: ?[]const u8, code: []const u8, reason: ?[]const u8 };
    pub const Skipped = struct { root: []const u8, reason: enum { unreadable, scan_limit } };
    pub const Catalog = struct {
        skills: []const Skill,
        issues: []const Issue,
        skipped_sources: []const Skipped,
    };

    state_root: []const u8,
    catalog: ?Catalog,
};
