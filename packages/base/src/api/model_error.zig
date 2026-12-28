/// What kind of failure this was, from transport facts (HTTP status, stream
/// shape) and the provider's technical error types. It never encodes billing:
/// `payment_required` is HTTP 402, whatever the provider means by it.
pub const Category = enum {
    authentication,
    permission,
    payment_required,
    not_found,
    invalid_request,
    context_window,
    rate_limited,
    overloaded,
    server_error,
    timeout,
    connection,
    stream_interrupted,
    output_limit,
    unexpected_html,
    unknown,
};

/// Whether sending the same request again can be expected to help. `unknown`
/// is the honest answer when an upstream code this module does not recognize
/// qualifies an otherwise retryable status: a 429 can be a burst limit or an
/// exhausted quota, and only the provider's code tells them apart.
pub const Retry = enum { retryable, not_retryable, unknown };

/// JSON shape of one failure on every host surface. Never empty `message`.
pub const View = struct {
    category: Category,
    code: ?[]const u8,
    type: ?[]const u8,
    message: []const u8,
    http_status: ?u16,
    request_id: ?[]const u8,
    retry: Retry,
    retry_after_ms: ?u64,
    attempts: u32,
    truncated: bool,
    synthetic_message: bool = true,
    elapsed_ms: u64 = 0,
};
