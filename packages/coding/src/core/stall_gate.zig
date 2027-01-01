//! Stall gate: in-run zero-information-gain breaker.
//!
//! The kernel bounds a run's safety and resources, but until this gate it had
//! no notion of progress: `max_turns` was the only behavioural backstop. Runs
//! on long-context, flash-class models do not loop by sending malformed calls.
//! They loop by taking steps that return nothing new, such as polling a job
//! that prints nothing, re-running a command and getting identical output, or
//! re-reading something that has not changed. Soft reminders are ignored
//! there: 76% of `[progress update]` nudges went unanswered at 400K–850K
//! context. So this gate does not remind. It stops the run and hands the
//! decision back to the person (design note: doc/STALL_GATE_DESIGN.md).
//!
//!   * sensor: once per executed tool round. Every slot that ran yields a call
//!     key `H(tool, input)` and, unless it failed, an evidence key. A realized
//!     file change is keyed by its action, `H(tool, input)`. Anything else is
//!     keyed by what came back, `H(tool, result)`, with the host's own
//!     bookkeeping left out: BashOutput's `waited_ms` and its poll guard's
//!     `low_yield_polls` and `min_wait_ms`. The round is *progress* when
//!     some evidence key is not in the gate's memory, *stale* when something
//!     ran but nothing is new, and *neutral* when nothing ran (denied,
//!     deferred, suspended). The memory follows what the model can still see.
//!     Each key is anchored to the newest tool_result block that carried it,
//!     and is forgotten once that block leaves the view: compaction moves the
//!     window, or microcompaction or truncation rewrites the block in place.
//!     Forgetting only ever makes a key look new again.
//!   * policy (`State.decide`, Lean `decide`): a run of `stale_rounds`
//!     consecutive stale rounds stops it. So does a shorter run of
//!     `repeat_rounds`, if within it one identical call was made at least
//!     `repeat_calls` times. A progress round resets the stretch, and
//!     `stale_rounds == 0` never fires whatever the thresholds are. At most
//!     `MAX_STALL_DECISIONS` decisions are made per run.
//!   * actuation: enforce mode ends the run with `StopReason.stalled` after the
//!     round's results are committed, so a resumed run sees the evidence. No
//!     text is injected and provider-visible bytes are unchanged. The REPL
//!     prints `renderStopNotice`. Observe mode records the round where an
//!     enforced run would have stopped and changes nothing.
//!   * hosts opt in: `agent_loop.Options.stall_gate` is a host-contract field
//!     like the sibling gates. Interactive hosts enforce by default because a
//!     person can resume. Headless runs, macro runs and embedders leave it
//!     off.
//!
//! What it is not: hash novelty is syntactic. Outputs that differ only by a
//! timestamp, or a job that prints one progress byte per poll, are new results
//! to this gate. Semantic stagnation needs a relation judge, not a hash.
//!
//! Lean mirror: control-plane/lean/MetaCodesControl/StallGate.lean proves
//! `decisions_bounded`, `fresh_rounds_never_fire`, `new_rounds_never_fire`
//! and `stale_stretch_fires`. `maxDecisions`, the default thresholds and the
//! stretch capacity are lockstep-checked against this file by
//! scripts/eval/tests/test_delivery_cadence_constants.py.

const std = @import("std");
const msg = @import("metacodes-kernel").message;
const tools_mod = @import("../tools.zig");
const tool_exec = @import("tool_exec.zig");
const verification_progress = @import("verification_progress.zig");
const delivery_cadence = @import("delivery_cadence.zig");

/// Per-run bound on decisions. Enforce mode stops at the first one; observe
/// mode records only the first, which is the one that would have stopped the
/// run. Lean mirror: `maxDecisions`.
pub const MAX_STALL_DECISIONS: u8 = 1;

/// Stale rounds required by the repeat tier. With `DEFAULT_REPEAT_CALLS` this
/// means one identical call has returned an already-seen answer four rounds in
/// a row, i.e. five identical calls counting the novel first one. A job that
/// must be waited on has `wait_ms` (up to 600 s), and ending the turn lets a
/// job notification wake the run.
pub const DEFAULT_REPEAT_ROUNDS: u32 = 4;
/// Occurrences of one identical call within the stale stretch for the repeat
/// tier.
pub const DEFAULT_REPEAT_CALLS: u32 = 4;
/// Stale rounds that stop the run on their own: eight rounds in which
/// everything that came back had already been seen, or failed.
pub const DEFAULT_STALE_ROUNDS: u32 = 8;

/// Evidence keys remembered at once, least recently touched evicted first.
/// Eviction only forgets, so it errs toward silence.
pub const SEEN_CAPACITY: usize = 512;
/// Calls remembered in the current stale stretch (oldest dropped first). Only
/// the repeat count reads it, so the bound can only lower that count. Lean
/// mirror: `stretchCap`.
pub const STRETCH_CAPACITY: usize = 32;
pub const MAX_TOOL_NAME_BYTES: usize = 64;

pub const Mode = enum { enforce, observe };

/// Host configuration as the CLI spells it. `host_default` enforces where a
/// person can resume the run and is off where nobody can. Declared in
/// `types.zig` so `Config` can name it without importing this file.
pub const Setting = @import("metacodes-ai").types.StallGateSetting;
pub const Host = enum { interactive, headless };

pub fn modeFor(setting: Setting, host: Host) ?Mode {
    return switch (setting) {
        .host_default => switch (host) {
            .interactive => .enforce,
            // Evaluation rollouts run headless and their stop-reason sets are
            // fixed; a person opts in with --stall-gate.
            .headless => null,
        },
        .enforce => .enforce,
        .observe => .observe,
        .off => null,
    };
}

pub const Thresholds = struct {
    repeat_rounds: u32 = DEFAULT_REPEAT_ROUNDS,
    repeat_calls: u32 = DEFAULT_REPEAT_CALLS,
    stale_rounds: u32 = DEFAULT_STALE_ROUNDS,
};

pub const Cause = enum { repeating, stale };
pub const Tag = enum { progress, stale, neutral };

pub const Key = u64;

/// Domain separation: a call, an action and an observation with the same
/// bytes are different facts.
const CALL_DOMAIN = "C";
const ACTION_DOMAIN = "A";
const OBSERVATION_DOMAIN = "O";
const QUERY_OBSERVATION_DOMAIN = "Q";

/// Numeric result fields that describe the host's own handling of a call
/// rather than anything about the world. Their digits are left out of the key;
/// the field names stay in. Without this, every poll of a job that printed
/// nothing would hash differently and the gate could never see a stuck poll:
///   * `waited_ms`: how long BashOutput's long-poll waited;
///   * `low_yield_polls`, `min_wait_ms`: BashOutput's poll guard (#235)
///     counts consecutive low-yield polls and doubles the minimum wait, so
///     both change on every guarded poll even when the job is silent.
/// Everything else BashOutput reports is information about the job, and is
/// the same across polls of a silent job: `returned_on`, `poll_guard.until`,
/// the guard `note` (fixed per mode), byte counters, and
/// `pattern_searched_to` (a byte offset into the output).
const HOST_BOOKKEEPING_FIELDS = [_][]const u8{ "\"waited_ms\":", "\"low_yield_polls\":", "\"min_wait_ms\":" };

fn keyed(domain: []const u8, name: []const u8) std.hash.Wyhash {
    var h = std.hash.Wyhash.init(0);
    h.update(domain);
    h.update(name);
    h.update(&.{0});
    return h;
}

pub fn callKey(name: []const u8, input: []const u8) Key {
    var h = keyed(CALL_DOMAIN, name);
    h.update(input);
    return h.final();
}

