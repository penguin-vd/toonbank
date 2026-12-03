//! Every visual choice in one place: colours, corners, spacing, type and sizes. Components take
//! their values from here; none of them carries a colour or a measure of its own.
//!
//! The design is the "Mono" canvas: greys, white for what is on or playing, colour only to tell
//! channels apart. Slightly rounded corners; only knobs and status dots are round.

const rl = @import("raylib");
const Color = rl.Color;

pub const Palette = struct {
    /// Behind the widgets.
    ground: Color,
    /// A widget and the dock.
    widget: Color,
    /// Buttons, fields and selected rows.
    raised: Color,
    /// Under the mouse, and the empty part of tracks and steps.
    hover: Color,
    line: Color,
    text: Color,
    /// Captions and what is off.
    soft: Color,
    /// What is on or playing.
    accent: Color,
    /// Text and icons on the accent.
    on_accent: Color,
    meter: Color,
    warn: Color,
    alert: Color,
    shadow: Color,
    /// The piano roll's keyboard.
    key_white: Color,
    key_black: Color,
    /// Between white keys, and C's name on its key.
    key_edge: Color,
    key_name: Color,
    channels: [6]Color,
};

pub const mono: Palette = .{
    .ground = hex(0x101010),
    .widget = hex(0x1a1a1a),
    .raised = hex(0x252525),
    .hover = hex(0x343434),
    .line = hex(0x2c2c2c),
    .text = hex(0xf2f2f2),
    .soft = hex(0x9d9d9d),
    .accent = hex(0xf2f2f2),
    .on_accent = hex(0x111111),
    .meter = hex(0x5fd68a),
    .warn = hex(0xe5c15a),
    .alert = hex(0xf0685c),
    .shadow = hex(0x000000),
    .key_white = hex(0xc9c9c9),
    .key_black = hex(0x161616),
    .key_edge = hex(0x8c8c8c),
    .key_name = hex(0x4a4a4a),
    .channels = .{
        hex(0xe0918a), // coral
        hex(0xd6b273), // amber
        hex(0x82c2ac), // mint
        hex(0x86b2d8), // sky
        hex(0xab9fd4), // violet
        hex(0xd597b6), // pink
    },
};

/// The palette in use.
pub const color = mono;

/// A channel keeps its colour for life: it follows the slot.
pub fn channelColor(slot: usize) Color {
    return color.channels[slot % color.channels.len];
}

/// Patterns on the playlist: the first one white, the rest in the channels' colours.
pub fn patternColor(index: usize) Color {
    if (index % (color.channels.len + 1) == 0) return color.accent;
    const order = [_]usize{ 1, 4, 5, 2, 3, 0 };
    return color.channels[order[(index - 1) % (color.channels.len + 1) % order.len]];
}

pub const opacity = struct {
    /// Behind a channel's icon and inside a clip.
    pub const tint = 0.2;
    pub const shadow = 0.09;
    /// The lanes of white keys in the piano roll.
    pub const lane = 0.025;
    /// The line under each octave's C in the piano roll.
    pub const octave = 0.06;
    /// Inside the selection box.
    pub const box = 0.06;
    /// Its edge.
    pub const box_edge = 0.6;
    /// Grid lines finer than a bar.
    pub const faint = 0.45;
    /// Over what lies past a pattern's end.
    pub const beyond = 0.4;
    /// What a fade takes away of an audio clip, shaded off, and the line along it.
    pub const fade_shade = 0.8;
    pub const fade_edge = 0.7;
    /// Over the lanes outside the part of the song that plays round.
    pub const loop_dim = 0.3;
    /// A muted track's clips.
    pub const muted = 0.35;
    /// The other channels' notes behind the piano roll's own.
    pub const ghost = 0.22;
};

pub const radius = struct {
    /// Widgets and the dock.
    pub const widget = 8;
    /// Buttons, fields and rows.
    pub const control = 6;
    /// Steps, handles and small things.
    pub const small = 4;
    /// The grips on a clip.
    pub const grip = 2;
};

/// Straight pieces per rounded corner.
pub const corner_segments = 8;

pub const space = struct {
    pub const xs = 4;
    pub const s = 8;
    pub const m = 12;
    pub const l = 16;
    pub const xl = 24;
};

