const std = @import("std");
const builtin = @import("builtin");
const http_connection = @import("metacodes-internal").api.http_connection;
const http_status = @import("metacodes-internal").api.http_status;
const deadline_race = @import("metacodes-internal").api.deadline_race;
const model_error = @import("metacodes-internal").api.model_error;
const oauth = @import("metacodes-internal").provider.oauth;
const metask_oauth = @import("metacodes-internal").api.metask_oauth;
const url_util = @import("metacodes-internal").util.url;
const provider_ids = @import("metacodes-internal").provider.ids;
const platform = @import("metacodes-internal").platform;
const util_time = @import("metacodes-internal").util.time;

pub const default_origin = "https://support.metask-ai.com";
pub const origin_env = "METACODES_FEEDBACK_URL";
pub const error_reports_env = "METACODES_ERROR_REPORTS";
pub const token_env = "METACODES_FEEDBACK_TOKEN";
pub const product = "metacodes";
pub const ModelFailure = model_error.Detail;

pub const submit_timeout_ms: u32 = 60_000;
pub const error_report_timeout_ms: u32 = 15_000;
pub const max_bundle_bytes: usize = 256 * 1024 * 1024;

pub const Kind = enum { suggestion, bug, @"error" };

pub const Build = struct {
    commit: []const u8 = "unknown",
    dirty: bool = false,
};

pub var build: Build = .{};

pub const Client = struct {
    product: []const u8 = product,
    version: []const u8 = @import("metacodes-internal").version.semver,
    commit: []const u8,
    dirty: bool,
    os: []const u8 = @tagName(builtin.os.tag),
    arch: []const u8 = @tagName(builtin.cpu.arch),
    terminal: ?[]const u8,
    model: ?[]const u8,
    provider: ?[]const u8,
};

pub fn client(model: ?[]const u8, provider: ?[]const u8) Client {
    return .{
        .commit = build.commit,
        .dirty = build.dirty,
        .terminal = terminalName(),
        .model = nonEmpty(model),
        .provider = nonEmpty(provider),
    };
}

fn terminalName() ?[]const u8 {
    for ([_][*:0]const u8{ "TERM_PROGRAM", "TERM" }) |name| {
        if (std.c.getenv(name)) |raw| if (nonEmpty(std.mem.span(raw))) |value| return value;
    }
    return null;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

pub const Diagnostics = struct {
    stop_reason: []const u8,
    category: ?[]const u8 = null,
    retry: ?[]const u8 = null,
    code: ?[]const u8 = null,
    http_status: ?u16 = null,
    request_id: ?[]const u8 = null,
    attempts: ?u32 = null,
};

pub fn diagnostics(stop_reason: []const u8, failure: ?*const model_error.Detail) Diagnostics {
    const detail = failure orelse return .{ .stop_reason = stop_reason };
    const view = detail.view();
    return .{
        .stop_reason = stop_reason,
        .category = @tagName(view.category),
        .retry = @tagName(view.retry),
        .code = view.code,
        .http_status = view.http_status,
        .request_id = view.request_id,
        .attempts = view.attempts,
    };
}

pub const Report = struct {
    kind: Kind,
    description: []const u8 = "",
    client: Client,
    diagnostics: ?Diagnostics = null,
    session_id: ?[]const u8 = null,
};

pub fn reportJson(gpa: std.mem.Allocator, report: Report) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(gpa, report, .{ .emit_null_optional_fields = false });
}

pub const Attachment = struct {
    name: []const u8,
    bytes: []const u8,
};

pub const IdempotencyKey = [32]u8;

pub fn randomBytes(buf: []u8) void {
    if (platform.rng.randomBytes(buf)) return;
    var prng = std.Random.DefaultPrng.init(@truncate(@as(u128, @bitCast(util_time.nowWallNs()))));
    prng.random().bytes(buf);
}

pub fn idempotencyKey() IdempotencyKey {
    var random: [16]u8 = undefined;
    randomBytes(&random);
    return std.fmt.bytesToHex(random, .lower);
}