/// A realized change is identified by what was done: its acknowledgement
/// carries nothing the model did not choose, and two different edits can
/// return byte-identical acknowledgements.
pub fn actionKey(name: []const u8, input: []const u8) Key {
    var h = keyed(ACTION_DOMAIN, name);
    h.update(input);
    return h.final();
}

fn updateNormalizedObservation(h: *std.hash.Wyhash, content: []const u8) void {
    var rest = content;
    while (rest.len > 0) {
        var at: ?usize = null;
        var field_len: usize = 0;
        for (HOST_BOOKKEEPING_FIELDS) |field| {
            const found = std.mem.indexOf(u8, rest, field) orelse continue;
            if (at == null or found < at.?) {
                at = found;
                field_len = field.len;
            }
        }
        const start = at orelse {
            h.update(rest);
            break;
        };
        var end = start + field_len;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        h.update(rest[0 .. start + field_len]);
        rest = rest[end..];
    }
}

pub fn observationKey(name: []const u8, content: []const u8) Key {
    var h = keyed(OBSERVATION_DOMAIN, name);
    updateNormalizedObservation(&h, content);
    return h.final();
}

fn hashCanonicalLen(h: *std.hash.Wyhash, len: usize) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @intCast(len), .little);
    h.update(&buf);
}

fn hashCanonicalJson(h: *std.hash.Wyhash, value: std.json.Value, depth: u8) bool {
    if (depth > 32) return false;
    switch (value) {
        .null => h.update("n"),
        .bool => |flag| h.update(if (flag) "T" else "F"),
        .integer => |n| {
            h.update("i");
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return false;
            hashCanonicalLen(h, text.len);
            h.update(text);
        },
        .float => |f| {
            h.update("f");
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return false;
            hashCanonicalLen(h, text.len);
            h.update(text);
        },
        .number_string => |s| {
            h.update("d");
            hashCanonicalLen(h, s.len);
            h.update(s);
        },
        .string => |s| {
            h.update("s");
            hashCanonicalLen(h, s.len);
            h.update(s);
        },
        .array => |arr| {
            h.update("[");
            hashCanonicalLen(h, arr.items.len);
            for (arr.items) |item| {
                if (!hashCanonicalJson(h, item, depth + 1)) return false;
            }
            h.update("]");
        },
        .object => |obj| {
            var order: [128]usize = undefined;
            const count = obj.count();
            if (count > order.len) return false;
            const keys = obj.keys();
            const vals = obj.values();
            for (0..count) |i| order[i] = i;
            var i: usize = 1;
            while (i < count) : (i += 1) {
                const cur = order[i];
                var j = i;
                while (j > 0 and std.mem.order(u8, keys[order[j - 1]], keys[cur]) == .gt) : (j -= 1) {
                    order[j] = order[j - 1];
                }
                order[j] = cur;
            }
            h.update("{");
            hashCanonicalLen(h, count);
            for (order[0..count]) |idx| {
                h.update("k");
                hashCanonicalLen(h, keys[idx].len);
                h.update(keys[idx]);
                if (!hashCanonicalJson(h, vals[idx], depth + 1)) return false;
            }
            h.update("}");
        },
    }
    return true;
}

fn updateNormalizedInput(h: *std.hash.Wyhash, input: []const u8) void {
    var buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var parsed = std.json.parseFromSlice(std.json.Value, fba.allocator(), input, .{}) catch {
        h.update("?");
        return;
    };
    defer parsed.deinit();
    var sub = std.hash.Wyhash.init(0);
    if (hashCanonicalJson(&sub, parsed.value, 0)) {
        var digest: [8]u8 = undefined;
        std.mem.writeInt(u64, &digest, sub.final(), .little);
        h.update("J");
        h.update(&digest);
    } else {
        h.update("?");
    }
}

pub fn queryObservationKey(name: []const u8, input: []const u8, content: []const u8) Key {
    var h = keyed(QUERY_OBSERVATION_DOMAIN, name);
    updateNormalizedInput(&h, input);
    h.update(&.{0});
    updateNormalizedObservation(&h, content);
    return h.final();
}

const BUILTIN_READ_ONLY_QUERY_TOOLS = [_][]const u8{
    "Read",
    "Glob",
    "Grep",
    "CodeMap",
    "FindSymbol",
    "ReadArtifact",
    "ListMcpResourcesTool",
    "ReadMcpResourceTool",
    "CronList",
    "WebFetch",
    "WebSearch",
    "KgRecall",
    "KgContext",
    "FormalAuditTask",
    "TaskGet",
    "TaskList",
    "ToolSearch",
};