/// Type styles. Sizes are CSS pixels, as on the design canvas.
pub const TextStyle = enum {
    caption,
    label,
    body,
    strong,
    title,
    display,
    wordmark,

    pub const Weight = enum { regular, semibold, bold };
    pub const Spec = struct { weight: Weight, size: f32, tracking: f32 = 0 };

    pub fn spec(self: TextStyle) Spec {
        return switch (self) {
            .caption => .{ .weight = .regular, .size = 10 },
            .label => .{ .weight = .regular, .size = 11 },
            .body => .{ .weight = .regular, .size = 12 },
            .strong => .{ .weight = .semibold, .size = 12 },
            .title => .{ .weight = .semibold, .size = 13 },
            .display => .{ .weight = .semibold, .size = 20, .tracking = -0.3 },
            .wordmark => .{ .weight = .bold, .size = 24, .tracking = -0.5 },
        };
    }
};

pub const window = struct {
    pub const width = 1180;
    pub const height = 640;
    pub const min_width = 980;
    pub const min_height = 480;
};

/// The area the widgets float in.
pub const desktop = struct {
    pub const margin = space.m;
    pub const gap = space.m;
    /// Of the room beside the browser, the part the upper widget gets when they lay themselves out.
    pub const upper_share = 0.58;
};

/// The frame every widget shares.
pub const widget = struct {
    pub const title_height = 44;
    pub const title_pad = space.l;
    /// The title's own room before anything a widget adds beside it.
    pub const title_width = 96;
    /// The close button.
    pub const close = 26;
    pub const close_inset = space.s + 2;
    pub const resize_grip = 16;
    /// The grip's two strokes: distance from the corner, how far each reaches, their weight.
    pub const grip_inset = 4;
    pub const grip_strokes = [_]f32{ 4, 8 };
    pub const grip_weight = 1.5;
    /// Soft shadow: this many rings, each a step further out.
    pub const shadow_rings = 5;
    pub const shadow_step = 3;
    pub const shadow_drop = 6;
};

pub const dock = struct {
    pub const height = 60;
    pub const pad = space.m;
    /// The logo's icon, and with the project's name beside it the button for the project menu.
    pub const logo = 32;
    pub const project_width = 176;
    pub const logo_gap = space.s + 2;
    pub const project_pad = space.xs;
    pub const tempo_width = 80;
    pub const position_width = 84;
    pub const stop = 36;
    pub const play_width = 48;
    /// What play plays: the song or a pattern, each as a tile with a little picture of itself.
    pub const tile_height = 40;
    pub const song_width = 92;
    pub const song_narrow = 56;
    pub const pattern_width = 150;
    pub const picture_width = 40;
    pub const picture_height = 22;
    /// The song's picture: a line per track, the first few.
    pub const picture_rows = 4;
    pub const picture_line = 5;
    pub const tile_gap = 2;
    pub const tile_pad = space.s;
    /// The snap's ruler and its label.
    pub const snap_width = 72;
    pub const ruler_height = 12;
    pub const toggle = 36;
    pub const toggle_height = 40;
    pub const toggle_icon = 16;
    pub const toggle_dot = 4;
    pub const toggle_dot_gap = 4;
    pub const number_pad = space.xs;
    pub const unit_gap = space.xs + 1;
    /// Puts a small unit on a large number's baseline, as a part of their height difference.
    pub const baseline = 0.72;
    pub const meter_width = 92;
    pub const meter_height = 3;
    /// From the dock's middle up to the first meter.
    pub const meter_rise = 12;
    pub const status_height = 14;
    pub const small_gap = space.xs + 2;
    pub const group_gap = space.l + 2;
    /// The pattern list's tiles.
    pub const patterns_columns = 3;
};

/// A pattern in miniature, in the dock and the pattern list.
pub const picture = struct {
    pub const note_weight = 2;
};

/// The snap's ruler.
pub const snap = struct {
    pub const beat_share = 0.7;
    pub const line_share = 0.4;
    /// In the snap list, before each label.
    pub const list_ruler = 56;
    pub const list_ruler_height = 10;
};

pub const browser = struct {
    pub const width = 250;
    pub const pad = space.s + 2;
    pub const search_height = 32;
    pub const caption_height = 22;
    pub const row_height = 27;
    pub const indent = space.l;
    pub const icon = 14;
    pub const preview_height = 100;
    pub const waveform_height = 40;
    pub const scroll_rows = 3;
};