pub const Endpoint = struct {
    origin: []const u8,

    pub fn fromEnv() error{InvalidFeedbackUrl}!Endpoint {
        const raw = if (std.c.getenv(origin_env)) |value| std.mem.span(value) else default_origin;
        return parse(raw);
    }

    pub fn parse(raw: []const u8) error{InvalidFeedbackUrl}!Endpoint {
        const origin = std.mem.trimEnd(u8, raw, "/");
        const uri = std.Uri.parse(origin) catch return error.InvalidFeedbackUrl;
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidFeedbackUrl;
        if (std.mem.eql(u8, uri.scheme, "https")) return .{ .origin = origin };
        if (!std.mem.eql(u8, uri.scheme, "http")) return error.InvalidFeedbackUrl;
        var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.getHost(&host_buffer) catch return error.InvalidFeedbackUrl).bytes;
        if (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "::1")) return .{ .origin = origin };
        return error.InvalidFeedbackUrl;
    }

    pub fn url(self: Endpoint, gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
        return std.fmt.allocPrint(gpa, "{s}{s}", .{ self.origin, path });
    }
};

pub fn errorReportsEnabled() bool {
    const raw = std.c.getenv(error_reports_env) orelse return true;
    const value = std.mem.span(raw);
    for ([_][]const u8{ "off", "0", "false", "no" }) |off| {
        if (std.ascii.eqlIgnoreCase(value, off)) return false;
    }
    return true;
}

pub const Sender = struct {
    endpoint: Endpoint,
    bearer: ?[]u8,

    pub fn prepare(gpa: std.mem.Allocator, state_root: []const u8) error{InvalidFeedbackUrl}!Sender {
        return prepareFor(gpa, try Endpoint.fromEnv(), state_root);
    }

    pub fn prepareFor(gpa: std.mem.Allocator, endpoint: Endpoint, state_root: []const u8) Sender {
        const ours = url_util.sameOrigin(endpoint.origin, default_origin);
        return .{ .endpoint = endpoint, .bearer = if (ours) unexpiredMetaskToken(gpa, state_root) else null };
    }

    pub fn deinit(self: *Sender, gpa: std.mem.Allocator) void {
        if (self.bearer) |token| {
            std.crypto.secureZero(u8, token);
            gpa.free(token);
        }
        self.* = undefined;
    }
};

fn unexpiredMetaskToken(gpa: std.mem.Allocator, state_root: []const u8) ?[]u8 {
    var session = oauth.Session.initHome(gpa, state_root, provider_ids.Slug.lit("metask")) catch return null;
    defer session.deinit();
    if (!(session.load() catch false)) return null;
    const tokens = session.tokens orelse return null;
    if (tokens.access_token.len == 0 or tokens.isExpiredAt(util_time.nowUnix())) return null;
    return gpa.dupe(u8, tokens.access_token) catch null;
}

pub const Body = struct {
    content_type: []u8,
    bytes: []u8,

    pub fn deinit(self: *Body, gpa: std.mem.Allocator) void {
        gpa.free(self.content_type);
        gpa.free(self.bytes);
        self.* = undefined;
    }
};

pub fn requestBody(gpa: std.mem.Allocator, report_json: []const u8, attachments: []const Attachment) error{OutOfMemory}!Body {
    if (attachments.len == 0) return .{
        .content_type = try gpa.dupe(u8, "application/json"),
        .bytes = try gpa.dupe(u8, report_json),
    };
    const boundary = boundaryFor(report_json, attachments);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("--{s}\r\nContent-Disposition: form-data; name=\"report\"\r\nContent-Type: application/json\r\n\r\n{s}\r\n", .{ &boundary, report_json }) catch return error.OutOfMemory;
    for (attachments) |attachment| {
        w.print("--{s}\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"{s}\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ &boundary, attachment.name }) catch return error.OutOfMemory;
        w.writeAll(attachment.bytes) catch return error.OutOfMemory;
        w.writeAll("\r\n") catch return error.OutOfMemory;
    }
    w.print("--{s}--\r\n", .{&boundary}) catch return error.OutOfMemory;
    const content_type = try std.fmt.allocPrint(gpa, "multipart/form-data; boundary={s}", .{&boundary});
    errdefer gpa.free(content_type);
    return .{ .content_type = content_type, .bytes = try out.toOwnedSlice() };
}

