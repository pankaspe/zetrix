//! Zetrix — a falling-blocks (like a tetris) game for the terminal.
//! Dev: Andrea JB
//! Build:     zig build-exe main.zig -O ReleaseSafe --name zetrix
//! Controls:  ← → move · ↓ soft drop · ↑/x rotate · z rotate back
//!            space hard drop · c hold · p pause · r restart · q quit
const std = @import("std");
const linux = std.os.linux;
const width = 10;
const height = 20;
const lock_ms = 500;
const hline = "────────────────────"; // 2 * width
const Shape = struct { n: i8, cells: [4][2]i8 };
const shapes = [7]Shape{
    .{ .n = 4, .cells = .{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 } } }, // I
    .{ .n = 2, .cells = .{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } } }, // O
    .{ .n = 3, .cells = .{ .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } } }, // T
    .{ .n = 3, .cells = .{ .{ 1, 0 }, .{ 2, 0 }, .{ 0, 1 }, .{ 1, 1 } } }, // S
    .{ .n = 3, .cells = .{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 2, 1 } } }, // Z
    .{ .n = 3, .cells = .{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } } }, // J
    .{ .n = 3, .cells = .{ .{ 2, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } } }, // L
};

// Tokyo Night palette (truecolor), index = piece kind + 1.
const colors = [8][]const u8{
    "59;66;97", // empty
    "125;207;255", // cyan
    "224;175;104", // yellow
    "187;154;247", // purple
    "158;206;106", // green
    "247;118;142", // red
    "122;162;247", // blue
    "255;158;100", // orange
};

/// ANSI escape sequences for the UI text styles.
const style = struct {
    const accent = "\x1b[1;38;2;122;162;247m";
    const text = "\x1b[38;2;192;202;245m";
    const dim = "\x1b[38;2;86;95;137m";
    const reset = "\x1b[0m";
};

const Piece = struct {
    kind: u3,
    cells: [4][2]i8,
    x: i8,
    y: i8,
};

const Rng = struct {
    s: u64,
    fn next(self: *Rng) u64 {
        var x = self.s;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.s = x;
        return x;
    }
};

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

var out_buf: [32 * 1024]u8 = undefined;
var out_len: usize = 0;

fn put(s: []const u8) void {
    if (out_len + s.len > out_buf.len) flush();
    @memcpy(out_buf[out_len..][0..s.len], s);
    out_len += s.len;
}

fn print(comptime f: []const u8, args: anytype) void {
    if (out_len + 256 > out_buf.len) flush();
    const s = std.fmt.bufPrint(out_buf[out_len..], f, args) catch return;
    out_len += s.len;
}

fn fg(c: u8) void {
    print("\x1b[38;2;{s}m", .{colors[c]});
}

fn flush() void {
    var off: usize = 0;
    while (off < out_len) {
        const r = linux.write(1, out_buf[off..].ptr, out_len - off);
        switch (linux.errno(r)) {
            .SUCCESS => off += r,
            .INTR, .AGAIN => continue,
            else => break,
        }
    }
    out_len = 0;
}