fn isBuiltinReadOnlyQueryTool(name: []const u8) bool {
    for (BUILTIN_READ_ONLY_QUERY_TOOLS) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

pub fn isReadOnlyQueryToolWithContext(
    name: []const u8,
    dispatcher: ?tools_mod.ToolDispatcher,
    dyn_registry: ?*const @import("../tools/dynamic.zig").DynRegistry,
) bool {
    if (dispatcher) |d| {
        const meta = d.metadata(name) orelse return false;
        return switch (meta.kind) {
            .builtin => isBuiltinReadOnlyQueryTool(name),
            .host => meta.category == .read and meta.replay == .read_only,
            .external => meta.read_only_hint,
        };
    }
    if (isBuiltinReadOnlyQueryTool(name)) return true;
    if (dyn_registry) |dyn| return dyn.isMcpReadOnlyHint(name);
    return false;
}

pub fn isReadOnlyQueryTool(name: []const u8, dispatcher: ?tools_mod.ToolDispatcher) bool {
    return isReadOnlyQueryToolWithContext(name, dispatcher, null);
}

pub const Reading = struct {
    call: Key,
    evidence: ?Key,
    name: []const u8,
};

pub fn readSlotWithContext(
    slot: *const tool_exec.Slot,
    dispatcher: ?tools_mod.ToolDispatcher,
    dyn_registry: ?*const @import("../tools/dynamic.zig").DynRegistry,
) ?Reading {
    if (slot.decision != .run or slot.pending) return null;
    const realized = verification_progress.isRealizedMutation(slot.effect, slot.effect_valid) or
        delivery_cadence.State.fileChangesRealized(slot.*);
    const call = callKey(slot.name, slot.input);
    if (realized) return .{ .call = call, .evidence = actionKey(slot.name, slot.input), .name = slot.name };
    const content = slot.content orelse return null;
    if (slot.is_error) return .{ .call = call, .evidence = null, .name = slot.name };
    const evidence = if (isReadOnlyQueryToolWithContext(slot.name, dispatcher, dyn_registry))
        queryObservationKey(slot.name, slot.input, content)
    else
        observationKey(slot.name, content);
    return .{ .call = call, .evidence = evidence, .name = slot.name };
}

pub fn readSlotWithDispatcher(slot: *const tool_exec.Slot, dispatcher: ?tools_mod.ToolDispatcher) ?Reading {
    return readSlotWithContext(slot, dispatcher, null);
}

pub fn readSlot(slot: *const tool_exec.Slot) ?Reading {
    return readSlotWithDispatcher(slot, null);
}

pub const ToolName = struct {
    bytes: [MAX_TOOL_NAME_BYTES]u8 = [_]u8{0} ** MAX_TOOL_NAME_BYTES,
    len: u8 = 0,

    pub fn of(name: []const u8) ToolName {
        const n = @min(name.len, MAX_TOOL_NAME_BYTES);
        var out = ToolName{ .len = @intCast(n) };
        @memcpy(out.bytes[0..n], name[0..n]);
        return out;
    }

    pub fn slice(self: *const ToolName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Where a key's newest evidence sits in the conversation. The block is still
/// in view while the same bytes are there: a cleared or truncated result is a
/// new slice.
const Anchor = struct {
    message: usize,
    block: usize,
    ptr: usize,
    len: usize,
};

const Entry = struct {
    key: Key,
    /// Recency stamp for eviction.
    touched: u64,
    /// Set when this round touched the key; the block is that slot's result.
    pending_slot: ?usize = null,
    anchor: ?Anchor = null,
};

/// Evidence keys the model can still see.
const Memory = struct {
    entries: [SEEN_CAPACITY]Entry = undefined,
    len: usize = 0,
    clock: u64 = 0,

    fn find(self: *Memory, key: Key) ?*Entry {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.key == key) return entry;
        }
        return null;
    }

    pub fn contains(self: *const Memory, key: Key) bool {
        for (self.entries[0..self.len]) |entry| {
            if (entry.key == key) return true;
        }
        return false;
    }

    /// Record `key` as the evidence of slot `slot` in this round. A hit
    /// refreshes it; a miss admits it, evicting the least recently touched
    /// entry when full. Returns true when the key was new.
    fn touch(self: *Memory, key: Key, slot: usize) bool {
        self.clock += 1;
        if (self.find(key)) |entry| {
            entry.touched = self.clock;
            entry.pending_slot = slot;
            return false;
        }
        const index = if (self.len < SEEN_CAPACITY) blk: {
            self.len += 1;
            break :blk self.len - 1;
        } else blk: {
            var oldest: usize = 0;
            for (self.entries[0..self.len], 0..) |entry, i| {
                if (entry.touched < self.entries[oldest].touched) oldest = i;
            }
            break :blk oldest;
        };
        self.entries[index] = .{ .key = key, .touched = self.clock, .pending_slot = slot };
        return true;
    }

    fn remove(self: *Memory, index: usize) void {
        self.len -= 1;
        self.entries[index] = self.entries[self.len];
    }

    /// The round's results were appended as the last message, one
    /// tool_result block per slot in slot order. Anchor every key this round
    /// touched to its block, and forget any that has none.
    fn anchorRound(self: *Memory, messages: []const msg.Message) u32 {
        var forgotten: u32 = 0;
        var i: usize = 0;
        while (i < self.len) {
            const entry = &self.entries[i];
            const slot = entry.pending_slot orelse {
                i += 1;
                continue;
            };
            entry.pending_slot = null;
            if (messages.len > 0) {
                const last = messages.len - 1;
                if (slot < messages[last].blocks.len) switch (messages[last].blocks[slot]) {
                    .tool_result => |result| {
                        entry.anchor = .{ .message = last, .block = slot, .ptr = @intFromPtr(result.content.ptr), .len = result.content.len };
                        i += 1;
                        continue;
                    },
                    else => {},
                };
            }
            self.remove(i);
            forgotten += 1;
        }
        return forgotten;
    }

    /// Forget every key whose newest evidence is no longer in the model's
    /// view: the block fell behind the compaction boundary, the message is
    /// gone, or the block's bytes were replaced (cleared or truncated).
    fn forgetInvisible(self: *Memory, messages: []const msg.Message, active_start: usize) u32 {
        var forgotten: u32 = 0;
        var i: usize = 0;
        while (i < self.len) {
            if (visible(self.entries[i].anchor, messages, active_start)) {
                i += 1;
            } else {
                self.remove(i);
                forgotten += 1;
            }
        }
        return forgotten;
    }

    fn visible(anchor: ?Anchor, messages: []const msg.Message, active_start: usize) bool {
        const a = anchor orelse return false;
        if (a.message < active_start or a.message >= messages.len) return false;
        const blocks = messages[a.message].blocks;
        if (a.block >= blocks.len) return false;
        return switch (blocks[a.block]) {
            .tool_result => |result| @intFromPtr(result.content.ptr) == a.ptr and result.content.len == a.len,
            else => false,
        };
    }
};

const StretchEntry = struct { call: Key, name: ToolName };

/// Calls of the current stale stretch, oldest dropped first.
const Stretch = struct {
    entries: [STRETCH_CAPACITY]StretchEntry = undefined,
    len: usize = 0,
    next: usize = 0,

    fn push(self: *Stretch, call: Key, name: []const u8) void {
        self.entries[self.next] = .{ .call = call, .name = ToolName.of(name) };
        self.next = (self.next + 1) % STRETCH_CAPACITY;
        if (self.len < STRETCH_CAPACITY) self.len += 1;
    }

    fn clear(self: *Stretch) void {
        self.len = 0;
        self.next = 0;
    }

    const Top = struct { count: u32, name: ToolName };

    /// The most frequent identical call and how often it occurs (Lean
    /// `maxRepeat`).
    fn mostRepeated(self: *const Stretch) Top {
        var top = Top{ .count = 0, .name = .{} };
        for (self.entries[0..self.len], 0..) |entry, i| {
            var count: u32 = 0;
            for (self.entries[0..self.len]) |other| {
                if (other.call == entry.call) count += 1;
            }
            if (count > top.count) top = .{ .count = count, .name = self.entries[i].name };
        }
        return top;
    }
};

/// What a decision saw, carried out of the run (`RunResult.stall`) for the
/// host to show. Value type: it outlives the conversation's borrowed names.
pub const Report = struct {
    cause: Cause,
    /// Consecutive stale rounds at the decision.
    stale_rounds: u32,
    /// The most repeated identical call in the stretch and its count.
    tool: ToolName,
    repeats: u32,
    /// Counted tool rounds observed when the gate decided (1-based).
    round: u32,
};

const RoundScan = struct { counted: bool = false, novel: bool = false };

pub const State = struct {
    memory: Memory = .{},
    stretch: Stretch = .{},
    /// Consecutive stale rounds (0 after any progress round).
    stale_rounds: u32 = 0,
    /// 0..MAX_STALL_DECISIONS.
    decisions: u8 = 0,
    /// Terminal record.
    rounds: u32 = 0,
    progress_rounds: u32 = 0,
    max_stale_rounds: u32 = 0,
    max_repeats: u32 = 0,
    /// Keys dropped because their evidence left the model's view.
    forgotten: u32 = 0,
    decided: ?Report = null,

    /// Forget keys whose evidence the model can no longer see. Call it before
    /// observing a round; messages are the conversation's, read in place.
    pub fn forgetInvisible(self: *State, messages: []const msg.Message, active_start: usize) void {
        self.forgotten +|= self.memory.forgetInvisible(messages, active_start);
    }

    pub fn observeSlots(self: *State, slots: []const tool_exec.Slot) Tag {
        return self.observeSlotsWithDispatcher(slots, null);
    }

    pub fn observeSlotsWithContext(
        self: *State,
        slots: []const tool_exec.Slot,
        dispatcher: ?tools_mod.ToolDispatcher,
        dyn_registry: ?*const @import("../tools/dynamic.zig").DynRegistry,
    ) Tag {
        var scan = RoundScan{};
        for (slots, 0..) |*slot, index| {
            if (readSlotWithContext(slot, dispatcher, dyn_registry)) |reading| self.scanOne(&scan, reading, index);
        }
        return self.closeRound(scan);
    }

    pub fn observeSlotsWithDispatcher(self: *State, slots: []const tool_exec.Slot, dispatcher: ?tools_mod.ToolDispatcher) Tag {
        return self.observeSlotsWithContext(slots, dispatcher, null);
    }

    /// Same, over readings already taken: reading `i` is slot `i`.
    pub fn observeReadings(self: *State, readings: []const Reading) Tag {
        var scan = RoundScan{};
        for (readings, 0..) |reading, index| self.scanOne(&scan, reading, index);
        return self.closeRound(scan);
    }

    fn scanOne(self: *State, scan: *RoundScan, reading: Reading, slot: usize) void {
        scan.counted = true;
        self.stretch.push(reading.call, reading.name);
        if (reading.evidence) |key| {
            if (self.memory.touch(key, slot)) scan.novel = true;
        }
    }

    fn closeRound(self: *State, scan: RoundScan) Tag {
        if (!scan.counted) return .neutral;
        self.rounds +|= 1;
        if (scan.novel) {
            self.progress_rounds +|= 1;
            self.stale_rounds = 0;
            self.stretch.clear();
            return .progress;
        }
        self.stale_rounds +|= 1;
        self.max_stale_rounds = @max(self.max_stale_rounds, self.stale_rounds);
        self.max_repeats = @max(self.max_repeats, self.stretch.mostRepeated().count);
        return .stale;
    }

    /// The round's results were committed as the conversation's last message:
    /// anchor this round's keys to their blocks.
    pub fn anchorRound(self: *State, messages: []const msg.Message) void {
        self.forgotten +|= self.memory.anchorRound(messages);
    }

    /// Pure policy over the observed stretch. Lean mirror: `decide`.
    pub fn decide(self: *const State, thresholds: Thresholds) ?Cause {
        if (self.decisions >= MAX_STALL_DECISIONS) return null;
        if (self.stale_rounds == 0) return null;
        if (self.stale_rounds >= thresholds.repeat_rounds and
            self.stretch.mostRepeated().count >= thresholds.repeat_calls) return .repeating;
        if (self.stale_rounds >= thresholds.stale_rounds) return .stale;
        return null;
    }

    /// Count the decision and keep what it saw. Lean mirror: `step`.
    pub fn noteDecided(self: *State, cause: Cause) Report {
        self.decisions +|= 1;
        const top = self.stretch.mostRepeated();
        const report = Report{
            .cause = cause,
            .stale_rounds = self.stale_rounds,
            .tool = top.name,
            .repeats = top.count,
            .round = self.rounds,
        };
        self.decided = report;
        return report;
    }
};

/// What the REPL prints after a stalled stop. It names the cause, the
/// evidence and how to continue. The conversation is intact, so the person's
/// next message resumes it.
pub fn renderStopNotice(allocator: std.mem.Allocator, report: Report) ![]u8 {
    return switch (report.cause) {
        .repeating => std.fmt.allocPrint(
            allocator,
            "运行已停止(stalled):连续 {d} 轮工具调用没有带回任何新结果,其中 {s} 以完全相同的输入调用了 {d} 次。" ++
                "看起来在原地打转(轮询没有变化的作业 / 反复执行同一命令)。\n" ++
                "直接输入下一步续接:换个方向,或说明要它继续等(长等待用 BashOutput 的 wait_ms,或结束本轮等作业通知)。",
            .{ report.stale_rounds, report.tool.slice(), report.repeats },
        ),
        .stale => std.fmt.allocPrint(
            allocator,
            "运行已停止(stalled):连续 {d} 轮工具调用没有带回任何新结果(返回的都是已经看过的输出,或调用失败)。" ++
                "看起来在原地打转。\n直接输入下一步续接:换个方向,或给它新的线索。",
            .{report.stale_rounds},
        ),
    };
}

// ── Tests: synthetic traces only ──────────────────────────────────────────

const testing = std.testing;

fn obs(name: []const u8, input: []const u8, result: []const u8) Reading {
    return .{ .call = callKey(name, input), .evidence = observationKey(name, result), .name = name };
}

fn failed(name: []const u8, input: []const u8) Reading {
    return .{ .call = callKey(name, input), .evidence = null, .name = name };
}

fn act(name: []const u8, input: []const u8) Reading {
    return .{ .call = callKey(name, input), .evidence = actionKey(name, input), .name = name };
}

/// Feed `rounds` rounds of the same readings and let the policy step after
/// each, as the agent loop does. Returns the round (1-based) of the first
/// decision, or null.
fn drive(s: *State, t: Thresholds, round: []const Reading, rounds: usize) ?usize {
    var first: ?usize = null;
    for (0..rounds) |i| {
        _ = s.observeReadings(round);
        if (s.decide(t)) |cause| {
            _ = s.noteDecided(cause);
            if (first == null) first = i + 1;
        }
    }
    return first;
}

test "repeating trace: the same poll returning the same snapshot fires the repeat tier exactly once" {
    var s = State{};
    const poll = obs("BashOutput", "{\"job_id\":\"j1\"}", "{\"status\":\"running\",\"stdout\":\"\",\"waited_ms\":30001}");
    // Round 1 is novel; rounds 2..5 are stale with 1..4 identical calls.
    const first = drive(&s, .{}, &.{poll}, 20);
    try testing.expectEqual(@as(?usize, 5), first);
    try testing.expectEqual(@as(u8, 1), s.decisions);
    try testing.expectEqual(Cause.repeating, s.decided.?.cause);
    try testing.expectEqualStrings("BashOutput", s.decided.?.tool.slice());
    try testing.expectEqual(@as(u32, 4), s.decided.?.repeats);
    try testing.expectEqual(@as(u32, 4), s.decided.?.stale_rounds);
    // Bounded: twenty rounds of the same loop still decided once.
    try testing.expectEqual(MAX_STALL_DECISIONS, s.decisions);
}

/// A guarded BashOutput poll of a running job that printed nothing, in the
/// shape BashOutput renders it (#235). The real writers are pinned against
/// these keys by a test in tools/bash_output.zig.
fn guardedPoll(buf: []u8, waited_ms: u64, low_yield_polls: u8, min_wait_ms: u64) ![]const u8 {
    return std.fmt.bufPrint(buf, "{{\"job_id\":\"0123456789ab\",\"status\":\"running\",\"stdout\":\"\",\"stdout_encoding\":\"utf-8\"," ++
        "\"stdout_total_bytes\":64,\"stdout_next_offset\":64,\"stdout_truncated\":false,\"waited_ms\":{d},\"returned_on\":\"deadline\"," ++
        "\"poll_guard\":{{\"low_yield_polls\":{d},\"until\":\"exit\",\"min_wait_ms\":{d}}},\"note\":\"Several polls in a row returned only a few bytes.\"}}", .{ waited_ms, low_yield_polls, min_wait_ms });
}

test "repeating trace: a silent job polled under BashOutput's poll guard still fires the repeat tier" {
    // The guard raises low_yield_polls and doubles min_wait_ms on every poll,
    // and each poll waits a little differently: every result differs as
    // bytes, none carries anything new about the job.
    var s = State{};
    var first: ?usize = null;
    var bufs: [12][512]u8 = undefined;
    for (0..12) |i| {
        const n: u8 = @intCast(3 + i);
        const min_wait = @min(@as(u64, 30_000) << @intCast(@min(i, 4)), 300_000);
        const result = try guardedPoll(&bufs[i], min_wait + i, n, min_wait);
        _ = s.observeReadings(&.{obs("BashOutput", "{\"job_id\":\"0123456789ab\"}", result)});
        if (s.decide(.{})) |cause| {
            _ = s.noteDecided(cause);
            if (first == null) first = i + 1;
        }
    }
    try testing.expectEqual(@as(?usize, 5), first);
    try testing.expectEqual(Cause.repeating, s.decided.?.cause);
}

test "host bookkeeping is not information: polls differing only in waited_ms or poll-guard counters are the same answer" {
    try testing.expectEqual(
        observationKey("BashOutput", "{\"status\":\"running\",\"waited_ms\":30001,\"x\":1}"),
        observationKey("BashOutput", "{\"status\":\"running\",\"waited_ms\":29998,\"x\":1}"),
    );
    var a_buf: [512]u8 = undefined;
    var b_buf: [512]u8 = undefined;
    try testing.expectEqual(
        observationKey("BashOutput", try guardedPoll(&a_buf, 30_002, 3, 30_000)),
        observationKey("BashOutput", try guardedPoll(&b_buf, 299_998, 9, 300_000)),
    );
    // The field names stay in the key: a guarded poll is not an unguarded one.
    try testing.expect(observationKey("BashOutput", "{\"status\":\"running\",\"waited_ms\":1}") !=
        observationKey("BashOutput", "{\"status\":\"running\",\"waited_ms\":1,\"poll_guard\":{\"low_yield_polls\":3,\"until\":\"exit\",\"min_wait_ms\":30000}}"));
    // Anything else that changes is information.
    try testing.expect(observationKey("BashOutput", "{\"status\":\"running\",\"waited_ms\":1}") !=
        observationKey("BashOutput", "{\"status\":\"exited\",\"waited_ms\":1}"));
    try testing.expect(observationKey("BashOutput", "{\"stdout\":\"a\",\"waited_ms\":1}") !=
        observationKey("BashOutput", "{\"stdout\":\"ab\",\"waited_ms\":1}"));
    // The same bytes from another tool are another fact.
    try testing.expect(observationKey("Read", "x") != observationKey("Grep", "x"));
    try testing.expect(observationKey("Read", "x") != actionKey("Read", "x"));
}

test "stale trace: varied calls that only return seen answers fire the stale tier" {
    var s = State{};
    const a = obs("Read", "{\"file_path\":\"a\"}", "A");
    const b = obs("Read", "{\"file_path\":\"b\"}", "B");
    _ = s.observeReadings(&.{ a, b });
    try testing.expectEqual(@as(?Cause, null), s.decide(.{}));
    // Different inputs each round (no call repeats 4 times), same answers.
    var i: u32 = 0;
    while (i < DEFAULT_STALE_ROUNDS - 1) : (i += 1) {
        var input_buf: [32]u8 = undefined;
        const input = try std.fmt.bufPrint(&input_buf, "{{\"pattern\":\"p{d}\"}}", .{i});
        const r = Reading{ .call = callKey("Grep", input), .evidence = observationKey("Read", "A"), .name = "Grep" };
        try testing.expectEqual(Tag.stale, s.observeReadings(&.{r}));
        try testing.expectEqual(@as(?Cause, null), s.decide(.{}));
    }
    // A failure is not a new result either.
    try testing.expectEqual(Tag.stale, s.observeReadings(&.{failed("Edit", "{\"x\":1}")}));
    try testing.expectEqual(@as(?Cause, .stale), s.decide(.{}));
}

test "progressing trace: a round with one new result never fires, however repetitive the rest" {
    var s = State{};
    const poll = obs("BashOutput", "{\"job_id\":\"j1\"}", "{\"status\":\"running\"}");
    var i: u32 = 0;
    while (i < 200) : (i += 1) {
        // The same stale poll three times per round, plus one read that returns
        // something never seen before (a job whose log grows).
        var buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "line {d}", .{i});
        const tag = s.observeReadings(&.{ poll, poll, poll, obs("Read", "{\"file_path\":\"log\"}", line) });
        try testing.expectEqual(Tag.progress, tag);
        try testing.expectEqual(@as(?Cause, null), s.decide(.{ .repeat_rounds = 1, .repeat_calls = 1, .stale_rounds = 1 }));
    }
    try testing.expectEqual(@as(u8, 0), s.decisions);
    try testing.expectEqual(@as(u32, 0), s.max_stale_rounds);
}