fn boundaryFor(report_json: []const u8, attachments: []const Attachment) [42]u8 {
    while (true) {
        var random: [16]u8 = undefined;
        randomBytes(&random);
        var boundary: [42]u8 = undefined;
        @memcpy(boundary[0..10], "metacodes-");
        boundary[10..].* = std.fmt.bytesToHex(random, .lower);
        if (std.mem.indexOf(u8, report_json, &boundary) != null) continue;
        for (attachments) |attachment| {
            if (std.mem.indexOf(u8, attachment.bytes, &boundary) != null) break;
        } else return boundary;
    }
}

pub const Submission = struct {
    report_json: []const u8,
    attachments: []const Attachment = &.{},
    idempotency_key: IdempotencyKey,
    bearer: ?[]const u8 = null,
    timeout_ms: u32 = submit_timeout_ms,
};

pub const Outcome = union(enum) {
    accepted: []u8,
    too_large,
    refused: Refusal,
    failed: []const u8,

    pub fn deinit(self: *Outcome, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .accepted => |id| gpa.free(id),
            .refused => |refusal| gpa.free(refusal.message),
            else => {},
        }
        self.* = undefined;
    }
};

pub const Refusal = struct {
    status: u16,
    message: []u8,
};

pub fn submit(gpa: std.mem.Allocator, endpoint: Endpoint, submission: Submission) Outcome {
    var body = requestBody(gpa, submission.report_json, submission.attachments) catch return .{ .failed = "OutOfMemory" };
    defer body.deinit(gpa);
    const url = endpoint.url(gpa, "/v1/feedback") catch return .{ .failed = "OutOfMemory" };
    defer gpa.free(url);
    var authorization: ?[]u8 = null;
    defer if (authorization) |value| {
        std.crypto.secureZero(u8, value);
        gpa.free(value);
    };
    if (submission.bearer) |token| authorization = std.fmt.allocPrint(gpa, "Bearer {s}", .{token}) catch return .{ .failed = "OutOfMemory" };
    var headers: [3]std.http.Header = undefined;
    var count: usize = 0;
    headers[count] = .{ .name = "content-type", .value = body.content_type };
    count += 1;
    headers[count] = .{ .name = "idempotency-key", .value = &submission.idempotency_key };
    count += 1;
    if (authorization) |value| {
        headers[count] = .{ .name = "authorization", .value = value };
        count += 1;
    }
    const answer = exchange(gpa, .{
        .method = .POST,
        .url = url,
        .headers = headers[0..count],
        .body = body.bytes,
        .limit = 64 * 1024,
        .timeout_ms = submission.timeout_ms,
    }) catch |err| return .{ .failed = @errorName(err) };
    defer gpa.free(answer.body);
    return outcomeOf(gpa, answer.status, answer.body);
}

pub fn outcomeOf(gpa: std.mem.Allocator, status: u16, body: []const u8) Outcome {
    if (status == 413) return .too_large;
    const Parsed = struct { id: ?[]const u8 = null, @"error": ?[]const u8 = null };
    const parsed = std.json.parseFromSlice(Parsed, gpa, body, .{ .ignore_unknown_fields = true }) catch null;
    defer if (parsed) |p| p.deinit();
    const fields: Parsed = if (parsed) |p| p.value else .{};
    if (status >= 200 and status < 300) {
        const id = fields.id orelse return .{ .failed = "MalformedResponse" };
        return .{ .accepted = gpa.dupe(u8, id) catch return .{ .failed = "OutOfMemory" } };
    }
    const message = gpa.dupe(u8, fields.@"error" orelse "") catch return .{ .failed = "OutOfMemory" };
    return .{ .refused = .{ .status = status, .message = message } };
}

pub const Fetched = struct {
    status: u16,
    body: []u8,
};