const Game = struct {
    board: [height][width]u8 = @splat(@splat(0)),
    cur: Piece = undefined,
    hold: ?u3 = null,
    can_hold: bool = true,
    bag: [7]u3 = undefined,
    bag_i: usize = 7,
    queue: [3]u3 = undefined,
    rng: Rng,
    score: u32 = 0,
    lines: u32 = 0,
    level: u32 = 1,
    combo: u32 = 0,
    over: bool = false,
    paused: bool = false,
    last_fall: i64 = 0,
    lock_start: ?i64 = null,
    lock_resets: u8 = 0,
    msg: []const u8 = "",
    msg_until: i64 = 0,

    fn init(seed: u64) Game {
        var g = Game{ .rng = .{ .s = seed | 1 } };
        for (&g.queue) |*q| q.* = g.drawFromBag();
        g.spawnNext();
        g.last_fall = nowMs();
        return g;
    }

    /// 7-bag: every piece comes out once per round, in random order.
    fn drawFromBag(g: *Game) u3 {
        if (g.bag_i == 7) {
            g.bag = .{ 0, 1, 2, 3, 4, 5, 6 };
            var i: usize = 6;
            while (i > 0) : (i -= 1) {
                const j: usize = @intCast(g.rng.next() % (i + 1));
                std.mem.swap(u3, &g.bag[i], &g.bag[j]);
            }
            g.bag_i = 0;
        }
        defer g.bag_i += 1;
        return g.bag[g.bag_i];
    }

    fn spawnNext(g: *Game) void {
        const k = g.queue[0];
        g.queue[0] = g.queue[1];
        g.queue[1] = g.queue[2];
        g.queue[2] = g.drawFromBag();
        g.spawn(k);
    }

    fn spawn(g: *Game, k: u3) void {
        const s = shapes[k];
        g.cur = .{
            .kind = k,
            .cells = s.cells,
            .x = @divTrunc(width - s.n, 2),
            .y = if (k == 0) -1 else 0,
        };
        g.lock_start = null;
        g.lock_resets = 0;
        if (!g.fits(g.cur.cells, g.cur.x, g.cur.y)) g.over = true;
    }

    fn fits(g: *const Game, cells: [4][2]i8, x: i8, y: i8) bool {
        for (cells) |c| {
            const cx = x + c[0];
            const cy = y + c[1];
            if (cx < 0 or cx >= width or cy >= height) return false;
            if (cy >= 0 and g.board[@intCast(cy)][@intCast(cx)] != 0) return false;
        }
        return true;
    }

    /// Every successful move while the piece is resting delays the lock (at most 15 times).
    fn touched(g: *Game) void {
        if (g.lock_start != null and g.lock_resets < 15) {
            g.lock_start = nowMs();
            g.lock_resets += 1;
        }
    }

    fn tryMove(g: *Game, dx: i8, dy: i8) bool {
        if (!g.fits(g.cur.cells, g.cur.x + dx, g.cur.y + dy)) return false;
        g.cur.x += dx;
        g.cur.y += dy;
        g.touched();
        return true;
    }

    fn rotate(g: *Game, cw: bool) void {
        const n = shapes[g.cur.kind].n;
        if (n == 2) return;
        var nc: [4][2]i8 = undefined;
        for (g.cur.cells, 0..) |c, i| {
            nc[i] = if (cw) .{ n - 1 - c[1], c[0] } else .{ c[1], n - 1 - c[0] };
        }
        // If the rotation hits something, try nudging the piece a little.
        const kicks = [_][2]i8{
            .{ 0, 0 },
            .{ -1, 0 },
            .{ 1, 0 },
            .{ 0, -1 },
            .{ -2, 0 },
            .{ 2, 0 },
            .{ -1, -1 },
            .{ 1, -1 },
        };
        for (kicks) |k| {
            if (g.fits(nc, g.cur.x + k[0], g.cur.y + k[1])) {
                g.cur.cells = nc;
                g.cur.x += k[0];
                g.cur.y += k[1];
                g.touched();
                return;
            }
        }
    }

    fn dropDist(g: *const Game) i8 {
        var d: i8 = 0;
        while (g.fits(g.cur.cells, g.cur.x, g.cur.y + d + 1)) d += 1;
        return d;
    }

    fn hardDrop(g: *Game) void {
        const d = g.dropDist();
        g.cur.y += d;
        g.score += 2 * @as(u32, @intCast(d));
        g.lock();
    }

    fn holdPiece(g: *Game) void {
        if (!g.can_hold) return;
        const k = g.cur.kind;
        if (g.hold) |h| g.spawn(h) else g.spawnNext();
        g.hold = k;
        g.can_hold = false;
        g.last_fall = nowMs();
    }

    fn lock(g: *Game) void {
        for (g.cur.cells) |c| {
            const cx = g.cur.x + c[0];
            const cy = g.cur.y + c[1];
            if (cy < 0) {
                g.over = true;
                return;
            }
            g.board[@intCast(cy)][@intCast(cx)] = @as(u8, g.cur.kind) + 1;
        }
        g.clearLines();
        g.can_hold = true;
        g.spawnNext();
        g.last_fall = nowMs();
    }

    fn clearLines(g: *Game) void {
        var cleared: u32 = 0;
        var dst: usize = height;
        var src: usize = height;
        while (src > 0) {
            src -= 1;
            const full = for (g.board[src]) |c| {
                if (c == 0) break false;
            } else true;
            if (full) {
                cleared += 1;
            } else {
                dst -= 1;
                g.board[dst] = g.board[src];
            }
        }
        while (dst > 0) {
            dst -= 1;
            g.board[dst] = @splat(0);
        }
        if (cleared == 0) {
            g.combo = 0;
            return;
        }
        const base = [5]u32{ 0, 100, 300, 500, 800 };
        g.score += (base[cleared] + 50 * g.combo) * g.level;
        g.combo += 1;
        g.lines += cleared;
        const new_level = g.lines / 10 + 1;
        const names = [5][]const u8{ "", "Single", "Double", "Triple", "QUADRUPLE!" };
        g.msg = names[cleared];
        if (new_level > g.level) g.msg = "Level up!";
        g.level = new_level;
        g.msg_until = nowMs() + 1200;
    }

    fn gravityMs(g: *const Game) i64 {
        const lv: i64 = @min(g.level, 15);
        return 800 - (lv - 1) * 52;
    }

    /// Advances time; returns true if anything on screen changed.
    fn update(g: *Game, now: i64) bool {
        if (g.over or g.paused) return false;
        var changed = false;
        if (g.msg.len > 0 and now >= g.msg_until) {
            g.msg = "";
            changed = true;
        }
        if (!g.fits(g.cur.cells, g.cur.x, g.cur.y + 1)) {
            if (g.lock_start) |t| {
                if (now - t >= lock_ms) {
                    g.lock();
                    return true;
                }
            } else g.lock_start = now;
        } else {
            g.lock_start = null;
            if (now - g.last_fall >= g.gravityMs()) {
                g.cur.y += 1;
                g.last_fall = now;
                changed = true;
            }
        }
        return changed;
    }

    /// Handles a key; returns false when the game should quit.
    fn key(g: *Game, k: u8) bool {
        switch (k) {
            'q', 3 => return false,
            'r' => g.* = Game.init(g.rng.next()),
            'p' => if (!g.over) {
                g.paused = !g.paused;
                g.last_fall = nowMs();
            },
            else => {},
        }
        if (g.over or g.paused) return true;
        switch (k) {
            'a', 'h' => _ = g.tryMove(-1, 0),
            'd', 'l' => _ = g.tryMove(1, 0),
            's', 'j' => if (g.tryMove(0, 1)) {
                g.score += 1;
                g.last_fall = nowMs();
            },
            'x', 'w', 'k' => g.rotate(true),
            'z' => g.rotate(false),
            ' ' => g.hardDrop(),
            'c' => g.holdPiece(),
            else => {},
        }
        return true;
    }

    fn render(g: *const Game) void {
        // Display grid: 0 empty, 1..7 locked/active, 9..15 ghost.
        var view = g.board;
        if (!g.over) {
            const gy = g.cur.y + g.dropDist();
            for (g.cur.cells) |c| {
                const cx: usize = @intCast(g.cur.x + c[0]);
                const cy = gy + c[1];
                if (cy < 0) continue;
                const cell = &view[@intCast(cy)][cx];
                if (cell.* == 0) cell.* = 9 + @as(u8, g.cur.kind);
            }
            for (g.cur.cells) |c| {
                const cy = g.cur.y + c[1];
                if (cy >= 0) view[@intCast(cy)][@intCast(g.cur.x + c[0])] = 1 + @as(u8, g.cur.kind);
            }
        }

        put("\x1b[H");
        var r: usize = 0;
        while (r < height + 2) : (r += 1) {
            put("  " ++ style.dim);
            if (r == 0) {
                put("╭" ++ hline ++ "╮");
            } else if (r == height + 1) {
                put("╰" ++ hline ++ "╯");
            } else if (g.overlay(r - 1)) |text| {
                print("│" ++ style.accent ++ "{s: ^20}" ++ style.dim ++ "│", .{text});
            } else {
                put("│");
                for (view[r - 1]) |v| {
                    if (v == 0) {
                        fg(0);
                        put(" ·");
                    } else if (v >= 9) {
                        fg(v - 8);
                        put("░░");
                    } else {
                        fg(v);
                        put("██");
                    }
                }
                put(style.dim ++ "│");
            }
            put(style.reset);
            g.side(r);
            put(style.reset ++ "\x1b[K\r\n");
        }
        put(style.dim ++ "  ←→ move  ↓ down  ↑/x z rotate  space drop\x1b[K\r\n");
        put("  c hold  p pause  r restart  q quit" ++ style.reset ++ "\x1b[K\x1b[J");
    }

    fn overlay(g: *const Game, row: usize) ?[]const u8 {
        if (!g.over and !g.paused) return null;
        return switch (row) {
            8, 12 => "",
            9 => if (g.over) "GAME OVER" else "PAUSED",
            10 => "",
            11 => if (g.over) "r restart" else "p resume",
            else => null,
        };
    }

    fn side(g: *const Game, r: usize) void {
        put("   ");
        switch (r) {
            1 => put(style.accent ++ "Z E T R I X"),
            3 => put(style.text ++ "HOLD"),
            4, 5 => mini(g.hold, @intCast(r - 4), !g.can_hold),
            7 => put(style.text ++ "NEXT"),
            8, 9 => mini(g.queue[0], @intCast(r - 8), false),
            11, 12 => mini(g.queue[1], @intCast(r - 11), true),
            14, 15 => mini(g.queue[2], @intCast(r - 14), true),
            17 => print(style.dim ++ "Score   " ++ style.text ++ "{d}", .{g.score}),
            18 => print(style.dim ++ "Level   " ++ style.text ++ "{d}", .{g.level}),
            19 => print(style.dim ++ "Lines   " ++ style.text ++ "{d}", .{g.lines}),
            20 => if (g.msg.len > 0) print(style.accent ++ "{s}", .{g.msg}),
            else => {},
        }
    }
};