pub const channels = struct {
    pub const default_width = 820;
    pub const default_height = 280;
    pub const min_width = 680;
    pub const min_height = 150;
    pub const pad = space.m;
    /// The small names above the columns.
    pub const header_height = 18;
    pub const row_height = 44;
    pub const row_gap = 2;
    /// The mute light's room.
    pub const mute_width = 26;
    pub const icon_button = 30;
    pub const icon = 14;
    pub const gap = space.s + 2;
    pub const row_inset = space.xs;
    /// The name's share of a row, kept between its bounds.
    pub const name_share = 0.16;
    pub const name_min = 80;
    pub const name_max = 150;
    pub const knob = 26;
    pub const slider_width = 70;
    /// The mixer insert the channel plays into, a dropdown.
    pub const insert_width = 124;
    pub const insert_number = 18;
    /// Opens a plugin's parameters and window.
    pub const editor_button = 28;
    /// The picture of the channel's notes in the pattern, which opens the piano roll.
    pub const notes_height = 32;
    pub const notes_min = 60;
    pub const note_weight = 3;
    /// The add button in the title bar.
    pub const add_width = 72;
};

pub const mixer = struct {
    pub const default_width = 940;
    pub const default_height = 420;
    pub const min_width = 360;
    pub const min_height = 300;
    pub const pad = space.s;
    pub const strip_width = 54;
    pub const strip_gap = 2;
    /// Between the master and the inserts.
    pub const master_gap = 12;
    /// Inside a strip, above and below, and between its parts.
    pub const strip_pad = 6;
    pub const part_gap = 6;
    pub const name_height = 16;
    pub const knob = 26;
    pub const meter_width = 4;
    pub const meter_gap = 2;
    /// Between the meters and the fader.
    pub const fader_gap = 9;
    pub const fader_width = 20;
    pub const fader_track = 4;
    pub const handle_height = 10;
    pub const value_height = 14;
    pub const mute = 14;
    /// The fader's travel per wheel notch.
    pub const fader_per_notch = 0.02;
    /// The panel beside the strips: the chosen insert's sends.
    pub const panel_width = 172;
    pub const panel_gap = space.m;
    pub const panel_title = 22;
    pub const panel_label = 20;
    pub const send_height = 26;
    pub const send_remove = 18;
    /// A send's level per pixel dragged, as fader travel.
    pub const send_per_pixel = 0.005;
    /// An effect's on light, and the room it is clicked in.
    pub const light = 8;
    pub const light_area = 18;
};

/// The effect widget.
pub const effect = struct {
    /// Room for seven knobs in a row: the equalizer's.
    pub const default_width = 7 * cell_width + 2 * pad;
    pub const default_height = 210;
    pub const min_width = 260;
    pub const min_height = 170;
    pub const pad = space.m;
    pub const gap = space.s;
    pub const knob = 36;
    pub const cell_width = 72;
    pub const cell_height = 84;
    pub const caption = 15;
    /// The on light left of the name in the title bar, and the room it is clicked in.
    pub const power = 22;
    /// The title bar's Plugin and Parameters, the plugin's editor or its parameters.
    pub const tab_height = 26;
    pub const tab_plugin = 64;
    pub const tab_parameters = 92;
    pub const tab_gap = 2;
    /// The search above a plugin's parameters.
    pub const search_height = 28;
    /// A plugin's parameters, one row each: name, slider, value.
    pub const param_height = 28;
    pub const param_name_share = 0.4;
    pub const param_value_width = 96;
};

