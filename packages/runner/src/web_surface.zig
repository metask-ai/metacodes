const surface = @import("metacodes-internal").util.http_surface;

pub const MAX_TOKEN_LEN = surface.MAX_TOKEN_LEN;
pub const TokenError = surface.TokenError;
pub const validateToken = surface.validateToken;
pub const Surface = surface.Surface;
pub const ExposureError = surface.ExposureError;
pub const checkExposure = surface.checkExposure;
pub const DEFAULT_MAX_SESSIONS = surface.DEFAULT_MAX_SESSIONS;
pub const Env = surface.Env;
pub const bindHint = surface.bindHint;
pub const tokenHint = surface.tokenHint;
pub const resolve = surface.resolve;
pub const fromConfig = surface.fromConfig;
pub const sessionCap = surface.sessionCap;
