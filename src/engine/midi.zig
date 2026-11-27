//! MIDI from controllers, as the engine plays it: what a raw message means, and when in the
//! block it came. Every channel counts (omni); what the engine doesn't play is left out.
//! (Aftertouch is two bytes, which `parse` leaves out with the rest of the short ones.)

const std = @import("std");

pub const Message = union(enum) {
    /// Velocity 1 to 127; a note-on with 0 is a note-off.
    note_on: struct { key: u8, velocity: u8 },
    note_off: u8,
    /// The sustain pedal (CC 64), down at 64 and above.
    sustain: bool,
    /// All sound off or all notes off (CC 120, 123).
    all_off,
    /// The pitch wheel, -1 to 1, 0 in the middle.
    bend: f32,
    /// Any other control change (1 is the mod wheel), its value 0 to 127.
    control: struct { number: u8, value: u8 },
};

/// A message at a frame within the block it came in.
pub const Event = struct {
    frame: u32,
    message: Message,
};

/// What the engine can take in one block; JACK's port holds more only in odd bursts.
pub const max_events = 256;

/// Reads one complete message, as JACK hands them over (no running status).
pub fn parse(bytes: []const u8) ?Message {
    if (bytes.len < 3) return null;
    const data1 = bytes[1] & 0x7f;
    const data2 = bytes[2] & 0x7f;
    return switch (bytes[0] & 0xf0) {
        0x90 => if (data2 == 0) .{ .note_off = data1 } else .{ .note_on = .{ .key = data1, .velocity = data2 } },
        0x80 => .{ .note_off = data1 },
        0xb0 => switch (data1) {
            64 => .{ .sustain = data2 >= 64 },
            120, 123 => .all_off,
            // The rest of the channel mode messages, which aren't a knob.
            121...122, 124...127 => null,
            else => .{ .control = .{ .number = data1, .value = data2 } },
        },
        0xe0 => .{ .bend = bendOf(@as(u16, data2) << 7 | data1) },
        else => null,
    };
}

/// The wheel's 14 bits as -1 to 1: the middle is 8192, and both ends reach all the way.
fn bendOf(value: u16) f32 {
    const from_middle = @as(f32, @floatFromInt(value)) - 8192;
    return from_middle / @as(f32, if (from_middle > 0) 8191 else 8192);
}

const testing = std.testing;

/// The controllers there are, by JACK port name, for Settings to list. UI thread.
pub const Devices = struct {
    pub const max = 16;
    names: [max][128]u8 = undefined,
    lens: [max]usize = @splat(0),
    count: usize = 0,

    /// Leaves out what doesn't fit.
    pub fn add(self: *Devices, name: []const u8) void {
        if (self.count == max or name.len > self.names[0].len) return;
        @memcpy(self.names[self.count][0..name.len], name);
        self.lens[self.count] = name.len;
        self.count += 1;
    }

    pub fn port(self: *const Devices, i: usize) []const u8 {
        return self.names[i][0..self.lens[i]];
    }
};

/// What a device is called: its port's name without the client before it or "(capture)"
/// after. Part of the port's name, so it does as a config's `midi` entry.
pub fn deviceName(port: []const u8) []const u8 {
    var name = port;
    if (std.mem.findScalar(u8, name, ':')) |colon| {
        const rest = std.mem.trimStart(u8, name[colon + 1 ..], " ");
        if (rest.len > 0) name = rest;
    }
    const tail = " (capture)";
    if (std.mem.endsWith(u8, name, tail)) name = name[0 .. name.len - tail.len];
    return name;
}

test "a device is named by its port without the bridge or capture" {
    try std.testing.expectEqualStrings("JD-Xi: MIDI 1", deviceName("Midi-Bridge:JD-Xi: MIDI 1 (capture)"));
    try std.testing.expectEqualStrings("Midi Through Port-0", deviceName("Midi-Bridge:Midi Through Port-0 (capture)"));
    try std.testing.expectEqualStrings("plain", deviceName("plain"));
}

test "reads notes, the pedal and all-off on any channel, and leaves out the rest" {
    try testing.expectEqual(Message{ .note_on = .{ .key = 60, .velocity = 100 } }, parse(&.{ 0x90, 60, 100 }).?);
    try testing.expectEqual(Message{ .note_on = .{ .key = 64, .velocity = 1 } }, parse(&.{ 0x9f, 64, 1 }).?);
    try testing.expectEqual(Message{ .note_off = 60 }, parse(&.{ 0x93, 60, 0 }).?);
    try testing.expectEqual(Message{ .note_off = 61 }, parse(&.{ 0x80, 61, 40 }).?);
    try testing.expectEqual(Message{ .sustain = true }, parse(&.{ 0xb0, 64, 127 }).?);
    try testing.expectEqual(Message{ .sustain = false }, parse(&.{ 0xb5, 64, 63 }).?);
    try testing.expectEqual(Message.all_off, parse(&.{ 0xb0, 123, 0 }).?);
    try testing.expectEqual(Message.all_off, parse(&.{ 0xb0, 120, 0 }).?);
    try testing.expectEqual(Message{ .control = .{ .number = 1, .value = 64 } }, parse(&.{ 0xb2, 1, 64 }).?);
    try testing.expectEqual(Message{ .bend = 0 }, parse(&.{ 0xe0, 0, 64 }).?);
    try testing.expectEqual(Message{ .bend = -1 }, parse(&.{ 0xe0, 0, 0 }).?);
    try testing.expectEqual(Message{ .bend = 1 }, parse(&.{ 0xe0, 127, 127 }).?);
    try testing.expect(parse(&.{ 0xb0, 121, 0 }) == null); // reset all controllers
    try testing.expect(parse(&.{0xfe}) == null); // active sensing
    try testing.expect(parse(&.{ 0xf8, 0, 0 }) == null);
    try testing.expect(parse(&.{ 0xd0, 30 }) == null); // aftertouch
    try testing.expect(parse(&.{ 0x90, 60 }) == null);
}
