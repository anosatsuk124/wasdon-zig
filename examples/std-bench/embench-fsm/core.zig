const input = @import("input");

const Token = enum(u8) { space, name, number, dot, quote, slash, newline, other };
const Mode = enum(u8) { idle, identifier, integer, decimal, quoted, escaped, comment, invalid };

fn classify(byte: u8) Token {
    return switch (byte) {
        ' ', '\t' => .space,
        'a'...'z', 'A'...'Z', '_' => .name,
        '0'...'9' => .number,
        '.' => .dot,
        '"' => .quote,
        '\\' => .slash,
        '\n' => .newline,
        else => .other,
    };
}

noinline fn next(mode: Mode, token: Token) Mode {
    return switch (mode) {
        .idle => switch (token) {
            .space, .newline => .idle,
            .name => .identifier,
            .number => .integer,
            .quote => .quoted,
            .slash => .comment,
            else => .invalid,
        },
        .identifier => switch (token) {
            .name, .number => .identifier,
            .space, .newline => .idle,
            else => .invalid,
        },
        .integer => switch (token) {
            .number => .integer,
            .dot => .decimal,
            .space, .newline => .idle,
            else => .invalid,
        },
        .decimal => switch (token) {
            .number => .decimal,
            .space, .newline => .idle,
            else => .invalid,
        },
        .quoted => switch (token) {
            .quote => .idle,
            .slash => .escaped,
            .newline => .invalid,
            else => .quoted,
        },
        .escaped => .quoted,
        .comment => if (token == .newline) .idle else .comment,
        .invalid => if (token == .space or token == .newline) .idle else .invalid,
    };
}

pub const State = struct {
    text: [3072]u8,
    output: [@typeInfo(Mode).@"enum".fields.len + 1]u32,

    pub fn init(self: *State, seed: u32) void {
        var rng = seed;
        const alphabet = "a 81.3 foo _l XOR \"caf\\e\" /comment\n ! ";
        for (&self.text) |*byte| byte.* = alphabet[(input.next(&rng) >> 16) % alphabet.len];
    }

    pub fn run(self: *State) void {
        var mode: Mode = .idle;
        @memset(&self.output, 0);
        var digest: u32 = 2166136261;
        for (&self.text) |byte| {
            mode = next(mode, classify(byte));
            const id = @intFromEnum(mode);
            self.output[id] += 1;
            digest = (digest ^ id) *% 16777619;
        }
        self.output[self.output.len - 1] = digest;
    }
};