pub const playlist = struct {
    pub const default_width = 900;
    pub const default_height = 420;
    pub const min_width = 620;
    pub const min_height = 180;
    pub const pad = space.s + 2;
    /// The pattern the pencil places, in the title bar.
    pub const brush_width = 130;
    pub const patterns_width = 150;
    pub const pattern_height = 30;
    pub const swatch = 9;
    pub const ruler_height = 22;
    pub const header_width = 110;
    /// The mute light's room in a track's header.
    pub const light_width = 24;
    pub const track_height = 44;
    /// Ctrl and the wheel over the headers make tracks this low or this tall.
    pub const track_min = 24;
    pub const track_max = 140;
    pub const clip_inset = 2;
    pub const clip_title = 14;
    pub const note_weight = 2;
    /// Half the height of an audio clip's waveform where it is silent: a line, so it shows.
    pub const wave_floor = 0.5;
    pub const selected_ring = 1.5;
    /// Zoom, in pixels per bar.
    pub const bar_width = 64;
    /// Low enough for a long recording (hundreds of bars) to fit.
    pub const bar_min = 0.5;
    pub const bar_max = 256;
    /// Bars are numbered at least this far apart: every one, else every 4th, 16th, ...
    pub const numbered_min = 28;
    /// Bar lines at least this far apart, counted the same way.
    pub const line_min = 6;
    /// From this on, the beats have lines.
    pub const beats_min = 48;
    pub const resize_edge = 8;
    /// An audio clip's gain, after its name; shown on clips at least `gain_min_clip` wide.
    pub const gain_width = 48;
    pub const gain_min_clip = 72;
    /// The squares that set an audio clip's fades, at the top corners of its waveform.
    pub const fade_handle = 12;
    /// What is drawn of it.
    pub const fade_grip = 7;
    pub const fade_line = 1;
    pub const slice_line = 1;
    /// The part of the song that plays round, as a bar along the ruler's foot.
    pub const loop_bar = 3;
    pub const playhead = 2;
    pub const playhead_dot = 5;
};

pub const piano = struct {
    pub const default_width = 960;
    pub const default_height = 520;
    pub const min_width = 680;
    pub const min_height = 300;
    pub const pad = space.s + 2;
    /// The keyboard, and the gap between it and the grid.
    pub const keys_width = 56;
    pub const keys_gap = space.s;
    /// A key's row, and how far it zooms.
    pub const key_height = 22;
    pub const key_min = 10;
    pub const key_max = 40;
    /// Lower rows leave the names off notes and keys.
    pub const named_height = 15;
    /// A black key's length, as a part of a white one's.
    pub const black_share = 0.6;
    /// Between a note and its row's edges.
    pub const note_inset = 2;
    pub const ruler_height = 24;
    pub const ruler_tick = 5;
    /// The playhead's head on the ruler.
    pub const head_width = 12;
    pub const head_height = 8;
    /// The bar that names the lane and folds it.
    pub const lane_bar = 30;
    pub const lane_toggle = 24;
    pub const lane_chevron = 10;
    pub const channel_width = 140;
    pub const tool = 28;
    pub const tool_gap = 2;
    pub const tool_icon = 14;
    pub const edit_width = 70;
    /// The pattern's name shows in the title bar only with this much room.
    pub const pattern_min = 56;
    /// The selection's ring, outside the note.
    pub const ring = 1.5;
    /// A muted note's outline.
    pub const muted_line = 1.5;
    /// The slice tool's line.
    pub const slice_line = 2;
    pub const lane_height = 72;
    pub const lane_stem = 2;
    pub const lane_dot = 4;
    /// How near a stem the mouse must pass to set it.
    pub const lane_reach = 5;
    /// Near the middle of a two-sided lane, a value snaps to it.
    pub const lane_centre = 0.05;
    /// Zoom, in pixels per beat.
    pub const beat_width = 64;
    pub const beat_min = 16;
    pub const beat_max = 320;
    pub const resize_edge = 6;
    /// Wider notes show their name.
    pub const named_width = 26;
    pub const scroll_keys = 3;
    pub const playhead = 2;
};

pub const knob = struct {
    pub const stroke = 3;
    pub const needle = 2.5;
    /// Where the needle starts, as a part of the radius.
    pub const needle_from = 0.25;
    /// Degrees clockwise from three o'clock.
    pub const start = 135;
    pub const sweep = 270;
};

/// The light that mutes a channel, a track or a MIDI input.
pub const mute = struct {
    pub const dot = 8;
};

pub const slider = struct {
    pub const height = 14;
    pub const track = 4;
    pub const handle_width = 6;
};

pub const meter = struct {
    pub const floor_db = -60.0;
    pub const ceiling_db = 6.0;
    pub const hot_db = -12.0;
    pub const fall_db_per_second = 30.0;
};

pub const field = struct {
    pub const icon = 12;
    pub const caret_width = 1;
    pub const blink_seconds = 0.5;
};

