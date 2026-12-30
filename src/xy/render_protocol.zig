//! Internal borrowed render request. No ownership crosses the C boundary.
pub const Config = @import("view_config").Config;
pub const RubySpan = @import("document.zig").RubySpan;
pub const ImeCandidate = extern struct { text: [*]const u8, length: usize };
/// Borrowed VT cells remain immutable for the duration of a foreground draw.
/// `cells` points to `cols * rows` terminal_adapter.Cell values.
pub const TerminalView = extern struct {
    cols: u16,
    rows: u16,
    cursor_col: u16,
    cursor_row: u16,
    cursor_visible: bool,
    cells: [*]const u8,
};
/// Only public form text may be borrowed; seed bytes never enter this view.
pub const PrivateInputView = extern struct {
    field: u8,
    secret_length: u8,
    invalid: u8,
    text: [*]const u8,
    text_length: usize,
};
pub const TouchGlyph = extern struct {
    x: i16 = 0,
    y: i16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    byte_offset: u32 = 0,
};
/// Borrowed geometry filled during a document render so touch handlers can map
/// taps to exact glyph clusters, candidate rows, and status-bar actions.
pub const TouchMap = extern struct {
    valid: u8 = 0,
    axis: u8 = 0,
    popup_count: u8 = 0,
    _pad: u8 = 0,
    popup_x: i16 = 0,
    popup_y: i16 = 0,
    popup_w: u16 = 0,
    popup_row_h: u16 = 0,
    status_y: u16 = 0,
    status_h: u16 = 0,
    glyph_count: u16 = 0,
    end_byte_offset: u32 = 0,
    glyphs: [256]TouchGlyph = @splat(.{}),
};
pub const Request = extern struct {
    workspace: *anyopaque,
    learning: ?*@import("learning_session.zig").Session = null,
    navigation: ?*@import("navigation.zig").State = null,
    frame: [*]u8,
    frame_length: usize,
    config: *const Config,
    text: [*]const u8,
    text_length: usize,
    cursor: usize,
    status: [*]const u8,
    status_length: usize,
    show_cursor: u32,
    reserved_bottom_px: u16 = 0,
    portrait: u8 = 0, // explicit host/fixture selection; native session still uses landscape
    keyboard: u8 = 0, // 0 hidden; 1 letters; 2 shifted letters; 3 symbols; 4 shifted symbols
    book_prose: u32 = 0,
    code_spans: ?[*]const @import("view_config").CodeSpan = null,
    code_count: usize = 0,
    page_mode: u32 = 0, // pre-fitted read-only page; no caret-following crop
    ruby_text: [*]const u8 = "",
    ruby_text_length: usize = 0,
    ruby_spans: ?[*]const RubySpan = null,
    ruby_count: usize = 0,
    private_input: ?*const PrivateInputView = null,
    preedit: [*]const u8 = "",
    preedit_length: usize = 0,
    candidates: ?[*]const ImeCandidate = null,
    candidate_count: u8 = 0,
    candidate_selected: u8 = 0,
    ime_active: u8 = 0,
    touch_map: ?*TouchMap = null,
};