/// Draws one row (0 or 1) of a miniature piece.
fn mini(kind: ?u3, row: i8, dim: bool) void {
    const k = kind orelse return;
    const s = shapes[k];
    const off: i8 = if (k == 0) 1 else 0;
    if (dim) put(style.dim) else fg(@as(u8, k) + 1);
    var x: i8 = 0;
    while (x < 4) : (x += 1) {
        const hit = for (s.cells) |c| {
            if (c[0] == x and c[1] - off == row) break true;
        } else false;
        put(if (hit) "██" else "  ");
    }
}

/// A decoded key press: the game command (0 = ignored) and how many input bytes it used.
const Key = struct { code: u8, len: usize };

/// Decodes the key at the start of `bytes`, which must not be empty.
/// Arrow keys become their letter commands; any other escape sequence is consumed
/// whole and ignored, so its bytes are not mistaken for commands.
fn decodeKey(bytes: []const u8) Key {
    if (bytes[0] != 0x1b) return .{ .code = std.ascii.toLower(bytes[0]), .len = 1 };
    if (bytes.len < 2) return .{ .code = 0, .len = 1 };
    var i: usize = 2;
    switch (bytes[1]) {
        // CSI: ESC [ <parameter/intermediate bytes 0x20..0x3F> <final byte>,
        // e.g. ESC [ C for →, ESC [ 1 ; 5 C for Ctrl+→.
        '[' => {
            while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x3f) i += 1;
        },
        // SS3: ESC O <final byte>, sent by arrows in application cursor mode.
        'O' => {},
        // Alt+key or a lone ESC: drop the ESC, the next byte is handled on its own.
        else => return .{ .code = 0, .len = 1 },
    }
    if (i >= bytes.len) return .{ .code = 0, .len = bytes.len };
    const code: u8 = switch (bytes[i]) {
        'A' => 'x',
        'B' => 's',
        'C' => 'd',
        'D' => 'a',
        else => 0,
    };
    return .{ .code = code, .len = i + 1 };
}