/// The mouse's own shapes (`cursor.zig`), on a square of `size`.
pub const cursor = struct {
    pub const size = 32;
    /// The dark edge around the light lines.
    pub const edge = 1.25;
    pub const stroke = 1.6;
    /// Half the length of a resize arrow and of the text bar.
    pub const reach = 8;
    pub const head = 4;
    /// Half the cross a tool acts at, and its icon beside it.
    pub const cross = 4;
    pub const icon = 15;
};

pub const scrollbar = struct {
    pub const thickness = 4;
    /// Between what scrolls and its bar.
    pub const gap = 3;
    pub const thumb_min = 24;
};

pub const tooltip = struct {
    pub const pad = space.s;
    pub const height = 24;
    pub const offset = 14;
};

pub const dropdown = struct {
    pub const height = 28;
    pub const width = 150;
    /// For lists with shortcuts beside their items.
    pub const wide = 190;
    /// For lists with long items.
    pub const widest = 250;
    /// A colour's dot before a label.
    pub const dot = 8;
    pub const row_height = 26;
    pub const pad = space.xs;
    pub const gap = space.xs;
    pub const text_pad = space.s + 2;
    pub const caption_gap = 6;
    pub const chevron = 8;
    /// A list of tiles, each a picture over its label.
    pub const tile_width = 92;
    pub const tile_height = 54;
    pub const tile_gap = 6;
    pub const tile_pad = space.s;
    pub const tile_inset = 6;
    pub const tile_label = 14;
    pub const tile_ring = 1.5;
    /// The colours to choose from, in a row of this many small squares.
    pub const color_columns = 4;
    pub const swatch = 34;
    pub const swatch_inset = 5;
};

pub const dialog = struct {
    pub const width = 420;
    /// The card of keys and gestures: two columns, each its keys and what they do.
    pub const help_width = 860;
    pub const help_row = 20;
    pub const help_keys = 150;
    pub const menu_width = 240;
    pub const pad = space.l;
    /// A line of text.
    pub const line = 28;
    pub const field_height = 32;
    pub const button_width = 108;
    pub const button_height = 32;
    pub const row_height = 30;
    pub const list_rows = 7;
    /// How dark the window gets behind a dialog.
    pub const dim = 0.6;
    /// A row of options, with its name before them.
    pub const option_row = 34;
    pub const option_label = 64;
    pub const option_width = 100;
    pub const option_height = 26;
    pub const option_gap = 2;
    /// A progress bar.
    pub const bar_height = 4;
};

/// The Settings dialog: sections of rows, scrolling when the window is short.
pub const settings = struct {
    pub const width = 640;
    /// A section's name, with room above it.
    pub const heading = 32;
    pub const row = 30;
    /// Before a row's text, inside its hover.
    pub const row_pad = 6;
    /// The room of the light that turns a MIDI input on.
    pub const toggle = 22;
    pub const remove_icon = 9;
    pub const add_icon = 10;
    /// Buffer sizes and helper threads, picked side by side.
    pub const option_row = 34;
    pub const option_label = 96;
    pub const option_width = 56;
    /// Between the rows and the bottom line with Done.
    pub const footer_gap = 14;
    /// From the window's edges when it is short.
    pub const margin = space.l;
};

pub const toast = struct {
    pub const seconds = 6.0;
    pub const height = 32;
    pub const pad = space.m;
};

/// How things respond to the mouse.
pub const feel = struct {
    pub const double_click_seconds = 0.35;
    /// Wheel turns closer together than this are one step to undo.
    pub const wheel_settle_seconds = 0.4;
    pub const drag_threshold = 6;
    /// Knob travel (0 to 1) per pixel dragged and per wheel notch.
    pub const knob_per_pixel = 0.006;
    pub const knob_per_notch = 0.03;
    pub const tempo_per_pixel = 0.5;
    pub const pan_per_pixel = 0.01;
    pub const pan_per_notch = 0.05;
    pub const pitch_per_pixel = 0.1;
    /// Decibels per pixel dragged on a clip's gain.
    pub const gain_per_pixel = 0.1;
    /// Zoom per wheel notch with Ctrl.
    pub const zoom_per_notch = 1.15;
};

fn hex(value: u24) Color {
    return .init(@intCast(value >> 16), @intCast((value >> 8) & 0xff), @intCast(value & 0xff), 255);
}
