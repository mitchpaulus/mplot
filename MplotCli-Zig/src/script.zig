//! The modules that read an mplot script, for programs that use them without the rest of mplot.
pub const diag = @import("diag.zig");
pub const keywords = @import("keywords.zig");
pub const lexer = @import("lexer.zig");
pub const parser = @import("parser.zig");
pub const resolve = @import("resolve.zig");
pub const spec = @import("spec.zig");

test {
    _ = .{ keywords, lexer, parser, resolve };
    _ = @import("parser_match.zig");
    _ = @import("parser_text.zig");
}