pub fn fetchBundle(gpa: std.mem.Allocator, endpoint: Endpoint, id: []const u8, token: []const u8) !Fetched {
    for (id) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_')) return error.InvalidReportId;
    const path = try std.fmt.allocPrint(gpa, "/api/reports/{s}/bundle", .{id});
    defer gpa.free(path);
    const url = try endpoint.url(gpa, path);
    defer gpa.free(url);
    const authorization = try std.fmt.allocPrint(gpa, "Bearer {s}", .{token});
    defer {
        std.crypto.secureZero(u8, authorization);
        gpa.free(authorization);
    }
    return exchange(gpa, .{
        .method = .GET,
        .url = url,
        .headers = &.{.{ .name = "authorization", .value = authorization }},
        .limit = max_bundle_bytes,
        .timeout_ms = 5 * 60_000,
    });
}

const Exchange = struct {
    method: std.http.Method,
    url: []const u8,
    headers: []const std.http.Header,
    body: ?[]const u8 = null,
    limit: usize,
    timeout_ms: u32,
};

const ExchangeError = error{ OutOfMemory, InvalidUrl, RequestFailed, TooLarge, Interrupted, TimedOut };

fn exchange(gpa: std.mem.Allocator, request: Exchange) ExchangeError!Fetched {
    var io_runtime = platform.signal.threadedIo(gpa, .{});
    defer io_runtime.deinit();
    const io = io_runtime.io();
    return deadline_race.run(io, request.timeout_ms, exchangeNow, .{ gpa, io, request }, discardLate) catch |err| switch (err) {
        error.TimedOut => error.TimedOut,
        error.Unavailable => error.RequestFailed,
    };
}

fn discardLate(args: deadline_race.Args(exchangeNow), late: deadline_race.Answer(exchangeNow)) void {
    const answer = late catch return;
    args[0].free(answer.body);
}

fn exchangeNow(gpa: std.mem.Allocator, io: std.Io, request: Exchange) ExchangeError!Fetched {
    const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;
    var http_client = std.http.Client{ .allocator = gpa, .io = platform.name_lookup.cancelable(io) };
    defer http_client.deinit();
    var http_request = http_client.request(request.method, uri, .{
        .extra_headers = request.headers,
        .redirect_behavior = .unhandled,
    }) catch return error.RequestFailed;
    defer http_request.deinit();
    if (request.body) |body| {
        http_connection.sendBodyComplete(&http_request, body) catch return error.RequestFailed;
    } else {
        http_connection.sendBodiless(&http_request) catch return error.RequestFailed;
    }
    var redirect_buffer: [4096]u8 = undefined;
    const response = http_connection.receiveHead(&http_request, &redirect_buffer) catch return error.RequestFailed;
    const status = http_status.ResponseStatus.capture(&response).code;
    const announced = response.head.content_length;
    var transfer_buffer: [16384]u8 = undefined;
    const reader = http_connection.bodyReader(&response, &transfer_buffer);
    const body = reader.allocRemaining(gpa, .limited(request.limit)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => error.Interrupted,
    };
    if (announced) |length| if (body.len < length) {
        gpa.free(body);
        return error.Interrupted;
    };
    return .{ .status = status, .body = body };
}

var error_reports_in_flight: std.atomic.Value(u32) = .init(0);

pub fn submitErrorInBackground(endpoint: Endpoint, report_json: []const u8, bearer: ?[]const u8) void {
    const job = ErrorJob.create(endpoint, report_json, bearer) catch return;
    const thread = platform.thread.spawn(.full, ErrorJob.run, .{job}) catch {
        job.destroy();
        return;
    };
    thread.detach();
}

pub fn awaitErrorReports(limit_ms: u64) void {
    var waited: u64 = 0;
    while (waited < limit_ms and error_reports_in_flight.load(.acquire) > 0) : (waited += 50) util_time.sleepMs(50);
}

