//! Zero-Allocation Host Example
//!
//! Demonstrates the recommended low-level API for hosts (such as a JS engine's
//! RegExp implementation or high-throughput scanners):
//! - `Regex.compileWithOptions` + `ExecLimits`
//! - Reusable `Scratch` (zero heap allocations once warm) and caller-owned `MatchSlots`
//! - `execAt` + `advanceIndex` loop over WTF-8 and UTF-16 `Subject`s
//! - `Regex.iterator` for allocation-free iteration over all matches
//!
//! Build and run:
//!   zig build examples
//!   ./zig-out/bin/zero_alloc_host

const std = @import("std");
const zregex = @import("zregex");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Compile once; reuse across any number of WTF-8 or UTF-16 subjects.
    const re = try zregex.Regex.compileWithOptions(allocator, "(\\p{Lu}\\p{Ll}+)-(\\d{2,4})", .{
        .unicode = true,
    });
    defer re.deinit();

    // One Scratch per thread, reused across calls (0 allocations once warm).
    var scratch = zregex.Scratch.init(allocator);
    defer scratch.deinit();

    // Caller-owned slot buffer: 2 * (groupCount + 1) slots (group 0 is the match).
    var slot_buf: [6]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = slot_buf[0..re.slotCount()] };
    const limits: zregex.ExecLimits = .{ .max_steps = 500_000 };

    // 1. Allocation-free iteration with Regex.iterator over WTF-8 bytes.
    const utf8_text = "Tickets: Alpha-42, Ωμέγα-2026 and Beta-99";
    std.debug.print("=== WTF-8 iterator ===\n", .{});
    var it = re.iterator(.{ .wtf8 = utf8_text }, &scratch, &out, limits);
    while (try it.next()) |m| {
        const name = utf8_text[m.slots[2].?..m.slots[3].?];
        const code = utf8_text[m.slots[4].?..m.slots[5].?];
        std.debug.print("match [{d}, {d}): {s} (name={s}, code={s})\n", .{
            m.start,
            m.end,
            utf8_text[m.start..m.end],
            name,
            code,
        });
    }

    // 2. Host-style execAt + advanceIndex loop over UTF-16 code units.
    const utf16_text = std.unicode.utf8ToUtf16LeStringLiteral("IDs: 😀 Alpha-42 Beta-99");
    const subj16: zregex.Subject = .{ .utf16 = utf16_text };
    std.debug.print("\n=== UTF-16 execAt loop ===\n", .{});
    var index: usize = 0;
    while (try re.execAt(subj16, index, &scratch, &out, limits)) {
        const start = slot_buf[0].?;
        const end = slot_buf[1].?;
        std.debug.print("utf16 match [{d}, {d}) group1=[{d}, {d}) group2=[{d}, {d})\n", .{
            start,
            end,
            slot_buf[2].?,
            slot_buf[3].?,
            slot_buf[4].?,
            slot_buf[5].?,
        });
        index = if (end == start) re.advanceIndex(subj16, end) else end;
    }
}
