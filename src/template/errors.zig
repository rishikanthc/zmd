//! Error and warning types — port of src/errors.ts.

pub const ErrorCode = enum {
    PARSE_ERROR,
    UNKNOWN_FILTER,
    INVALID_FILTER_ARGUMENTS,
    RESOLVE_ERROR,
    FILTER_ERROR,
    LIMIT_EXCEEDED,
    RENDER_ERROR,
};

pub const WarningCode = enum {
    INVALID_FILTER_INPUT,
    FILTER_WARNING,
};

pub const TemplateError = struct {
    message: []const u8,
    line: u32,
    column: u32,
    code: ErrorCode,
};

pub const TemplateWarning = struct {
    message: []const u8,
    line: u32,
    column: u32,
    code: WarningCode,
    filter: []const u8,
};

/// A thrown `TemplateRuntimeError`. Zig code returns `error.Runtime` and
/// leaves the details in a `Runtime` value owned by the render.
pub const Runtime = struct {
    code: ErrorCode = .RENDER_ERROR,
    message: []const u8 = "",
    line: ?u32 = null,
    column: ?u32 = null,
    /// A plain `Error` (not a TemplateRuntimeError): the engine wraps it as FILTER_ERROR.
    generic: bool = false,
};

pub const Err = error{ Runtime, OutOfMemory };