test "progressing trace: TDD (same test command, new output after each edit) and distinct edits never fire" {
    var s = State{};
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        var edit_buf: [48]u8 = undefined;
        var out_buf: [48]u8 = undefined;
        const edit = try std.fmt.bufPrint(&edit_buf, "{{\"old\":\"v{d}\",\"new\":\"v{d}\"}}", .{ i, i + 1 });
        // A passing suite prints the same line every time; the edits are the news.
        try testing.expectEqual(Tag.progress, s.observeReadings(&.{ act("Edit", edit), obs("Bash", "{\"command\":\"zig build test\"}", "All 42 tests passed.") }));
        try testing.expectEqual(@as(?Cause, null), s.decide(.{}));
        // And a failing suite whose output changes is news on its own.
        const out = try std.fmt.bufPrint(&out_buf, "1 failed: expected {d}", .{i});
        try testing.expectEqual(Tag.progress, s.observeReadings(&.{obs("Bash", "{\"command\":\"zig build test\"}", out)}));
    }
    try testing.expectEqual(@as(u8, 0), s.decisions);
}

test "neutral rounds (nothing ran) neither reset nor lengthen the stretch" {
    var s = State{};
    const poll = obs("BashOutput", "{\"job_id\":\"j1\"}", "same");
    _ = s.observeReadings(&.{poll});
    _ = s.observeReadings(&.{poll});
    try testing.expectEqual(@as(u32, 1), s.stale_rounds);
    try testing.expectEqual(Tag.neutral, s.observeReadings(&.{}));
    try testing.expectEqual(@as(u32, 1), s.stale_rounds);
    try testing.expectEqual(@as(u32, 2), s.rounds);
}