const ErrorJob = struct {
    arena: std.heap.ArenaAllocator,
    origin: []const u8,
    report_json: []const u8,
    bearer: ?[]u8,

    fn create(endpoint: Endpoint, report_json: []const u8, bearer: ?[]const u8) !*ErrorJob {
        const job = try std.heap.page_allocator.create(ErrorJob);
        job.arena = .init(std.heap.page_allocator);
        _ = error_reports_in_flight.fetchAdd(1, .acq_rel);
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.origin = try a.dupe(u8, endpoint.origin);
        job.report_json = try a.dupe(u8, report_json);
        job.bearer = if (bearer) |token| try a.dupe(u8, token) else null;
        return job;
    }

    fn destroy(job: *ErrorJob) void {
        if (job.bearer) |token| std.crypto.secureZero(u8, token);
        job.arena.deinit();
        std.heap.page_allocator.destroy(job);
        _ = error_reports_in_flight.fetchSub(1, .acq_rel);
    }

    fn run(job: *ErrorJob) void {
        defer job.destroy();
        var outcome = submit(std.heap.page_allocator, .{ .origin = job.origin }, .{
            .report_json = job.report_json,
            .idempotency_key = idempotencyKey(),
            .bearer = job.bearer,
            .timeout_ms = error_report_timeout_ms,
        });
        outcome.deinit(std.heap.page_allocator);
    }
};

const testing = std.testing;

test "a report carries the environment labels and drops what it does not have" {
    const json = try reportJson(testing.allocator, .{
        .kind = .@"error",
        .client = .{ .commit = "abc", .dirty = false, .terminal = null, .model = "m", .provider = "Metask" },
        .diagnostics = .{ .stop_reason = "api_error", .category = "rate_limited", .http_status = 429, .request_id = "req-1", .attempts = 3 },
    });
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("error", root.get("kind").?.string);
    try testing.expectEqualStrings("", root.get("description").?.string);
    const env = root.get("client").?.object;
    try testing.expectEqualStrings("metacodes", env.get("product").?.string);
    try testing.expectEqualStrings(@import("metacodes-internal").version.semver, env.get("version").?.string);
    try testing.expectEqualStrings("Metask", env.get("provider").?.string);
    try testing.expect(env.get("terminal") == null);
    const diag = root.get("diagnostics").?.object;
    try testing.expectEqual(@as(i64, 429), diag.get("http_status").?.integer);
    try testing.expect(diag.get("code") == null);
    try testing.expect(diag.get("message") == null);
    try testing.expect(root.get("session_id") == null);
}

test "the diagnostics of a model failure keep its structure and never its message" {
    var detail: model_error.Detail = .{};
    model_error.Detail.unknownFailure(&detail);
    const diag = diagnostics("api_error", &detail);
    const json = try std.json.Stringify.valueAlloc(testing.allocator, diag, .{ .emit_null_optional_fields = false });
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"stop_reason\":\"api_error\",\"category\":\"unknown\",\"retry\":\"unknown\",\"attempts\":1}", json);
}

test "a report with attachments is multipart with the report first" {
    var body = try requestBody(testing.allocator, "{\"kind\":\"bug\"}", &.{
        .{ .name = "transcript.jsonl", .bytes = "{\"role\":\"user\"}\n" },
        .{ .name = "meta.json", .bytes = "{}" },
    });
    defer body.deinit(testing.allocator);
    const prefix = "multipart/form-data; boundary=";
    try testing.expect(std.mem.startsWith(u8, body.content_type, prefix));
    const boundary = body.content_type[prefix.len..];
    const expected = try std.fmt.allocPrint(testing.allocator, "--{0s}\r\nContent-Disposition: form-data; name=\"report\"\r\nContent-Type: application/json\r\n\r\n{{\"kind\":\"bug\"}}\r\n" ++
        "--{0s}\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"transcript.jsonl\"\r\nContent-Type: application/octet-stream\r\n\r\n{{\"role\":\"user\"}}\n\r\n" ++
        "--{0s}\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"meta.json\"\r\nContent-Type: application/octet-stream\r\n\r\n{{}}\r\n" ++
        "--{0s}--\r\n", .{boundary});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, body.bytes);

    var plain = try requestBody(testing.allocator, "{}", &.{});
    defer plain.deinit(testing.allocator);
    try testing.expectEqualStrings("application/json", plain.content_type);
}

