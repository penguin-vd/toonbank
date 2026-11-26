//! Every visual choice of our plugins' windows: colours, corners, sizes and type. They follow
//! toonbank's "Mono" design (`ui/theme.zig`), so a Toony plugin looks like part of the family in
//! toonbank and in any other host. A plugin brings only its own accent.

const canvas = @import("canvas.zig");
const Color = canvas.Color;

pub const color = struct {
    pub const widget: Color = .hex(0x1a1a1a);
    pub const raised: Color = .hex(0x252525);
    pub const hover: Color = .hex(0x343434);
    pub const line: Color = .hex(0x2c2c2c);
    pub const text: Color = .hex(0xf2f2f2);
    pub const soft: Color = .hex(0x9d9d9d);
    /// What has faded: a damped tail.
    pub const faded: Color = .hex(0x6b6b6b);
    /// A room's floor and walls, seen from above.
    pub const floor: Color = .hex(0x1f1f1f);
    pub const wall: Color = .hex(0x5a5a5a);
};

pub const radius = struct {
    pub const window: f32 = 7;
    pub const panel: f32 = 5;
    pub const small: f32 = 3;
};

pub const header_height: f32 = 44;
pub const pad: f32 = 12;
pub const gap: f32 = 8;
pub const caption_inset: f32 = 12;
pub const caption_top: f32 = 9;

pub const knob = struct {
    pub const size: f32 = 44;
    pub const radius: f32 = 17;
    pub const track: f32 = 4;
    pub const needle: f32 = 2.6;
    pub const needle_from: f32 = 6;
    pub const needle_to: f32 = 15;
    /// The knob's column: the dial, its name and its value.
    pub const width: f32 = 64;
    /// Pixels of drag for the whole range; with Shift, ten times as many.
    pub const drag_range: f32 = 160;
    pub const fine: f32 = 10;
    pub const wheel_step: f32 = 0.02;
    /// The dial sweeps from 135° to 405°, like toonbank's knobs.
    pub const start: f32 = 135;
    pub const sweep: f32 = 270;
};

/// Type: Geist, sized as CSS sizes it (the em).
pub const Type = enum {
    title,
    body,
    label,
    caption,
    small,

    pub fn size(self: Type) f32 {
        return switch (self) {
            .title => 13,
            .body => 12,
            .label, .caption => 11,
            .small => 10,
        };
    }

    pub fn semibold(self: Type) bool {
        return self == .title;
    }
};