test "policy: zero stale rounds never fires for any thresholds; each tier needs its own condition" {
    var s = State{};
    try testing.expectEqual(@as(?Cause, null), s.decide(.{ .repeat_rounds = 0, .repeat_calls = 0, .stale_rounds = 0 }));
    const poll = obs("BashOutput", "{\"job_id\":\"j1\"}", "same");
    _ = s.observeReadings(&.{poll}); // novel
    _ = s.observeReadings(&.{poll}); // stale 1, one call in the stretch
    try testing.expectEqual(@as(?Cause, .repeating), s.decide(.{ .repeat_rounds = 1, .repeat_calls = 1, .stale_rounds = 9 }));
    try testing.expectEqual(@as(?Cause, null), s.decide(.{ .repeat_rounds = 1, .repeat_calls = 2, .stale_rounds = 9 }));
    try testing.expectEqual(@as(?Cause, null), s.decide(.{ .repeat_rounds = 2, .repeat_calls = 1, .stale_rounds = 9 }));
    try testing.expectEqual(@as(?Cause, .stale), s.decide(.{ .repeat_rounds = 2, .repeat_calls = 9, .stale_rounds = 1 }));
    _ = s.noteDecided(.stale);
    try testing.expectEqual(@as(?Cause, null), s.decide(.{ .repeat_rounds = 0, .repeat_calls = 0, .stale_rounds = 0 }));
}

fn toolResultMessage(blocks: []msg.Block) msg.Message {
    return .{ .role = .user, .blocks = blocks };
}