test "the Metask token goes only to the built-in feedback origin" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "oauth");
    const stored = try std.fmt.allocPrint(testing.allocator, "{{\"access_token\":\"at-feedback\",\"refresh_token\":\"rt-feedback\",\"token_type\":\"Bearer\",\"expires_at\":{d}}}", .{util_time.nowUnix() + 3600});
    defer testing.allocator.free(stored);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "oauth/metask.json", .data = stored });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    var ours = Sender.prepareFor(testing.allocator, try Endpoint.parse(default_origin ++ "/"), root);
    defer ours.deinit(testing.allocator);
    try testing.expectEqualStrings("at-feedback", ours.bearer.?);
    for ([_][]const u8{ "http://127.0.0.1:8080", "https://feedback.example.com", "https://support.metask-ai.com.example.com" }) |origin| {
        var other = Sender.prepareFor(testing.allocator, try Endpoint.parse(origin), root);
        defer other.deinit(testing.allocator);
        try testing.expect(other.bearer == null);
    }
}

test "the endpoint is https, or http to this machine only" {
    try testing.expectEqualStrings("https://support.metask-ai.com", (try Endpoint.parse(default_origin)).origin);
    try testing.expectEqualStrings("http://127.0.0.1:8080", (try Endpoint.parse("http://127.0.0.1:8080/")).origin);
    try testing.expectError(error.InvalidFeedbackUrl, Endpoint.parse("http://support.metask-ai.com"));
    try testing.expectError(error.InvalidFeedbackUrl, Endpoint.parse("https://user:pw@example.com"));
    try testing.expectError(error.InvalidFeedbackUrl, Endpoint.parse("ftp://127.0.0.1"));
}

test "the server's answer becomes an id, a size refusal or a refusal with its reason" {
    var created = outcomeOf(testing.allocator, 201, "{\"id\":\"FB-20261203-ABCDEFGH\",\"duplicate\":false}");
    defer created.deinit(testing.allocator);
    try testing.expectEqualStrings("FB-20261203-ABCDEFGH", created.accepted);
    var big = outcomeOf(testing.allocator, 413, "<html>413</html>");
    defer big.deinit(testing.allocator);
    try testing.expect(big == .too_large);
    var limited = outcomeOf(testing.allocator, 429, "{\"error\":\"too many reports\"}");
    defer limited.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 429), limited.refused.status);
    try testing.expectEqualStrings("too many reports", limited.refused.message);
    var odd = outcomeOf(testing.allocator, 200, "not json");
    defer odd.deinit(testing.allocator);
    try testing.expectEqualStrings("MalformedResponse", odd.failed);
}

test "#1285 a report to a name the resolver never answers fails at its deadline and leaves nothing" {
    const name_lookup = platform.name_lookup;
    var stalled = platform.test_support.StalledNameLookup.install();
    defer stalled.remove();

    const deadline_ms: u32 = 1_000;
    const io = testing.io;
    const started = std.Io.Clock.awake.now(io);
    var outcome = submit(testing.allocator, .{ .origin = "http://stalled-name-lookup.invalid" }, .{
        .report_json = "{}",
        .idempotency_key = idempotencyKey(),
        .timeout_ms = deadline_ms,
    });
    defer outcome.deinit(testing.allocator);
    const waited_ms = started.untilNow(io, .awake).toMilliseconds();
    try testing.expectEqualStrings("TimedOut", outcome.failed);
    try testing.expect(waited_ms >= deadline_ms - 50);
    try testing.expect(waited_ms < deadline_ms + 3_000);
    try stalled.awaitAsked(io, 1);
    try testing.expectEqual(@as(u32, 1), stalled.asked());
    try testing.expectEqual(@as(u32, 1), name_lookup.inFlight());

    stalled.release();
    var settled_ms: u32 = 0;
    while (name_lookup.inFlight() != 0) : (settled_ms += 5) {
        if (settled_ms >= 10_000) return error.TestUnexpectedResult;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}