pub fn main() void {
    var orig: linux.termios = undefined;
    if (linux.errno(linux.tcgetattr(0, &orig)) != .SUCCESS) {
        put("zetrix: must be run in a terminal\n");
        flush();
        return;
    }
    var raw = orig;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.cc[@backingInt(linux.V.MIN)] = 0;
    raw.cc[@backingInt(linux.V.TIME)] = 0;
    _ = linux.tcsetattr(0, .FLUSH, &raw);
    defer _ = linux.tcsetattr(0, .FLUSH, &orig);

    // Alternate screen + hidden cursor; both restored on exit.
    put("\x1b[?1049h\x1b[?25l\x1b[2J");
    flush();
    defer {
        put(style.reset ++ "\x1b[?25h\x1b[?1049l");
        flush();
    }

    var seed: u64 = 0;
    _ = linux.getrandom(@ptrCast(&seed), @sizeOf(u64), 0);
    seed ^= @bitCast(nowMs());
    var g = Game.init(seed);

    var dirty = true;
    while (true) {
        if (dirty) {
            g.render();
            flush();
            dirty = false;
        }
        var pfd = [1]linux.pollfd{.{ .fd = 0, .events = linux.POLL.IN }};
        _ = linux.poll(&pfd, 1, 16);
        if (pfd[0].revents & linux.POLL.IN != 0) {
            var buf: [64]u8 = undefined;
            const n = linux.read(0, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) continue;
            var i: usize = 0;
            while (i < n) {
                const k = decodeKey(buf[i..n]);
                i += k.len;
                if (!g.key(k.code)) return;
            }
            dirty = true;
        }
        if (g.update(nowMs())) dirty = true;
    }
}