test "memory follows the view: a result cleared out of the context may be fetched again as news" {
    var s = State{};
    const read = obs("Read", "{\"file_path\":\"a\"}", "A");
    try testing.expectEqual(Tag.progress, s.observeReadings(&.{read}));
    var original = [_]u8{ 'A', 'A' };
    var blocks = [_]msg.Block{.{ .tool_result = .{ .tool_use_id = "t1", .content = &original } }};
    var messages = [_]msg.Message{toolResultMessage(&blocks)};
    s.anchorRound(&messages);
    // Still in view: the same answer is stale.
    s.forgetInvisible(&messages, 0);
    try testing.expectEqual(Tag.stale, s.observeReadings(&.{read}));
    s.anchorRound(&messages);
    // Microcompaction rewrites the block in place: the model no longer sees it.
    const stub = "[cleared]";
    blocks[0].tool_result.content = stub;
    s.forgetInvisible(&messages, 0);
    try testing.expectEqual(@as(u32, 1), s.forgotten);
    try testing.expectEqual(Tag.progress, s.observeReadings(&.{read}));
    try testing.expectEqual(@as(u32, 0), s.stale_rounds);
    // Compaction moves the window past it: forgotten again.
    s.anchorRound(&messages);
    s.forgetInvisible(&messages, 1);
    try testing.expectEqual(Tag.progress, s.observeReadings(&.{read}));
}

test "memory follows the view: a loop whose newest copy stays visible is still stale under microcompaction" {
    var s = State{};
    const poll = obs("BashOutput", "{\"job_id\":\"j1\"}", "same");
    var contents: [8][4]u8 = undefined;
    var blocks: [8][1]msg.Block = undefined;
    var messages: [8]msg.Message = undefined;
    var first: ?usize = null;
    for (0..8) |round| {
        _ = s.observeReadings(&.{poll});
        contents[round] = .{ 's', 'a', 'm', 'e' };
        blocks[round][0] = .{ .tool_result = .{ .tool_use_id = "t", .content = &contents[round] } };
        messages[round] = toolResultMessage(&blocks[round]);
        s.anchorRound(messages[0 .. round + 1]);
        if (first == null) if (s.decide(.{})) |cause| {
            _ = s.noteDecided(cause);
            first = round + 1;
        };
        // Keep only the newest result intact, as microcompaction does at the
        // top of the context window.
        if (round > 0) blocks[round - 1][0].tool_result.content = "[cleared]";
        s.forgetInvisible(messages[0 .. round + 1], 0);
    }
    try testing.expectEqual(@as(?usize, 5), first);
}

test "memory: a key with no block in the committed message is forgotten (errs toward silence)" {
    var s = State{};
    _ = s.observeReadings(&.{ obs("Read", "a", "A"), obs("Read", "b", "B") });
    var content = [_]u8{'A'};
    var blocks = [_]msg.Block{.{ .tool_result = .{ .tool_use_id = "t1", .content = &content } }};
    var messages = [_]msg.Message{toolResultMessage(&blocks)};
    s.anchorRound(&messages); // slot 1 has no block
    try testing.expectEqual(@as(u32, 1), s.forgotten);
    try testing.expectEqual(Tag.progress, s.observeReadings(&.{ obs("Read", "a", "A"), obs("Read", "b", "B") }));
}

test "memory: eviction past capacity only forgets the least recently touched key" {
    var m = Memory{};
    var i: u64 = 0;
    while (i < SEEN_CAPACITY) : (i += 1) try testing.expect(m.touch(i, 0));
    try testing.expect(!m.touch(0, 0)); // refresh key 0
    try testing.expect(m.touch(SEEN_CAPACITY, 0)); // evicts key 1, the oldest untouched
    try testing.expect(m.contains(0));
    try testing.expect(!m.contains(1));
    try testing.expectEqual(SEEN_CAPACITY, m.len);
}

test "stretch: bounded window, most repeated call" {
    var st = Stretch{};
    var i: u64 = 0;
    while (i < STRETCH_CAPACITY + 5) : (i += 1) st.push(i % 3, "T");
    try testing.expectEqual(STRETCH_CAPACITY, st.len);
    const top = st.mostRepeated();
    try testing.expect(top.count >= STRETCH_CAPACITY / 3);
    try testing.expectEqualStrings("T", top.name.slice());
    st.clear();
    try testing.expectEqual(@as(u32, 0), st.mostRepeated().count);
}

test "modeFor: interactive hosts enforce by default, headless only on request" {
    try testing.expectEqual(@as(?Mode, .enforce), modeFor(.host_default, .interactive));
    try testing.expectEqual(@as(?Mode, null), modeFor(.host_default, .headless));
    try testing.expectEqual(@as(?Mode, .enforce), modeFor(.enforce, .headless));
    try testing.expectEqual(@as(?Mode, .observe), modeFor(.observe, .interactive));
    try testing.expectEqual(@as(?Mode, null), modeFor(.off, .interactive));
}

test "renderStopNotice names the cause, the evidence and how to continue" {
    const report = Report{ .cause = .repeating, .stale_rounds = 4, .tool = ToolName.of("BashOutput"), .repeats = 4, .round = 5 };
    const text = try renderStopNotice(testing.allocator, report);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "stalled") != null);
    try testing.expect(std.mem.indexOf(u8, text, "BashOutput") != null);
    try testing.expect(std.mem.indexOf(u8, text, "4 次") != null);
    const stale = try renderStopNotice(testing.allocator, .{ .cause = .stale, .stale_rounds = 8, .tool = .{}, .repeats = 1, .round = 9 });
    defer testing.allocator.free(stale);
    try testing.expect(std.mem.indexOf(u8, stale, "8 轮") != null);
}

test "readSlotWithDispatcher: keys read-only builtin and host queries by input while keeping polling and execute tools result-only" {
    const FakeDispatcher = struct {
        fn dispatch(_: *const anyopaque, _: *const tools_mod.ToolContext, _: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            return error.UnknownTool;
        }

        fn metadata(_: *const anyopaque, name: []const u8) ?tools_mod.ToolMeta {
            if (std.mem.eql(u8, name, "host_lookup")) {
                return .{ .kind = .host, .category = .read, .replay = .read_only, .prefetch_safe = false };
            }
            if (std.mem.eql(u8, name, "host_exec")) {
                return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
            }
            return null;
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
    };

    var sentinel: u8 = 0;
    const dispatcher = tools_mod.ToolDispatcher{
        .ctx = @ptrCast(&sentinel),
        .dispatchFn = FakeDispatcher.dispatch,
        .metadataFn = FakeDispatcher.metadata,
        .nameAtFn = FakeDispatcher.nameAt,
    };

    var content_a = "No matches found".*;
    var content_b = "No matches found".*;
    const grep_a = tool_exec.Slot{ .decision = .run, .name = "Grep", .id = "1", .input = "{\"pattern\":\"alpha\"}", .content = &content_a };
    const grep_b = tool_exec.Slot{ .decision = .run, .name = "Grep", .id = "2", .input = "{\"pattern\":\"beta\"}", .content = &content_b };
    try testing.expect(readSlotWithDispatcher(&grep_a, null).?.evidence.? != readSlotWithDispatcher(&grep_b, null).?.evidence.?);
    try testing.expectEqual(readSlotWithDispatcher(&grep_a, null).?.evidence.?, readSlotWithDispatcher(&grep_a, null).?.evidence.?);

    var avail_a = "AVAILABLE".*;
    var avail_b = "AVAILABLE".*;
    const host_ro_a = tool_exec.Slot{ .decision = .run, .name = "host_lookup", .id = "3", .input = "{\"ref\":\"s1\"}", .content = &avail_a };
    const host_ro_b = tool_exec.Slot{ .decision = .run, .name = "host_lookup", .id = "4", .input = "{\"ref\":\"s2\"}", .content = &avail_b };
    try testing.expect(readSlotWithDispatcher(&host_ro_a, dispatcher).?.evidence.? != readSlotWithDispatcher(&host_ro_b, dispatcher).?.evidence.?);

    const host_ex_a = tool_exec.Slot{ .decision = .run, .name = "host_exec", .id = "5", .input = "{\"x\":1}", .content = &avail_a };
    const host_ex_b = tool_exec.Slot{ .decision = .run, .name = "host_exec", .id = "6", .input = "{\"x\":2}", .content = &avail_b };
    try testing.expectEqual(readSlotWithDispatcher(&host_ex_a, dispatcher).?.evidence.?, readSlotWithDispatcher(&host_ex_b, dispatcher).?.evidence.?);

    var poll_a = "{\"status\":\"running\",\"waited_ms\":1000}".*;
    var poll_b = "{\"status\":\"running\",\"waited_ms\":2000}".*;
    const bo_a = tool_exec.Slot{ .decision = .run, .name = "BashOutput", .id = "7", .input = "{\"job_id\":\"j1\",\"wait_ms\":1000}", .content = &poll_a };
    const bo_b = tool_exec.Slot{ .decision = .run, .name = "BashOutput", .id = "8", .input = "{\"job_id\":\"j1\",\"wait_ms\":2000}", .content = &poll_b };
    try testing.expectEqual(readSlotWithDispatcher(&bo_a, null).?.evidence.?, readSlotWithDispatcher(&bo_b, null).?.evidence.?);

    var bash_out_a = "ok".*;
    var bash_out_b = "ok".*;
    const bash_a = tool_exec.Slot{ .decision = .run, .name = "Bash", .id = "9", .input = "{\"command\":\"echo ok #1\"}", .content = &bash_out_a };
    const bash_b = tool_exec.Slot{ .decision = .run, .name = "Bash", .id = "10", .input = "{\"command\":\"echo ok #2\"}", .content = &bash_out_b };
    try testing.expectEqual(readSlotWithDispatcher(&bash_a, null).?.evidence.?, readSlotWithDispatcher(&bash_b, null).?.evidence.?);
}

test "isReadOnlyQueryTool: allowlists only the 17 built-in read-only query tools and explicitly read-only host tools" {
    const FakeDispatcher = struct {
        fn dispatch(_: *const anyopaque, _: *const tools_mod.ToolContext, _: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            return error.UnknownTool;
        }

        fn metadata(_: *const anyopaque, name: []const u8) ?tools_mod.ToolMeta {
            if (std.mem.eql(u8, name, "host_ro")) {
                return .{ .kind = .host, .category = .read, .replay = .read_only, .prefetch_safe = false };
            }
            if (std.mem.eql(u8, name, "host_read_never")) {
                return .{ .kind = .host, .category = .read, .replay = .never, .prefetch_safe = false };
            }
            if (std.mem.eql(u8, name, "host_exec_ro")) {
                return .{ .kind = .host, .category = .execute, .replay = .read_only, .prefetch_safe = false };
            }
            if (std.mem.eql(u8, name, "host_exec")) {
                return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
            }
            if (std.mem.eql(u8, name, "ext_ro")) {
                return .{ .kind = .external, .category = .read, .replay = .read_only, .prefetch_safe = false };
            }
            if (std.mem.eql(u8, name, "unregistered_read")) {
                return null;
            }
            if (tools_mod.builtinEntry(name)) |entry| {
                return .{ .kind = .builtin, .category = entry.category, .replay = entry.replay, .prefetch_safe = true };
            }
            return null;
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
    };

    var sentinel: u8 = 0;
    const dispatcher = tools_mod.ToolDispatcher{
        .ctx = @ptrCast(&sentinel),
        .dispatchFn = FakeDispatcher.dispatch,
        .metadataFn = FakeDispatcher.metadata,
        .nameAtFn = FakeDispatcher.nameAt,
    };

    const allowed = [_][]const u8{
        "Read",
        "Glob",
        "Grep",
        "CodeMap",
        "FindSymbol",
        "ReadArtifact",
        "ListMcpResourcesTool",
        "ReadMcpResourceTool",
        "CronList",
        "WebFetch",
        "WebSearch",
        "KgRecall",
        "KgContext",
        "FormalAuditTask",
        "TaskGet",
        "TaskList",
        "ToolSearch",
    };
    for (allowed) |name| {
        try testing.expect(isReadOnlyQueryTool(name, null));
        try testing.expect(isReadOnlyQueryTool(name, dispatcher));
    }

    const rejected = [_][]const u8{
        "ExecuteCode",
        "TaskStop",
        "Task",
        "Agent",
        "TaskBatch",
        "SendMessage",
        "SpawnTeammate",
        "TeamCreate",
        "TeamDelete",
        "TaskCreate",
        "TaskUpdate",
        "CronCreate",
        "CronDelete",
        "ScheduleWakeup",
        "PushNotification",
        "AskUserQuestion",
        "BashOutput",
        "TaskOutput",
        "KillShell",
        "Bash",
        "Write",
        "Edit",
        "ApplyPatch",
    };
    for (rejected) |name| {
        try testing.expect(!isReadOnlyQueryTool(name, null));
        try testing.expect(!isReadOnlyQueryTool(name, dispatcher));
    }

    try testing.expect(isReadOnlyQueryTool("host_ro", dispatcher));
    try testing.expect(!isReadOnlyQueryTool("host_read_never", dispatcher));
    try testing.expect(!isReadOnlyQueryTool("host_exec_ro", dispatcher));
    try testing.expect(!isReadOnlyQueryTool("host_exec", dispatcher));
    try testing.expect(!isReadOnlyQueryTool("ext_ro", dispatcher));
    try testing.expect(!isReadOnlyQueryTool("unregistered_read", dispatcher));
}

test "stall_gate: varied inputs with identical results still stall for non-query read-category builtins and non-read-only host tools" {
    const HostReadNeverDispatcher = struct {
        fn dispatch(_: *const anyopaque, _: *const tools_mod.ToolContext, _: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            return error.UnknownTool;
        }

        fn metadata(_: *const anyopaque, name: []const u8) ?tools_mod.ToolMeta {
            if (std.mem.eql(u8, name, "host_read_never")) {
                return .{ .kind = .host, .category = .read, .replay = .never, .prefetch_safe = false };
            }
            return null;
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
    };

    var sentinel: u8 = 0;
    const dispatcher = tools_mod.ToolDispatcher{
        .ctx = @ptrCast(&sentinel),
        .dispatchFn = HostReadNeverDispatcher.dispatch,
        .metadataFn = HostReadNeverDispatcher.metadata,
        .nameAtFn = HostReadNeverDispatcher.nameAt,
    };

    const non_query_builtins = [_][]const u8{
        "ExecuteCode",
        "Agent",
        "SendMessage",
        "TaskStop",
        "Task",
        "TaskBatch",
        "CronCreate",
        "ScheduleWakeup",
        "PushNotification",
        "AskUserQuestion",
    };

    for (non_query_builtins) |tool_name| {
        var s = State{};
        var round: u32 = 0;
        while (round <= DEFAULT_STALE_ROUNDS) : (round += 1) {
            var input_buf: [32]u8 = undefined;
            const input = try std.fmt.bufPrint(&input_buf, "{{\"n\":{d}}}", .{round});
            var content = "unchanged".*;
            const slot = tool_exec.Slot{
                .decision = .run,
                .name = tool_name,
                .id = "id",
                .input = input,
                .content = &content,
            };
            const tag = s.observeSlotsWithDispatcher(&.{slot}, null);
            if (round == 0) {
                try testing.expectEqual(Tag.progress, tag);
                try testing.expectEqual(@as(?Cause, null), s.decide(.{}));
            } else if (round < DEFAULT_STALE_ROUNDS) {
                try testing.expectEqual(Tag.stale, tag);
                try testing.expectEqual(@as(?Cause, null), s.decide(.{}));
            } else {
                try testing.expectEqual(Tag.stale, tag);
                try testing.expectEqual(@as(?Cause, .stale), s.decide(.{}));
            }
        }
    }

    var s_host = State{};
    var round: u32 = 0;
    while (round <= DEFAULT_STALE_ROUNDS) : (round += 1) {
        var input_buf: [32]u8 = undefined;
        const input = try std.fmt.bufPrint(&input_buf, "{{\"n\":{d}}}", .{round});
        var content = "unchanged".*;
        const slot = tool_exec.Slot{
            .decision = .run,
            .name = "host_read_never",
            .id = "id",
            .input = input,
            .content = &content,
        };
        const tag = s_host.observeSlotsWithDispatcher(&.{slot}, dispatcher);
        if (round == 0) {
            try testing.expectEqual(Tag.progress, tag);
            try testing.expectEqual(@as(?Cause, null), s_host.decide(.{}));
        } else if (round < DEFAULT_STALE_ROUNDS) {
            try testing.expectEqual(Tag.stale, tag);
            try testing.expectEqual(@as(?Cause, null), s_host.decide(.{}));
        } else {
            try testing.expectEqual(Tag.stale, tag);
            try testing.expectEqual(@as(?Cause, .stale), s_host.decide(.{}));
        }
    }
}

test "queryObservationKey normalizes JSON whitespace and key order" {
    try testing.expectEqual(
        queryObservationKey("mcp__s__q", "{\"a\":1,\"ref\":\"slot1\"}", "AVAILABLE"),
        queryObservationKey("mcp__s__q", "{ \"ref\" : \"slot1\" , \"a\" : 1 }", "AVAILABLE"),
    );
    try testing.expect(
        queryObservationKey("mcp__s__q", "{\"ref\":\"slot1\"}", "AVAILABLE") !=
            queryObservationKey("mcp__s__q", "{\"ref\":\"slot2\"}", "AVAILABLE"),
    );
}

test "readSlotWithContext keys read-only external MCP tools by normalized input and keeps non-read-only external tools result-only" {
    const ExtDispatcher = struct {
        fn dispatch(_: *const anyopaque, _: *const tools_mod.ToolContext, _: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            return error.UnknownTool;
        }
        fn metadata(_: *const anyopaque, name: []const u8) ?tools_mod.ToolMeta {
            if (std.mem.eql(u8, name, "mcp__plc__qa_audit")) {
                return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false, .read_only_hint = true };
            }
            if (std.mem.eql(u8, name, "mcp__plc__mutate")) {
                return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false, .read_only_hint = false };
            }
            return null;
        }
        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
    };
    var sentinel: u8 = 0;
    const dispatcher = tools_mod.ToolDispatcher{
        .ctx = @ptrCast(&sentinel),
        .dispatchFn = ExtDispatcher.dispatch,
        .metadataFn = ExtDispatcher.metadata,
        .nameAtFn = ExtDispatcher.nameAt,
    };
    var content = "AVAILABLE".*;
    const ro_1 = tool_exec.Slot{ .decision = .run, .name = "mcp__plc__qa_audit", .id = "1", .input = "{\"ref\":\"slot1\"}", .content = &content };
    const ro_2 = tool_exec.Slot{ .decision = .run, .name = "mcp__plc__qa_audit", .id = "2", .input = "{\"ref\":\"slot2\"}", .content = &content };
    const ro_1_ws = tool_exec.Slot{ .decision = .run, .name = "mcp__plc__qa_audit", .id = "3", .input = "{ \"ref\" : \"slot1\" }", .content = &content };
    try testing.expect(readSlotWithContext(&ro_1, dispatcher, null).?.evidence.? != readSlotWithContext(&ro_2, dispatcher, null).?.evidence.?);
    try testing.expectEqual(readSlotWithContext(&ro_1, dispatcher, null).?.evidence.?, readSlotWithContext(&ro_1_ws, dispatcher, null).?.evidence.?);

    const rw_1 = tool_exec.Slot{ .decision = .run, .name = "mcp__plc__mutate", .id = "4", .input = "{\"ref\":\"slot1\"}", .content = &content };
    const rw_2 = tool_exec.Slot{ .decision = .run, .name = "mcp__plc__mutate", .id = "5", .input = "{\"ref\":\"slot2\"}", .content = &content };
    try testing.expectEqual(readSlotWithContext(&rw_1, dispatcher, null).?.evidence.?, readSlotWithContext(&rw_2, dispatcher, null).?.evidence.?);

    const DynFixture = struct {
        fn exec(_: *const tools_mod.ToolContext, _: []const u8, _: ?*anyopaque) anyerror!tools_mod.ToolResultBody {
            return tools_mod.ToolResultBody.initInline(try testing.allocator.dupe(u8, "AVAILABLE"));
        }
    };
    var dyn = @import("../tools/dynamic.zig").DynRegistry.init(testing.allocator);
    defer dyn.deinit();
    try dyn.registerMcpDefinitionBodyWithReadOnlyHint(.{
        .name = "mcp__plc__qa_audit",
        .description = "audit",
        .input_schema = .{ .type = "object" },
    }, DynFixture.exec, null, "plc", true);
    try dyn.registerMcpDefinitionBody(.{
        .name = "mcp__plc__mutate",
        .description = "mutate",
        .input_schema = .{ .type = "object" },
    }, DynFixture.exec, null, "plc");
    try testing.expect(readSlotWithContext(&ro_1, null, &dyn).?.evidence.? != readSlotWithContext(&ro_2, null, &dyn).?.evidence.?);
    try testing.expectEqual(readSlotWithContext(&rw_1, null, &dyn).?.evidence.?, readSlotWithContext(&rw_2, null, &dyn).?.evidence.?);
}

test "queryObservationKey falls back to result-only evidence when JSON canonicalization exceeds limits" {
    const a = testing.allocator;
    var big_a: std.ArrayList(u8) = .empty;
    defer big_a.deinit(a);
    var big_b: std.ArrayList(u8) = .empty;
    defer big_b.deinit(a);

    try big_a.appendSlice(a, "{");
    try big_b.appendSlice(a, "{ ");
    for (0..140) |i| {
        if (i > 0) {
            try big_a.appendSlice(a, ",");
            try big_b.appendSlice(a, ", ");
        }
        try big_a.print(a, "\"k{d}\":{d}", .{ i, i });
        try big_b.print(a, "\"k{d}\" : {d}", .{ 139 - i, 139 - i });
    }
    try big_a.appendSlice(a, "}");
    try big_b.appendSlice(a, " }");
    try testing.expectEqual(
        queryObservationKey("mcp__s__q", big_a.items, "AVAILABLE"),
        queryObservationKey("mcp__s__q", big_b.items, "AVAILABLE"),
    );
    try testing.expect(
        queryObservationKey("mcp__s__q", big_a.items, "AVAILABLE") !=
            queryObservationKey("mcp__s__q", big_a.items, "BUSY"),
    );

    const pad = try a.alloc(u8, 9000);
    defer a.free(pad);
    @memset(pad, 'x');
    const huge_a = try std.fmt.allocPrint(a, "{{\"p\":\"{s}\"}}", .{pad});
    defer a.free(huge_a);
    const huge_b = try std.fmt.allocPrint(a, "{{ \"p\" : \"{s}\" }}", .{pad});
    defer a.free(huge_b);
    try testing.expectEqual(
        queryObservationKey("mcp__s__q", huge_a, "AVAILABLE"),
        queryObservationKey("mcp__s__q", huge_b, "AVAILABLE"),
    );
}
