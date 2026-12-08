//! Stateful, bounded two-pane terminal reader over compiled dictionary presentation data.
const std = @import("std");
const builtin = @import("builtin");
const term = @import("terminal.zig");
const store = @import("store.zig");
const model = @import("model.zig");
const enc = @import("blob_encoder");
const output = @import("output.zig");
const L = std.os.linux;
pub const Theme = @import("args.zig").Theme;
const ReadingState = @import("reading_state.zig").State;
const Search = @import("search.zig").Task;
const MediaJob = @import("media_job.zig");
const creation = @import("page_creation.zig");
const body_actions = @import("body_links.zig");
const external_notice = "External links are unavailable in this terminal";
const reader_media = @import("reader_media.zig");
const library = @import("library.zig");
const Page = enum { saved, history, search, learn, settings, library };
const Focus = enum { search, matches, entry };

const wideHelp = [_][]const u8{ "KEYBOARD", "Type in Search; ↑/↓ moves straight into results", "Enter reads the selected word; Esc steps back", "/ returns to Search from results or reading", "Tab cycles Search → Matches → Reading", "Arrows or j/k move; PgUp/PgDn and Home/End jump", "Ctrl-U clears the query; Ctrl-C/D quits", "[ ] selects a section; e toggles its fold", "d toggles all details; s saves the word", "r random word; 1 Saved 2 History 3 Search", "4 Learn: Tab game; Space reveal; y/n grade", "Quiz: 6-9 answer; Scramble: type then Enter", "v offline speech; m media in desktop player", "5 Settings: arrows adjust limits and appearance", "t cycles terminal/dark/light; q quits outside Search", "Reading: n/p disclosure focus; Space toggles focused body", "Reading: l opens links; Enter follows internal targets", "Any key closes this help" };
const helpScrollHint = "↑↓ scroll PgUp/Dn Home/End Esc close";
const helpCloseHint = "Any key closes help";
fn helpLines(columns: usize) []const []const u8 {
    for (wideHelp) |line| if (term.cellWidth(line) > columns -| 4) return &.{
        "KEYBOARD",
        "Type in Search; ↑↓ selects results",
        "Enter reads; Esc steps back",
        "/ Search; Tab cycles panes",
        "Arrows/j/k move; PgUp/PgDn page",
        "Home/End jump; Ctrl-U clears",
        "Ctrl-C/D quits",
        "[ ] section; e folds; d all details",
        "s saves; r random word",
        "1 Saved; 2 History; 3 Search",
        "4 Learn: Tab game; Space reveal",
        "y/n grade; Quiz: 6-9 answer",
        "Scramble: type then Enter",
        "v offline speech",
        "m media in desktop player",
        "5 Settings: arrows adjust limits",
        "and appearance",
        "t terminal/dark/light theme",
        "q quits outside Search",
        "Reading: n/p disclosure focus",
        "Space toggles focused body",
        "l opens links; Enter follows",
        "Esc returns from link list",
        "Any key closes this help",
    };
    return &wideHelp;
}

fn readingHints(columns: usize) []const u8 {
    const wide = "Esc results  / search  ↑↓ scroll  PgUp/PgDn page  [ ] section  e fold  d all  s save  ? help";
    // Reserve the existing left/right footer margins and measure terminal cells.
    return if (term.cellWidth(wide) <= columns -| 4) wide else "Esc back ↑↓ e fold d details ? help";
}

// Match the existing Qt/Android compiled ISBN form; do not reinterpret
// ordinary titles or nonempty fragments as a source-page action.
fn compiledBookSourcesTarget(target: []const u8, fragment: ?[]const u8) bool {
    if (fragment) |value| if (value.len != 0) return false;
    const prefix = "Special:BookSources/";
    if (!std.mem.startsWith(u8, target, prefix)) return false;
    const isbn = target[prefix.len..];
    if (isbn.len != 10 and isbn.len != 13) return false;
    if (isbn.len == 13 and !std.mem.startsWith(u8, isbn, "978") and
        !std.mem.startsWith(u8, isbn, "979")) return false;
    for (isbn[0 .. isbn.len - 1]) |byte| if (!std.ascii.isDigit(byte)) return false;
    return std.ascii.isDigit(isbn[isbn.len - 1]) or isbn[isbn.len - 1] == 'X';
}

fn studyMeaning(entry: model.Entry) error{InvalidPresentation}!?model.Block {
    if (entry.organization.lexemes.len != 0) {
        var selected: ?model.Block = null;
        for (entry.organization.lexemes) |lexeme| {
            if (lexeme.section >= entry.sections.len) return error.InvalidPresentation;
            const blocks = entry.sections[lexeme.section].blocks;
            for (lexeme.definitions, 0..) |sense, index| {
                if (sense.parent) |parent| if (parent >= index) return error.InvalidPresentation;
                const block = enc.presentation_types.resolveBlockPath(blocks, sense.block, sense.block_path) orelse
                    return error.InvalidPresentation;
                if (selected == null) selected = block.*;
            }
        }
        // An explicit organization with no senses is not permission to guess
        // a clue from supporting body. Validate all addresses before choosing.
        return selected;
    }
    // Preserve the legacy fallback for records without lexical organization.
    for (entry.sections) |section| if (output.firstDefinition(section.blocks, 0)) |block| return block;
    return null;
}
const Palette = struct { base: []const u8, accent: []const u8, muted: []const u8, selected: []const u8 };
fn palette(theme: Theme, color: bool) Palette {
    if (!color) return .{ .base = "\x1b[0m", .accent = "\x1b[1m", .muted = "\x1b[0m", .selected = "\x1b[7m" };
    return switch (theme) {
        .terminal => .{ .base = "\x1b[0m", .accent = "\x1b[1;36m", .muted = "\x1b[2m", .selected = "\x1b[7m" },
        .dark => .{ .base = "\x1b[0;48;2;23;37;30;38;2;228;231;218m", .accent = "\x1b[1;38;2;233;184;138m", .muted = "\x1b[38;2;167;180;166m", .selected = "\x1b[48;2;76;56;39;38;2;233;184;138m" },
        .light => .{ .base = "\x1b[0;47;30m", .accent = "\x1b[1;34m", .muted = "\x1b[38;5;240m", .selected = "\x1b[48;5;252;30m" },
    };
}
// The query retains its original bytes for search and editing. Measure the
// exact escaped display, and scroll only past complete original clusters.
const QueryDisplay = struct { text: []u8, caret_cells: usize };
fn queryDisplay(a: std.mem.Allocator, query: []const u8, cursor: usize, cells: usize) !QueryDisplay {
    var rendered: std.Io.Writer.Allocating = .init(a);
    defer rendered.deinit();
    var boundaries: std.ArrayList(usize) = .empty;
    defer boundaries.deinit(a);
    try boundaries.append(a, 0);
    var raw: usize = 0;
    while (raw < cursor) {
        const end = @min(cursor, term.nextClusterEnd(query, raw));
        try output.terminalText(&rendered.writer, query[raw..end]);
        try boundaries.append(a, rendered.written().len);
        raw = end;
    }
    const rendered_cursor = rendered.written().len;
    try output.terminalText(&rendered.writer, query[cursor..]);
    // Match the single-line field's existing whitespace presentation.
    for (rendered.written()) |*byte| if (byte.* == '\n' or byte.* == '\t') {
        byte.* = ' ';
    };
    var first: usize = 0;
    while (term.cellWidth(rendered.written()[boundaries.items[first]..rendered_cursor]) >= @max(cells, 1)) first += 1;
    const start = boundaries.items[first];
    return .{ .text = try a.dupe(u8, rendered.written()[start..]), .caret_cells = term.cellWidth(rendered.written()[start..rendered_cursor]) };
}

const State = struct {
    io: std.Io = undefined,
    a: std.mem.Allocator,
    db: *store.Store,
    label: []const u8,
    label_owned: bool = false,
    library_names: std.ArrayList([]const u8) = .empty,
    library_selected: usize = 0,
    startup_library: bool = false,
    query: [4096]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    range: store.Range = .{ .start = 0, .end = 0 },
    search: Search = .{},
    folded_search: bool = false,
    exact_title_index: ?usize = null,
    displayed_match_count: usize = 0,
    case_sensitive: bool = true,
    selected: usize = 0,
    scroll: usize = 0,
    focus: Focus = .search,
    theme: Theme,
    color: bool,
    details: bool = false,
    help: bool = false,
    help_offset: usize = 0,
    notice: []const u8 = "",
    media_index: usize = 0,
    media_job: MediaJob.Job = .{},
    reading: ?*ReadingState = null,
    nav: Page = .search,
    filtered: std.ArrayList(usize) = .empty,
    setting: usize = 0,
    confirm_clear_history: bool = false,
    revealed: bool = false,
    section: usize = 0,
    section_count: usize = 0,
    section_indices: std.ArrayList(usize) = .empty,
    section_offset: usize = 0,
    jump_section: bool = false,
    // Own the fragment across BodyLinkState arena resets and record decoding.
    pending_heading: ?struct { record: usize, fragment: []u8 } = null,
    fold_word: ?usize = null,
    disclosures: output.DisclosureState = .{},
    body_links: output.BodyLinkState = .{},
    body_links_open: bool = false,
    edition_offer: ?[32]u8 = null,
    form_editor: ?creation.Editor = null,
    jump_disclosure: bool = false,
    game: enum { cards, quiz, scramble } = .cards,
    choices: [4]usize = @splat(0),
    choice_count: usize = 0,
    answer_query: [4096]u8 = undefined,
    answer_len: usize = 0,
    correct_choice: usize = 0,
    answered: bool = false,
    study_meaning_index: ?usize = null,
    study_has_meaning: bool = false,
    expanded: std.ArrayList(usize) = .empty,
    round: usize = 0,
    correct: usize = 0,
    random: std.Random.DefaultPrng = .init(31337),
    loaded: ?usize = null,
    loaded_unreadable: bool = false,
    text: []const u8 = &.{},
    rows: []term.RenderRow = &.{},
    visual_text: []const u8 = &.{},
    row_origins: []output.FlowOrigin = &.{},
    flow_events: std.ArrayList(output.FlowEvent) = .empty,
    float_unsupported: usize = 0,
    poem_lines: std.ArrayList(term.PoemLine) = .empty,
    wrap_width: usize = 0,
    format_width: usize = 0,
    format_theme: ?Theme = null,
    screen: term.Size = .{},

    fn clearPendingHeading(self: *State) void {
        if (self.pending_heading) |pending| self.a.free(pending.fragment);
        self.pending_heading = null;
    }
    fn deinit(self: *State) void {
        self.clearPendingHeading();
        self.media_job.deinit(self.io);
        if (self.label_owned) self.a.free(self.label);
        for (self.library_names.items) |name| self.a.free(name);
        self.library_names.deinit(self.a);
        self.search.deinit(self.a);
        self.filtered.deinit(self.a);
        self.expanded.deinit(self.a);
        self.disclosures.deinit(self.a);
        self.closeForm();
        self.body_links.deinit();
        self.section_indices.deinit(self.a);
        self.poem_lines.deinit(self.a);
        self.a.free(self.rows);
        self.a.free(self.visual_text);
        self.a.free(self.row_origins);
        self.flow_events.deinit(self.a);
        self.a.free(self.text);
    }
    fn count(self: State) usize {
        return if (self.usesFilteredRecords()) self.filtered.items.len else self.range.end - self.range.start;
    }
    fn recordIndex(self: State, n: usize) usize {
        return if (self.usesFilteredRecords()) self.filtered.items[n] else self.range.start + n;
    }
    fn usesFilteredRecords(self: State) bool {
        return (self.nav == .search and self.folded_search) or self.nav == .saved or self.nav == .history or
            (self.nav == .learn and self.reading != null and self.reading.?.data.study_pool != .all);
    }
    fn navigate(self: *State, page_name: Page) !void {
        self.clearPendingHeading();
        self.closeForm();
        self.body_links_open = false;
        if (page_name == .library) try self.loadLibrary() else self.startup_library = false;
        self.notice = "";
        self.confirm_clear_history = false;
        self.nav = page_name;
        self.selected = 0;
        self.scroll = 0;
        self.loaded = null;
        self.focus = if (page_name == .search) .search else .matches;
        self.filtered.clearRetainingCapacity();
        if (self.reading) |r| {
            const words = if (page_name == .saved or (page_name == .learn and r.data.study_pool == .saved)) r.data.saved else if (page_name == .history or (page_name == .learn and r.data.study_pool == .history)) r.data.history else &.{};
            for (words) |word| if (try self.db.find(word)) |index| try self.filtered.append(self.a, index);
        }
        if (page_name == .learn) {
            self.range = .{ .start = 0, .end = self.db.count() };
            self.focus = .entry;
            self.round = 0;
            self.correct = 0;
            self.nextCard();
        }
        if (page_name == .search) try self.changed();
    }
    fn loadLibrary(self: *State) !void {
        const path = try std.fs.path.join(self.a, &.{ self.db.root, store.catalog.manifest_filename });
        defer self.a.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(16 * 1024 * 1024));
        defer self.a.free(bytes);
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| self.a.free(name);
            names.deinit(self.a);
        }
        var iterator = try store.catalog.Iterator.init(bytes);
        while (try iterator.next()) |entry| {
            const name = try self.a.dupe(u8, entry.heading);
            errdefer self.a.free(name);
            try names.append(self.a, name);
        }
        for (self.library_names.items) |name| self.a.free(name);
        self.library_names.deinit(self.a);
        self.library_names = names;
        self.library_selected = @min(self.library_selected, names.items.len -| 1);
    }
    fn switchDictionary(self: *State, heading: []const u8) !void {
        var next_db = try store.Store.open(self.io, self.a, self.db.root, .language, heading);
        errdefer next_db.deinit();
        try self.adoptDictionary(next_db);
    }
    fn adoptDictionary(self: *State, next_db: store.Store) !void {
        const label = try next_db.labelAlloc(self.a);
        errdefer self.a.free(label);
        var next_reading = ReadingState.init(self.a);
        errdefer next_reading.deinit();
        try next_reading.load(self.io, next_db.root, label);
        const reading = self.reading orelse return error.InvalidArgument;
        try reading.save(self.io);
        self.media_job.cancel(self.io);
        self.db.deinit();
        self.db.* = next_db;
        reading.deinit();
        reading.* = next_reading;
        if (self.label_owned) self.a.free(self.label);
        self.label = label;
        self.label_owned = true;
        self.theme = @fromBackingInt(@intCast(@backingInt(reading.data.theme)));
        self.details = reading.data.details;
        self.nav = .search;
        self.focus = .search;
        self.len = 0;
        self.cursor = 0;
        self.selected = 0;
        self.scroll = 0;
        self.folded_search = false;
        self.range = .{ .start = 0, .end = self.db.count() };
        self.loaded = null;
        self.fold_word = null;
        self.disclosures.reset();
        self.closeForm();
        self.body_links.reset();
        self.body_links_open = false;
        self.jump_disclosure = false;
        self.study_meaning_index = null;
        self.expanded.clearRetainingCapacity();
        self.a.free(self.text);
        self.text = &.{};
        self.poem_lines.clearRetainingCapacity();
        self.a.free(self.rows);
        self.rows = &.{};
        self.notice = "Dictionary opened.";
    }
    fn nextCard(self: *State) void {
        if (self.roundComplete()) return;
        if (self.count() != 0) self.selected = self.random.random().uintLessThan(usize, self.count());
        self.revealed = false;
        self.answered = false;
        self.study_meaning_index = null;
        self.loaded = null;
        self.scroll = 0;
        self.answer_len = 0;
        self.choice_count = @min(self.choices.len, self.count());
        if (self.count() != 0) {
            for (self.choices[0..self.choice_count], 0..) |*choice, i| choice.* = (self.selected + i) % self.count();
            self.correct_choice = self.random.random().uintLessThan(usize, self.choice_count);
            std.mem.swap(usize, &self.choices[0], &self.choices[self.correct_choice]);
        }
    }
    fn roundComplete(self: State) bool {
        return if (self.reading) |r| self.round >= r.data.quiz_length else false;
    }
    fn decodeEntry(self: *State, raw: *const store.Store.Raw) !?model.DecodedEntry {
        return model.fromRecord(self.a, raw.record) catch |err| switch (err) {
            error.InvalidPresentation => null,
            else => return err,
        };
    }
    fn entryReadable(self: *State, index: usize) !bool {
        if (self.loaded == index) return !self.loaded_unreadable;
        var raw = try self.db.recordAlloc(self.a, index);
        defer raw.deinit();
        var doc = (try self.decodeEntry(&raw)) orelse return false;
        doc.deinit();
        return true;
    }
    fn hasStudyMeaning(self: *State) !bool {
        if (self.count() == 0) return false;
        const index = self.recordIndex(self.selected);
        if (self.study_meaning_index != index) {
            var record = try self.db.recordAlloc(self.a, index);
            defer record.deinit();
            self.study_has_meaning = false;
            if (try self.decodeEntry(&record)) |decoded| {
                var doc = decoded;
                defer doc.deinit();
                self.study_has_meaning = (try studyMeaning(doc.entry)) != null;
            }
            self.study_meaning_index = index;
        }
        return self.study_has_meaning;
    }
    fn answer(self: *State, correct: bool) !void {
        if (self.answered or self.roundComplete() or self.count() == 0) return;
        // Reading material is not automatically a structured study clue.
        if (!try self.hasStudyMeaning()) return;
        self.round += 1;
        if (correct) self.correct += 1;
        if (self.reading) |r| {
            if (correct) r.data.right +|= 1 else r.data.wrong +|= 1;
            try r.save(self.io);
        }
        self.answered = true;
        self.revealed = true;
        self.loaded = null;
    }
    fn mediaAction(self: *State, speech: bool) !void {
        return self.mediaActionWith(speech, MediaJob.Job.start);
    }

    fn mediaActionWith(self: *State, speech: bool, comptime start: anytype) !void {
        const kind: MediaJob.Kind = if (speech) .speech else .media;
        if (self.media_job.kind() == kind or (!speech and self.media_job.kind() == .video)) {
            self.media_job.cancel(self.io);
            self.notice = if (speech) "Speech stopped." else "Media request canceled.";
            return;
        }
        if (self.count() == 0) return;
        var record = try self.db.recordAlloc(self.a, self.recordIndex(self.selected));
        defer record.deinit();
        var doc = (try self.decodeEntry(&record)) orelse {
            self.notice = "This entry's presentation could not be read.";
            return;
        };
        defer doc.deinit();
        if (speech) {
            try start(&self.media_job, self.io, self.a, .{ .speech = .{ .word = doc.entry.title, .language = doc.entry.language_code } });
            self.notice = "Speaking offline; v stops.";
            return;
        }
        const preferences = if (self.reading) |r| r.data else return;
        if (doc.entry.media.len == 0) {
            self.notice = "This word has no media.";
            return;
        }
        const visible = try @import("body_links.zig").visibleMedia(self.a, doc.entry, &self.disclosures);
        defer self.a.free(visible);
        const selected_media = selected: {
            for (0..doc.entry.media.len) |_| {
                const index = self.media_index % doc.entry.media.len;
                self.media_index +%= 1;
                if (visible[index]) break :selected index;
            }
            self.notice = "This view has no visible media; expand its disclosure first.";
            return;
        };
        const item = doc.entry.media[selected_media];
        const image = item.kind == .image;
        const occurrence = if (image) try output.imageMediaOccurrence(doc.entry, item.file) else .absent;
        if (occurrence == .static_poster) {
            self.notice = "3D preview unavailable here; its text label and File action are retained.";
            return;
        }
        if (!(if (image) preferences.allow_images else preferences.allow_audio)) {
            self.notice = "Enable online images/audio in Settings first.";
            return;
        }
        const scope = if (image) installed_scope: {
            if (occurrence == .absent) {
                self.notice = "This file has no compiled image occurrence; m tries the next item.";
                return;
            }
            const installed = library.installedEditionScope(self.io, self.a, self.db.root) catch |err| switch (err) {
                error.InvalidEditionScope, error.StreamTooLong => {
                    self.notice = "Installed edition metadata is invalid or conflicting.";
                    return;
                },
                else => return err,
            } orelse {
                self.notice = "Online images need an installed source edition.";
                return;
            };
            break :installed_scope installed;
        } else null;
        defer if (scope) |installed| self.a.free(installed);
        try start(&self.media_job, self.io, self.a, .{ .media = .{
            .root = self.db.root,
            .edition_scope = scope,
            .file = item.file,
            .image = image,
            .cache_mb = preferences.media_cache_mb,
        } });
        self.notice = "Opening media; m cancels.";
    }
    fn mediaPoll(self: *State) bool {
        const result = self.media_job.poll(self.io) orelse return false;
        self.notice = if (result.err) |err| switch (err) {
            error.Canceled => "Media request canceled.",
            error.FileNotFound => switch (result.kind) {
                .speech => "Install espeak-ng or espeak with an offline voice.",
                .video => "Video requires curl, ffmpeg and ffplay for clips, or xdg-open for the source page.",
                .media => "Media needs curl and a desktop viewer (xdg-open).",
            },
            error.InvalidEditionScope => "Installed edition has no supported source wiki.",
            error.UnsupportedMedia => "This media format cannot be opened here; m tries the next item.",
            error.MediaNotFound => "This file is unavailable; m tries the next item.",
            else => if (result.kind == .speech) "Speech failed; check the installed offline voice." else "Media failed; check your connection or try the next item with m.",
        } else switch (result.kind) {
            .speech => "Speech finished.",
            .video => "Video action completed.",
            .media => "Opened in desktop player; m opens the next item.",
        };
        return true;
    }
    fn libraryPageSize(self: State) usize {
        return @max(1, self.screen.rows -| 10);
    }
    fn bodyHeight(self: State) usize {
        return self.screen.rows -| 8;
    }
    fn split(self: State) usize {
        return if (self.screen.cols >= 80) @min(36, self.screen.cols / 3) else 0;
    }
    fn page(self: *State, down: bool, amount: usize) void {
        if (self.focus == .entry) self.scroll = if (down) @min(self.scroll +| amount, self.rows.len -| self.bodyHeight()) else self.scroll -| amount else self.selected = if (down) @min(self.selected +| amount, self.count() -| 1) else self.selected -| amount;
    }
    fn changed(self: *State) !void {
        self.clearPendingHeading();
        self.nav = .search;
        self.notice = "";
        self.filtered.clearRetainingCapacity();
        self.folded_search = !self.case_sensitive and std.mem.trim(u8, self.query[0..self.len], " \t\r\n").len != 0;
        if (self.folded_search) {
            try self.search.begin(self.a, self.query[0..self.len]);
            self.exact_title_index = try self.db.find(std.mem.trim(u8, self.query[0..self.len], " \t\r\n"));
            self.displayed_match_count = 0;
            if (self.exact_title_index) |index| try self.filtered.append(self.a, index);
        } else self.range = try self.db.prefix(if (self.case_sensitive) self.query[0..self.len] else "");
        self.selected = 0;
        self.scroll = 0;
    }
    fn searchPending(self: State) bool {
        return self.nav == .search and self.folded_search and !self.search.complete;
    }
    fn searchStep(self: *State, budget: usize) !bool {
        if (!self.searchPending()) return false;
        const before = self.count();
        try self.search.step(self.a, self.db, budget);
        if (!self.search.complete and (self.displayed_match_count != 0 or self.search.matches.items.len == 0) and self.search.cursor % 65536 != 0) return false;
        if (self.displayed_match_count == self.search.total_matches) return true;
        const selected = if (self.focus != .search and before != 0) self.recordIndex(self.selected) else null;
        try self.search.rankedRecordIndices(self.a, &self.filtered);
        if (self.exact_title_index) |exact| {
            // Case-folded peers stay searchable. The user's exact spelling leads even before the scan reaches it.
            if (std.mem.indexOfScalar(usize, self.filtered.items, exact)) |slot| {
                std.mem.copyBackwards(usize, self.filtered.items[1 .. slot + 1], self.filtered.items[0..slot]);
                self.filtered.items[0] = exact;
            } else {
                if (self.filtered.items.len == self.search.max_matches) _ = self.filtered.pop();
                try self.filtered.insert(self.a, 0, exact);
            }
        }
        self.displayed_match_count = self.search.total_matches;
        self.selected = if (selected) |index| std.mem.indexOfScalar(usize, self.filtered.items, index) orelse 0 else 0;
        return true;
    }
    fn insert(self: *State, text: []const u8) !void {
        if (self.len + text.len > self.query.len) return;
        std.mem.copyBackwards(u8, self.query[self.cursor + text.len .. self.len + text.len], self.query[self.cursor..self.len]);
        @memcpy(self.query[self.cursor..][0..text.len], text);
        self.len += text.len;
        self.cursor += text.len;
        try self.changed();
    }
    fn previous(self: State) usize {
        return term.previousClusterStart(self.query[0..self.len], self.cursor);
    }
    fn next(self: State) usize {
        return term.nextClusterEnd(self.query[0..self.len], self.cursor);
    }
    fn openSelected(self: *State) !void {
        self.focus = .entry;
        if (self.count() != 0) if (self.reading) |r| {
            const index = self.recordIndex(self.selected);
            if (!try self.entryReadable(index)) return;
            try r.remember(try self.db.titleAt(index));
            try r.save(self.io);
        };
    }
    fn linkEditionScope(self: *State) !?[]u8 {
        if (self.db.root.len == 0) {
            self.notice = "The source edition for this link is unavailable.";
            return null;
        }
        return library.installedEditionScope(self.io, self.a, self.db.root) catch |err| switch (err) {
            error.InvalidEditionScope, error.StreamTooLong => {
                self.notice = "Installed edition metadata is invalid or conflicting.";
                return null;
            },
            else => return err,
        } orelse {
            self.notice = "The source edition for this link is unavailable.";
            return null;
        };
    }

    fn closeForm(self: *State) void {
        if (self.form_editor) |*editor| editor.deinit(self.a);
        self.form_editor = null;
    }

    fn checkFormEdition(self: *State, endpoint: []const u8) !bool {
        const scope = (try self.linkEditionScope()) orelse return false;
        defer self.a.free(scope);
        if (creation.matchesSource(scope, endpoint)) return true;
        self.notice = "The page creation action belongs to another edition.";
        return false;
    }

    fn matchesHeading(section: model.Section, fragment: []const u8) bool {
        return std.mem.eql(u8, fragment, section.anchor) or
            std.mem.eql(u8, fragment, section.anchor_fallback) or
            std.mem.eql(u8, fragment, enc.presentation_types.headingContentDestination(section));
    }

    fn recordHasHeading(self: *State, db: *store.Store, index: usize, fragment: []const u8) !bool {
        var raw = try db.recordAlloc(self.a, index);
        defer raw.deinit();
        var doc = (try self.decodeEntry(&raw)) orelse return false;
        defer doc.deinit();
        for (doc.entry.sections) |section| {
            if (output.foldedSectionVisible(section) and matchesHeading(section, fragment)) return true;
        }
        return false;
    }

    // A source article can be split into multiple language records. Use a sibling
    // only when its installed language heading and the actual entry anchor both match.
    fn openLinkedLanguage(self: *State, title: []const u8, fragment: []const u8, local_index: ?usize) !?usize {
        if (self.reading == null or self.db.heading() == null or self.db.root.len == 0 or
            fragment.len == 0 or std.mem.eql(u8, fragment, self.db.heading().?)) return null;
        if (local_index) |local| if (try self.recordHasHeading(self.db, local, fragment)) return null;
        if (self.library_names.items.len == 0) self.loadLibrary() catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const heading = for (self.library_names.items) |name| {
            if (std.mem.eql(u8, fragment, name)) break name;
        } else return null;
        var sibling = store.Store.open(self.io, self.a, self.db.root, .language, heading) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var adopted = false;
        defer if (!adopted) sibling.deinit();
        const index = (try sibling.find(title)) orelse return null;
        if (!try self.recordHasHeading(&sibling, index, fragment)) return null;
        try self.adoptDictionary(sibling);
        adopted = true;
        return index;
    }

    // Only a direct unqualified definition link can use the edition's own
    // language as its candidate. The catalog lists headings, not language codes.
    fn openEditionGloss(self: *State, title: []const u8, confirmation: ?[32]u8) !?usize {
        const storage = @import("blob_storage");
        const origin = self.db.metadata() orelse return null;
        if (self.reading == null or self.db.root.len == 0) return null;
        const scope = (try library.installedEditionScope(self.io, self.a, self.db.root)) orelse return null;
        defer self.a.free(scope);
        const wiki = library.editionWiki(scope) orelse return error.InvalidEditionScope;
        const code = wiki[0 .. wiki.len - "wiktionary".len];
        if (std.mem.eql(u8, code, origin.code)) return null;

        // Refresh the catalog without borrowing its old names across loadLibrary.
        const offered_name = if (confirmation != null)
            try self.a.dupe(u8, self.library_names.items[self.library_selected])
        else null;
        defer if (offered_name) |name| self.a.free(name);
        self.loadLibrary() catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        for (self.library_names.items) |heading| {
            if (std.mem.eql(u8, heading, origin.heading)) break;
        } else return null;
        var edition_member: ?usize = null;
        for (self.library_names.items, 0..) |heading, i| {
            if (offered_name) |name| {
                if (std.mem.eql(u8, name, heading)) {
                    edition_member = i;
                    break;
                }
                continue;
            }
            if (std.mem.eql(u8, heading, origin.heading)) continue;
            const path = try store.pathAlloc(self.a, self.db.root, .language, heading);
            defer self.a.free(path);
            const header = storage.headerAlloc(self.io, self.a, path) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer self.a.free(header);
            const view = try enc.blob_format.openTrusted(header);
            const meta = try view.languageMetadata();
            if (!std.mem.eql(u8, meta.heading, heading)) return error.UnexpectedLanguageBlob;
            if (!std.mem.eql(u8, meta.code, code)) continue;
            if (edition_member != null) return error.AmbiguousEditionLanguage;
            edition_member = i;
        }
        const candidate = edition_member orelse return null;
        const name = self.library_names.items[candidate];
        var sibling = try store.Store.open(self.io, self.a, self.db.root, .language, name);
        var adopted = false;
        defer if (!adopted) sibling.deinit();
        const meta = sibling.metadata() orelse return error.UnexpectedLanguageBlob;
        if (!std.mem.eql(u8, meta.code, code)) return error.SourceChanged;
        if (sibling.file.find(title) == null) return null;
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        digest.update(&sibling.file.fingerprint);
        digest.update(scope);
        digest.update("\x00");
        digest.update(name);
        digest.update("\x00");
        digest.update(title);
        const binding = digest.finalResult();
        if (confirmation) |expected| {
            if (!std.mem.eql(u8, &expected, &binding)) return error.ChangedEditionOffer;
            try self.db.requireUnchanged();
            try sibling.requireUnchanged();
        } else {
            // An exact edition-language definition exists. Check for a competing
            // physical owner before switching. A cold XZ member has unknown titles.
            var unknown = false;
            for (self.library_names.items, 0..) |heading, i| {
                if (i == candidate or std.mem.eql(u8, heading, origin.heading)) continue;
                const path = try store.pathAlloc(self.a, self.db.root, .language, heading);
                defer self.a.free(path);
                var file = storage.File.openForTitleCheck(self.io, self.a, path) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    error.ColdCompressedDirectory => { unknown = true; continue; },
                    else => return err,
                };
                defer file.deinit();
                const peer = try file.view.languageMetadata();
                if (!std.mem.eql(u8, peer.heading, heading)) return error.UnexpectedLanguageBlob;
                if (file.find(title) != null) {
                    self.edition_offer = binding;
                    self.library_selected = candidate;
                    return error.AmbiguousLinkedTitle;
                }
            }
            if (unknown) {
                self.edition_offer = binding;
                self.library_selected = candidate;
                return error.UnverifiedLinkedTitle;
            }
        }
        const index = (try sibling.find(title)) orelse return error.SourceChanged;
        try self.adoptDictionary(sibling);
        adopted = true;
        return index;
    }

    fn openBodyLink(self: *State, confirmation: ?[32]u8) !void {
        const link = self.body_links.current() orelse return;
        switch (link.action) {
            .create_page => {
                if (!try self.checkFormEdition(link.target)) return;
                self.closeForm();
                self.form_editor = .{ .id = link.id };
                self.notice = "";
                return;
            },
            .external => { self.notice = external_notice; return; },
            .media => { self.notice = "Media links cannot be opened from this list."; return; },
            .video_source, .video_play => {
                if (self.reading == null or !self.reading.?.data.allow_video) {
                    self.notice = "Enable online video in Settings first.";
                    return;
                }
                const video = link.video orelse return error.InvalidPresentation;
                try self.media_job.start(self.io, self.a, .{ .video = .{ .root = self.db.root, .action = video } });
                self.body_links_open = false;
                self.notice = if (video == .play) "Playing video clip; m cancels." else "Opening the video source page.";
                return;
            },
            .internal => {},
        }
        if (compiledBookSourcesTarget(link.target, link.fragment)) {
            // Source edition comes from the installed root, never the entry's
            // lexical language. Even unavailable source actions do not look up
            // a colliding local title. No URL or browser process is launched.
            const scope = (try self.linkEditionScope()) orelse return;
            defer self.a.free(scope);
            self.notice = external_notice;
            return;
        }
        if (link.language.len != 0) {
            const metadata = self.db.metadata() orelse {
                self.notice = "Open the target language in Library (L)."; return;
            };
            if (!std.mem.eql(u8, link.language, metadata.code)) {
                self.notice = "Open the target language in Library (L)."; return;
            }
        }
        if (link.target.len == 0 and (link.fragment == null or self.count() == 0)) return;
        if (link.target.len > self.query.len) { self.notice = "This link is too long for search."; return; }
        // Switching dictionaries clears the old body-link arena.
        const original = try self.a.dupe(u8, link.target);
        defer self.a.free(original);
        var target: []const u8 = original;
        var fragment = link.fragment;
        var local = if (target.len == 0) self.recordIndex(self.selected) else try self.db.find(target);
        // For a legacy combined target, keep an installed literal title authoritative.
        // A split is usable only if its destination heading actually exists.
        const legacy = fragment == null and local == null;
        if (legacy) {
            if (std.mem.indexOfScalar(u8, target, '#')) |separator| {
                fragment = target[separator + 1 ..];
                target = target[0..separator];
                if (fragment.?.len != 0) {
                    local = if (target.len != 0) try self.db.find(target) else if (self.count() != 0) self.recordIndex(self.selected) else null;
                }
            }
        }
        var pending: @TypeOf(self.pending_heading) = if (fragment) |value|
            .{ .record = 0, .fragment = try self.a.dupe(u8, value) } else null;
        defer if (pending) |owned| self.a.free(owned.fragment);
        if (confirmation != null and (local != null or pending != null or !link.direct_definition or link.language.len != 0)) return;
        const sibling = if (target.len > 0 and pending != null)
            try self.openLinkedLanguage(target, pending.?.fragment, local)
        else if (local == null and target.len != 0 and link.language.len == 0 and link.direct_definition)
            self.openEditionGloss(target, confirmation) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                error.ChangedEditionOffer => {
                    self.notice = "Edition match changed. Press Enter to check.";
                    return;
                },
                error.AmbiguousEditionLanguage => {
                    self.notice = "Several dictionaries use the edition language. Choose one in Library (L).";
                    return;
                },
                error.AmbiguousLinkedTitle => {
                    self.notice = "O opens edition match. L for other owners.";
                    return;
                },
                error.UnverifiedLinkedTitle => {
                    self.notice = "O opens edition match. L for Library.";
                    return;
                },
                else => {
                    self.notice = "Could not verify the installed language dictionaries.";
                    return;
                },
            }
        else null;
        const index = sibling orelse local orelse {
            self.notice = "Linked entry is not installed in this dictionary."; return;
        };
        if (legacy and sibling == null and !try self.recordHasHeading(self.db, index, pending.?.fragment)) {
            self.notice = "Linked entry is not installed in this dictionary."; return;
        }
        if (pending) |*owned| owned.record = index;
        const same_entry = sibling == null and pending != null and self.count() != 0 and index == self.recordIndex(self.selected);
        if (!same_entry) {
            @memcpy(self.query[0..target.len], target);
            self.len = target.len;
            self.cursor = self.len;
            try self.changed();
            if (self.folded_search) {
                // changed() normalizes a typed query. A link is an exact source target:
                // preserve that record through the maintained folded-search promotion.
                self.exact_title_index = index;
                self.filtered.clearRetainingCapacity();
                try self.filtered.append(self.a, index);
                self.selected = 0;
            } else {
                // Store.find and prefix share exact byte ordering, including aliases.
                // Use the literal prefix even when changed() treated whitespace as empty.
                self.range = try self.db.prefix(self.query[0..self.len]);
                self.selected = index - self.range.start;
            }
            self.disclosures.reset();
            self.fold_word = null;
            self.loaded = null;
            try self.openSelected();
        }
        self.clearPendingHeading();
        self.pending_heading = pending;
        pending = null;
        self.closeForm();
        self.body_links.reset();
        self.body_links_open = false;
        self.jump_disclosure = false;
        // Reformat even a same-entry jump; retain its scroll if the ID is absent.
        self.format_width = 0;
    }
    fn formKey(self: *State, event: term.Event) !bool {
        const editor = if (self.form_editor) |*active| active else return false;
        if (event.key == .quit) return false;
        const link = self.body_links.current();
        if (!self.body_links_open or self.focus != .entry or link == null or link.?.action != .create_page or
            !body_actions.Identity.equal(editor.id, link.?.id)) {
            self.closeForm();
            return false;
        }
        switch (event.key) {
            .escape => { self.closeForm(); self.notice = ""; },
            .tab => { editor.button_focused = !editor.button_focused; self.notice = ""; },
            .enter => {
                if (try self.checkFormEdition(link.?.target)) {
                    self.notice = if (try editor.submit(self.a, link.?)) external_notice else "Enter a page title.";
                } else editor.clearTarget(self.a);
            },
            else => { try editor.edit(self.a, event); self.notice = ""; },
        }
        return true;
    }

    fn bodyLinkKey(self: *State, event: term.Event) !bool {
        if (self.focus != .entry or self.nav == .learn or self.nav == .settings or self.nav == .library or self.help) return false;
        if (self.edition_offer) |offered| {
            self.edition_offer = null;
            self.notice = "";
            if (!event.pasted and self.body_links_open and event.key == .text and event.len == 1 and event.bytes[0] == 'O') {
                try self.openBodyLink(offered);
                return true;
            }
        }
        if (event.pasted) return false;
        if (event.key == .text and event.len == 1 and event.bytes[0] == 'l') {
            self.body_links_open = !self.body_links_open;
            self.notice = "";
            if (self.body_links_open and self.body_links.current() == null) _ = self.body_links.move(true);
            return true;
        }
        if (!self.body_links_open) return false;
        switch (event.key) {
            .up, .down => { _ = self.body_links.move(event.key == .down); self.notice = ""; },
            .home, .end => {
                _ = self.body_links.clearFocus();
                _ = self.body_links.move(event.key == .home);
                self.notice = "";
            },
            .page_up, .page_down => {
                for (0..@max(1, self.screen.rows -| 12)) |_| _ = self.body_links.move(event.key == .page_down);
                self.notice = "";
            },
            .enter => try self.openBodyLink(null),
            .escape => { self.body_links_open = false; self.notice = ""; },
            .tab => { self.body_links_open = false; return false; }, // Existing pane action remains authoritative.
            else => return false,
        }
        return true;
    }
    fn drawBodyLinks(self: *State, w: *std.Io.Writer) !void {
        const sz = self.screen;
        const p = palette(self.theme, self.color);
        const split_at = self.split();
        const content_col = if (split_at == 0) 3 else split_at + 3;
        try self.prepare(sz.cols - content_col - 1); // Same body width; the panel never rewrites its projection.
        if (self.form_editor) |*editor| {
            if (self.body_links_open) if (self.body_links.current()) |link| {
                if (link.title_field) |field| if (body_actions.Identity.equal(editor.id, link.id)) {
                    const cells = @min(sz.cols - 5, @as(usize, field.size_chars));
                    const view = try queryDisplay(self.a, editor.title.items, editor.cursor, cells);
                    defer self.a.free(view.text);
                    try self.putLine(w, 2, 3, sz.cols - 4, link.label, p.accent, .ellipsis);
                    try self.putLine(w, 3, 3, sz.cols - 4, self.notice, p.muted, .ellipsis);
                    try self.putLine(w, 4, 3, sz.cols - 4, field.label orelse "Page title", p.base, .ellipsis);
                    try self.put(w, 5, 3, 1, if (editor.button_focused) " " else ">", p.accent);
                    try self.put(w, 5, 5, cells, if (editor.title.items.len == 0) field.placeholder orelse "" else view.text, p.base);
                    try self.put(w, 7, 3, 1, if (editor.button_focused) ">" else " ", p.accent);
                    try self.putLine(w, 7, 5, sz.cols - 6, link.label, if (editor.button_focused) p.selected else p.base, .ellipsis);
                    if (editor.submitted) |url| try self.putLine(w, 9, 3, sz.cols - 4, url, p.muted, .ellipsis);
                    try self.put(w, sz.rows - 1, 3, sz.cols - 4, "Tab field/button  Enter submit  Esc back", p.muted);
                    try self.dock(w);
                    if (!editor.button_focused) try w.print("\x1b[5;{d}H\x1b[?25h", .{5 + view.caret_cells});
                    return;
                };
            };
            self.closeForm();
        }
        if (self.body_links.current() == null) _ = self.body_links.move(true);
        var line: std.Io.Writer.Allocating = .init(self.a);
        defer line.deinit();
        try line.writer.print("Reading links / {d} / section {d}", .{ self.body_links.items.items.len, self.body_links.section + 1 });
        try self.putLine(w, 2, 3, sz.cols - 4, line.written(), p.accent, .ellipsis);
        try self.putLine(w, 3, 3, sz.cols - 4, if (self.notice.len != 0) self.notice else self.label, p.muted, .ellipsis);
        if (self.body_links.unavailable) {
            try self.put(w, 5, 3, sz.cols - 4, "Links are unavailable for this section.", p.base);
        } else if (self.body_links.current()) |link| {
            try self.putLine(w, 4, 3, sz.cols - 4, link.label, p.selected, .ellipsis);
            line.clearRetainingCapacity();
            try line.writer.print("target: {s}", .{link.target});
            try self.putLine(w, 5, 3, sz.cols - 4, line.written(), p.base, .ellipsis);
            line.clearRetainingCapacity();
            if (self.edition_offer != null)
                try line.writer.print("Dictionary: {s}", .{self.library_names.items[self.library_selected]})
            else
                try line.writer.print("{s}; language: {s}; anchor: {s}", .{ @tagName(link.action), if (link.language.len == 0) "current" else link.language, link.fragment orelse "none" });
            try self.putLine(w, 6, 3, sz.cols - 4, line.written(), p.base, .ellipsis);
            line.clearRetainingCapacity();
            try line.writer.print("Link {d} of {d}", .{ self.body_links.focusedIndex().? + 1, self.body_links.items.items.len });
            try self.putLine(w, 7, 3, sz.cols - 4, line.written(), p.muted, .ellipsis);
            const capacity = @max(1, sz.rows -| 12);
            const focused = self.body_links.focusedIndex().?;
            const begin = focused / capacity * capacity;
            for (self.body_links.items.items[begin..@min(self.body_links.items.items.len, begin + capacity)], begin..) |item, i| {
                line.clearRetainingCapacity();
                try line.writer.print("{s}{d}. {s}", .{ if (i == focused) "> " else "  ", i + 1, item.label });
                try self.putLine(w, 9 + i - begin, 3, sz.cols - 4, line.written(), if (i == focused) p.selected else p.base, .ellipsis);
            }
        } else try self.put(w, 5, 3, sz.cols - 4, "No visible links in this section.", p.base);
        try self.put(w, sz.rows - 1, 3, sz.cols - 4, "Up/Down link Enter open Esc reading", p.muted);
        try self.dock(w);
    }

    fn disclosureKey(self: *State, event: term.Event) !bool {
        if (self.focus != .entry or self.nav == .learn or self.nav == .settings or self.nav == .library or
            self.help or event.pasted or event.key != .text or event.len != 1) return false;
        const disclosure_changed = switch (event.bytes[0]) {
            'n' => self.disclosures.move(true),
            'p' => self.disclosures.move(false),
            ' ' => try self.disclosures.toggle(self.a),
            else => false,
        };
        if (!disclosure_changed) return false;
        self.loaded = null;
        self.jump_disclosure = true;
        return true;
    }

    fn key(self: *State, event: term.Event) !bool {
        if (try self.formKey(event)) return true;
        if (try self.bodyLinkKey(event)) return true;
        if (try self.disclosureKey(event)) return true;
        if (event.key == .quit) return false;
        if (self.help) {
            const maximum = self.helpMaxOffset();
            self.help_offset = @min(self.help_offset, maximum);
            // Full-height Help keeps its existing any-key-close behavior.
            if (maximum != 0) {
                const step = @max(1, self.helpCapacity() -| 1);
                switch (event.key) {
                    .up => self.help_offset -|= 1,
                    .down => self.help_offset = @min(maximum, self.help_offset +| 1),
                    .page_up => self.help_offset -|= step,
                    .page_down => self.help_offset = @min(maximum, self.help_offset +| step),
                    .home => self.help_offset = 0,
                    .end => self.help_offset = maximum,
                    else => {
                        self.help = false;
                        self.help_offset = 0;
                    },
                }
            } else {
                self.help = false;
                self.help_offset = 0;
            }
            return true;
        }
        if (self.confirm_clear_history) {
            self.confirm_clear_history = false;
            if (event.key == .enter) {
                const r = self.reading.?;
                self.a.free(r.data.history);
                r.data.history = &.{};
                try r.save(self.io);
                self.notice = "History cleared. Saved words are kept.";
            } else self.notice = "History kept.";
            return true;
        }
        const missing_meaning = self.nav == .learn and !self.answered and !self.roundComplete() and self.count() != 0 and !try self.hasStudyMeaning();
        const answering = self.nav == .learn and self.game == .scramble and !self.answered and !self.roundComplete() and !missing_meaning;
        if (event.key == .text and !event.pasted and !answering and self.focus != .search and event.len == 1 and event.bytes[0] == 'L') {
            self.navigate(.library) catch {
                self.notice = "Could not read installed dictionaries. Check the dataset folder.";
            };
            return true;
        }
        if (event.key == .text and !event.pasted and !answering and self.focus != .search and event.len == 1 and event.bytes[0] >= '1' and event.bytes[0] <= '5') {
            try self.navigate(@fromBackingInt(@intCast(event.bytes[0] - '1')));
            return true;
        }
        if (self.nav == .library) {
            switch (event.key) {
                .up => self.library_selected -|= 1,
                .down => self.library_selected = @min(self.library_names.items.len -| 1, self.library_selected + 1),
                .page_up => self.library_selected -|= self.libraryPageSize(),
                .page_down => self.library_selected = @min(self.library_names.items.len -| 1, self.library_selected +| self.libraryPageSize()),
                .home => self.library_selected = 0,
                .end => self.library_selected = self.library_names.items.len -| 1,
                .enter => if (self.library_names.items.len != 0) {
                    const prefix_len = if (self.startup_library) self.len else 0;
                    self.switchDictionary(self.library_names.items[self.library_selected]) catch {
                        self.notice = "Could not open this dictionary. Your current word is kept.";
                        return true;
                    };
                    self.startup_library = false;
                    if (prefix_len != 0) {
                        self.len = prefix_len;
                        self.cursor = prefix_len;
                        try self.changed();
                    }
                },
                .escape => try self.navigate(.search),
                .text => if (event.len == 1 and event.bytes[0] == 'q') return false,
                else => {},
            }
            return true;
        }
        if (self.nav == .settings and self.reading != null) {
            const r = self.reading.?;
            switch (event.key) {
                .up => self.setting -|= 1,
                .down => self.setting = @min(14, self.setting + 1),
                .left, .right, .enter => {
                    const increase = event.key != .left;
                    switch (self.setting) {
                        0 => {
                            self.theme = switch (self.theme) {
                                .terminal => .dark,
                                .dark => .light,
                                .light => .terminal,
                            };
                            r.data.theme = @fromBackingInt(@intCast(@backingInt(self.theme)));
                        },
                        1 => {
                            self.details = !self.details;
                            r.data.details = self.details;
                            self.loaded = null;
                        },
                        2 => r.data.history_limit = if (increase) @min(100_000, @max(1, r.data.history_limit * 2)) else r.data.history_limit / 2,
                        3 => r.data.quiz_length = if (increase) @min(50, r.data.quiz_length + 1) else @max(3, r.data.quiz_length -| 1),
                        4 => r.data.collapse_pronunciation = !r.data.collapse_pronunciation,
                        5 => r.data.collapse_etymology = !r.data.collapse_etymology,
                        6 => r.data.collapse_other = !r.data.collapse_other,
                        7 => r.data.collapse_notes = !r.data.collapse_notes,
                        8 => {
                            if (event.key == .enter) {
                                self.confirm_clear_history = true;
                                self.notice = "Clear history? Enter confirms; any other key cancels.";
                            }
                        },
                        9 => r.data.allow_images = !r.data.allow_images,
                        10 => r.data.allow_audio = !r.data.allow_audio,
                        11 => r.data.media_cache_mb = if (increase) @min(4096, @max(1, r.data.media_cache_mb * 2)) else r.data.media_cache_mb / 2,
                        12 => self.navigate(.library) catch {
                            self.notice = "Could not read installed dictionaries. Check the dataset folder.";
                        },
                        13 => r.data.study_pool = switch (r.data.study_pool) {
                            .all => if (increase) .history else .saved,
                            .history => if (increase) .saved else .all,
                            .saved => if (increase) .all else .history,
                        },
                        14 => {
                            r.data.allow_video = !r.data.allow_video;
                            if (!r.data.allow_video and self.media_job.kind() == .video) self.media_job.cancel(self.io);
                        },
                        else => {},
                    }
                    try r.save(self.io);
                },
                .escape => try self.navigate(.search),
                .text => if (event.len == 1 and event.bytes[0] == 'q') return false,
                else => {},
            }
            return true;
        }
        if (self.nav == .learn) {
            if (event.key == .escape) {
                try self.navigate(.search);
                return true;
            }
            if (event.key == .tab) {
                self.game = switch (self.game) {
                    .cards => .quiz,
                    .quiz => .scramble,
                    .scramble => .cards,
                };
                self.round = 0;
                self.correct = 0;
                self.nextCard();
                return true;
            }
            if (self.roundComplete()) return !(event.key == .text and event.len == 1 and event.bytes[0] == 'q');
            if (missing_meaning) {
                if (event.key == .text and !event.pasted and event.len == 1) switch (event.bytes[0]) {
                    'c' => {
                        self.game = .cards;
                        self.revealed = false;
                        self.answer_len = 0;
                        self.loaded = null;
                        return true;
                    },
                    'o' => {
                        self.revealed = true;
                        self.loaded = null;
                        return true;
                    },
                    ' ' => {
                        if (self.game == .cards) {
                            self.revealed = !self.revealed;
                            self.loaded = null;
                        } else self.nextCard();
                        return true;
                    },
                    'n' => {
                        self.nextCard();
                        return true;
                    },
                    'q' => return false,
                    else => {},
                };
                // Open entry keeps ordinary body navigation, never answer input.
                if (!self.revealed or event.key == .enter or event.key == .backspace or event.pasted) return true;
                if (event.key == .text and event.len == 1 and (event.bytes[0] == 'y' or (event.bytes[0] >= '6' and event.bytes[0] <= '9'))) return true;
            }
            if (self.game == .scramble and !self.answered and !missing_meaning) {
                if (event.key == .text) {
                    if (self.answer_len + event.len <= self.answer_query.len) {
                        @memcpy(self.answer_query[self.answer_len..][0..event.len], event.bytes[0..event.len]);
                        self.answer_len += event.len;
                        self.loaded = null;
                    }
                    return true;
                }
                if (event.key == .backspace) {
                    self.answer_len = term.previousClusterStart(self.answer_query[0..self.answer_len], self.answer_len);
                    self.loaded = null;
                    return true;
                }
                if (event.key == .enter and self.count() != 0) {
                    const lower = @import("unicode_lower");
                    const typed = try lower.lowerAlloc(self.a, std.mem.trim(u8, self.answer_query[0..self.answer_len], " \t\r\n"));
                    defer self.a.free(typed);
                    const expected = try lower.lowerAlloc(self.a, try self.db.titleAt(self.recordIndex(self.selected)));
                    defer self.a.free(expected);
                    try self.answer(std.mem.eql(u8, typed, expected));
                    return true;
                }
            }
            if (event.key == .text and event.len == 1) {
                const c = event.bytes[0];
                if (c == ' ' and self.answered) {
                    self.nextCard();
                    return true;
                }
                if (self.game == .quiz and !self.answered and !missing_meaning and c >= '6' and c < '6' + self.choice_count) {
                    try self.answer(self.choices[c - '6'] == self.selected);
                    return true;
                }
                if (self.game == .cards) {
                    if (c == ' ') {
                        self.revealed = !self.revealed;
                        self.loaded = null;
                        return true;
                    }
                    if ((c == 'y' or c == 'n') and self.revealed) {
                        try self.answer(c == 'y');
                        self.nextCard();
                        return true;
                    }
                }
            }
        }
        switch (event.key) {
            .quit => unreachable,
            .escape => switch (self.focus) {
                .entry => self.focus = .matches,
                .matches, .search => try self.navigate(.search),
            },
            .tab => switch (self.focus) {
                .search => self.focus = .matches,
                .matches => try self.openSelected(),
                .entry => self.focus = .search,
            },
            .enter => if (self.count() != 0) try self.openSelected(),
            .up, .down => {
                if (self.focus == .search and self.count() != 0) self.focus = .matches else self.page(event.key == .down, 1);
            },
            .page_up => self.page(false, @max(1, self.bodyHeight() -| 1)),
            .page_down => self.page(true, @max(1, self.bodyHeight() -| 1)),
            .left => {
                if (self.focus == .search) self.cursor = self.previous() else self.focus = .matches;
            },
            .right => {
                if (self.focus == .search) self.cursor = self.next() else if (self.focus != .entry and self.nav != .learn) try self.openSelected() else self.focus = .entry;
            },
            .home => {
                switch (self.focus) {
                    .search => self.cursor = 0,
                    .matches => self.selected = 0,
                    .entry => self.scroll = 0,
                }
            },
            .end => {
                switch (self.focus) {
                    .search => self.cursor = self.len,
                    .matches => self.selected = self.count() -| 1,
                    .entry => self.scroll = self.rows.len -| self.bodyHeight(),
                }
            },
            .clear => {
                self.len = 0;
                self.cursor = 0;
                self.focus = .search;
                try self.changed();
            },
            .backspace => if (self.focus == .search and self.cursor != 0) {
                const p = self.previous();
                std.mem.copyForwards(u8, self.query[p..], self.query[self.cursor..self.len]);
                self.len -= self.cursor - p;
                self.cursor = p;
                try self.changed();
            },
            .delete => {
                if (self.focus == .search and self.cursor < self.len) {
                    const end = self.next();
                    std.mem.copyForwards(u8, self.query[self.cursor..], self.query[end..self.len]);
                    self.len -= end - self.cursor;
                    try self.changed();
                } else if (self.nav == .history and self.count() != 0) {
                    if (self.reading) |r| {
                        try r.forget(try self.db.titleAt(self.recordIndex(self.selected)));
                        try r.save(self.io);
                        const selected = self.selected;
                        try self.navigate(.history);
                        self.selected = @min(selected, self.count() -| 1);
                        self.notice = "Removed from history.";
                    }
                }
            },
            .text => {
                const text = event.bytes[0..event.len];
                if (event.pasted) self.focus = .search;
                if (self.focus == .search) try self.insert(text) else if (event.len == 1) switch (text[0]) {
                    'q' => return false,
                    '/' => {
                        try self.navigate(.search);
                        self.focus = .search;
                        self.cursor = self.len;
                    },
                    'v' => self.mediaAction(true) catch {
                        self.notice = "Install an offline espeak-ng voice for this language.";
                    },
                    'm' => self.mediaAction(false) catch {
                        self.notice = "Media unavailable; check Settings, network and desktop viewer.";
                    },
                    '[' => {
                        self.section -|= 1;
                        self.loaded = null;
                        self.jump_section = true;
                    },
                    ']' => {
                        self.section = @min(self.section_count -| 1, self.section + 1);
                        self.loaded = null;
                        self.jump_section = true;
                    },
                    'e' => {
                        if (self.section_indices.items.len != 0) {
                            const selected = self.section_indices.items[self.section];
                            if (std.mem.indexOfScalar(usize, self.expanded.items, selected)) |i| _ = self.expanded.orderedRemove(i) else try self.expanded.append(self.a, selected);
                            self.loaded = null;
                            self.jump_section = true;
                        }
                    },
                    's' => {
                        if (self.count() != 0) if (self.reading) |r| {
                            const index = self.recordIndex(self.selected);
                            const title = try self.db.titleAt(index);
                            const was_saved = ReadingState.contains(r.data.saved, title);
                            if (!was_saved and !try self.entryReadable(index)) return true;
                            try r.bookmark(title);
                            try r.save(self.io);
                            if (self.nav == .saved) {
                                const selected = self.selected;
                                try self.navigate(.saved);
                                self.selected = @min(selected, self.count() -| 1);
                            }
                            self.notice = if (was_saved) "Removed from Saved." else "Saved. Press 1 to see saved words.";
                        };
                    },
                    'r' => {
                        if (self.db.count() != 0) {
                            try self.navigate(.search);
                            self.len = 0;
                            self.cursor = 0;
                            try self.changed();
                            self.selected = self.random.random().uintLessThan(usize, self.count());
                            try self.openSelected();
                        }
                    },
                    't' => {
                        self.theme = switch (self.theme) {
                            .terminal => .dark,
                            .dark => .light,
                            .light => .terminal,
                        };
                        if (self.reading) |r| {
                            r.data.theme = @fromBackingInt(@intCast(@backingInt(self.theme)));
                            try r.save(self.io);
                        }
                    },
                    'd' => {
                        self.details = !self.details;
                        self.expanded.clearRetainingCapacity();
                        if (self.reading) |r| {
                            r.data.details = self.details;
                            try r.save(self.io);
                        }
                        self.loaded = null;
                        self.scroll = 0;
                    },
                    '?' => {
                        self.help = true;
                        self.help_offset = 0;
                    },
                    'j' => self.page(true, 1),
                    'k' => self.page(false, 1),
                    ' ' => self.page(true, @max(1, self.bodyHeight() -| 1)),
                    'b' => self.page(false, @max(1, self.bodyHeight() -| 1)),
                    else => {},
                };
            },
        }
        return true;
    }
    fn prepare(self: *State, width: usize) !void {
        const index: ?usize = if (self.count() == 0) null else self.recordIndex(self.selected);
        if (self.pending_heading) |pending| if (index != pending.record) self.clearPendingHeading();
        var jump_top = false;
        if (index != self.fold_word) {
            self.expanded.clearRetainingCapacity();
            self.section = 0;
            self.fold_word = index;
            self.disclosures.reset();
            self.closeForm();
            self.body_links.reset();
            self.body_links_open = false;
            self.jump_disclosure = false;
        }
        if (index == null or index != self.loaded or self.text.len == 0 or self.format_width != width or self.format_theme != self.theme) {
            const preserve_scroll = index != null and index == self.loaded and self.text.len != 0;
            const previous_scroll = self.scroll;
            if (self.pending_heading == null and self.format_width != width and self.disclosures.focused != null) self.jump_disclosure = true;
            self.disclosures.begin();
            // The offer belongs to the projection that displayed this occurrence.
            if (self.edition_offer != null) {
                self.edition_offer = null;
                self.notice = "";
            }
            self.body_links.begin(self.a);
            var formatted: std.Io.Writer.Allocating = .init(self.a);
            defer formatted.deinit();
            var poem_lines: std.ArrayList(term.PoemLine) = .empty;
            defer poem_lines.deinit(self.a);
            var float_flow: output.FloatProjection = .{ .allocator = self.a, .frame = &formatted, .columns = width };
            defer float_flow.events.deinit(self.a);
            var projection: output.PoemProjection = .{ .frame = &formatted, .allocator = self.a, .lines = &poem_lines, .table_columns = width, .float_flow = &float_flow, .viewport_columns = width, .dark_theme = switch (self.theme) { .dark => true, .light => false, .terminal => null } };
            var unreadable = false;
            if (index) |i| entry: {
                var source_record = try self.db.recordAlloc(self.a, i);
                defer source_record.deinit();
                var doc = (try self.decodeEntry(&source_record)) orelse {
                    unreadable = true;
                    self.study_meaning_index = i;
                    self.study_has_meaning = false;
                    self.section_indices.clearRetainingCapacity();
                    self.section_count = 0;
                    self.section = 0;
                    self.section_offset = 0;
                    self.jump_section = false;
                    self.clearPendingHeading();
                    try output.terminalText(&formatted.writer, try self.db.titleAt(i));
                    try formatted.writer.writeAll("\n\n");
                    try formatted.writer.writeAll("This entry's presentation could not be read.\n\nPress Esc to go back or / to search.");
                    break :entry;
                };
                defer doc.deinit();
                if (self.nav != .learn) {
                    projection.disclosures = &self.disclosures;
                    projection.disclosure_allocator = self.a;
                    projection.body_links = &self.body_links;
                }
                const meaning = try studyMeaning(doc.entry);
                self.study_meaning_index = i;
                self.study_has_meaning = meaning != null;
                if (self.nav == .learn and self.reading != null and self.round >= self.reading.?.data.quiz_length) {
                    try formatted.writer.print("Round complete\n\n{d} / {d} correct\n\n4 starts another round.", .{ self.correct, self.round });
                } else if (self.nav == .learn and !self.revealed) {
                    try formatted.writer.print("{s}  /  {d} correct, {d} answered\n\n", .{ @tagName(self.game), self.correct, self.round });
                    if (self.game == .cards) {
                        try output.terminalText(&formatted.writer, doc.entry.title);
                        try formatted.writer.writeAll(if (meaning == null)
                            "\n\nNo structured meaning for a scored question.\n\nSpace reveals the entry; n skips.\nTab changes game."
                        else
                            "\n\nRecall the meaning.\n\nSpace reveals it; y got it; n again.\nTab changes game.");
                    } else if (meaning == null) {
                        try formatted.writer.writeAll("No structured meaning for a scored question.\n\nc Cards   o Open entry\nSpace skips without scoring.\nTab changes game.");
                    } else {
                        try output.spansPlainText(&formatted.writer, meaning.?.spans);
                        try formatted.writer.writeAll("\n\n");
                        if (self.game == .quiz) {
                            for (self.choices[0..self.choice_count], 0..) |choice, n| {
                                try formatted.writer.print("{d}  ", .{6 + n});
                                try output.terminalText(&formatted.writer, try self.db.titleAt(self.recordIndex(choice)));
                                try formatted.writer.writeByte('\n');
                            }
                            try formatted.writer.writeAll("\nTab changes game.");
                        } else {
                            const answer_title = try self.db.titleAt(self.recordIndex(self.selected));
                            var at = answer_title.len;
                            while (at > 0) {
                                const prev = term.previousClusterStart(answer_title, at);
                                try output.terminalText(&formatted.writer, answer_title[prev..at]);
                                at = prev;
                            }
                            try formatted.writer.writeAll("\n\nYour answer: ");
                            try output.terminalText(&formatted.writer, self.answer_query[0..self.answer_len]);
                            try formatted.writer.writeAll("\nEnter checks; Tab changes game.");
                        }
                    }
                } else {
                    self.section_indices.clearRetainingCapacity();
                    for (doc.entry.sections, 0..) |section, s| if (output.foldedSectionVisible(section)) try self.section_indices.append(self.a, s);
                    self.section_count = self.section_indices.items.len;
                    self.section = @min(self.section, self.section_count -| 1);
                    if (self.pending_heading) |pending| {
                        defer self.clearPendingHeading();
                        self.jump_section = false;
                        self.notice = "";
                        if (pending.fragment.len == 0) {
                            jump_top = true;
                        } else {
                            for (self.section_indices.items, 0..) |source_index, visible_index| {
                                const section = doc.entry.sections[source_index];
                                if (matchesHeading(section, pending.fragment)) {
                                    self.section = visible_index;
                                    self.jump_section = true;
                                    break;
                                }
                            }
                            if (!self.jump_section) self.notice = "Heading is not present in this entry.";
                        }
                    }
                    if (self.nav == .learn and self.answered) try formatted.writer.writeAll("Space: next word\n\n");
                    if (self.nav == .learn and meaning == null) try formatted.writer.writeAll("Unscored entry: no structured meaning.\nc Cards   n Skip   Esc search\n\n");
                    if (!preserve_scroll and self.focus == .entry) if (self.reading) |r| {
                        const selected_title = try self.db.titleAt(i);
                        if (r.data.history.len == 0 or !std.mem.eql(u8, r.data.history[0], selected_title)) {
                            try r.remember(selected_title);
                            try r.save(self.io);
                        }
                    };
                    if (self.reading) |r| {
                        var preferences = r.data;
                        preferences.details = self.details;
                        const selected = if (self.section_indices.items.len == 0) 0 else self.section_indices.items[self.section];
                        self.body_links.section = selected;
                        self.section_offset = try output.entryTextFoldedProjected(&formatted, doc.entry, self.color, preferences, self.expanded.items, selected, &projection);
                    } else try output.entryTextWithDetailsProjected(&formatted.writer, doc.entry, self.color, self.details, &projection);
                    if (self.nav != .learn) try output.writeEmptyLanguageNotice(&formatted.writer, doc.entry);
                }
            } else try formatted.writer.writeAll(if (self.searchPending()) "Searching dictionary...\n\nKeep typing to refine the search; Ctrl-U clears it." else switch (self.nav) {
                .saved => "No saved words yet.\n\nOpen a word, then press s to save it.\nPress / to find a word.",
                .history => "No viewed words yet.\n\nOpen a word with Enter to remember it.\nHistory can be enabled in Settings.",
                .learn => "No words in this study pool.\n\nChoose All in Settings, or add words to Saved or History.\nEsc returns to Search.",
                else => "No matching words.\n\nPress / to edit the prefix; Ctrl-U clears it.",
            });
            self.disclosures.end();
            self.body_links.end();
            const text = try self.a.dupe(u8, formatted.written());
            for (text) |*b| if (b.* == '\t') {
                b.* = ' ';
            };
            self.a.free(self.rows);
            self.rows = &.{};
            self.a.free(self.visual_text);
            self.visual_text = &.{};
            self.a.free(self.row_origins);
            self.row_origins = &.{};
            self.a.free(self.text);
            self.text = text;
            self.poem_lines.deinit(self.a);
            self.poem_lines = poem_lines;
            poem_lines = .empty;
            self.flow_events.deinit(self.a);
            self.flow_events = float_flow.events;
            float_flow.events = .empty;
            self.loaded = index;
            self.loaded_unreadable = unreadable;
            self.format_width = width;
            self.format_theme = self.theme;
            self.wrap_width = 0;
            self.scroll = if (preserve_scroll) previous_scroll else 0;
        }
        if (self.wrap_width != width) {
            if (self.flow_events.items.len != 0) {
                const layout = try output.floatLayoutAlloc(self.a, self.text, width, self.poem_lines.items, self.flow_events.items, self.color);
                self.a.free(self.rows);
                self.a.free(self.visual_text);
                self.a.free(self.row_origins);
                self.rows = layout.rows;
                self.visual_text = layout.text;
                self.row_origins = layout.origins;
                self.float_unsupported = layout.unsupported;
            } else {
                const rows = try term.wrapPaneProse(self.a, self.text, width, self.poem_lines.items);
                self.a.free(self.rows);
                self.a.free(self.visual_text);
                self.visual_text = &.{};
                self.a.free(self.row_origins);
                self.row_origins = &.{};
                self.float_unsupported = 0;
                self.rows = rows;
            }
            self.wrap_width = width;
        }
        self.scroll = @min(self.scroll, self.rows.len -| self.bodyHeight());
        if (self.jump_section) {
            if (self.row_origins.len != 0) {
                self.scroll = @min(output.flowRowForOffset(self.row_origins, self.section_offset), self.rows.len -| self.bodyHeight());
            } else for (self.rows, 0..) |row, i| {
                const offset = @intFromPtr(row.bytes.ptr) - @intFromPtr(self.text.ptr);
                if (offset > self.section_offset) break;
                self.scroll = @min(i, self.rows.len -| self.bodyHeight());
            }
            self.jump_section = false;
        }
        if (self.jump_disclosure) {
            if (self.disclosures.focusedOffset()) |offset| {
                if (self.row_origins.len != 0) {
                    self.scroll = @min(output.flowRowForOffset(self.row_origins, offset), self.rows.len -| self.bodyHeight());
                } else for (self.rows, 0..) |row, i| {
                    const row_offset = @intFromPtr(row.bytes.ptr) - @intFromPtr(self.text.ptr);
                    if (row_offset > offset) break;
                    self.scroll = @min(i, self.rows.len -| self.bodyHeight());
                }
            }
            self.jump_disclosure = false;
        }
        if (jump_top) self.scroll = 0;
    }
    fn put(self: State, w: *std.Io.Writer, row: usize, col: usize, cells: usize, text: []const u8, style: []const u8) !void {
        return self.putLine(w, row, col, cells, text, style, .clip);
    }
    fn putLine(self: State, w: *std.Io.Writer, row: usize, col: usize, cells: usize, text: []const u8, style: []const u8, overflow: enum { clip, ellipsis }) !void {
        if (cells == 0) return;
        var safe: std.Io.Writer.Allocating = .init(self.a);
        defer safe.deinit();
        try output.terminalText(&safe.writer, text);
        for (safe.written()) |*b| if (b.* == '\n' or b.* == '\t') {
            b.* = ' ';
        };
        try w.print("\x1b[{d};{d}H{s}{s}", .{ row, col, palette(self.theme, self.color).base, style });
        const line = safe.written();
        const end = term.prefixBytes(line, cells);
        if (overflow == .ellipsis and end < line.len and term.cellWidth("…") <= cells) {
            try w.writeAll(line[0..term.prefixBytes(line[0..end], cells - term.cellWidth("…"))]);
            try w.writeAll("…");
        } else try w.writeAll(line[0..end]);
    }
    fn helpCapacity(self: State) usize {
        return self.screen.rows -| 7;
    }
    fn helpMaxOffset(self: State) usize {
        return helpLines(self.screen.cols).len -| self.helpCapacity();
    }
    fn drawHelp(self: *State, w: *std.Io.Writer) !void {
        const sz = self.screen;
        const p = palette(self.theme, self.color);
        const lines = helpLines(sz.cols);
        const maximum = self.helpMaxOffset();
        // Resize changes both line count and capacity without a key event.
        self.help_offset = @min(self.help_offset, maximum);
        if (sz.rows <= 7) return;
        for (6..sz.rows - 1) |row| try w.print("\x1b[{d};1H{s}\x1b[2K", .{ row, p.base });
        for (lines[self.help_offset..], 0..) |line, i| {
            if (i >= self.helpCapacity()) break;
            const index = self.help_offset + i;
            const visible = if (maximum != 0 and index + 1 == lines.len) "Other keys close this help" else line;
            try self.put(w, 6 + i, 3, sz.cols -| 4, visible, if (index == 0) p.accent else p.base);
        }
        try w.print("\x1b[{d};1H{s}\x1b[2K", .{ sz.rows - 1, p.base });
        try self.put(w, sz.rows - 1, 3, sz.cols -| 4, if (maximum != 0) helpScrollHint else helpCloseHint, p.muted);
    }
    fn dock(self: State, w: *std.Io.Writer) !void {
        const labels = if (self.screen.cols < 72) [_][]const u8{ "1Save", "2Hist", "3Find", "4Lrn", "5Set", "L Lib" } else [_][]const u8{ "1 Saved", "2 History", "3 Search", "4 Learn", "5 Settings", "L Library" };
        const width = self.screen.cols / labels.len;
        for (labels, 0..) |label, i| try self.put(w, self.screen.rows, i * width + 1, width, label, if (@backingInt(self.nav) == i) palette(self.theme, self.color).selected else palette(self.theme, self.color).muted);
    }
    fn draw(self: *State) !void {
        const sz = self.screen;
        const p = palette(self.theme, self.color);
        var frame: std.Io.Writer.Allocating = .init(self.a);
        defer frame.deinit();
        const w = &frame.writer;
        try w.writeAll("\x1b[?2026h\x1b[?25l");
        for (0..sz.rows) |i| try w.print("\x1b[{d};1H{s}\x1b[2K", .{ i + 1, p.base });
        if (sz.cols < 40 or sz.rows < 12) {
            if (sz.rows >= 1 and sz.cols >= 1) try self.put(w, 1, 1, sz.cols, "dict: resize to at least 40 x 12", p.accent);
            if (sz.rows >= 3 and sz.cols >= 1) try self.put(w, 3, 1, sz.cols, "Ctrl-C to leave safely.", p.base);
        } else if (self.nav == .library) {
            try self.put(w, 2, 3, sz.cols - 4, "Library", p.accent);
            try self.put(w, 3, 3, sz.cols - 4, if (self.notice.len == 0) self.db.root else self.notice, p.muted);
            try self.put(w, 4, 3, sz.cols - 4, "Installed dictionaries", p.muted);
            const visible = self.libraryPageSize();
            const begin = self.library_selected / visible * visible;
            for (self.library_names.items[begin..@min(self.library_names.items.len, begin + visible)], begin..) |name, i| {
                try self.put(w, 6 + i - begin, 3, sz.cols - 4, name, if (i == self.library_selected) p.selected else p.base);
            }
            try self.put(w, sz.rows - 3, 3, sz.cols - 4, "Add files: dict install --help", p.muted);
            try self.put(w, sz.rows - 2, 3, sz.cols - 4, "Downloads: dict catalog", p.muted);
            try self.put(w, sz.rows - 1, 3, sz.cols - 4, if (sz.cols < 72) "↑↓ PgUp/Dn Home/End  Enter  Esc" else "↑↓ choose  PgUp/PgDn page  Home/End  Enter open  Esc search", p.muted);
            try self.dock(w);
        } else if (self.nav == .settings and self.reading != null) {
            const r = self.reading.?;
            try self.put(w, 2, 3, sz.cols - 4, "Settings", p.accent);
            var buf: [128]u8 = undefined;
            const labels = [_][]const u8{ "Atmosphere", "Supporting details", "Remember words", "Questions per round", "Pronunciation folded", "Etymology folded", "Other sections folded", "Examples & notes folded", "Clear history", "Online images", "Online audio", "Media cache (MiB)", "Dictionaries", "Study pool", "Online video" };
            const visible = @max(1, (sz.rows -| 8) / 2);
            const begin = self.setting / visible * visible;
            for (labels[begin..@min(labels.len, begin + visible)], begin..) |label, i| {
                const row = 5 + (i - begin) * 2;
                try self.put(w, row, 3, sz.cols - 4, label, if (i == self.setting) p.selected else p.base);
                const value = switch (i) {
                    0 => @tagName(self.theme),
                    1 => if (self.details) "Expanded" else "Folded",
                    2 => if (r.data.history_limit == 0) "Off (existing history kept)" else try std.fmt.bufPrint(&buf, "{d}", .{r.data.history_limit}),
                    3 => try std.fmt.bufPrint(&buf, "{d}", .{r.data.quiz_length}),
                    4 => if (r.data.collapse_pronunciation) "On" else "Off",
                    5 => if (r.data.collapse_etymology) "On" else "Off",
                    6 => if (r.data.collapse_other) "On" else "Off",
                    7 => if (r.data.collapse_notes) "On" else "Off",
                    9 => if (r.data.allow_images) "On" else "Off",
                    10 => if (r.data.allow_audio) "On" else "Off",
                    11 => try std.fmt.bufPrint(&buf, "{d}", .{r.data.media_cache_mb}),
                    13 => switch (r.data.study_pool) {
                        .all => "All words",
                        .history => "History",
                        .saved => "Saved words",
                    },
                    14 => if (r.data.allow_video) "On" else "Off",
                    else => "Enter",
                };
                try self.put(w, row + 1, 5, sz.cols - 6, value, p.muted);
            }
            try self.put(w, sz.rows - 1, 3, sz.cols - 4, "↑↓ choose  ←→ adjust  Esc search", p.muted);
            if (self.notice.len != 0) try self.put(w, 3, 3, sz.cols - 4, self.notice, p.accent);
            try self.dock(w);
        } else if (self.body_links_open and self.focus == .entry and self.nav != .learn) {
            try self.drawBodyLinks(w);
        } else {
            const empty_personal_list = (self.nav == .saved or self.nav == .history) and self.count() == 0;
            const split_at = if (self.nav == .learn or empty_personal_list) 0 else self.split();
            const content_col = if (split_at == 0) 3 else split_at + 3;
            const content_width = sz.cols - content_col - 1;
            try self.prepare(content_width);
            try self.put(w, 1, 3, 9, "dict.", p.accent);
            try self.put(w, 1, 13, sz.cols -| 15, self.label, p.muted);
            var buf: [256]u8 = undefined;
            const words = self.db.count();
            try self.put(w, 2, 3, sz.cols - 4, try std.fmt.bufPrint(&buf, "{s}  /  {d} {s}  /  {d}/{d}", .{
                @tagName(self.nav), words, if (words == 1) "word" else "words",
                if (self.count() == 0) @as(usize, 0) else self.selected + 1, self.count(),
            }), p.muted);
            if (self.notice.len != 0) try self.put(w, 3, 3, sz.cols - 4, self.notice, p.accent);
            if (self.searchPending()) try self.put(w, 3, 3, sz.cols - 4, try std.fmt.bufPrint(&buf, "Searching... {d}%  /  {d} matches", .{ self.search.cursor * 100 / @max(1, self.db.count()), self.count() }), p.muted);
            try self.put(w, 4, 3, 10, if (self.nav == .learn) "Study" else "Search /", if (self.focus == .search) p.accent else p.muted);
            const input_width = sz.cols - 15;
            const query = self.query[0..self.len];
            const query_view = if (self.focus == .search) try queryDisplay(self.a, query, self.cursor, input_width) else null;
            defer if (query_view) |view| self.a.free(view.text);
            if (self.nav == .learn) {
                try self.put(w, 4, 13, input_width, "Tab game; Esc search", p.base);
            } else if (query_view) |view| {
                try self.put(w, 4, 13, input_width, view.text, p.base);
            } else {
                try self.putLine(w, 4, 13, input_width, query, p.base, .ellipsis);
            }
            const show_matches = !empty_personal_list and (split_at != 0 or self.focus != .entry);
            if (show_matches) {
                const cols = if (split_at == 0) sz.cols - 4 else split_at - 4;
                try self.put(w, 6, 3, cols, try std.fmt.bufPrint(&buf, "MATCHES  {d}", .{self.count()}), if (self.focus != .entry) p.accent else p.muted);
                const offset = (self.selected / @max(1, self.bodyHeight())) * @max(1, self.bodyHeight());
                for (0..self.bodyHeight()) |i| {
                    const n = offset + i;
                    if (n >= self.count()) break;
                    const title = try self.db.titleAt(self.recordIndex(n));
                    try self.putLine(w, 7 + i, 3, cols, title, if (n == self.selected) p.selected else p.base, .ellipsis);
                }
                if (self.count() == 0) {
                    try self.put(w, 7, 3, cols, if (self.searchPending()) "Searching..." else "No matching words.", p.muted);
                    try self.put(w, 8, 3, cols, "/ search; Ctrl-U clear", p.muted);
                }
            }
            if (split_at != 0) for (5..sz.rows - 1) |row| try self.put(w, row, split_at, 1, "│", p.muted);
            const empty_search_in_matches = show_matches and self.nav == .search and self.count() == 0;
            if ((empty_personal_list or split_at != 0 or self.focus == .entry) and !empty_search_in_matches) {
                const heading = if (!empty_personal_list) "READING" else if (self.nav == .saved) "SAVED" else "HISTORY";
                try self.put(w, 6, content_col, content_width, heading, if (self.focus == .entry) p.accent else p.muted);
                if (self.count() != 0 and content_width > 12) {
                    const title = try self.db.titleAt(self.recordIndex(self.selected));
                    const saved = if (self.reading) |r| ReadingState.contains(r.data.saved, title) else false;
                    if (saved or !self.loaded_unreadable) try self.put(w, 6, content_col + 10, content_width - 10, if (saved) "Saved" else "s to save", if (saved) p.accent else p.muted);
                }
                for (0..self.bodyHeight()) |i| {
                    if (self.scroll + i >= self.rows.len) break;
                    const row = self.rows[self.scroll + i];
                    try w.print("\x1b[{d};{d}H{s}", .{ 7 + i, content_col, p.base });
                    try term.writeRenderRow(w, row, content_width, p.base);
                    try w.writeAll(p.base);
                }
            }
            const hints: []const u8 = if (self.focus == .entry and self.loaded_unreadable)
                "Esc back  / search  ? help"
            else if (self.nav == .learn)
                (if (self.count() != 0 and !self.study_has_meaning and !self.roundComplete()) "c Cards  o Open  n Skip  Esc search" else "Tab game  Esc search  Ctrl-C quit")
            else if (empty_personal_list) "/ search  5 Settings  ? help  q quit" else switch (self.focus) {
                .search => if (sz.cols < 81) "type  ↑↓ select  Enter read  ^C quit" else "type to search  ↑↓ results  Enter read  Tab switch  Ctrl-U clear  Ctrl-C quit",
                .matches => if (self.nav == .history) "Enter read  Del remove  / search  ? help" else "/ search  ↑↓ select  Enter read  PgUp/PgDn page  ? help  q quit",
                .entry => readingHints(sz.cols),
            };
            try self.put(w, sz.rows - 1, 3, sz.cols - 4, hints, p.muted);
            try self.dock(w);
            if (self.help) {
                try self.drawHelp(w);
            } else if (query_view) |view| try w.print("\x1b[{d};{d}H\x1b[?25h", .{ 4, 13 + view.caret_cells });
        }
        try w.writeAll("\x1b[?2026l");
        try term.writeAll(frame.written());
    }
};

pub fn run(io: std.Io, a: std.mem.Allocator, db: *store.Store, label: []const u8, query: []const u8, theme: Theme, color: bool, initial_details: bool, case_sensitive: bool, choose_language: bool) !void {
    if (builtin.os.tag != .linux) return error.UnsupportedTerminalPlatform;
    if (!try std.Io.File.stdin().isTty(io) or !try std.Io.File.stdout().isTty(io)) return error.TerminalRequired;
    if (!std.unicode.utf8ValidateSlice(query) or query.len > 4096) return error.InvalidQuery;
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(io, db.root, label);
    defer reader_media.trimCache(io, a, db.root, reading.data.media_cache_mb) catch {};
    var state: State = .{ .reading = &reading, .a = a, .io = io, .db = db, .label = label, .theme = theme, .color = color, .details = initial_details };
    state.case_sensitive = case_sensitive;
    defer state.deinit();
    if (theme == .terminal) state.theme = @fromBackingInt(@intCast(@backingInt(reading.data.theme)));
    state.details = initial_details or reading.data.details;
    @memcpy(state.query[0..query.len], query);
    state.len = query.len;
    state.cursor = query.len;
    try state.changed();
    if (query.len == 0 and reading.data.last_title.len != 0) if (try db.find(reading.data.last_title)) |index| {
        state.selected = index;
        state.focus = .entry;
    };
    if (choose_language) {
        state.startup_library = true;
        try state.navigate(.library);
    }
    var session = try term.Session.enter();
    defer session.leave();
    var input: term.Input = .{};
    var dirty = true;
    var last_input = std.Io.Clock.awake.now(io).toNanoseconds();
    var running = true;
    while (running and !term.Session.shouldQuit()) {
        dirty = state.mediaPoll() or dirty;
        dirty = try state.searchStep(4096) or dirty;
        const sz = term.size();
        if (!std.meta.eql(sz, state.screen)) {
            state.screen = sz;
            dirty = true;
        }
        if (dirty) {
            try state.draw();
            dirty = false;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, if (state.searchPending()) 0 else 100) == 0) {
            if (std.Io.Clock.awake.now(io).toNanoseconds() - last_input >= 100_000_000) if (input.flushEscape()) |event| {
                if (!try state.key(event)) break;
                dirty = true;
            };
            continue;
        }
        if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) break;
        var bytes: [256]u8 = undefined;
        const n = L.read(0, &bytes, bytes.len);
        switch (L.errno(n)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => return error.TerminalReadFailed,
        }
        if (n == 0) break;
        last_input = std.Io.Clock.awake.now(io).toNanoseconds();
        for (bytes[0..n]) |b| if (input.feed(b)) |event| {
            if (!try state.key(event)) {
                running = false;
                break;
            }
            dirty = true;
        };
    }
    try reading.save(io);
}

test "terminal partial prefix results rank exact titles and preserve an explicit selection" {
    const a = std.testing.allocator;
    const titles = [_][]const u8{ "FOB", "FOOBAR", "fo", "fox", "խեղճ", "խեղճուկրակություն", "տուն" };
    var records: [titles.len]enc.blob_format.RecordInput = undefined;
    for (&records, titles) |*record, title| record.* = .{ .title = title, .payload = "" };
    const bytes = try enc.blob_format.buildAlloc(a, .citations, "", &records);
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "titles", .data = bytes });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/titles", .{tmp.sub_path});
    defer a.free(path);
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .label = "Titles", .theme = .terminal, .color = false, .case_sensitive = false };
    defer state.deinit();
    try state.insert("խեղճ");
    try std.testing.expect(try state.searchStep(6));
    try std.testing.expect(state.searchPending());
    try std.testing.expectEqualStrings("խեղճ", try db.titleAt(state.recordIndex(0)));
    try std.testing.expectEqualStrings("խեղճուկրակություն", try db.titleAt(state.recordIndex(1)));
    for ([_]bool{ false, true }) |select_second| {
        _ = try state.key(.{ .key = .clear });
        try state.insert("fO");
        try std.testing.expect(try state.searchStep(2));
        try std.testing.expectEqualStrings("FOB", try db.titleAt(state.recordIndex(0)));
        if (select_second) {
            _ = try state.key(.{ .key = .down });
            _ = try state.key(.{ .key = .down });
            _ = try state.key(.{ .key = .enter });
        }
        try std.testing.expect(try state.searchStep(titles.len));
        try std.testing.expect(!state.searchPending());
        try std.testing.expectEqualStrings("fo", try db.titleAt(state.recordIndex(0)));
        try std.testing.expectEqualStrings(if (select_second) "FOOBAR" else "fo", try db.titleAt(state.recordIndex(state.selected)));
    }
}

test "terminal exact spelling leads folded peers before and after scanning" {
    const a = std.testing.allocator;
    const bytes = try enc.blob_format.buildAlloc(a, .citations, "", &.{
        .{ .title = "Aabo", .payload = "" }, .{ .title = "aabayeelid", .payload = "" }, .{ .title = "aabo", .payload = "" },
    });
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "titles", .data = bytes });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/titles", .{tmp.sub_path});
    defer a.free(path);
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .label = "Titles", .theme = .terminal, .color = false, .case_sensitive = false };
    defer state.deinit();
    try state.insert("aabo");
    try std.testing.expectEqualStrings("aabo", try db.titleAt(state.recordIndex(0)));
    try std.testing.expect(try state.searchStep(1));
    try std.testing.expect(state.searchPending());
    try std.testing.expectEqual(@as(usize, 2), state.count());
    try std.testing.expectEqualStrings("aabo", try db.titleAt(state.recordIndex(0)));
    try std.testing.expectEqualStrings("Aabo", try db.titleAt(state.recordIndex(1)));
    _ = try state.key(.{ .key = .down });
    _ = try state.key(.{ .key = .down });
    try std.testing.expect(try state.searchStep(2));
    try std.testing.expectEqual(@as(usize, 2), state.count());
    try std.testing.expectEqualStrings("aabo", try db.titleAt(state.recordIndex(0)));
    try std.testing.expectEqualStrings("Aabo", try db.titleAt(state.recordIndex(state.selected)));
}

test "terminal neutral redirect selection has no invented library heading" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const fixture = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(fixture, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var aliases: [2]enc.blob_format.RecordInput = undefined;
    for ([_][]const u8{ "A", "B" }, [_][]const u8{ "B", "Missing" }, 0..) |source, target, i| {
        const presentation = try enc.presentation_codec.encodeAlloc(fixture, .{ .entry = .{
            .title = source,
            .kind = .alias,
            .preamble_spans = &.{.{ .kind = .link, .text = target, .target = target }},
        } });
        aliases[i] = .{ .title = try enc.alias_codec.keyAlloc(fixture, .language, source), .payload = try enc.alias_codec.encodeAlloc(fixture, .{
            .source_namespace = 0,
            .source_kind = .language,
            .source_title = source,
            .source_key = source,
            .xml_target = target,
            .target_title = target,
            .target_namespace = 0,
            .target_kind = .language,
            .target_key = target,
            .fragment = "",
            .presentation = presentation,
        }) };
    }
    const bytes = try enc.blob_format.buildAlloc(fixture, .alias, "", &aliases);
    const path = try store.pathAlloc(fixture, root, .alias, "");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    const manifest = try std.fs.path.join(fixture, &.{ root, store.catalog.manifest_filename });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest, .data = store.catalog.manifest_header ++ "\n" });
    var db = try store.Store.open(std.testing.io, a, root, .language, "English");
    defer db.deinit();
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .label = try db.labelAlloc(a), .label_owned = true, .theme = .terminal, .color = false };
    defer state.deinit();
    try std.testing.expectEqualStrings("Redirects", state.label);
    try state.loadLibrary();
    try std.testing.expectEqual(@as(usize, 0), state.library_names.items.len);
    try state.insert("A");
    try std.testing.expectEqual(@as(usize, 1), state.count());
    try std.testing.expectEqualStrings("A", try db.titleAt(state.recordIndex(0)));
    try state.prepare(80);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "Missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "English") == null);
    try std.testing.expect(db.heading() == null);
}

test "terminal unreadable presentation keeps results usable and only remembers readable entries" {
    const a = std.testing.allocator;
    const good = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{
        .title = "beta", .kind = .language, .language = "English", .language_code = "en",
        .sections = &.{.{ .level = 2, .title = "Entry", .blocks = &.{.{
            .kind = .definition, .spans = &.{.{ .text = "Readable definition" }},
        }} }},
    } });
    defer a.free(good);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "en", "English");
    defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{
        .{ .title = "alpha", .payload = "DPRP" },
        .{ .title = "beta", .payload = good },
    });
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample", .data = bytes });
    const path = try std.fs.path.join(a, &.{ root, "sample" });
    defer a.free(path);
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(std.testing.io, root, "English");
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "English", .theme = .terminal, .color = false, .screen = .{ .cols = 90, .rows = 30 } };
    defer state.deinit();
    try state.changed();
    try std.testing.expectEqual(@as(usize, 2), state.count());
    var raw = try db.recordAlloc(a, state.recordIndex(state.selected));
    defer raw.deinit();
    try std.testing.expectError(error.InvalidPresentation, model.fromRecord(a, raw.record));

    // This is the same pane preparation invoked for the startup preview.
    try state.prepare(60);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "presentation could not be read") != null);
    try std.testing.expect(state.loaded_unreadable);
    try std.testing.expect(!try state.hasStudyMeaning());
    try std.testing.expect(try state.key(.{ .key = .enter }));
    try std.testing.expectEqual(Focus.entry, state.focus);
    try std.testing.expect(try state.key(.{ .key = .text, .bytes = .{ 's', 0, 0, 0 }, .len = 1 }));
    try std.testing.expectEqual(@as(usize, 0), reading.data.saved.len);
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
    try std.testing.expectEqualStrings("", reading.data.last_title);

    try std.testing.expect(try state.key(.{ .key = .escape }));
    try std.testing.expectEqual(Focus.matches, state.focus);
    try std.testing.expect(try state.key(.{ .key = .down }));
    try std.testing.expect(try state.key(.{ .key = .enter }));
    try state.prepare(60);
    try std.testing.expect(!state.loaded_unreadable);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "Readable definition") != null);
    try std.testing.expectEqual(@as(usize, 1), reading.data.history.len);
    try std.testing.expectEqualStrings("beta", reading.data.history[0]);
    try std.testing.expectEqualStrings("beta", reading.data.last_title);
}

test "terminal empty language body distinguishes a title from entry content" {
    const title: model.Entry = .{ .kind = .language, .title = "czytać", .language = "polski", .language_code = "pl" };
    try std.testing.expect(output.emptyLanguageBody(title));
    var entry = title;
    entry.display_title = &.{.{ .text = "Czytać" }};
    try std.testing.expect(output.emptyLanguageBody(entry));
    entry.kind = .supplemental;
    try std.testing.expect(!output.emptyLanguageBody(entry));
    entry = title;
    entry.sections = &.{.{ .level = 2, .title = "wymowa" }};
    try std.testing.expect(!output.emptyLanguageBody(entry));
    entry = title;
    entry.preamble_spans = &.{.{ .text = "wstęp" }};
    try std.testing.expect(!output.emptyLanguageBody(entry));
    entry = title;
    entry.media = &.{.{ .file = "Pl-czytać.ogg", .kind = .audio, .caption = "" }};
    try std.testing.expect(!output.emptyLanguageBody(entry));
    entry = title;
    entry.references = &.{.{ .number = 1, .group_number = null, .spans = &.{.{ .text = "przypis" }} }};
    try std.testing.expect(!output.emptyLanguageBody(entry));
}

test "terminal missing structured meaning preserves body and cannot grade quiz typing or cards" {
    const a = std.testing.allocator;
    const T = enc.presentation_types;
    // Same list-item shape and Greek gloss as the retained ancient entry;
    // this controlled fixture never promotes that bullet to a definition.
    const gloss = "συνώνυμο του λέκος πιάτο, κατσαρόλα, δοχείο σαν κύπελλο";
    const bullet: T.Stored = .{ .entry = .{ .title = "bullet", .kind = .language, .language = "English", .language_code = "en", .sections = &.{.{ .level = 3, .title = "Ουσιαστικό", .blocks = &.{.{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &.{.{ .text = gloss }} }} }} } };
    const normal: T.Stored = .{ .entry = .{ .title = "café", .kind = .language, .language = "English", .language_code = "en", .sections = &.{.{ .level = 3, .title = "Noun", .blocks = &.{.{ .kind = .container, .container = .{ .blocks = &.{.{ .kind = .definition, .depth = 1, .list_path = "#", .number = "1", .spans = &.{.{ .text = "A place to drink coffee." }} }} } }} }} } };
    const bullet_payload = try enc.presentation_codec.encodeAlloc(a, bullet);
    defer a.free(bullet_payload);
    const normal_payload = try enc.presentation_codec.encodeAlloc(a, normal);
    defer a.free(normal_payload);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "en", "English");
    defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{ .{ .title = "bullet", .payload = bullet_payload }, .{ .title = "café", .payload = normal_payload } });
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "sample" });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(std.testing.io, root, "English");
    reading.data.history_limit = 0;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "English", .theme = .terminal, .color = false, .screen = .{ .cols = 80, .rows = 32 } };
    defer state.deinit();
    for ([_]usize{ 36, 76, 116 }) |width| {
        for (0..2) |game| {
            state.game = if (game == 0) .quiz else .scramble;
            state.details = false;
            try state.navigate(.learn);
            state.selected = (try db.find("bullet")).?;
            // Direct grading is refused even before the first paint.
            try state.answer(true);
            try state.answer(false);
            try state.prepare(width);
            try std.testing.expect(std.mem.indexOf(u8, state.text, "No structured meaning") != null);
            try std.testing.expect(std.mem.indexOf(u8, state.text, "6  ") == null);
            try std.testing.expect(std.mem.indexOf(u8, state.text, "Your answer:") == null);
            _ = try state.key(.{ .key = .text, .bytes = .{ '6', 0, 0, 0 }, .len = 1 });
            _ = try state.key(.{ .key = .text, .bytes = .{ 0xc3, 0xa9, 0, 0 }, .len = 2, .pasted = true });
            _ = try state.key(.{ .key = .enter });
            try std.testing.expectEqual(@as(usize, 0), state.answer_len);
            try std.testing.expectEqual(@as(usize, 0), state.round);
            try std.testing.expect(!state.answered);
            _ = try state.key(.{ .key = .text, .bytes = .{ 'o', 0, 0, 0 }, .len = 1 });
            try state.prepare(width);
            try std.testing.expect(std.mem.indexOf(u8, state.text, gloss) == null);
            // Ordinary Open entry honors folds; d explicitly opens supporting body.
            _ = try state.key(.{ .key = .text, .bytes = .{ 'd', 0, 0, 0 }, .len = 1 });
            try state.prepare(width);
            try std.testing.expect(std.mem.indexOf(u8, state.text, gloss) != null);
            try std.testing.expect(std.mem.indexOf(u8, state.text, "Unscored entry") != null);
            _ = try state.key(.{ .key = .enter });
            _ = try state.key(.{ .key = .text, .bytes = .{ '6', 0, 0, 0 }, .len = 1 });
            _ = try state.key(.{ .key = .text, .bytes = .{ 'c', 0, 0, 0 }, .len = 1 });
            try std.testing.expectEqualStrings("bullet", try db.titleAt(state.recordIndex(state.selected)));
            _ = try state.key(.{ .key = .text, .bytes = .{ ' ', 0, 0, 0 }, .len = 1 });
            try state.prepare(width);
            try std.testing.expect(std.mem.indexOf(u8, state.text, gloss) != null);
            _ = try state.key(.{ .key = .text, .bytes = .{ 'y', 0, 0, 0 }, .len = 1 });
            _ = try state.key(.{ .key = .text, .bytes = .{ 'n', 0, 0, 0 }, .len = 1 });
            try std.testing.expectEqual(@as(usize, 0), state.round);
            try std.testing.expectEqual(@as(usize, 0), reading.data.right);
            try std.testing.expectEqual(@as(usize, 0), reading.data.wrong);
        }
    }
    // Replacing the selected record must discard the unavailable-clue cache.
    state.game = .quiz;
    try state.navigate(.learn);
    state.selected = (try db.find("café")).?;
    try state.prepare(76);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "A place to drink coffee.") != null);
    try state.answer(true);
    try state.answer(true);
    try std.testing.expectEqual(@as(usize, 1), reading.data.right);
    state.game = .scramble;
    try state.navigate(.learn);
    state.selected = (try db.find("café")).?;
    for ([_]term.Event{
        .{ .key = .text, .bytes = .{ 'c', 0, 0, 0 }, .len = 1 },
        .{ .key = .text, .bytes = .{ 'a', 0, 0, 0 }, .len = 1 },
        .{ .key = .text, .bytes = .{ 'f', 0, 0, 0 }, .len = 1 },
        .{ .key = .text, .bytes = .{ 0xc3, 0xa9, 0, 0 }, .len = 2 },
        .{ .key = .enter },
    }) |event| _ = try state.key(event);
    try std.testing.expect(state.answered);
    try std.testing.expectEqual(@as(usize, 2), reading.data.right);
    state.nextCard();
    state.selected = (try db.find("café")).?;
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqual(@as(usize, 1), reading.data.wrong);
    var restored = ReadingState.init(a);
    defer restored.deinit();
    try restored.load(std.testing.io, root, "English");
    try std.testing.expectEqual(@as(usize, 2), restored.data.right);
    try std.testing.expectEqual(@as(usize, 1), restored.data.wrong);
    var original = try db.recordAlloc(a, (try db.find("bullet")).?);
    defer original.deinit();
    var doc = try model.fromRecord(a, original.record);
    defer doc.deinit();
    try std.testing.expect((try studyMeaning(doc.entry)) == null);
    try std.testing.expectEqual(T.BlockKind.list_item, doc.entry.sections[0].blocks[0].kind);
    try std.testing.expectEqualStrings(gloss, doc.entry.sections[0].blocks[0].spans[0].text);
    const roundtrip = try enc.presentation_codec.encodeAlloc(a, .{ .entry = doc.entry });
    defer a.free(roundtrip);
    try std.testing.expectEqualSlices(u8, bullet_payload, roundtrip);
}

test "terminal query editing is bounded and UTF8-aware" {
    const dec = @import("blob_decoder");
    const a = std.testing.allocator;
    const stored: enc.presentation_types.Stored = .{ .entry = .{ .title = "café", .kind = .citations, .sections = &.{.{ .level = 2, .title = "Meaning", .blocks = &.{.{ .kind = .definition, .spans = &.{.{ .text = "A place to drink coffee." }} }} }} } };
    const payload = try enc.presentation_codec.encodeAlloc(a, stored);
    defer a.free(payload);
    const bytes = try enc.blob_format.buildAlloc(a, .citations, "", &.{ .{ .title = "café", .payload = payload }, .{ .title = "cat", .payload = payload } });
    defer a.free(bytes);
    var index = try (try dec.openTrustedBlob(bytes)).buildIndexAlloc(a);
    defer index.deinit(a);
    // Test the pure state; Store's mapping and OS handles are not used by input handling.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/sample", .{tmp.sub_path});
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var state: State = .{ .a = a, .db = &db, .label = "test", .theme = .terminal, .color = false };
    defer state.deinit();
    try state.insert("café");
    try std.testing.expectEqual(@as(usize, 1), state.count());
    _ = try state.key(.{ .key = .backspace });
    try std.testing.expectEqualStrings("caf", state.query[0..state.len]);
    _ = try state.key(.{ .key = .home });
    try state.insert("x");
    try std.testing.expectEqualStrings("xcaf", state.query[0..state.len]);
    _ = try state.key(.{ .key = .delete });
    try std.testing.expectEqualStrings("xaf", state.query[0..state.len]);
    _ = try state.key(.{ .key = .clear });
    try std.testing.expectEqual(@as(usize, 0), state.len);
    term.initLocale();
    try state.insert("é👩‍💻");
    _ = try state.key(.{ .key = .backspace });
    try std.testing.expectEqualStrings("é", state.query[0..state.len]);
    _ = try state.key(.{ .key = .backspace });
    try std.testing.expectEqual(@as(usize, 0), state.len);
    try state.insert("x👩\u{200d}");
    _ = try state.key(.{ .key = .left });
    try std.testing.expectEqual(@as(usize, 1), state.cursor);
    _ = try state.key(.{ .key = .right });
    try std.testing.expectEqual(state.len, state.cursor);
    _ = try state.key(.{ .key = .backspace });
    try std.testing.expectEqualStrings("x", state.query[0..state.len]);
    _ = try state.key(.{ .key = .clear });
    try state.insert("c");
    try std.testing.expectEqual(Focus.search, state.focus);
    _ = try state.key(.{ .key = .down });
    try std.testing.expectEqual(Focus.matches, state.focus);
    // An empty paste interrupted in its closing marker is not a route or an
    // edit. Dispatch any emitted event just as the terminal poll loop does.
    _ = try state.key(.{ .key = .down });
    try std.testing.expectEqual(@as(usize, 1), state.selected);
    const choice = state.recordIndex(state.selected);
    const cursor = state.cursor;
    var input: term.Input = .{};
    for ("\x1b[200~\x1b[20") |byte| {
        if (input.feed(byte)) |event| try std.testing.expect(try state.key(event));
    }
    if (input.flushEscape()) |event| try std.testing.expect(try state.key(event));
    for ("1~") |byte| {
        if (input.feed(byte)) |event| try std.testing.expect(try state.key(event));
    }
    try std.testing.expectEqual(Focus.matches, state.focus);
    try std.testing.expectEqualStrings("c", state.query[0..state.len]);
    try std.testing.expectEqual(cursor, state.cursor);
    try std.testing.expectEqual(choice, state.recordIndex(state.selected));
    try std.testing.expect(try state.key(input.feed('\r').?));
    try std.testing.expectEqual(Focus.entry, state.focus);
    try std.testing.expectEqual(choice, state.recordIndex(state.selected));
    _ = try state.key(.{ .key = .escape });
    try std.testing.expectEqual(Focus.matches, state.focus);
    _ = try state.key(.{ .key = .escape });
    try std.testing.expectEqual(Focus.search, state.focus);
    _ = try state.key(.{ .key = .clear });
    _ = try state.key(.{ .key = .tab });
    try std.testing.expectEqual(Focus.matches, state.focus);
    try std.testing.expect(!try state.key(.{ .key = .text, .bytes = .{ 'q', 0, 0, 0 }, .len = 1 }));
    try std.testing.expect(try state.key(.{ .key = .text, .bytes = .{ 'q', 0, 0, 0 }, .len = 1, .pasted = true }));
    try std.testing.expectEqual(Focus.search, state.focus);
    try std.testing.expectEqualStrings("q", state.query[0..state.len]);

    // Opening an already formatted preview must persist just like Enter.
    for ([_]term.Key{ .tab, .right }) |key| {
        for ([_]usize{ 36, 50, 92 }) |width| {
            for ([_]usize{ 0, 1000 }) |history_limit| {
                const label = try std.fmt.allocPrint(a, "focus-{s}-{d}-{d}", .{ @tagName(key), width, history_limit });
                defer a.free(label);
                const root = std.fs.path.dirname(path).?;
                var focused_reading = ReadingState.init(a);
                defer focused_reading.deinit();
                try focused_reading.load(std.testing.io, root, label);
                focused_reading.data.history_limit = history_limit;
                var focused: State = .{
                    .io = std.testing.io,
                    .a = a,
                    .db = &db,
                    .reading = &focused_reading,
                    .label = label,
                    .theme = .terminal,
                    .color = false,
                    .focus = .matches,
                    .range = .{ .start = 0, .end = db.count() },
                };
                defer focused.deinit();
                try focused.prepare(width);
                const preview = focused.text.ptr;
                try std.testing.expectEqual(@as(usize, 0), focused_reading.data.history.len);
                try std.testing.expectEqualStrings("", focused_reading.data.last_title);
                _ = try focused.key(.{ .key = key });
                try focused.prepare(width);
                try std.testing.expectEqual(Focus.entry, focused.focus);
                try std.testing.expect(focused.text.ptr == preview);
                _ = try focused.key(.{ .key = .escape });
                _ = try focused.key(.{ .key = .escape });
                try std.testing.expectEqual(Focus.search, focused.focus);
                var restored_focus = ReadingState.init(a);
                defer restored_focus.deinit();
                try restored_focus.load(std.testing.io, root, label);
                try std.testing.expectEqualStrings("café", restored_focus.data.last_title);
                try std.testing.expectEqual(@as(usize, if (history_limit == 0) 0 else 1), restored_focus.data.history.len);
                if (history_limit != 0) try std.testing.expectEqualStrings("café", restored_focus.data.history[0]);
            }
        }
    }

    var reading = ReadingState.init(a);
    defer reading.deinit();
    state.reading = &reading;
    state.io = std.testing.io;
    _ = try state.key(.{ .key = .clear });
    try state.insert("ca");
    _ = try state.key(.{ .key = .down });
    try std.testing.expectEqual(@as(usize, 0), state.selected);
    _ = try state.key(.{ .key = .enter });
    try state.navigate(.history);
    try std.testing.expectEqual(@as(usize, 1), state.count());
    _ = try state.key(.{ .key = .clear });
    try std.testing.expectEqual(Page.search, state.nav);
    try state.insert("ca");
    try state.navigate(.learn);
    try std.testing.expectEqualStrings("ca", state.query[0..state.len]);
    try std.testing.expectEqual(@as(usize, 2), state.choice_count);
    try std.testing.expect(state.choices[0] != state.choices[1]);
    reading.data.quiz_length = 1;
    try state.answer(true);
    try state.answer(true);
    try std.testing.expectEqual(@as(usize, 1), state.round);
    try std.testing.expectEqual(@as(usize, 1), reading.data.right);
    _ = try state.key(.{ .key = .escape });
    try std.testing.expectEqual(Page.search, state.nav);
    try std.testing.expectEqualStrings("ca", state.query[0..state.len]);
    state.game = .scramble;
    try state.navigate(.learn);
    _ = try state.key(.{ .key = .text, .bytes = .{ '1', 0, 0, 0 }, .len = 1 });
    try std.testing.expectEqual(Page.learn, state.nav);
    try std.testing.expectEqualStrings("1", state.answer_query[0..state.answer_len]);
    _ = try state.key(.{ .key = .escape });
    _ = try state.key(.{ .key = .tab });
    state.help = true;
    _ = try state.key(.{ .key = .text, .bytes = .{ '1', 0, 0, 0 }, .len = 1 });
    try std.testing.expectEqual(Page.search, state.nav);
    try std.testing.expect(!state.help);
    _ = try state.key(.{ .key = .text, .bytes = .{ 't', 0, 0, 0 }, .len = 1 });
    try std.testing.expectEqual(@backingInt(state.theme), @backingInt(reading.data.theme));
    try state.navigate(.settings);
    state.setting = 8;
    _ = try state.key(.{ .key = .right });
    try std.testing.expectEqual(@as(usize, 1), reading.data.history.len);
    _ = try state.key(.{ .key = .enter });
    try std.testing.expect(state.confirm_clear_history);
    _ = try state.key(.{ .key = .escape });
    try std.testing.expectEqual(@as(usize, 1), reading.data.history.len);
    _ = try state.key(.{ .key = .enter });
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
    state.case_sensitive = false;
    try state.navigate(.search);
    _ = try state.key(.{ .key = .clear });
    try state.insert("CA");
    try std.testing.expect(state.searchPending());
    _ = try state.searchStep(4096);
    try std.testing.expect(!state.searchPending());
    try std.testing.expectEqual(@as(usize, 2), state.count());
    try std.testing.expectEqualStrings("café", try state.db.titleAt(state.recordIndex(0)));
    _ = try state.key(.{ .key = .clear });
    try state.insert("missing");
    _ = try state.searchStep(4096);
    try std.testing.expectEqual(@as(usize, 0), state.count());
    try state.prepare(40);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "No matching words") != null);
    // Restricted study pools must never silently draw from the full dictionary.
    reading.data.study_pool = .history;
    try state.navigate(.learn);
    try std.testing.expectEqual(@as(usize, 0), state.count());
    try state.prepare(40);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "No words in this study pool") != null);
    try reading.remember("cat");
    try state.navigate(.learn);
    try std.testing.expectEqual(@as(usize, 1), state.count());
    try std.testing.expectEqualStrings("cat", try state.db.titleAt(state.recordIndex(state.selected)));
    try std.testing.expectEqual(@as(usize, 1), state.choice_count);
}

test "terminal redirected reading preserves selected identity in history saved and resume" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const fixture = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(fixture, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const Fixture = struct {
        fn write(alloc: std.mem.Allocator, directory: []const u8, kind: store.Kind, records: []const enc.blob_format.RecordInput) !void {
            const metadata = if (kind == .language) try enc.blob_format.buildLanguageMetadataAlloc(alloc, "en", "English") else "";
            const bytes = try enc.blob_format.buildAlloc(alloc, kind, metadata, records);
            const path = try store.pathAlloc(alloc, directory, kind, if (kind == .language) "English" else "");
            try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
        }
        fn payload(alloc: std.mem.Allocator, kind: store.Kind, title: []const u8, body: []const u8) ![]const u8 {
            return enc.presentation_codec.encodeAlloc(alloc, .{ .entry = .{
                .title = title,
                .kind = kind,
                .language = if (kind == .language) "English" else null,
                .language_code = if (kind == .language) "en" else "",
                .sections = &.{.{ .level = 2, .title = "Entry", .blocks = &.{.{
                    .kind = .definition,
                    .spans = &.{.{ .text = body }},
                }} }},
            } });
        }
    };
    try Fixture.write(fixture, root, .language, &.{.{
        .title = "cat",
        .payload = try Fixture.payload(fixture, .language, "cat", "ordinary redirect body"),
    }});
    try Fixture.write(fixture, root, .thesaurus, &.{.{
        .title = "animal",
        .payload = try Fixture.payload(fixture, .thesaurus, "animal", "feature redirect body"),
    }});
    const sources = [_][]const u8{ "Alpha", "Feature" };
    const targets = [_][]const u8{ "cat", "Thesaurus:animal" };
    const displayed = [_][]const u8{ "cat", "animal" };
    const bodies = [_][]const u8{ "ordinary redirect body", "feature redirect body" };
    var aliases: [3]enc.blob_format.RecordInput = undefined;
    for (sources, targets, 0..) |source, target, i| {
        const feature = i == 1;
        aliases[i] = .{
            .title = try enc.alias_codec.keyAlloc(fixture, .language, source),
            .payload = try enc.alias_codec.encodeAlloc(fixture, .{
                .source_namespace = 0,
                .source_kind = .language,
                .source_title = source,
                .source_key = source,
                .xml_target = target,
                .target_title = target,
                .target_namespace = if (feature) 110 else 0,
                .target_kind = if (feature) .thesaurus else .language,
                .target_key = displayed[i],
                .fragment = "",
                .presentation = try Fixture.payload(fixture, .alias, source, "compiled redirect"),
            }),
        };
    }
    aliases[2] = .{
        .title = try enc.alias_codec.keyAlloc(fixture, .thesaurus, "Old"),
        .payload = try enc.alias_codec.encodeAlloc(fixture, .{
            .source_namespace = 110,
            .source_kind = .thesaurus,
            .source_title = "Thesaurus:Old",
            .source_key = "Old",
            .xml_target = "Thesaurus:animal",
            .target_title = "Thesaurus:animal",
            .target_namespace = 110,
            .target_kind = .thesaurus,
            .target_key = "animal",
            .fragment = "",
            .presentation = try Fixture.payload(fixture, .alias, "Thesaurus:Old", "compiled feature redirect"),
        }),
    };
    std.mem.sort(enc.blob_format.RecordInput, &aliases, {}, struct {
        fn less(_: void, left: enc.blob_format.RecordInput, right: enc.blob_format.RecordInput) bool {
            return std.mem.order(u8, left.title, right.title) == .lt;
        }
    }.less);
    try Fixture.write(fixture, root, .alias, &aliases);
    var db = try store.Store.open(std.testing.io, a, root, .language, "English");
    defer db.deinit();
    const label = try db.labelAlloc(fixture);
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(std.testing.io, root, label);
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = label, .theme = .terminal, .color = false, .details = true };
    defer state.deinit();
    for (sources, displayed, bodies, 0..) |source, target, body, n| {
        _ = try state.key(.{ .key = .clear });
        try state.insert(source);
        _ = try state.key(.{ .key = .enter });
        try state.prepare(80);
        try std.testing.expectEqualStrings(source, reading.data.last_title);
        try std.testing.expectEqual(n + 1, reading.data.history.len);
        try std.testing.expectEqualStrings(source, reading.data.history[0]);
        try std.testing.expect(!ReadingState.contains(reading.data.history, target));
        try std.testing.expect(std.mem.indexOf(u8, state.text, body) != null);
        var raw = try db.recordAlloc(a, state.recordIndex(state.selected));
        defer raw.deinit();
        var doc = try model.fromRecord(a, raw.record);
        defer doc.deinit();
        try std.testing.expectEqualStrings(target, doc.entry.title);
        try std.testing.expectEqualStrings(source, doc.entry.redirect.?.source_title);
        try std.testing.expect(doc.entry.redirect.?.followed);
        // Saving and reopening retain the same source selection as History.
        _ = try state.key(.{ .key = .text, .bytes = .{ 's', 0, 0, 0 }, .len = 1 });
        try std.testing.expect(ReadingState.contains(reading.data.saved, source));
        try std.testing.expect(!ReadingState.contains(reading.data.saved, target));
        try state.navigate(.saved);
        _ = try state.key(.{ .key = .enter });
        try state.prepare(80);
        try std.testing.expectEqualStrings(source, try db.titleAt(state.recordIndex(state.selected)));
        try std.testing.expectEqualStrings(source, reading.data.last_title);
        try state.navigate(.history);
        _ = try state.key(.{ .key = .enter });
        try state.prepare(80);
        try std.testing.expectEqualStrings(source, try db.titleAt(state.recordIndex(state.selected)));
        try std.testing.expectEqual(n + 1, reading.data.history.len);
    }
    // Study the selected alias spelling while retaining the resolved definition.
    {
        var study_reading = ReadingState.init(a);
        defer study_reading.deinit();
        study_reading.data.study_pool = .saved;
        for (sources) |source| try study_reading.bookmark(source);
        var study: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &study_reading, .label = label, .theme = .terminal, .color = false };
        defer study.deinit();
        for (sources, [_][]const u8{ "\nahplA\n", "\nerutaeF\n" }) |source, reversed| {
            study.game = .cards;
            try study.navigate(.learn);
            _ = try study.key(.{ .key = .tab });
            _ = try study.key(.{ .key = .tab });
            study.selected = std.mem.indexOfScalar(usize, study.filtered.items, (try db.find(source)).?).?;
            try study.prepare(80);
            try std.testing.expectEqualStrings(source, try db.titleAt(study.recordIndex(study.selected)));
            try std.testing.expect(std.mem.indexOf(u8, study.text, reversed) != null);
            const before_right = study_reading.data.right;
            const before_wrong = study_reading.data.wrong;
            for (source) |c| {
                _ = try study.key(.{ .key = .text, .bytes = .{ c, 0, 0, 0 }, .len = 1 });
            }
            _ = try study.key(.{ .key = .enter });
            try std.testing.expect(study.answered);
            try std.testing.expectEqual(before_right + 1, study_reading.data.right);
            try std.testing.expectEqual(before_wrong, study_reading.data.wrong);
        }
    }
    // The startup path resolves the persisted source title, not the body title.
    {
        var restored = ReadingState.init(a);
        defer restored.deinit();
        try restored.load(std.testing.io, root, label);
        try std.testing.expectEqualStrings("Feature", restored.data.last_title);
        try std.testing.expectEqual(@as(usize, 2), restored.data.history.len);
        try std.testing.expectEqualStrings("Feature", restored.data.history[0]);
        try std.testing.expectEqualStrings("Alpha", restored.data.history[1]);
        var resumed: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &restored, .label = label, .theme = .terminal, .color = false, .details = true };
        defer resumed.deinit();
        try resumed.changed();
        resumed.selected = (try db.find(restored.data.last_title)).?;
        resumed.focus = .entry;
        try resumed.prepare(40);
        try std.testing.expectEqualStrings("Feature", restored.data.last_title);
        try std.testing.expectEqual(@as(usize, 2), restored.data.history.len);
        try std.testing.expect(std.mem.indexOf(u8, resumed.text, "feature redirect body") != null);
    }
    // Disabling new history still keeps the selected source as the resume title.
    reading.data.history_limit = 0;
    _ = try state.key(.{ .key = .clear });
    try state.insert("Alpha");
    _ = try state.key(.{ .key = .enter });
    try state.prepare(40);
    try std.testing.expectEqualStrings("Alpha", reading.data.last_title);
    try std.testing.expectEqual(@as(usize, 2), reading.data.history.len);
    try std.testing.expectEqualStrings("Feature", reading.data.history[0]);
    // A feature dictionary stores its local navigation key, not the XML namespace spelling.
    {
        var feature_db = try store.Store.open(std.testing.io, a, root, .thesaurus, "");
        defer feature_db.deinit();
        const feature_label = try feature_db.labelAlloc(fixture);
        var feature_reading = ReadingState.init(a);
        defer feature_reading.deinit();
        try feature_reading.load(std.testing.io, root, feature_label);
        var feature_state: State = .{ .io = std.testing.io, .a = a, .db = &feature_db, .reading = &feature_reading, .label = feature_label, .theme = .terminal, .color = false, .details = true };
        defer feature_state.deinit();
        try feature_state.insert("Old");
        _ = try feature_state.key(.{ .key = .enter });
        try feature_state.prepare(80);
        try std.testing.expectEqualStrings("Old", feature_reading.data.last_title);
        try std.testing.expectEqual(@as(usize, 1), feature_reading.data.history.len);
        try std.testing.expectEqualStrings("Old", feature_reading.data.history[0]);
        try std.testing.expect(!ReadingState.contains(feature_reading.data.history, "animal"));
        try std.testing.expect(!ReadingState.contains(feature_reading.data.history, "Thesaurus:Old"));
        try std.testing.expect(std.mem.indexOf(u8, feature_state.text, "feature redirect body") != null);
        _ = try feature_state.key(.{ .key = .text, .bytes = .{ 's', 0, 0, 0 }, .len = 1 });
        try std.testing.expect(ReadingState.contains(feature_reading.data.saved, "Old"));
        var feature_restored = ReadingState.init(a);
        defer feature_restored.deinit();
        try feature_restored.load(std.testing.io, root, feature_label);
        try std.testing.expectEqualStrings("Old", feature_restored.data.last_title);
        try std.testing.expect((try feature_db.find(feature_restored.data.last_title)) != null);
        try std.testing.expectEqual(@as(usize, 1), feature_restored.data.history.len);
    }
}

test "terminal table resize preserves folds scroll and disabled history state" {
    const a = std.testing.allocator;
    const types = enc.presentation_types;
    const title = "እንኳን ወደ ዊኪ መዝገበ ቃላት በደህና መጡ";
    const header = [_]types.Cell{.{ .header = true, .spans = &.{.{ .text = "translation" }} }};
    const french = [_]types.Cell{.{ .spans = &.{ .{ .text = "French : " }, .{ .kind = .link, .text = "Bienvenue sur le Wiktionnaire", .target = "Bienvenue sur le Wiktionnaire" } } }};
    const greek = [_]types.Cell{.{ .spans = &.{ .{ .text = "greek : " }, .{ .kind = .link, .text = "καλωσορίσατε στο Βικιλεξικό", .target = "καλωσορίσατε στο Βικιλεξικό" }, .{ .text = "!" } } }};
    const rows = [_]types.Row{ .{ .cells = &header }, .{ .cells = &french }, .{ .cells = &greek } };
    const sections = [_]model.Section{
        .{ .level = 3, .title = "Pronunciation", .blocks = &.{.{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &.{ .{ .text = "IPA" }, .{ .text = "(", .superscript = true }, .{ .kind = .external_link, .text = "am", .target = "https://en.wikipedia.org/wiki/Amharic#Phonology", .superscript = true }, .{ .text = ")", .superscript = true } } }} },
        .{ .level = 3, .title = "ትርጉም", .blocks = &.{.{ .kind = .table, .table = .{ .rows = &rows } }} },
    };
    const payload = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = title, .kind = .language, .language = "አማርኛ", .language_code = "am", .sections = &sections } });
    defer a.free(payload);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "am", "አማርኛ");
    defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{.{ .title = title, .payload = payload }});
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const path = try std.fmt.allocPrint(a, "{s}/sample", .{root});
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(std.testing.io, root, "አማርኛ");
    reading.data.history_limit = 0;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "አማርኛ", .theme = .terminal, .color = true, .details = true, .focus = .entry, .screen = .{ .cols = 40, .rows = 10 } };
    defer state.deinit();
    try state.changed();
    try state.prepare(36);
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
    try std.testing.expectEqualStrings(title, reading.data.last_title);
    // Fold one section before the resize baseline; keep the table expanded.
    try state.expanded.append(a, 0);
    state.section = 1;
    state.loaded = null;
    try state.prepare(36);
    const initial = try a.dupe(u8, state.text);
    defer a.free(initial);
    const saved_path_address = @intFromPtr(reading.path.ptr);
    const persisted = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, reading.path, a, .limited(1024 * 1024));
    defer a.free(persisted);
    state.scroll = 3;
    for ([_]usize{ 50, 80, 36 }) |width| {
        const old_scroll = state.scroll;
        try state.prepare(width);
        try std.testing.expectEqual(width, state.format_width);
        try std.testing.expectEqual(@min(old_scroll, state.rows.len -| state.bodyHeight()), state.scroll);
        try std.testing.expect(state.scroll != 0);
        try std.testing.expectEqual(@as(usize, 1), state.section);
        try std.testing.expectEqualSlices(usize, &.{0}, state.expanded.items);
        try std.testing.expectEqual(@as(usize, 0), state.selected);
        try std.testing.expectEqual(saved_path_address, @intFromPtr(reading.path.ptr));
        try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
        try std.testing.expectEqualStrings(title, reading.data.last_title);
        if (width >= 44) try std.testing.expect(std.mem.indexOf(u8, state.text, "Bienvenue sur le Wiktionnaire") != null);
    }
    try std.testing.expectEqualStrings(initial, state.text);
    // A taller terminal changes the scroll limit even when width and cached
    // formatted rows are unchanged. Reuse this entry and preserve its state.
    const text_address = @intFromPtr(state.text.ptr);
    const rows_address = @intFromPtr(state.rows.ptr);
    const previous_height = state.screen.rows;
    state.scroll = state.rows.len -| state.bodyHeight();
    try std.testing.expect(state.scroll > 0);
    state.screen.rows = @max(12, state.rows.len + 8);
    try state.prepare(36);
    try std.testing.expectEqual(@as(usize, 0), state.scroll);
    try std.testing.expectEqual(text_address, @intFromPtr(state.text.ptr));
    try std.testing.expectEqual(rows_address, @intFromPtr(state.rows.ptr));
    try std.testing.expectEqual(@as(usize, 36), state.format_width);
    try std.testing.expectEqual(@as(usize, 1), state.section);
    try std.testing.expectEqualSlices(usize, &.{0}, state.expanded.items);
    try std.testing.expectEqual(@as(usize, 0), state.selected);
    try std.testing.expectEqual(saved_path_address, @intFromPtr(reading.path.ptr));
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
    try std.testing.expectEqualStrings(title, reading.data.last_title);
    state.screen.rows = previous_height;
    try state.prepare(36);
    try std.testing.expectEqual(@as(usize, 0), state.scroll);
    try std.testing.expectEqualStrings(initial, state.text);
    const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, reading.path, a, .limited(1024 * 1024));
    defer a.free(after);
    try std.testing.expectEqualStrings(persisted, after);
}

test "browsing shows the beginning of clipped titles and preserves whole display clusters" {
    term.initLocale();
    const state: State = .{ .a = std.testing.allocator, .db = undefined, .label = "", .theme = .terminal, .color = false, .details = false };
    for ([_]struct { text: []const u8, cells: usize, expected: []const u8 }{
        .{ .text = "Ætēaca:Germanisc word gelīcnessa", .cells = 10, .expected = "Ætēaca:Ge…" },
        .{ .text = "e\u{301}日本語", .cells = 4, .expected = "e\u{301}日…" },
        .{ .text = "機関車", .cells = 6, .expected = "機関車" },
        .{ .text = "機関車", .cells = 1, .expected = "…" },
        .{ .text = "a\t日", .cells = 4, .expected = "a 日" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try state.putLine(&out.writer, 4, 13, case.cells, case.text, "", .ellipsis);
        try std.testing.expectEqualStrings(case.expected, out.written()["\x1b[4;13H\x1b[0m".len..]);
    }
}

test "query viewport measures escaped controls while retaining raw clusters" {
    term.initLocale();
    const a = std.testing.allocator;
    const query = "a\u{9b}b";
    for ([_]usize{ 40, 80 }) |columns| {
        const view = try queryDisplay(a, query, query.len, columns - 15);
        defer a.free(view.text);
        try std.testing.expectEqualStrings("a\\u{9b}b", view.text);
        try std.testing.expectEqual(@as(usize, 8), view.caret_cells);
        const home = try queryDisplay(a, query, 0, columns - 15);
        defer a.free(home.text);
        try std.testing.expectEqualStrings("a\\u{9b}b", home.text);
        try std.testing.expectEqual(@as(usize, 0), home.caret_cells);
    }
    const narrow_query = "\u{9b}\u{9b}\u{9b}\u{9b}x";
    const narrow = try queryDisplay(a, narrow_query, narrow_query.len, 40 - 15);
    defer a.free(narrow.text);
    try std.testing.expectEqualStrings("\\u{9b}\\u{9b}\\u{9b}x", narrow.text);
    try std.testing.expectEqual(@as(usize, 19), narrow.caret_cells);
    const wide_query = "\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}\u{9b}x";
    const wide = try queryDisplay(a, wide_query, wide_query.len, 80 - 15);
    defer a.free(wide.text);
    try std.testing.expectEqualStrings("\\u{9b}\\u{9b}\\u{9b}\\u{9b}\\u{9b}\\u{9b}\\u{9b}\\u{9b}\\u{9b}\\u{9b}x", wide.text);
    try std.testing.expectEqual(@as(usize, 61), wide.caret_cells);
    // The combining accent stays with its original control-containing cluster;
    // the viewport never starts inside either the escape spelling or the mark.
    const combined = "e\u{301}\u{9b}\u{301}x";
    const combined_view = try queryDisplay(a, combined, combined.len, 7);
    defer a.free(combined_view.text);
    try std.testing.expectEqualStrings("x", combined_view.text);
    try std.testing.expectEqual(@as(usize, 1), combined_view.caret_cells);
    const middle = try queryDisplay(a, query, 3, 25);
    defer a.free(middle.text);
    try std.testing.expectEqualStrings("a\\u{9b}b", middle.text);
    try std.testing.expectEqual(@as(usize, 7), middle.caret_cells);
}


test "terminal cross section float preserves actual section jumps resize folds record and media routes" {
    const a = std.testing.allocator;
    const types = enc.presentation_types;
    const rows = [_]types.Row{
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_A" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_B" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_C" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_D" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_E" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_F" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_G" }} }} },
        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_H" }} }} },
    };
    const sections = [_]model.Section{
        .{ .level = 2, .title = "Poloniera", .blocks = &.{.{ .kind = .table, .table = .{
            .rows = &rows, .geometry = .{ .width = .{ .unit = .px, .value = 250 } },
            .style = .{ .float_side = .right, .margins = .{ .top = .{ .unit = .px, .value = 0 }, .right = .{ .unit = .px, .value = 0 }, .bottom = .{ .unit = .px, .value = 0 }, .left = .{ .unit = .px, .value = 20 } } },
        } }} },
        .{ .level = 3, .title = "Ahoskera", .blocks = &.{
            .{ .kind = .list_item, .depth = 2, .list_path = ":*", .spans = &.{.{ .text = "AHO_A" }} },
            .{ .kind = .list_item, .depth = 2, .list_path = ":*", .spans = &.{.{ .text = "AHO_B" }} },
        } },
        .{ .level = 3, .title = "Adjektiboa", .blocks = &.{
            .{ .kind = .indent, .depth = 1, .list_path = ":", .spans = &.{.{ .text = "ADJ_I" }} },
            .{ .kind = .list_item, .depth = 2, .list_path = ":#", .spans = &.{.{ .text = "ADJ_L" }} },
        } },
    };
    // Synthetic source-derived shape, not the pending genuine E Reader artifact.
    const payload = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "dwa", .kind = .language, .language = "poloniera", .language_code = "pl", .sections = &sections, .media = &.{.{ .file = "Icon.svg", .kind = .image, .caption = "" }} } });
    defer a.free(payload);
    const other = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "another", .kind = .language, .language = "poloniera", .language_code = "pl", .sections = &.{.{ .level = 2, .title = "Other", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "OTHER_RECORD" }} }} }} } });
    defer a.free(other);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "pl", "poloniera");
    defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{ .{ .title = "another", .payload = other }, .{ .title = "dwa", .payload = payload } });
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const path = try std.fmt.allocPrint(a, "{s}/sample", .{root});
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(std.testing.io, root, "poloniera");
    reading.data.history_limit = 0;
    reading.data.allow_images = false;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "poloniera", .theme = .terminal, .color = true, .details = true, .screen = .{ .cols = 56, .rows = 20 } };
    defer state.deinit();
    try state.changed();
    state.selected = (try db.find("dwa")).?;
    state.focus = .entry;
    try state.prepare(52);
    try std.testing.expect(state.row_origins.len != 0 and state.visual_text.len != 0);
    try std.testing.expectEqual(@as(usize, 0), state.float_unsupported);
    _ = try state.key(.{ .key = .text, .bytes = .{ ']', 0, 0, 0 }, .len = 1 });
    try state.prepare(52);
    try std.testing.expectEqual(@as(usize, 1), state.section);
    const expected_row = output.flowRowForOffset(state.row_origins, state.section_offset);
    try std.testing.expectEqual(@min(expected_row, state.rows.len -| state.bodyHeight()), state.scroll);
    try std.testing.expect(std.mem.indexOf(u8, state.rows[expected_row].bytes, "Ahoskera") != null);
    state.scroll = 2;
    state.screen.cols = 40;
    try state.prepare(36);
    try std.testing.expectEqual(@as(usize, 1), state.float_unsupported);
    try std.testing.expectEqual(@min(@as(usize, 2), state.rows.len -| state.bodyHeight()), state.scroll);
    state.screen.cols = 56;
    try state.prepare(52);
    try std.testing.expectEqual(@as(usize, 0), state.float_unsupported);
    state.section = 0;
    _ = try state.key(.{ .key = .text, .bytes = .{ 'e', 0, 0, 0 }, .len = 1 });
    try state.prepare(52);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "FLOAT_A") == null);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "[+]") != null);
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
    _ = try state.key(.{ .key = .text, .bytes = .{ 'm', 0, 0, 0 }, .len = 1 });
    try std.testing.expectEqual(@as(usize, 1), state.media_index);
    try std.testing.expectEqualStrings("Enable online images/audio in Settings first.", state.notice);
    state.focus = .matches;
    _ = try state.key(.{ .key = .up });
    _ = try state.key(.{ .key = .enter });
    try state.prepare(52);
    try std.testing.expectEqualStrings("another", try db.titleAt(state.recordIndex(state.selected)));
    try std.testing.expect(state.visual_text.len == 0 and state.row_origins.len == 0);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "OTHER_RECORD") != null);
}

test "terminal nested container keeps section fold keyboard resize and record navigation" {
    const a = std.testing.allocator;
    const sections = [_]model.Section{
        .{ .level = 2, .title = "Nested", .blocks = &.{.{ .kind = .container, .container = .{ .style = .{ .padding = enc.presentation_types.StyleEdges.all(.{ .unit = .px, .value = 8 }), .width = .{ .length = .{ .unit = .percent, .value = 80 } } }, .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "BOX_LINK", .target = "another" }} },
            .{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{.{ .kind = .definition, .spans = &.{.{ .text = "BOX_DEFINITION full retained body" }} }} } },
        } } }} },
        .{ .level = 3, .title = "Following", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "AFTER_BOX" }} }} },
    };
    const payload = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "boxes", .kind = .language, .language = "English", .language_code = "en", .sections = &sections } });
    defer a.free(payload);
    const other = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "another", .kind = .language, .language = "English", .language_code = "en", .sections = &.{.{ .level = 2, .title = "Other", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "OTHER_RECORD" }} }} }} } });
    defer a.free(other);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "en", "English"); defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{ .{ .title = "another", .payload = other }, .{ .title = "boxes", .payload = payload } }); defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const path = try std.fmt.allocPrint(a, "{s}/sample", .{root}); defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a }; defer db.file.deinit();
    var reading = ReadingState.init(a); defer reading.deinit();
    try reading.load(std.testing.io, root, "English");
    reading.data.history_limit = 0;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "English", .theme = .terminal, .color = true, .details = true, .screen = .{ .cols = 56, .rows = 12 } }; defer state.deinit();
    try state.changed();
    state.selected = (try db.find("boxes")) orelse return error.TestUnexpectedResult;
    state.focus = .entry;
    try state.prepare(52);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "BOX_LINK") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "BOX_DEFINITION") != null);
    _ = try state.key(.{ .key = .text, .bytes = .{ ']', 0, 0, 0 }, .len = 1 });
    try state.prepare(52);
    try std.testing.expectEqual(@as(usize, 1), state.section);
    state.screen.cols = 14;
    try state.prepare(10);
    for (state.rows) |row| try std.testing.expect(term.cellWidth(row.bytes) + row.left + row.right <= 10);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "AFTER_BOX") != null);
    state.section = 0;
    _ = try state.key(.{ .key = .text, .bytes = .{ 'e', 0, 0, 0 }, .len = 1 });
    try state.prepare(10);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "BOX_LINK") == null);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "[+]") != null);
    state.focus = .matches;
    _ = try state.key(.{ .key = .up });
    _ = try state.key(.{ .key = .enter });
    try state.prepare(10);
    try std.testing.expectEqualStrings("another", try db.titleAt(state.recordIndex(state.selected)));
    try std.testing.expect(std.mem.indexOf(u8, state.text, "OTHER_RECORD") != null);
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
}

test "terminal typed flex preserves theme keyboard reflow folds actions and record navigation" {
    const a = std.testing.allocator;
    const sections = [_]model.Section{
        .{ .level = 2, .title = "Nested", .blocks = &.{.{ .kind = .container, .container = .{ .style = .{
            .layout = .flex_row, .align_items = .center,
            .width = .{ .length = .{ .unit = .px, .value = 240 } },
            .background = .{ .light_dark = .{ .light = "#abcdef", .dark = "#123456" } },
            .screen_max_width = .{ .max_width_px = 719, .width = .{ .length = .{ .unit = .percent, .value = 100 } }, .box_sizing = .border_box },
        }, .blocks = &.{
            .{ .kind = .container, .container = .{ .style = .{ .flex_item = .none }, .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .kind = .link, .text = "BOX_LINK", .target = "another" }} }} } },
            .{ .kind = .container, .container = .{ .style = .{}, .blocks = &.{.{ .kind = .definition, .spans = &.{.{ .text = "BOX_DEFINITION full retained body" }} }} } },
        } } }} },
        .{ .level = 3, .title = "Following", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "AFTER_BOX" }} }} },
    };
    const payload = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "boxes", .kind = .language, .language = "English", .language_code = "en", .sections = &sections } });
    defer a.free(payload);
    const other = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "another", .kind = .language, .language = "English", .language_code = "en", .sections = &.{.{ .level = 2, .title = "Other", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "OTHER_RECORD" }} }} }} } });
    defer a.free(other);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "en", "English"); defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{ .{ .title = "another", .payload = other }, .{ .title = "boxes", .payload = payload } }); defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const path = try std.fmt.allocPrint(a, "{s}/sample", .{root}); defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a }; defer db.file.deinit();
    var reading = ReadingState.init(a); defer reading.deinit();
    try reading.load(std.testing.io, root, "English");
    reading.data.history_limit = 0;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "English", .theme = .terminal, .color = true, .details = true, .screen = .{ .cols = 56, .rows = 12 } }; defer state.deinit();
    try state.changed();
    state.selected = (try db.find("boxes")) orelse return error.TestUnexpectedResult;
    state.focus = .entry;
    try state.prepare(52);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "BOX_LINK") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "BOX_DEFINITION") != null);
    try std.testing.expect(state.float_unsupported > 0);
    _ = try state.key(.{ .key = .text, .bytes = .{ 't', 0, 0, 0 }, .len = 1 });
    try state.prepare(52);
    try std.testing.expect(state.theme == .dark and state.format_theme.? == .dark);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "48;2;18;52;86m") != null);
    // Theme change must invalidate the formatted container paint at the same width.
    _ = try state.key(.{ .key = .text, .bytes = .{ 't', 0, 0, 0 }, .len = 1 });
    try state.prepare(52);
    try std.testing.expect(state.theme == .light and state.format_theme.? == .light);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "48;2;171;205;239m") != null);

    _ = try state.key(.{ .key = .text, .bytes = .{ ']', 0, 0, 0 }, .len = 1 });
    try state.prepare(52);
    try std.testing.expectEqual(@as(usize, 1), state.section);
    state.screen.cols = 14;
    try state.prepare(10);
    for (state.rows) |row| try std.testing.expect(term.cellWidth(row.bytes) + row.left + row.right <= 10);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "AFTER_BOX") != null);
    state.section = 0;
    _ = try state.key(.{ .key = .text, .bytes = .{ 'e', 0, 0, 0 }, .len = 1 });
    try state.prepare(10);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "BOX_LINK") == null);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "[+]") != null);
    state.focus = .matches;
    _ = try state.key(.{ .key = .up });
    _ = try state.key(.{ .key = .enter });
    try state.prepare(10);
    try std.testing.expectEqualStrings("another", try db.titleAt(state.recordIndex(state.selected)));
    try std.testing.expect(std.mem.indexOf(u8, state.text, "OTHER_RECORD") != null);
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
}


test "M terminal poster preflight preserves reading and File action without starting media or cache work" {
    const a = std.testing.allocator; const T = enc.presentation_types;
    const image: model.Span = .{ .kind = .link, .target = "File:Model.stl", .image = .{ .file = "Model.stl", .width_px = 4, .height_px = 3,
        .static_poster = .{ .policy = .three_d_stl_v1, .label = "3D model", .file_sha1 = "0000000000000000000000000000000000000000", .file_timestamp = "2026-10-01T00:00:00Z" } } };
    const entry: model.Entry = .{ .title = "poster", .kind = .language, .language = "English", .language_code = "en", .sections = &.{.{ .level = 2, .title = "English", .blocks = &.{
        .{ .kind = .container, .container = .{ .style = .{ .height = .{ .unit = .px, .value = 0 }, .owner_font_scale = 0.9 }, .blocks = &.{
            .{ .kind = .paragraph, .spans = &.{.{ .text = "VISIBLE_BODY " }, image} },
        } } },
    } }} , .media = &.{.{ .file = "Model.stl", .kind = .image, .caption = "original model" }} };
    const encoded = try enc.presentation_codec.encodeAlloc(a, .{ .entry = entry }); defer a.free(encoded);
    try std.testing.expectEqualStrings(enc.presentation_codec.container_fonts_magic, encoded[0..4]);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, "en", "English"); defer a.free(metadata);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{.{ .title = "poster", .payload = encoded }}); defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const path = try std.fmt.allocPrint(a, "{s}/sample", .{root}); defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a }; defer db.file.deinit();
    var reading = ReadingState.init(a); defer reading.deinit(); try reading.load(std.testing.io, root, "English");
    reading.data.history_limit = 0;
    // Even a broken poster guard cannot start a network request in this test:
    // the ordinary media branch remains disabled independently.
    reading.data.allow_images = false;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "English", .theme = .terminal, .color = false, .details = true, .screen = .{ .cols = 56, .rows = 20 } };
    defer state.deinit(); try state.changed(); state.selected = (try db.find("poster")).?; state.focus = .entry;
    try state.prepare(52);
    for ([_][]const u8{ "layout unavailable", "VISIBLE_BODY", "3D model" }) |needle| try std.testing.expect(std.mem.indexOf(u8, state.text, needle) != null);
    try std.testing.expect(state.float_unsupported != 0);
    try state.mediaAction(false);
    try std.testing.expectEqualStrings("3D preview unavailable here; its text label and File action are retained.", state.notice);
    try std.testing.expectEqual(@as(usize, 1), state.media_index);
    try std.testing.expect(state.media_job.kind() == null);
    try std.testing.expectEqual(@as(usize, 0), reading.data.history.len);
    var record = try db.recordAlloc(a, state.recordIndex(state.selected)); defer record.deinit();
    var document = try model.fromRecord(a, record.record); defer document.deinit();
    try std.testing.expect(try output.mediaRequiresPoster(document.entry, "Model.stl"));
    const restored: T.Entry = document.entry;
    try std.testing.expectEqualStrings("File:Model.stl", restored.sections[0].blocks[0].container.?.blocks[0].spans[1].target);
    try std.testing.expectEqualStrings("3D model", restored.sections[0].blocks[0].container.?.blocks[0].spans[1].image.?.static_poster.?.label);
    try std.testing.expectEqual(@as(f32, 0), restored.sections[0].blocks[0].container.?.style.height.?.value);
}


test "terminal study follows validated organized sense addresses and preserves unstructured refusal" {
    const T = enc.presentation_types;
    const marked: T.Block = .{ .kind = .list_item, .depth = 1, .list_path = "*", .spans = &.{
        .{ .kind = .link, .text = "συνώνυμο", .target = "συνώνυμο", .italic = true },
        .{ .text = " του ", .italic = true },
        .{ .kind = .link, .text = "λέκος", .target = "λέκος#Αρχαία ελληνικά (grc)", .bold = true },
        .{ .text = " πιάτο, κατσαρόλα, δοχείο σαν κύπελλο" },
    } };
    const blocks = [_]T.Block{
        .{ .kind = .definition, .spans = &.{.{ .text = "Unselected ordinary definition" }} },
        .{ .kind = .container, .container = .{ .blocks = &.{marked} } },
    };
    const entry: T.Entry = .{ .title = "λεκάνη", .kind = .language, .language = "Αρχαία Ελληνικά", .language_code = "grc",
        .sections = &.{.{ .level = 3, .title = "Ουσιαστικό", .blocks = &blocks }},
        .organization = .{ .lexemes = &.{.{ .language = "Αρχαία Ελληνικά", .kind = "Noun", .section = 0,
            .definitions = &.{.{ .block = 1, .block_path = &.{0} }}, .other_blocks = &.{0} }} },
    };
    const payload = try enc.presentation_codec.encodeAlloc(std.testing.allocator, .{ .entry = entry });
    defer std.testing.allocator.free(payload);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const decoded = try enc.presentation_codec.decodeAlloc(arena.allocator(), payload, entry.title, .language, .{ .heading = entry.language.?, .code = "grc" });
    try std.testing.expectEqualDeep(marked, (try studyMeaning(decoded.entry)).?);
    try std.testing.expectEqualDeep(entry, decoded.entry);
    var changed = entry;
    changed.organization = .{};
    try std.testing.expectEqualDeep(blocks[0], (try studyMeaning(changed)).?);
    changed.sections = &.{.{ .level = 3, .title = "Ουσιαστικό", .blocks = &.{marked} }};
    try std.testing.expect((try studyMeaning(changed)) == null);
    changed = entry;
    changed.organization = .{ .lexemes = &.{.{ .language = "Αρχαία Ελληνικά", .kind = "Noun", .section = 0 }} };
    try std.testing.expect((try studyMeaning(changed)) == null);
    for (0..4) |mode| {
        var senses = [_]T.Sense{.{ .block = 1, .block_path = &.{0} }, .{ .block = 1, .block_path = &.{0} }};
        var lexical: T.Lexeme = .{ .language = "Αρχαία Ελληνικά", .kind = "Noun", .section = 0, .definitions = &senses };
        switch (mode) {
            0 => lexical.section = 9,
            1 => senses[1].block = 9,
            2 => senses[1].block_path = &.{9},
            3 => senses[1].parent = 1,
            else => unreachable,
        }
        changed = entry; changed.organization = .{ .lexemes = &.{lexical} };
        try std.testing.expectError(error.InvalidPresentation, studyMeaning(changed));
    }
}

test "terminal Learn scores compiled Greek synonym sense without rewriting the literal bullet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator); defer arena.deinit();
    const a = arena.allocator();
    const source = "===Ουσιαστικό===\n'''λεκάνη''' ''θηλυκό''\n" ++
        "* ''[[συνώνυμο|συνώνυμο]] του '''''[[λέκος#Αρχαία ελληνικά (grc)|λέκος]]''' πιάτο, κατσαρόλα, δοχείο σαν κύπελλο\n" ++
        "*: <span style=\"background:#ffffff; color:#002000;\">''άλλες μορφές:''</span> [[λεκάνιον#Αρχαία ελληνικά (grc)|λεκάνιον]]\n";
    const document_compiler = @import("encoder").presentation_document;
    const owner: document_compiler.ClassifiedLanguage = .{ .heading = "Αρχαία Ελληνικά", .code = "grc" };
    const payload = try document_compiler.compileClassifiedWithHeadingAnchorsAlloc(a, "λεκάνη", .language,
        owner.heading, owner.code, document_compiler.MissingText.untracked(source), null, .{}, null, null, null,
        .{}, null, null, &.{}, null, &.{}, owner);
    const decoded = try enc.presentation_codec.decodeAlloc(a, payload, "λεκάνη", .language, .{ .heading = owner.heading, .code = owner.code });
    try std.testing.expectEqual(@as(usize, 1), decoded.entry.organization.lexemes[0].definitions.len);
    const clue = (try studyMeaning(decoded.entry)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(enc.presentation_types.BlockKind.list_item, clue.kind);
    try std.testing.expectEqualStrings("*", clue.list_path);
    try std.testing.expectEqualStrings("λέκος#Αρχαία ελληνικά (grc)", clue.spans[2].target);
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(a, owner.code, owner.heading);
    const bytes = try enc.blob_format.buildAlloc(a, .language, metadata, &.{.{ .title = "λεκάνη", .payload = payload }});
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = try std.fs.path.join(a, &.{ root, "sample" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a); defer reading.deinit();
    try reading.load(std.testing.io, root, owner.heading);
    reading.data.history_limit = 0;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = owner.heading,
        .theme = .terminal, .color = false, .screen = .{ .cols = 80, .rows = 32 } };
    defer state.deinit();
    for (0..3) |game| {
        state.game = switch (game) { 0 => .quiz, 1 => .scramble, else => .cards };
        try state.navigate(.learn);
        try state.prepare(76);
        try std.testing.expect(state.study_has_meaning);
        try std.testing.expect(std.mem.indexOf(u8, state.text, "No structured meaning") == null);
        if (game == 2) {
            try std.testing.expect(std.mem.indexOf(u8, state.text, "Recall the meaning") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, state.text, "πιάτο, κατσαρόλα, δοχείο σαν κύπελλο") != null);
        }
        const previous = reading.data.right;
        try state.answer(true);
        try state.answer(true);
        try std.testing.expectEqual(previous + 1, reading.data.right);
        try std.testing.expect(state.answered);
    }
    var record = try db.recordAlloc(a, 0); defer record.deinit();
    var document = try model.fromRecord(a, record.record); defer document.deinit();
    try std.testing.expectEqualDeep(decoded.entry, document.entry);
    try std.testing.expectEqualSlices(u8, payload, try enc.presentation_codec.encodeAlloc(a, .{ .entry = document.entry }));
}


test "terminal narrow reading footer keeps back scroll fold details and help discoverable" {
    const a = std.testing.allocator;
    const compact = "Esc back ↑↓ e fold d details ? help";
    // The UTF-8 byte count exceeds 40-column capacity, but every display cell fits.
    try std.testing.expectEqual(@as(usize, 39), compact.len);
    try std.testing.expectEqual(@as(usize, 35), term.cellWidth(compact));
    for ([_]usize{ 39, 40, 56, 80 }) |columns| {
        const hint = readingHints(columns);
        var safe: std.Io.Writer.Allocating = .init(a);
        defer safe.deinit();
        try output.terminalText(&safe.writer, hint);
        const visible = safe.written()[0..term.prefixBytes(safe.written(), columns - 4)];
        try std.testing.expectEqualStrings(compact, visible);
        for ([_][]const u8{ "Esc back", "↑↓", "e fold", "d details", "? help" }) |action|
            try std.testing.expect(std.mem.indexOf(u8, visible, action) != null);
        try std.testing.expect(term.cellWidth(visible) <= columns - 4);
    }
    const wide = "Esc results  / search  ↑↓ scroll  PgUp/PgDn page  [ ] section  e fold  d all  s save  ? help";
    const threshold = term.cellWidth(wide) + 4;
    try std.testing.expectEqualStrings(compact, readingHints(threshold - 1));
    try std.testing.expectEqualStrings(wide, readingHints(threshold));
    try std.testing.expectEqualStrings(wide, readingHints(120));
}


test "terminal narrow help preserves bindings and clears the complete reading area" {
    const a = std.testing.allocator;
    const compact = helpLines(40);
    try std.testing.expect(compact.len <= 32 - 7);
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    for (compact) |line| {
        var safe: std.Io.Writer.Allocating = .init(a);
        defer safe.deinit();
        try output.terminalText(&safe.writer, line);
        try std.testing.expect(term.cellWidth(safe.written()) <= 36);
        try std.testing.expectEqual(safe.written().len, term.prefixBytes(safe.written(), 36));
        try text.writer.print("{s}\n", .{line});
    }
    for ([_][]const u8{ "↑↓", "Enter", "Esc", "/ Search", "Tab cycles", "Arrows/j/k", "PgUp/PgDn", "Home/End", "Ctrl-U", "Ctrl-C/D", "[ ] section", "e folds", "d all details", "s saves", "r random", "1 Saved", "2 History", "3 Search", "4 Learn", "Tab game", "Space reveal", "y/n", "6-9", "Scramble", "then Enter", "v offline speech", "m media", "5 Settings", "arrows adjust limits", "appearance", "t terminal/dark/light", "q quits outside Search", "Any key closes" }) |binding|
        try std.testing.expect(std.mem.indexOf(u8, text.written(), binding) != null);
    const wide = helpLines(120);
    try std.testing.expectEqualStrings("[ ] selects a section; e toggles its fold", wide[7]);
    try std.testing.expectEqualStrings("d toggles all details; s saves the word", wide[8]);
    var threshold: usize = 0;
    for (wide) |line| threshold = @max(threshold, term.cellWidth(line) + 4);
    try std.testing.expectEqualDeep(wide, helpLines(threshold));
    try std.testing.expectEqualDeep(compact, helpLines(threshold - 1));
    for ([_]usize{ 40, 120 }) |columns| {
        // This rendering seam uses allocator/theme/screen only, never the Store.
        var state: State = .{ .a = a, .db = undefined, .label = "", .theme = .terminal, .color = false,
            .screen = .{ .cols = columns, .rows = 32 } };
        var rendered: std.Io.Writer.Allocating = .init(a);
        defer rendered.deinit();
        try state.drawHelp(&rendered.writer);
        const title = std.mem.indexOf(u8, rendered.written(), "KEYBOARD").?;
        for (6..31) |row| {
            const clear = try std.fmt.allocPrint(a, "\x1b[{d};1H\x1b[0m\x1b[2K", .{row});
            defer a.free(clear);
            try std.testing.expect(std.mem.indexOf(u8, rendered.written(), clear).? < title);
            if (row >= 6 + helpLines(columns).len) {
                const paint = try std.fmt.allocPrint(a, "\x1b[{d};3H", .{row});
                defer a.free(paint);
                try std.testing.expect(std.mem.indexOf(u8, rendered.written(), paint) == null);
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, rendered.written(), "\x1b[31;1H\x1b[0m\x1b[2K") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.written(), helpCloseHint) != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.written(), "e fold d details") == null);
    }
}


test "terminal short help reaches every binding clamps resize and preserves reader state" {
    const a = std.testing.allocator;
    var state: State = .{ .a = a, .db = undefined, .label = "", .theme = .terminal, .color = false,
        .screen = .{ .cols = 40, .rows = 12 }, .help = true, .scroll = 17, .selected = 3, .section = 2,
        .focus = .entry, .details = true };
    try std.testing.expectEqual(@as(usize, 5), state.helpCapacity());
    try std.testing.expectEqual(@as(usize, 15), state.helpMaxOffset());
    try std.testing.expectEqual(@as(usize, 36), term.cellWidth(helpScrollHint));
    try std.testing.expectEqual(helpScrollHint.len, term.prefixBytes(helpScrollHint, 36));
    for ([_]struct { key: term.Key, offset: usize }{
        .{ .key = .down, .offset = 1 }, .{ .key = .up, .offset = 0 },
        .{ .key = .page_down, .offset = 4 }, .{ .key = .page_down, .offset = 8 },
        .{ .key = .end, .offset = 15 }, .{ .key = .down, .offset = 15 },
        .{ .key = .page_up, .offset = 11 }, .{ .key = .home, .offset = 0 },
        .{ .key = .up, .offset = 0 },
    }) |step| {
        try std.testing.expect(try state.key(.{ .key = step.key }));
        try std.testing.expect(state.help);
        try std.testing.expectEqual(step.offset, state.help_offset);
        try std.testing.expectEqual(@as(usize, 17), state.scroll);
        try std.testing.expectEqual(@as(usize, 3), state.selected);
        try std.testing.expectEqual(@as(usize, 2), state.section);
        try std.testing.expect(state.details and state.focus == .entry);
    }
    var seen: [20]bool = @splat(false);
    try std.testing.expectEqual(seen.len, helpLines(40).len);
    while (true) {
        var frame: std.Io.Writer.Allocating = .init(a);
        defer frame.deinit();
        try state.drawHelp(&frame.writer);
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), helpScrollHint) != null);
        try std.testing.expect(std.mem.indexOf(u8, frame.written(), "\x1b[11;1H\x1b[0m\x1b[2K") != null);
        for (0..state.helpCapacity()) |row| {
            const index = state.help_offset + row;
            const expected = if (index + 1 == seen.len) "Other keys close this help" else helpLines(40)[index];
            try std.testing.expect(std.mem.indexOf(u8, frame.written(), expected) != null);
            seen[index] = true;
        }
        if (state.help_offset == state.helpMaxOffset()) break;
        try std.testing.expect(try state.key(.{ .key = .page_down }));
    }
    for (seen) |visible| try std.testing.expect(visible);
    state.screen.cols = 120;
    var resized: std.Io.Writer.Allocating = .init(a);
    defer resized.deinit();
    try state.drawHelp(&resized.writer);
    try std.testing.expectEqual(@as(usize, 11), state.help_offset);
    state.screen.rows = 40;
    var tall: std.Io.Writer.Allocating = .init(a);
    defer tall.deinit();
    try state.drawHelp(&tall.writer);
    try std.testing.expectEqual(@as(usize, 0), state.help_offset);
    try std.testing.expect(std.mem.indexOf(u8, tall.written(), helpScrollHint) == null);
    try std.testing.expect(std.mem.indexOf(u8, tall.written(), helpCloseHint) != null);
    try std.testing.expect(std.mem.indexOf(u8, tall.written(), "Any key closes this help") != null);
    try std.testing.expect(try state.key(.{ .key = .down }));
    try std.testing.expect(!state.help); // Original full-height any-key close.
    state.help = true;
    state.screen = .{ .cols = 40, .rows = 12 };
    var short_again: std.Io.Writer.Allocating = .init(a);
    defer short_again.deinit();
    try state.drawHelp(&short_again.writer);
    try std.testing.expectEqual(@as(usize, 0), state.help_offset);
    for ([_]term.Event{ .{ .key = .escape }, .{ .key = .text, .bytes = .{ 'd', 0, 0, 0 }, .len = 1 } }) |close| {
        state.help = true;
        state.help_offset = 9;
        try std.testing.expect(try state.key(close));
        try std.testing.expect(!state.help);
        try std.testing.expectEqual(@as(usize, 0), state.help_offset);
    }
    state.help = true;
    try std.testing.expect(!try state.key(.{ .key = .quit }));
    try std.testing.expectEqual(@as(usize, 17), state.scroll);
    try std.testing.expectEqual(@as(usize, 3), state.selected);
    try std.testing.expectEqual(@as(usize, 2), state.section);
    try std.testing.expect(state.details and state.focus == .entry);
}

test "terminal Library paging uses displayed capacity and Home End preserve startup state" {
    const a = std.testing.allocator;
    var state: State = .{ .a = a, .db = undefined, .label = "", .theme = .terminal, .color = false,
        .screen = .{ .cols = 40, .rows = 12 }, .nav = .library, .focus = .entry,
        .startup_library = true, .len = 6, .cursor = 3, .selected = 19, .scroll = 27, .section = 2 };
    @memcpy(state.query[0..6], "prefix");
    defer state.library_names.deinit(a);
    for ([_][]const u8{ "A", "B", "C", "D", "E", "F", "G" }) |name|
        try state.library_names.append(a, name);
    try std.testing.expectEqual(@as(usize, 2), state.libraryPageSize());
    for ([_]struct { key: term.Key, index: usize }{
        .{ .key = .page_down, .index = 2 }, .{ .key = .page_down, .index = 4 },
        .{ .key = .page_down, .index = 6 }, .{ .key = .page_down, .index = 6 },
        .{ .key = .page_up, .index = 4 }, .{ .key = .home, .index = 0 },
        .{ .key = .up, .index = 0 }, .{ .key = .end, .index = 6 },
        .{ .key = .down, .index = 6 },
    }) |step| {
        try std.testing.expect(try state.key(.{ .key = step.key }));
        try std.testing.expectEqual(step.index, state.library_selected);
        try std.testing.expect(state.nav == .library and state.focus == .entry and state.startup_library);
        try std.testing.expectEqual(@as(usize, 19), state.selected);
        try std.testing.expectEqual(@as(usize, 27), state.scroll);
        try std.testing.expectEqual(@as(usize, 2), state.section);
        try std.testing.expectEqual(@as(usize, 6), state.len);
        try std.testing.expectEqual(@as(usize, 3), state.cursor);
        try std.testing.expectEqualStrings("prefix", state.query[0..state.len]);
    }
    // The same source-selected item survives resizing; only the next step changes.
    state.screen = .{ .cols = 90, .rows = 30 };
    try std.testing.expectEqual(@as(usize, 20), state.libraryPageSize());
    try std.testing.expectEqual(@as(usize, 6), state.library_selected);
    try std.testing.expect(try state.key(.{ .key = .page_up }));
    try std.testing.expectEqual(@as(usize, 0), state.library_selected);
    try std.testing.expect(try state.key(.{ .key = .page_down }));
    try std.testing.expectEqual(@as(usize, 6), state.library_selected);
}

test "terminal Library paging clamps empty singleton partial pages and large catalogs" {
    const a = std.testing.allocator;
    var state: State = .{ .a = a, .db = undefined, .label = "", .theme = .terminal, .color = false,
        .screen = .{ .cols = 45, .rows = 24 }, .nav = .library };
    defer state.library_names.deinit(a);
    for ([_]usize{ 0, 1 }) |count| {
        if (count != 0) try state.library_names.append(a, "only");
        for ([_]term.Key{ .page_up, .page_down, .home, .end, .up, .down }) |key| {
            try std.testing.expect(try state.key(.{ .key = key }));
            try std.testing.expectEqual(@as(usize, 0), state.library_selected);
        }
    }
    while (state.library_names.items.len < 31) try state.library_names.append(a, "heading");
    try std.testing.expectEqual(@as(usize, 14), state.libraryPageSize());
    for ([_]usize{ 14, 28, 30, 30 }) |index| {
        try std.testing.expect(try state.key(.{ .key = .page_down }));
        try std.testing.expectEqual(index, state.library_selected);
    }
    try std.testing.expect(try state.key(.{ .key = .page_up }));
    try std.testing.expectEqual(@as(usize, 16), state.library_selected);
    state.screen.rows = 12;
    try std.testing.expect(try state.key(.{ .key = .page_up }));
    try std.testing.expectEqual(@as(usize, 14), state.library_selected);
    while (state.library_names.items.len < 1399) try state.library_names.append(a, "heading");
    try std.testing.expect(try state.key(.{ .key = .end }));
    try std.testing.expectEqual(@as(usize, 1398), state.library_selected);
    try std.testing.expect(try state.key(.{ .key = .home }));
    try std.testing.expectEqual(@as(usize, 0), state.library_selected);
}

test "terminal English record in SD uses the installed image source and English speech voice" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const f = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_root = try std.fmt.allocPrint(f, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const original_name = "relocatable-dictionary";
    const renamed_name = "enwiktionary-20261001";
    const original_root = try std.fs.path.join(f, &.{ temp_root, original_name });
    const root = try std.fs.path.join(f, &.{ temp_root, renamed_name });
    const entry: model.Entry = .{
        .title = "fixture", .kind = .language, .language = "English", .language_code = "en",
        .sections = &.{.{ .level = 2, .title = "English", .blocks = &.{.{
            .kind = .paragraph, .spans = &.{.{ .image = .{ .file = "needle.jpg", .width_px = 32 } }},
        }} }},
        .media = &.{.{ .file = "needle.jpg", .kind = .image, .caption = "" }},
    };
    const payload = try enc.presentation_codec.encodeAlloc(f, .{ .entry = entry });
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(f, "en", "English");
    const bytes = try enc.blob_format.buildAlloc(f, .language, metadata, &.{.{ .title = "fixture", .payload = payload }});
    const path = try store.pathAlloc(f, original_root, .language, "English");
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    // The installed dictionary can be moved to a directory with a misleading edition-like name.
    try tmp.dir.rename(original_name, tmp.dir, renamed_name, io);
    const renamed_dir = try tmp.dir.openDir(io, renamed_name, .{});
    defer renamed_dir.close(io);
    var db = try store.Store.open(io, a, root, .language, "English");
    defer db.deinit();
    try std.testing.expectEqualStrings(root, db.root);
    const Capture = struct {
        var images: usize = 0;
        var speech: usize = 0;

        fn start(_: *MediaJob.Job, _: std.Io, _: std.mem.Allocator, request: MediaJob.Request) !void {
            switch (request) {
                .media => |item| {
                    try std.testing.expect(item.image);
                    try std.testing.expectEqualStrings("sdwiktionary-20261001", item.edition_scope.?);
                    try std.testing.expectEqualStrings("needle.jpg", item.file);
                    images += 1;
                },
                .speech => |item| {
                    try std.testing.expectEqualStrings("en", item.language);
                    try std.testing.expectEqualStrings("fixture", item.word);
                    speech += 1;
                },
                .video => return error.UnexpectedVideoRequest,
            }
        }
    };
    Capture.images = 0;
    Capture.speech = 0;
    var reading = ReadingState.init(a);
    defer reading.deinit();
    var state: State = .{
        .io = io, .a = a, .db = &db, .label = "English", .theme = .terminal, .color = false,
        .reading = &reading, .range = .{ .start = 0, .end = 1 },
    };
    defer state.deinit();

    // With permission disabled, even invalid marker contents cannot affect the action.
    reading.data.allow_images = false;
    try renamed_dir.writeFile(io, .{ .sub_path = ".desktop-edition", .data = "invalid" });
    try state.mediaActionWith(false, Capture.start);
    try std.testing.expectEqualStrings("Enable online images/audio in Settings first.", state.notice);
    try std.testing.expect(state.media_job.kind() == null);
    reading.data.allow_images = true;
    try state.mediaActionWith(false, Capture.start);
    try std.testing.expectEqualStrings("Installed edition metadata is invalid or conflicting.", state.notice);
    try std.testing.expect(state.media_job.kind() == null);
    try renamed_dir.deleteFile(io, ".desktop-edition");

    // Neither the renamed root nor the English entry can supply a source edition.
    try state.mediaActionWith(false, Capture.start);
    try std.testing.expectEqualStrings("Online images need an installed source edition.", state.notice);
    try std.testing.expect(state.media_job.kind() == null);
    try renamed_dir.writeFile(io, .{ .sub_path = "complete.json", .data = "{\"edition\":null,\"date\":\"20261001\"}" });
    try state.mediaActionWith(false, Capture.start);
    try std.testing.expectEqualStrings("Installed edition metadata is invalid or conflicting.", state.notice);
    try std.testing.expect(state.media_job.kind() == null);
    try std.testing.expectEqual(@as(usize, 0), Capture.images);
    try renamed_dir.writeFile(io, .{ .sub_path = "complete.json", .data = "{\"edition\":\"sdwiktionary\",\"date\":\"20261001\"}" });
    const scope = (try library.installedEditionScope(io, f, db.root)).?;
    try std.testing.expectEqualStrings("sdwiktionary-20261001", scope);
    try renamed_dir.writeFile(io, .{ .sub_path = ".desktop-edition", .data = "enwiktionary-20261001\n" });
    try state.mediaActionWith(false, Capture.start);
    try std.testing.expectEqualStrings("Installed edition metadata is invalid or conflicting.", state.notice);
    try std.testing.expect(state.media_job.kind() == null);
    try std.testing.expectEqual(@as(usize, 0), Capture.images);

    try renamed_dir.writeFile(io, .{ .sub_path = ".desktop-edition", .data = "sdwiktionary-20261001\n" });
    try state.mediaActionWith(false, Capture.start);
    try std.testing.expectEqual(@as(usize, 1), Capture.images);
    try std.testing.expectEqualStrings("Opening media; m cancels.", state.notice);
    try state.mediaActionWith(true, Capture.start);
    try std.testing.expectEqual(@as(usize, 1), Capture.speech);
    try std.testing.expectEqualStrings("Speaking offline; v stops.", state.notice);
    try std.testing.expectError(error.FileNotFound, renamed_dir.access(io, ".dict-media", .{}));
}

// Exact retained WIKBLB08 member in base64. The decoded bytes are pinned below.
const retained_sd_ordinary_member_base64 =
    "V0lLQkxCMDgBc2QAU2luZGhpANqP2Y/ZiNixINix2Y7YqNi32ZDZitin2KrZkACuRERQUk0AAAAABgAAAAIGAAAAU2luZGhp" ++
    "AAAAAAAAAAAEAAAAAAAAAQAAAAEAAAAAAAAXAAAARmlsZTpXaWtpcGVkaWEtbG9nby5zdmcAAAAAAAAAAE8AAAB3aWtpZGlj" ++
    "dC1tZWRpYSB3aWtpZGljdC1tZWRpYS1maWxlLTU3Njk2YjY5NzA2NTY0Njk2MTJkNmM2ZjY3NmYyZTczNzY2NyBub3ByaW50" ++
    "AAAAAAAAAAAAAAEAAIA/AQESAAAAV2lraXBlZGlhLWxvZ28uc3ZnATIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA" ++
    "AgAAAAEAABAAAADZiNqq2YrZvtmK2orZitinEAAAANmI2qrZitm+2YraitmK2KcAAAAAAAAAAAcAAABub3ByaW50AAAAAAAA" ++
    "AAAAAAEAAIA/AQAAAAAAABMAAAAg2KrZiiDZvtqZ2r7Zhtiv2Kc6AAAAAAAAAAAAAAAABwAAAG5vcHJpbnQAAAAAAAAAAAAA" ++
    "AQAAgD8BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAABAAAAAQADGwAAANqP2Y/ZiNixINix2Y7YqNi32ZDZitin2KrZ" ++
    "kB0AAAB3OtqP2Y/ZiNixINix2Y7YqNi32ZDZitin2KrZkAAAAAAAAAAABwAAAG5vcHJpbnQAAAAAAAAAAAAAAQAAgD8BAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAIBAQAAAD8BMzOzPwFmZqY/AAAA" ++
    "AAAAAABAQAAAAEBAAAAAQEAAAABAQAAAAAAAAAAAwEAAAADAQAAAAMBA001iPwGtaZ4/AAEAAACAPwAAAQAAAIA/AAAAAQAA" ++
    "AAAAABAAAABGaWxlOmFudGVubmEuanBnAAAAAAAAAAA5AAAAd2lraWRpY3QtbWVkaWEgd2lraWRpY3QtbWVkaWEtZmlsZS02" ++
    "MTZlNzQ2NTZlNmU2MTJlNmE3MDY3AAAAAAAAAAAAAAABCwAAAGFudGVubmEuanBnBZYAAAAAAAAAAAABAAAAAAAARwAAANin" ++
    "2YrZhtm92ZDZitmG2KcgLS0g2o/ZiNixINix2KjYt9mK2KfYqiDYs9ix2LTYqtmKINis2Ygg2KfZh9mFINis2Y/YstmIAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB001iPwEAAAAAAQICAJYAAABrAAAAAAIIAAAA2LPZhtqM2YoIAAAA2LPZhtqM2YoY" ++
    "AAAALkQ4LkIzLkQ5Ljg2LkRBLjhDLkQ5LjhBAQAAAAUBAAEAAAAAAAApAAAA2o/Zj9mIICsg2LEgKyDYsdmO2KggKyDYqtmQ" ++
    "ICsg2YrYpyArINiq2ZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAACoAAAAAAAAAAAAAAAAAAAAAAAMQAAAA" ++
    "2KjZj9q72oDZitin2LPZjxAAAADYqNmP2rvagNmK2KfYs9mPMAAAAC5EOC5BOC5EOS44Ri5EQS5CQi5EQS44MC5EOS44QS5E" ++
    "OC5BNy5EOC5CMy5EOS44RgMAAAAJAAMCAAAAAQAAAAAAAB0AAABGaWxlOk51dm9sYSBhcHBzIGJvb2tjYXNlLnBuZwAAAAAA" ++
    "AAAAUwAAAHdpa2lkaWN0LW1lZGlhIHdpa2lkaWN0LW1lZGlhLWZpbGUtNGU3NTc2NmY2YzYxMjA2MTcwNzA3MzIwNjI2ZjZm" ++
    "NmI2MzYxNzM2NTJlNzA2ZTY3AAAAAAAAAAAAAAABGAAAAE51dm9sYSBhcHBzIGJvb2tjYXNlLnBuZwEeAAAAAAETAAAAT3Jp" ++
    "Z2luZSBldCBoaXN0b2lyZQAAABEAAAAg2KjZj9q72oDZitin2LPZjwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARMA" ++
    "AABPcmlnaW5lIGV0IGhpc3RvaXJlAAAAAAAAAAAAABAAAADYqNmP2rvagNmK2KfYs9mPMAAAAC5EOC5BOC5EOS44Ri5EQS5C" ++
    "Qi5EQS44MC5EOS44QS5EOC5BNy5EOC5CMy5EOS44RgAAAAAFAQAEAAAAAQAABgAAANqP2YjYsQYAAADaj9mI2LEAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMAAAAgKyAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAGAAAA2LHYqNi3" ++
    "BgAAANix2KjYtwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFgAAACArINmK2KfYqiAo2b7ah9in2pnZiikAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAACoAAAAAAAAAAAAAAAAAAAAAAAcBAAMAAAAAAAAIAAAA2YbZiNm9OiAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAgAAAA2KfYrdiz2KfZhiDYp9it2YXYryDYudix2LPYp9q72YoMAAAAdXNl" ++
    "cjphdXJzYW5pAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAhAAAA2KHZjiDYrNmIINis2YjamdmK2YQg2KfYtdi32YTY" ++
    "p9itAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAA6AAAAAAAAAAAAAAAAAAAAAAADEQAAANin2LPZhSAo2YXZ" ++
    "iNmG2KspEQAAANin2LPZhV8o2YXZiNmG2KspMQAAAC5EOC5BNy5EOC5CMy5EOS44NV8uMjguRDkuODUuRDkuODguRDkuODYu" ++
    "RDguQUIuMjkBAAAAAgEABAAAAAEAAA4AAADYqNix2YLZitin2KrZig4AAADYqNix2YLZitin2KrZigAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAArwAAACDYsNix2YrYudinINin2LPYqti52YXYp9mEINqq2YbYr9mKINqP2YjYsdin2YbavtmGINmK" ++
    "2Kcg2b7Ysdin2YbavtmGINq+2YbajNmGINiq2Yog2LHYp9io2LfZiCDaqtix2rsg2KzZiCDYudmF2YQg270g2KfZhiDYs9in" ++
    "2YYg2YjYp9qz2YrZhCDYs9mF2YjYsdmKINiz2KfYptmG2LMg270g2LPZhdmI2LHZiCAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAABAAASAAAA2b3Zitqq2YbZitqA2YrYp9izEgAAANm92YraqtmG2YragNmK2KfYswAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAQAAAC4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAACMBAAAAMQAAAAAAAAAAAAAAAAAD" ++
    "CgAAANiq2LHYrNmF2KcKAAAA2KrYsdis2YXYpx4AAAAuRDguQUEuRDguQjEuRDguQUMuRDkuODUuRDguQTcDAAAACQADAgAA" ++
    "AAEAAAAAAAAOAAAARmlsZTp0cmFucy5wbmcAAAAAAAAAADUAAAB3aWtpZGljdC1tZWRpYSB3aWtpZGljdC1tZWRpYS1maWxl" ++
    "LTc0NzI2MTZlNzMyZTcwNmU2NwAAAAAAAAAAAAAAAQkAAAB0cmFucy5wbmcBHgAAAAAAAAAACwAAACDYqtix2KzZhdinAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoAAADYqtix2KzZhdinHgAAAC5EOC5BQS5EOC5CMS5EOC5B" ++
    "Qy5EOS44NS5EOC5BNwAAAAAMAAAAAAAAAAAAAAAAAAAAAQwKAAFkAAAAAAAAAAEAAAADAAAAAAEAAQABBwAAACNmOWY5ZjkA" ++
    "AAAAAAEHAAAABQEAAgAAAAAAABYAAADYp9mO2Ybar9mQ2LHZitiy2ZDZijogAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAQAAEQAAAHRlbGVjb21tdW5pY2F0aW9uEQAAAHRlbGVjb21tdW5pY2F0aW9uAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAQAAACoAAAAAAAAAAAAAAAAAAAAAAAUBAAQAAAAAAAAWAAAA2KLYsdmF2YrZhtmK2KfYptmQ2Yo6IAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAEAACgAAADVv9Wl1azVpdWv1bjVtNW41oLVttWr1a/VodaB1avVuNW21avVptW0MQAAANW/" ++
    "1aXVrNWl1a/VuNW01bjWgtW21avVr9Wh1oHVq9W41bbVq9Wm1bQjQXJtZW5pYW4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAEAQAAAAoaHkpKwAAAGh5OtW/1aXVrNWl1a/VuNW0" ++
    "1bjWgtW21avVr9Wh1oHVq9W41bbVq9Wm1bQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAKgAAAAAAAAAAAAAAAAAA" ++
    "AAAABQEAAQAAAAAAAA0AAADahtmQ2YrZhtmQ2Yo6AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAqAAAAAAAA" ++
    "AAAAAAAAAAAAAAAGAgABAAAAAAAAWQAAANmF2YrZhtqK2Y7YsdmQ2YY6IOmbu+ioiiDYjOeUteiuryAo2K/ZkNmK2KfZhtiy" ++
    "2Y/ZhinYjCDpm7vkv6Eg2IznlLXkv6EgKNiv2ZDZitin2YbYstmQ2YYpAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAIAAAAqOgAAAAAAAAAAAAAAAAAAAAAABQEABAAAAAAAAAwAAADZgdmQ2YbZkNmKOiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAABAAAOAAAAdGVsZXZpZXN0aW50w6QZAAAAdGVsZXZpZXN0aW50w6Qj2YHZkNmG2ZDZigAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAgAAAMKgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAQBAAAAChmaSkRAAAAZmk6dGVs" ++
    "ZXZpZXN0aW50w6QAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAKgAAAAAAAAAAAAAAAAAAAAAABQEABAAAAAAAABgA" ++
    "AADZgdmQ2LHYp9mG2LPZkNmK2LPZkNmKOiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAATAAAAdMOpbMOpY29t" ++
    "bXVuaWNhdGlvbiQAAAB0w6lsw6ljb21tdW5pY2F0aW9uI9mB2LHYp9mG2LPZitiz2YoAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAEAQAAAAoZnIpFgAAAGZyOnTDqWzDqWNvbW11" ++
    "bmljYXRpb24AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAKgAAAAAAAAAAAAAAAAAAAAAABQEABwAAAAEAAAwAAADY" ++
    "otmE2YXYp9qD2YoMAAAA2KLZhNmF2Kfag9mKAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAOiAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAABAAARAAAAVGVsZWtvbW11bmlrYXRpb24WAAAAVGVsZWtvbW11bmlrYXRpb24j2orahgAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAMKgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAQBAAAAChk" ++
    "ZSkUAAAAZGU6VGVsZWtvbW11bmlrYXRpb24AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAADCoAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAgIAAADZhQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARoAAADZhdmI2YbYq9iM" ++
    "INmF2KfYr9mKINis2YbYswABAAAAKgAAAAAAAAAAAAAAAAAAAAAAAYEBAAAAgD8HAAAAI2FhYWFhYQAAAQABAAAAAAAAAAAA" ++
    "AAEAAQABBwAAACNmOWY5Zjk5AAAAAAAABAAAAOKAoiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAASAAAA2YrZ" ++
    "j9mI2YbYp9mG2ZDZijogAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAHgAAAM+EzrfOu861z4DOuc66zr/Ouc69" ++
    "z4nOvc6vzrXPgisAAADPhM63zrvOtc+AzrnOus6/zrnOvc+Jzr3Or861z4Ij2YrZiNmG2KfZhtmKAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAACAAAAwqAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABABAEAAAAKGVsKSEAAABlbDrPhM63" ++
    "zrvOtc+AzrnOus6/zrnOvc+Jzr3Or861z4IAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMAAAEAAAAKAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAOKAoiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAASAAAA2KfZkNi3" ++
    "2KfZhNmQ2YjZkNmKEgAAANin2ZDYt9in2YTZkNmI2ZDZigAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAADogAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAEQAAAHRlbGVjb211bmljYXppb25pHgAAAHRlbGVjb211bmljYXppb25p" ++
    "I9in2LfYp9mE2YjZigAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAMKgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAQAQBAAAAChpdCkUAAAAaXQ6dGVsZWNvbXVuaWNhemlvbmkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMAAAEA" ++
    "AAAKAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAOKAoiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAQAAAA2KzYp9m+2KfZhtmQ2Yo6IAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAwAAADpm7vmsJfpgJrk" ++
    "v6EZAAAA6Zu75rCX6YCa5L+hI9is2KfZvtin2YbZigAAAAACAAAAamEAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAwqAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABABAEAAAAKGphKQ8AAABqYTrpm7vmsJfpgJrkv6EAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADMAAAAo44Gn44KT44GN44Gk44GG" ++
    "44GX44KT2Iwg2orZitmG2qrZkNmKINiz2Y/ZiNi02ZDZhikAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAAABAAAA" ++
    "CgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAADigKIgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAFgAAANm+2Y/Ysdiq2Y/ar9in2YTZkNmKOiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAARAAAAdGVsZWNv" ++
    "bXVuaWNhw6fDo28gAAAAdGVsZWNvbXVuaWNhw6fDo28j2b7Ysdiq2q/Yp9mE2YoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAEAQAAAAocHQpFAAAAHB0OnRlbGVjb211bmljYcOn" ++
    "w6NvAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAwqAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIC" ++
    "AAAA2YUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEaAAAA2YXZiNmG2KvYjCDZhdin2K/ZiiDYrNmG2LMDAAABAAAA" ++
    "CgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAADigKIgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAFgAAANix2YjZhdin2YbZitin2KbZkNmKOiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAQAAAAdGVsZWNv" ++
    "bXVuaWNhyJtpaSMAAAB0ZWxlY29tdW5pY2HIm2lpI9ix2YjZhdin2YbZitin2KbZigAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAgAAAMKgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAQBAAAAChybykTAAAAcm86dGVsZWNvbXVuaWNh" ++
    "yJtpaQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAMKgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAC" ++
    "AgAAANisAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABBgAAANis2YXYuQMAAAEAAAAKAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAABAAAAOKAoiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAOAAAA2LHZj9mI2LPZkNmK" ++
    "OiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAiAAAA0YLQtdC70LXQutC+0LzQvNGD0L3QuNC60LDMgdGG0LjQ" ++
    "uCkAAADRgtC10LvQtdC60L7QvNC80YPQvdC40LrQsNGG0LjRjyPYsdmI2LPZigAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAgAAAMKgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAQBAAAAChydSkjAAAAcnU60YLQtdC70LXQutC+0LzQ" ++
    "vNGD0L3QuNC60LDRhtC40Y8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAsIAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAEAAAoAAADRgdCy0Y/Qt9GMEwAAANGB0LLRj9C30Ywj2LHZiNiz2YoAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAEAQAAAAocnUpDQAAAHJ1OtGB0LLRj9C30YwA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgIAAADZ" ++
    "hQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARoAAADZhdmI2YbYq9iMINmF2KfYr9mKINis2YbYswAAAAIAAAAsIAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAABoAAADRjdC70LXQutGC0YDQvtGB0LLRj8yB0LfRjCMAAADRjdC70LXQ" ++
    "utGC0YDQvtGB0LLRj8yB0LfRjCPYsdmI2LPZigAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAMKgAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAQBAAAAChydSkdAAAAcnU60Y3Qu9C10LrRgtGA0L7RgdCy0Y/MgdC30YwAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAADCoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgIAAADZhQAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAARoAAADZhdmI2YbYq9iMINmF2KfYr9mKINis2YbYswMAAAEAAAAKAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAOKAoiAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABFAAAA2b/Y" ++
    "p9im2ZDZijog4LmC4LiX4Lij4LiE4Lih4LiZ4Liy4LiE4LihICjYqtmI2LHYpyDar9mO2YXZjtmG2Kfar9mI2YUpAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABgQEAAACAPwcAAAAjYWFhYWFhAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAMAAAEA" ++
    "AAAKAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMPAAAA2b7auyDaj9iz2YbY" ++
    "r9inDwAAANm+2rtf2o/Ys9mG2K/YpysAAAAuRDkuQkUuREEuQkJfLkRBLjhGLkQ4LkIzLkQ5Ljg2LkQ4LkFGLkQ4LkE3AgAA" ++
    "AAkAAwIAAAABAAAAAAAAGwAAAEZpbGU6Tm9pYSA2NCBhcHBzIHhleWVzLnBuZwAAAAAAAAAATwAAAHdpa2lkaWN0LW1lZGlh" ++
    "IHdpa2lkaWN0LW1lZGlhLWZpbGUtNGU2ZjY5NjEyMDM2MzQyMDYxNzA3MDczMjA3ODY1Nzk2NTczMmU3MDZlNjcAAAAAAAAA" ++
    "AAAAAAEWAAAATm9pYSA2NCBhcHBzIHhleWVzLnBuZwEeAAAAAAAAAAAQAAAAINm+2rsg2o/Ys9mG2K/YpwAAAAAAAAAAAAAA" ++
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAPAAAA2b7au1/aj9iz2YbYr9inKwAAAC5EOS5CRS5EQS5CQl8uREEuOEYu" ++
    "RDguQjMuRDkuODYuRDguQUYuRDguQTcAAAAABQEAAQAAAAEAABIAAADZvdmK2qrZhtmK2oDZitin2LMSAAAA2b3Zitqq2YbZ" ++
    "itqA2YrYp9izAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAACoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABgAAAAAA" ++
    "AAABAAAAAgAAAAMAAAAEAAAABQAAAAAAAAAFAAAAEgAAAFdpa2lwZWRpYS1sb2dvLnN2ZwASAAAAV2lraXBlZGlhLWxvZ28u" ++
    "c3ZnCwAAAGFudGVubmEuanBnAEcAAADYp9mK2YbZvdmQ2YrZhtinIC0tINqP2YjYsSDYsdio2LfZitin2Kog2LPYsdi02KrZ" ++
    "iiDYrNmIINin2YfZhSDYrNmP2LLZiBgAAABOdXZvbGEgYXBwcyBib29rY2FzZS5wbmcAGAAAAE51dm9sYSBhcHBzIGJvb2tj" ++
    "YXNlLnBuZwkAAAB0cmFucy5wbmcACQAAAHRyYW5zLnBuZxYAAABOb2lhIDY0IGFwcHMgeGV5ZXMucG5nABYAAABOb2lhIDY0" ++
    "IGFwcHMgeGV5ZXMucG5n";

test "retained ordinary SD dictionary member proves exact compiled image ownership" {
    const a = std.testing.allocator;
    const decoder = std.base64.standard.Decoder;
    const member = try a.alloc(u8, try decoder.calcSizeForSlice(retained_sd_ordinary_member_base64));
    defer a.free(member);
    try decoder.decode(member, retained_sd_ordinary_member_base64);
    try std.testing.expectEqual(@as(usize, 8799), member.len);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(member, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings("80801c43dfab081b0bd5a08a9ad215b65a46d94f9f510303c12414d659fb1c6e", &hex);

    const view = try enc.blob_format.inspect(member);
    try std.testing.expectEqual(store.Kind.language, view.kind);
    var iterator = view.iterator();
    const record = (try iterator.next()) orelse return error.TestExpectedRecord;
    try std.testing.expect((try iterator.next()) == null);
    var doc = try model.fromRecord(a, .{ .language = .{
        .title = record.title, .payload = record.payload, .metadata = try view.languageMetadata(),
    } });
    defer doc.deinit();
    var selected: ?model.Media = null;
    for (doc.entry.media) |media| {
        if (!std.mem.eql(u8, media.file, "antenna.jpg")) continue;
        try std.testing.expect(selected == null);
        selected = media;
    }
    const image = selected orelse return error.TestExpectedMedia;
    try std.testing.expect(image.kind == .image);
    try std.testing.expectEqual(output.MediaOccurrence.authored, try output.imageMediaOccurrence(doc.entry, image.file));
    try std.testing.expectEqual(output.MediaOccurrence.absent, try output.imageMediaOccurrence(doc.entry, "Antenna.jpg"));
    const catalogue_only: model.Entry = .{ .title = doc.entry.title, .kind = .language, .media = &.{image} };
    try std.testing.expectEqual(output.MediaOccurrence.absent, try output.imageMediaOccurrence(catalogue_only, image.file));
}


test "TUI disclosure01 actual State routes keys only in ordinary entry and preserves pane and section keys" {
    const a = std.testing.allocator;
    var state: State = .{ .a = a, .db = undefined, .label = "test", .theme = .terminal, .color = false, .focus = .entry };
    defer state.disclosures.deinit(a);
    try state.disclosures.observe(a, .{ .path = .{ .section = 9, .block = 3 }, .initially_collapsed = true, .offset = 41 });
    const next: term.Event = .{ .key = .text, .bytes = .{ 'n', 0, 0, 0 }, .len = 1 };
    const toggle: term.Event = .{ .key = .text, .bytes = .{ ' ', 0, 0, 0 }, .len = 1 };
    try std.testing.expect(try state.key(next));
    try std.testing.expect(state.jump_disclosure);
    try std.testing.expect(try state.key(toggle));
    try std.testing.expect(!state.disclosures.closed(.{ .section = 9, .block = 3 }, true));
    // The real dispatch consumes new keys. Existing Tab still cycles panes.
    try std.testing.expect(try state.key(.{ .key = .tab }));
    try std.testing.expectEqual(Focus.search, state.focus);
    try std.testing.expect(!try state.disclosureKey(next));
    state.focus = .matches; try std.testing.expect(!try state.disclosureKey(next));
    state.focus = .entry; state.nav = .learn;
    try std.testing.expect(!try state.disclosureKey(next)); try std.testing.expect(!try state.disclosureKey(toggle));
    state.nav = .search; state.help = true; try std.testing.expect(!try state.disclosureKey(next)); state.help = false;
    var pasted = next; pasted.pasted = true; try std.testing.expect(!try state.disclosureKey(pasted));
    try std.testing.expect(!try state.disclosureKey(.{ .key = .text, .bytes = .{ 'e', 0, 0, 0 }, .len = 1 }));
    state.disclosures.reset();
    try std.testing.expect(!try state.disclosureKey(toggle)); // Existing Space paging remains reachable.
    try std.testing.expect(state.disclosures.focused == null and state.disclosures.visible.items.len == 0);
}


test "TUI body links01 real State panel routes exact internal hits misses and reserved keys" {
    const a = std.testing.allocator;
    const body = [_]model.Block{.{ .kind = .paragraph, .spans = &.{
        .{ .kind = .link, .text = "hit", .target = "Beta" },
        .{ .kind = .link, .text = "miss", .target = "Missing" },
        .{ .kind = .external_link, .text = "external", .target = "https://example.invalid" },
        .{ .kind = .link, .text = "literal", .target = "Beta#literal" },
        .{ .kind = .link, .text = "foreign", .target = "Beta", .language = "it" },
        .{ .kind = .link, .text = "fragment", .target = "Beta", .target_fragment = "part" },
    } }};
    const alpha = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "Alpha", .kind = .citations,
        .sections = &.{.{ .level = 2, .title = "Links", .blocks = &body }} } });
    defer a.free(alpha);
    const beta = try enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = "Beta", .kind = .citations,
        .sections = &.{.{ .level = 2, .title = "Target", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "target body" }} }} }} } });
    defer a.free(beta);
    const bytes = try enc.blob_format.buildAlloc(a, .citations, "", &.{ .{ .title = "Alpha", .payload = alpha }, .{ .title = "Beta", .payload = beta } });
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const path = try std.fmt.allocPrint(a, "{s}/sample", .{root}); defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a }; defer db.file.deinit();
    var reading = ReadingState.init(a); defer reading.deinit();
    try reading.load(std.testing.io, root, "test");
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "test", .theme = .terminal,
        .color = false, .details = true, .screen = .{ .cols = 100, .rows = 40 } };
    defer state.deinit();
    try state.insert("Alpha"); try state.openSelected(); try state.prepare(63);
    try std.testing.expectEqual(@as(usize, 6), state.body_links.items.items.len);
    const panel: term.Event = .{ .key = .text, .bytes = .{ 'l', 0, 0, 0 }, .len = 1 };
    try std.testing.expect(try state.key(panel));
    try std.testing.expect(state.body_links_open and state.body_links.focusedIndex().? == 0);
    var panel_text: std.Io.Writer.Allocating = .init(a); defer panel_text.deinit();
    try state.drawBodyLinks(&panel_text.writer);
    try std.testing.expect(std.mem.indexOf(u8, panel_text.written(), "Link 1 of 6") != null);
    try std.testing.expect(std.mem.indexOf(u8, panel_text.written(), "/leaf:") == null);
    try std.testing.expect(std.mem.indexOf(u8, panel_text.written(), "s0/b0") == null);
    _ = try state.key(.{ .key = .down }); _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("Alpha", state.query[0..state.len]);
    try std.testing.expectEqualStrings("Linked entry is not installed in this dictionary.", state.notice);
    _ = try state.key(.{ .key = .down }); _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("External links are unavailable in this terminal", state.notice);
    _ = try state.key(.{ .key = .down }); _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("Alpha", state.query[0..state.len]); // literal # target was not split
    _ = try state.key(.{ .key = .down }); _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("Alpha", state.query[0..state.len]); // explicit language not silently dropped
    _ = try state.key(.{ .key = .escape });
    try std.testing.expect(!state.body_links_open and state.focus == .entry);
    state.nav = .learn; try std.testing.expect(!try state.bodyLinkKey(panel)); state.nav = .search;
    var pasted = panel; pasted.pasted = true; try std.testing.expect(!try state.bodyLinkKey(pasted));
    _ = try state.key(panel); _ = try state.key(.{ .key = .home });
    _ = try state.key(.{ .key = .tab });
    try std.testing.expect(state.focus == .search and !state.body_links_open);
    state.focus = .entry; _ = try state.key(panel); _ = try state.key(.{ .key = .end });
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("Beta", state.query[0..state.len]);
    try std.testing.expect(state.focus == .entry and !state.body_links_open and state.body_links.focused == null);
    try state.prepare(36);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "target body") != null);
    try std.testing.expect(state.body_links.items.items.len == 0);
}


test "TUI body links01 exact literal selection survives folded search and alias routing" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
    const fixture = arena.allocator();
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(fixture, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const targets = [_][]const u8{ " Beta ", "Beta", "Alias" };
    var source_spans: [targets.len]model.Span = undefined;
    for (&source_spans, targets) |*span, target| span.* = .{ .kind = .link, .text = target, .target = target, .language = "test" };
    const titles = [_][]const u8{ " Beta ", "BETA", "Beta", "Source", "beta" };
    var records: [titles.len]enc.blob_format.RecordInput = undefined;
    for (&records, titles) |*record, title| record.* = .{ .title = title, .payload = try enc.presentation_codec.encodeAlloc(fixture, .{ .entry = .{
        .title = title, .kind = .language, .language = "English", .language_code = "test",
        .sections = &.{.{ .level = 2, .title = "Links", .blocks = &.{.{ .kind = .paragraph,
            .spans = if (std.mem.eql(u8, title, "Source")) &source_spans else &.{.{ .text = "target body" }},
        }} }},
    } }) };
    const metadata = try enc.blob_format.buildLanguageMetadataAlloc(fixture, "test", "English");
    const member = try enc.blob_format.buildAlloc(fixture, .language, metadata, &records);
    const member_path = try store.pathAlloc(fixture, root, .language, "English");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(member_path).?);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = member_path, .data = member });
    const alias_presentation = try enc.presentation_codec.encodeAlloc(fixture, .{ .entry = .{
        .title = "Alias", .kind = .alias, .preamble_spans = &.{.{ .kind = .link, .text = "Beta", .target = "Beta" }},
    } });
    const alias_payload = try enc.alias_codec.encodeAlloc(fixture, .{
        .source_namespace = 0, .source_kind = .language, .source_title = "Alias", .source_key = "Alias",
        .xml_target = "Beta", .target_title = "Beta", .target_namespace = 0, .target_kind = .language,
        .target_key = "Beta", .fragment = "", .presentation = alias_presentation,
    });
    const alias_key = try enc.alias_codec.keyAlloc(fixture, .language, "Alias");
    const alias_member = try enc.blob_format.buildAlloc(fixture, .alias, "", &.{.{ .title = alias_key, .payload = alias_payload }});
    const alias_path = try store.pathAlloc(fixture, root, .alias, "");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = alias_path, .data = alias_member });
    var db = try store.Store.open(std.testing.io, a, root, .language, "English"); defer db.deinit();
    var reading = ReadingState.init(a); defer reading.deinit();
    try reading.load(std.testing.io, root, "English");
    for ([_]bool{ false, true }) |sensitive| for (targets, 0..) |target, occurrence| {
        var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading,
            .label = "English", .theme = .terminal, .color = false, .details = true,
            .case_sensitive = sensitive, .screen = .{ .cols = 100, .rows = 40 } };
        defer state.deinit();
        try state.insert("Source"); try state.openSelected(); try state.prepare(63);
        _ = try state.key(.{ .key = .text, .bytes = .{ 'l', 0, 0, 0 }, .len = 1 });
        for (0..occurrence) |_| _ = try state.key(.{ .key = .down });
        _ = try state.key(.{ .key = .enter });
        const exact = (try db.find(target)).?;
        try std.testing.expectEqualStrings(target, state.query[0..state.len]);
        try std.testing.expectEqual(exact, state.recordIndex(state.selected));
        try std.testing.expectEqualStrings(target, try db.titleAt(state.recordIndex(state.selected)));
        if (!sensitive) {
            _ = try state.searchStep(db.count());
            try std.testing.expectEqual(exact, state.recordIndex(state.selected));
            try std.testing.expectEqual(exact, state.exact_title_index.?);
        }
        try state.prepare(36);
        try std.testing.expect(std.mem.indexOf(u8, state.text, "target body") != null);
        try std.testing.expect(!state.body_links_open and state.body_links.focused == null);
        if (std.mem.eql(u8, target, "Alias")) {
            var raw = try db.recordAlloc(a, exact); defer raw.deinit();
            var doc = try model.fromRecord(a, raw.record); defer doc.deinit();
            try std.testing.expectEqualStrings("Beta", doc.entry.title);
            try std.testing.expectEqualStrings("Alias", doc.entry.redirect.?.source_title);
            try std.testing.expect(doc.entry.redirect.?.followed);
        }
    };
}


const HeadingFragmentTest = struct {
    fn key(state: *State, byte: u8) !void {
        _ = try state.key(.{ .key = .text, .bytes = .{ byte, 0, 0, 0 }, .len = 1 });
    }
    fn follow(state: *State, occurrence: usize, width: usize) !void {
        try key(state, 'l');
        _ = try state.key(.{ .key = .home });
        for (0..occurrence) |_| _ = try state.key(.{ .key = .down });
        _ = try state.key(.{ .key = .enter });
        try std.testing.expect(!state.body_links_open);
        try state.prepare(width);
        try std.testing.expect(state.pending_heading == null);
    }
    fn sectionRow(state: *const State) usize {
        if (state.row_origins.len != 0)
            return @min(output.flowRowForOffset(state.row_origins, state.section_offset), state.rows.len -| state.bodyHeight());
        var result: usize = 0;
        for (state.rows, 0..) |row, i| {
            const offset = @intFromPtr(row.bytes.ptr) - @intFromPtr(state.text.ptr);
            if (offset > state.section_offset) break;
            result = @min(i, state.rows.len -| state.bodyHeight());
        }
        return result;
    }
    fn payload(a: std.mem.Allocator, title: []const u8) ![]u8 {
        const spans = [_]model.Span{
            .{ .kind = .link, .text = "primary", .target = "", .target_fragment = "Target_名前" },
            .{ .kind = .link, .text = "fallback", .target = "", .target_fragment = "Target_.E5.90.8D.E5.89.8D" },
            .{ .kind = .link, .text = "authored", .target = "Alpha", .target_fragment = "toc" },
            .{ .kind = .link, .text = "sibling missing", .target = "", .target_fragment = "sibling-only" },
            .{ .kind = .link, .text = "filtered title", .target = "", .target_fragment = "Hidden" },
            .{ .kind = .link, .text = "top", .target = "", .target_fragment = "" },
            .{ .kind = .link, .text = "cross", .target = "Beta", .target_fragment = "Target_名前" },
            .{ .kind = .link, .text = "cross missing", .target = "Alpha", .target_fragment = "sibling-only" },
        };
        const lines = "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n" ++ "SCROLL_LINE 012345678901234567890123456789\n";
        return enc.presentation_codec.encodeAlloc(a, .{ .entry = .{
            .title = title, .kind = .citations, .sections = &.{
                .{ .level = 2, .title = "Hidden", .blocks = &.{} },
                .{ .level = 2, .title = "Intro", .anchor = "intro", .blocks = &.{
                    .{ .kind = .paragraph, .spans = &spans },
                    .{ .kind = .table, .table = .{ .rows = &.{
                        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_ONE" }} }} },
                        .{ .cells = &.{.{ .spans = &.{.{ .text = "FLOAT_TWO" }} }} },
                    }, .geometry = .{ .width = .{ .unit = .px, .value = 250 } },
                        .style = .{ .float_side = .right } } },
                    .{ .kind = .paragraph, .spans = &.{.{ .text = lines }} },
                } },
                .{ .level = 2, .title = "Target", .anchor = "Target_名前",
                    .anchor_fallback = "Target_.E5.90.8D.E5.89.8D", .heading_content_destination = "toc",
                    .blocks = &.{
                        .{ .kind = .heading, .level = 2, .anchor = "Target_名前",
                            .anchor_fallback = "Target_.E5.90.8D.E5.89.8D",
                            .spans = &.{ .{ .text = "Target" }, .{ .kind = .line_break, .text = "\n" } } },
                        .{ .kind = .paragraph, .spans = &.{.{ .text = "TARGET_BODY" }} },
                    } },
                .{ .level = 2, .title = "Tail", .anchor = "tail",
                    .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = lines }} }} },
            },
        } });
    }
    fn write(a: std.mem.Allocator, root: []const u8) ![]const u8 {
        const alpha = try payload(a, "Alpha"); defer a.free(alpha);
        const beta = try payload(a, "Beta"); defer a.free(beta);
        const bytes = try enc.blob_format.buildAlloc(a, .citations, "", &.{
            .{ .title = "Alpha", .payload = alpha }, .{ .title = "Beta", .payload = beta },
        });
        defer a.free(bytes);
        const path = try store.pathAlloc(a, root, .citations, "");
        errdefer a.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
        return path;
    }
};

test "TUI heading fragments follow keyboard primary fallback authored cross entry and missing IDs" {
    const a = std.testing.allocator;
    const F = HeadingFragmentTest;
    var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}); defer a.free(root);
    const path = try F.write(a, root); defer a.free(path);
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a); defer reading.deinit();
    try reading.load(std.testing.io, root, "test");
    reading.data.history_limit = 0;
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading,
        .label = "test", .theme = .terminal, .color = false, .details = true,
        .screen = .{ .cols = 56, .rows = 18 } };
    defer state.deinit();
    try state.insert("Alpha"); try state.openSelected(); try state.prepare(52);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, state.section_indices.items);
    try std.testing.expect(state.row_origins.len != 0);
    try state.disclosures.toggled.append(a, .{ .section = 1, .block = 0 });
    for (0..3) |occurrence| {
        try F.follow(&state, occurrence, 52);
        try std.testing.expectEqual(@as(usize, 1), state.section);
        try std.testing.expectEqual(F.sectionRow(&state), state.scroll);
        try std.testing.expect(state.scroll > 0 and state.notice.len == 0);
        try std.testing.expectEqual(@as(usize, 1), state.disclosures.toggled.items.len);
        try F.key(&state, '['); try state.prepare(52);
        try std.testing.expectEqual(@as(usize, 0), state.section);
    }
    for ([_]usize{ 3, 4 }) |occurrence| {
        state.scroll = 2;
        try F.follow(&state, occurrence, 52);
        try std.testing.expectEqualStrings("Heading is not present in this entry.", state.notice);
        try std.testing.expectEqual(@as(usize, 0), state.section);
        try std.testing.expectEqual(@as(usize, 2), state.scroll);
    }
    // Explicit empty fragment goes to the top without manufacturing an ID.
    state.scroll = 3;
    try F.follow(&state, 5, 52);
    try std.testing.expectEqual(@as(usize, 0), state.scroll);
    try std.testing.expectEqualStrings("", state.notice);
    // Pending fragment survives the source link arena reset and target decoding.
    try F.follow(&state, 6, 52);
    try std.testing.expectEqualStrings("Beta", state.query[0..state.len]);
    try std.testing.expectEqual(@as(usize, 1), state.section);
    try std.testing.expectEqual(F.sectionRow(&state), state.scroll);
    try std.testing.expectEqual(@as(usize, 0), state.disclosures.toggled.items.len);
    // Resize and scrolling remain normal controls, with no stale pending jump.
    _ = try state.key(.{ .key = .page_down }); const moved = state.scroll;
    try state.prepare(52); try std.testing.expectEqual(moved, state.scroll);
    state.screen = .{ .cols = 40, .rows = 18 }; try state.prepare(36);
    try std.testing.expectEqual(@min(moved, state.rows.len -| state.bodyHeight()), state.scroll);
    try F.key(&state, '['); try state.prepare(36);
    try F.follow(&state, 0, 36);
    try std.testing.expectEqual(F.sectionRow(&state), state.scroll);
    try F.key(&state, 'e'); try state.prepare(36);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "TARGET_BODY") == null);
    try F.key(&state, 'e'); try state.prepare(36);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "TARGET_BODY") != null);
    try F.key(&state, '['); try state.prepare(36);
    try F.follow(&state, 7, 36);
    try std.testing.expectEqualStrings("Alpha", state.query[0..state.len]);
    try std.testing.expectEqualStrings("Heading is not present in this entry.", state.notice);
    // Changing the search before a pending jump is prepared releases its ownership.
    try F.key(&state, 'l'); _ = try state.key(.{ .key = .home }); _ = try state.key(.{ .key = .enter });
    try std.testing.expect(state.pending_heading != null);
    try state.navigate(.search);
    try std.testing.expect(state.pending_heading == null);
}

test "TUI heading fragments retained Zhuang author owner and absent sibling IDs" {
    const a = std.testing.allocator;
    const F = HeadingFragmentTest;
    const Row = struct { title: []const u8, code: []const u8, payload_b64: []const u8 };
    const Packet = struct { payloads: []const Row };
    const packet = try std.json.parseFromSlice(Packet, a, @embedFile("za-heading-fragments-payloads.json"),
        .{ .ignore_unknown_fields = true }); defer packet.deinit();
    const generated = [_][]const u8{ "Vahcuengh_(za)", "Fazyij_(fr)", "Yinghyij_(en)", "Dutch_(nl)" };
    try std.testing.expectEqual(@as(usize, 4), packet.value.payloads.len);
    for (packet.value.payloads, generated, 0..) |row, primary, which| {
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const fixture = arena.allocator();
        const raw = try fixture.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(row.payload_b64));
        try std.base64.standard.Decoder.decode(raw, row.payload_b64);
        const source = try enc.presentation_codec.encodeAlloc(fixture, .{ .entry = .{
            .title = "ZZ links", .kind = .language, .language = row.code, .language_code = row.code,
            .sections = &.{.{ .level = 2, .title = "Links", .blocks = &.{.{ .kind = .paragraph, .spans = &.{
                .{ .kind = .link, .text = "generated", .target = row.title, .target_fragment = primary },
                .{ .kind = .link, .text = "author", .target = row.title, .target_fragment = "toc" },
            } }} }},
        } });
        const metadata = try enc.blob_format.buildLanguageMetadataAlloc(fixture, row.code, row.code);
        const bytes = try enc.blob_format.buildAlloc(fixture, .language, metadata, &.{
            .{ .title = row.title, .payload = raw }, .{ .title = "ZZ links", .payload = source },
        });
        var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
        const root = try std.fmt.allocPrint(fixture, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        const path = try std.fmt.allocPrint(fixture, "{s}/sample", .{root});
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
        var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
        defer db.file.deinit();
        var reading = ReadingState.init(a); defer reading.deinit();
        try reading.load(std.testing.io, root, row.code); reading.data.history_limit = 0;
        for (0..2) |occurrence| {
            var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading,
                .label = row.code, .theme = .terminal, .color = false, .details = true,
                .screen = .{ .cols = 40, .rows = 16 } };
            defer state.deinit();
            try state.insert("ZZ links"); try state.openSelected(); try state.prepare(36);
            try F.follow(&state, occurrence, 36);
            try std.testing.expectEqualStrings(row.title, state.query[0..state.len]);
            if (occurrence == 1 and which >= 2) {
                try std.testing.expectEqualStrings("Heading is not present in this entry.", state.notice);
            } else {
                try std.testing.expectEqualStrings("", state.notice);
                try std.testing.expectEqual(F.sectionRow(&state), state.scroll);
                var record = try db.recordAlloc(a, state.recordIndex(state.selected)); defer record.deinit();
                var doc = (try state.decodeEntry(&record)) orelse return error.TestUnexpectedResult; defer doc.deinit();
                const section = doc.entry.sections[state.section_indices.items[state.section]];
                try std.testing.expectEqualStrings(primary, section.anchor);
                if (occurrence == 1) try std.testing.expectEqualStrings("toc", section.heading_content_destination);
            }
        }
    }
}

test "TUI heading fragments marked normal CLI fixture" {
    const a = std.testing.allocator;
    const root = ".zig-cache/heading-fragment-fixture";
    const path = try HeadingFragmentTest.write(a, root); defer a.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = root ++ "/.reader-fixture",
        .data = "synthetic terminal heading-fragment keyboard fixture\n" });
}

// Synthetic compiled fixtures below retain Babi p4341/r35635's exact label
// and target, not its complete article or a new Writer/Worker observation.
// Receipt: .tmp/completion-council/S4-web/receipts/ha-babi-original-isbn.json
// SHA256 467fe370b01870fb250711e371222843adcd18bc2dd53ae401f0be6117ee5c05
const BabiBookSourceControls = struct {
    const target = "Special:BookSources/9789781601157";
    const external = "External links are unavailable in this terminal";
    const unavailable = "The source edition for this link is unavailable.";
    const invalid = "Installed edition metadata is invalid or conflicting.";
    const complete_ha = "{\"edition\":\"hawiktionary\",\"date\":\"20261001\"}";
    const Row = struct {
        target: []const u8 = BabiBookSourceControls.target,
        fragment: ?[]const u8 = null,
        marker: ?[]const u8 = null,
        complete: ?[]const u8 = null,
        empty_root: bool = false,
        expected_notice: ?[]const u8 = null,
    };

    fn exercise(row: Row) !void {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var arena = std.heap.ArenaAllocator.init(a); defer arena.deinit();
        const f = arena.allocator();
        var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();
        const root = try std.fmt.allocPrint(f, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        if (row.marker) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = ".desktop-edition", .data = bytes });
        if (row.complete) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = "complete.json", .data = bytes });
        const title = "Babi route control";
        const payload = try enc.presentation_codec.encodeAlloc(f, .{ .entry = .{
            .title = title, .kind = .language, .language = "English", .language_code = "en",
            .sections = &.{.{ .level = 2, .title = "English", .blocks = &.{.{
                .kind = .paragraph, .spans = &.{.{
                    .kind = .link, .text = "ISBN 9789781601157",
                    .target = row.target, .target_fragment = row.fragment,
                }},
            }} }},
        } });
        const collision = try enc.presentation_codec.encodeAlloc(f, .{ .entry = .{
            .title = row.target, .kind = .language, .language = "English", .language_code = "en",
            .sections = &.{.{ .level = 2, .title = "English", .blocks = &.{.{
                .kind = .paragraph, .spans = &.{.{ .text = "LOCAL COLLISION" }},
            }} }},
        } });
        const metadata = try enc.blob_format.buildLanguageMetadataAlloc(f, "en", "English");
        const bytes = try enc.blob_format.buildAlloc(f, .language, metadata, &.{
            .{ .title = title, .payload = payload }, .{ .title = row.target, .payload = collision },
        });
        const path = try std.fs.path.join(f, &.{ root, "sample" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        // Borrow root; only the opened File is owned by this test Store.
        var db: store.Store = .{
            .file = try @import("blob_storage").File.open(io, a, path),
            .allocator = a, .root = if (row.empty_root) "" else root,
        };
        defer db.file.deinit();
        try std.testing.expect((try db.find(row.target)) != null);
        var reading = ReadingState.init(a);
        defer reading.deinit();
        var state: State = .{
            .io = io, .a = a, .db = &db, .reading = &reading, .label = "English",
            .theme = .terminal, .color = false, .details = true,
            .screen = .{ .cols = 100, .rows = 40 },
        };
        defer state.deinit();
        try state.insert(title); try state.openSelected(); try state.prepare(63);
        try std.testing.expectEqual(@as(usize, 1), state.body_links.items.items.len);
        const panel: term.Event = .{ .key = .text, .bytes = .{ 'l', 0, 0, 0 }, .len = 1 };
        try std.testing.expect(try state.key(panel));
        const before = state.body_links.current().?;
        try std.testing.expectEqualStrings(row.target, before.target);
        try std.testing.expectEqualDeep(row.fragment, before.fragment);
        const text = try f.dupe(u8, state.text);
        const selected = state.selected;
        const scroll = state.scroll;
        const cursor = state.cursor;
        const loaded = state.loaded;
        try std.testing.expect(try state.key(.{ .key = .enter }));
        if (row.expected_notice) |notice| {
            // The collision exists: remaining on the source proves no local
            // navigation. Source ordering places this branch before db.find.
            try std.testing.expectEqualStrings(notice, state.notice);
            try std.testing.expectEqualStrings(title, state.query[0..state.len]);
            try std.testing.expectEqualStrings(text, state.text);
            try std.testing.expectEqual(selected, state.selected);
            try std.testing.expectEqual(scroll, state.scroll);
            try std.testing.expectEqual(cursor, state.cursor);
            try std.testing.expectEqual(loaded, state.loaded);
            try std.testing.expect(state.focus == .entry and state.body_links_open);
            try std.testing.expect(state.pending_heading == null);
            const after = state.body_links.current().?;
            try std.testing.expect(@import("body_links.zig").Identity.equal(before.id, after.id));
            try std.testing.expectEqualStrings(before.label, after.label);
            try std.testing.expectEqualStrings(row.target, after.target);
            try std.testing.expectEqualDeep(row.fragment, after.fragment);
        } else {
            // Excluded spellings/fragments must still reach the real local
            // collision, even while installed edition metadata is invalid.
            try std.testing.expectEqualStrings(row.target, state.query[0..state.len]);
            try std.testing.expect(!state.body_links_open);
            if (row.fragment) |fragment| {
                try std.testing.expect(state.pending_heading != null);
                try std.testing.expectEqualStrings(fragment, state.pending_heading.?.fragment);
            } else try std.testing.expect(state.pending_heading == null);
            try state.prepare(63);
            try std.testing.expect(std.mem.indexOf(u8, state.text, "LOCAL COLLISION") != null);
        }
        try std.testing.expect(state.media_job.kind() == null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".dict-media", .{}));
    }
};

test "TUI Babi source01 exact target uses installed edition before local collision" {
    const F = BabiBookSourceControls;
    const long_marker: [257]u8 = @splat('x');
    for ([_]F.Row{
        .{ .marker = "hawiktionary-20261001\n", .expected_notice = F.external },
        .{ .marker = "hawiktionary-20261001\n", .fragment = "", .expected_notice = F.external },
        .{ .complete = F.complete_ha, .expected_notice = F.external },
        .{ .marker = "hawiktionary-20261001\n", .complete = F.complete_ha, .expected_notice = F.external },
        .{ .expected_notice = F.unavailable },
        .{ .marker = "hawiktionary-20261001\n", .empty_root = true, .expected_notice = F.unavailable },
        .{ .marker = "invalid", .expected_notice = F.invalid },
        .{ .marker = "hawiktionary-20260230", .expected_notice = F.invalid },
        .{ .marker = &long_marker, .expected_notice = F.invalid },
        .{ .complete = "{", .expected_notice = F.invalid },
        .{ .marker = "hawiktionary-20261001\n", .complete = "{\"edition\":\"enwiktionary\",\"date\":\"20261001\"}", .expected_notice = F.invalid },
        .{ .marker = "invalid", .complete = F.complete_ha, .expected_notice = F.invalid },
    }) |row| try F.exercise(row);
}

test "TUI Babi source01 ISBN shape case and fragments preserve ordinary routing" {
    const F = BabiBookSourceControls;
    // The same existing Qt/Android grammar; these are synthetic positives.
    for ([_][]const u8{
        "Special:BookSources/123456789X",
        "Special:BookSources/0000000000",
        "Special:BookSources/9780306406157",
        "Special:BookSources/979123456789X",
    }) |target| try F.exercise(.{
        .target = target, .marker = "hawiktionary-20261001", .expected_notice = F.external,
    });
    for ([_][]const u8{
        "Special:Booksources/9789781601157",
        "Special:booksources/9789781601157",
        "special:BookSources/9789781601157",
        "Special:BOOKSOURCES/9789781601157",
        "Special:BookSources/",
        "Special:BookSources/not-an-isbn",
        "Special:BookSources/123456789",
        "Special:BookSources/12345678901",
        "Special:BookSources/123456789x",
        "Special:BookSources/9779781601157",
        "Special:BookSources/978978160115x",
        "Special:BookSources/978-9781601157",
        "Special:BookSources/9789781601157#Noun",
        "Special:BookSources/9789781601157?x=1",
        "Special:BookSources/9789781601157/extra",
        "Special:BookSources/%39%37%38%39%37%38%31%36%30%31%31%35%37",
        "Special:BookSources/٩٧٨٩٧٨١٦٠١١٥٧",
    }) |target| try F.exercise(.{ .target = target, .marker = "invalid" });
    try F.exercise(.{ .fragment = "Noun", .marker = "invalid" });
    try F.exercise(.{ .target = F.target ++ "#literal", .fragment = "", .marker = "invalid" });
}

test "terminal form activation uses TI physical homepage and keyboard edition contracts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const title = "መበገሲ ገጽ";
    const label = "ገጽ ፍጠር";
    const meta = try enc.blob_format.buildLanguageMetadataAlloc(a, "", "Unclassified");
    defer a.free(meta);
    const bytes = try enc.blob_format.buildAlloc(a, .language, meta,
        &.{.{ .title = title, .payload = @embedFile("ti-home-109.dpr") }});
    defer a.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{root, "sample"});
    defer a.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample", .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = ".desktop-edition", .data = "tiwiktionary-20261001\n" });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(io, a, path), .allocator = a, .root = root };
    defer db.file.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    var state: State = .{ .io = io, .a = a, .db = &db, .reading = &reading, .label = "Unclassified",
        .theme = .terminal, .color = false, .details = true, .screen = .{ .cols = 64, .rows = 32 } };
    defer state.deinit();
    try state.insert(title);
    try state.openSelected();
    try state.prepare(58);
    var count: usize = 0;
    for (state.body_links.items.items) |item| if (item.action == .create_page) {
        count += 1;
        try std.testing.expectEqualStrings(label, item.label);
        try std.testing.expect(item.id.path.section == 0 and item.id.path.block == 3 and item.id.span == 0);
    };
    try std.testing.expectEqual(@as(usize, 1), count);
    _ = try state.key(.{ .key = .text, .bytes = .{ 'l', 0, 0, 0 }, .len = 1 });
    for (0..state.body_links.items.items.len) |_| {
        if (state.body_links.current().?.action == .create_page) break;
        _ = try state.key(.{ .key = .down });
    }
    _ = try state.key(.{ .key = .enter });
    try std.testing.expect(state.form_editor != null);
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("Enter a page title.", state.notice);
    // Pasted shortcuts, Unicode and query separators belong to the field.
    var input: term.Input = .{};
    for ("\x1b[200~q 名+&\x1b[201~") |byte| if (input.feed(byte)) |event| {
        try std.testing.expect(try state.key(event));
    };
    _ = try state.key(.{ .key = .end });
    _ = try state.key(.{ .key = .backspace });
    _ = try state.key(.{ .key = .text, .bytes = .{ '#', 0, 0, 0 }, .len = 1 });
    state.screen.cols = 120;
    var frame: std.Io.Writer.Allocating = .init(a);
    defer frame.deinit();
    try state.drawBodyLinks(&frame.writer);
    try std.testing.expect(std.mem.indexOf(u8, frame.written(), "q 名+#") != null);
    _ = try state.key(.{ .key = .tab });
    try std.testing.expect(state.form_editor.?.button_focused);
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("External links are unavailable in this terminal", state.notice);
    try std.testing.expectEqualStrings("https://ti.wiktionary.org/w/index.php?action=edit&title=q+%E5%90%8D%2B%23&create=%E1%8C%88%E1%8C%BD+%E1%8D%8D%E1%8C%A0%E1%88%AD",
        state.form_editor.?.submitted.?);
    try std.testing.expectEqualStrings(title, state.query[0..state.len]);
    try tmp.dir.writeFile(io, .{ .sub_path = ".desktop-edition", .data = "enwiktionary-20261001\n" });
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("The page creation action belongs to another edition.", state.notice);
    try std.testing.expect(state.form_editor.?.submitted == null);
    _ = try state.key(.{ .key = .escape });
    try std.testing.expect(state.form_editor == null and state.body_links_open and state.body_links.current().?.action == .create_page);
    _ = try state.key(.{ .key = .end });
    try std.testing.expectEqualStrings("https://km.wiktionary.org/wiki/", state.body_links.current().?.target);
    _ = try state.key(.{ .key = .enter });
    try std.testing.expectEqualStrings("External links are unavailable in this terminal", state.notice);
}

const GvSymbolActionsTest = struct {
    const notice = "[grouped link hit regions unavailable; preserving semantic text and targets]\n";

    fn spans(a: std.mem.Allocator, symbol: []const u8, letters: []const u8, marker: []const u8, grouped: bool, adjacent: bool) ![]model.Span {
        var result: std.ArrayList(model.Span) = .empty;
        try result.append(a, .{ .text = marker });
        for (letters, 0..) |letter, i| {
            if (i != 0 and !adjacent) try result.append(a, .{ .text = ", " });
            const left = try a.dupe(u8, &.{letter});
            const destination = try std.mem.concat(a, u8, &.{ left, symbol });
            if (grouped) {
                const children = try a.dupe(model.Span, &.{
                    .{ .text = left, .italic = true },
                    .{ .text = symbol, .subscript = true },
                });
                const group = try a.create(enc.presentation_types.InlineActionGroup(model.Span));
                group.* = .{ .spans = children };
                try result.append(a, .{ .kind = .link, .target = destination, .inline_action_group = group });
            } else {
                try result.append(a, .{ .kind = .link, .target = destination, .text = left, .italic = true });
                try result.append(a, .{ .kind = .link, .target = destination, .text = symbol, .subscript = true });
            }
        }
        return result.toOwnedSlice(a);
    }

    fn entry(a: std.mem.Allocator, title: []const u8, values: []const model.Span) !model.Entry {
        const blocks = try a.dupe(model.Block, &.{.{ .kind = .indent, .depth = 2, .list_path = "::", .spans = values }});
        return .{ .title = title, .kind = .citations, .sections = try a.dupe(model.Section, &.{
            .{ .level = 2, .title = "Focklyn fraueaghey veih", .blocks = blocks },
        }) };
    }
};

test "GV symbol terminal groups keep one action per authenticated solar and earth link" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Authenticated p3659/r13975 and p3663/r13955. The encoder's producer
    // regression binds the source line. This fixture begins at the typed wire.
    const cases = [_]struct { symbol: []const u8, letters: []const u8, marker: []const u8, text: []const u8 }{
        .{ .symbol = "☉", .letters = "LMR", .marker = "[1]: ", .text = "L_☉, M_☉, R_☉" },
        .{ .symbol = "🜨", .letters = "MR", .marker = "[2]: ", .text = "M_🜨, R_🜨" },
    };
    for (cases) |fixture| {
        const grouped = try GvSymbolActionsTest.spans(a, fixture.symbol, fixture.letters, fixture.marker, true, false);
        const legacy = try GvSymbolActionsTest.spans(a, fixture.symbol, fixture.letters, fixture.marker, false, false);
        const wrapped = try GvSymbolActionsTest.entry(a, fixture.symbol, grouped);
        const split = try GvSymbolActionsTest.entry(a, fixture.symbol, legacy);
        const wire = try enc.presentation_codec.encodeAlloc(a, .{ .entry = wrapped });
        const decoded = try enc.presentation_codec.decodeAlloc(a, wire, fixture.symbol, .citations, null);
        var cli: std.Io.Writer.Allocating = .init(a);
        try output.entryTextWithDetails(&cli.writer, decoded.entry, false, true);
        try std.testing.expect(std.mem.indexOf(u8, cli.written(), fixture.text) != null);
        var old_cli: std.Io.Writer.Allocating = .init(a);
        try output.entryTextWithDetails(&old_cli.writer, split, false, true);
        const body_line = try std.mem.concat(a, u8, &.{ "\n    ", fixture.marker, fixture.text, "\n" });
        const line_at = std.mem.indexOf(u8, old_cli.written(), body_line) orelse return error.TestUnexpectedResult;
        const line_start = line_at + 1;
        const expected_cli = try std.mem.concat(a, u8, &.{
            old_cli.written()[0..line_start], GvSymbolActionsTest.notice, old_cli.written()[line_start..],
        });
        try std.testing.expectEqualStrings(expected_cli, cli.written());

        var links: output.BodyLinkState = .{};
        defer links.deinit();
        var controls: @import("disclosure_state.zig").State = .{};
        defer controls.deinit(a);
        const path: @import("disclosure_state.zig").Path = .{ .section = 0, .block = 0 };
        links.begin(a);
        try links.collectBlock(decoded.entry.sections[0].blocks[0], path, &controls);
        links.end();
        try std.testing.expectEqual(fixture.letters.len, links.items.items.len);
        for (links.items.items, 0..) |item, i| {
            const destination = try std.mem.concat(a, u8, &.{ fixture.letters[i..][0..1], fixture.symbol });
            try std.testing.expectEqualStrings(destination, item.target);
            try std.testing.expectEqualStrings(destination, item.label);
            try std.testing.expect(item.action == .internal and item.id.leaf == 0);
        }
        // A consumer must not deduplicate independent old-wire link records.
        links.begin(a);
        try links.collectBlock(split.sections[0].blocks[0], path, &controls);
        links.end();
        try std.testing.expectEqual(2 * fixture.letters.len, links.items.items.len);
    }
}

test "GV symbol terminal groups keep adjacent equal targets independently selectable" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const fixture = arena.allocator();
    const source = try GvSymbolActionsTest.spans(fixture, "☉", "MML", "", true, true);
    const sun = try enc.presentation_codec.encodeAlloc(fixture, .{
        .entry = try GvSymbolActionsTest.entry(fixture, "☉", source),
    });
    const installed = try enc.presentation_codec.encodeAlloc(fixture, .{ .entry = .{
        .title = "M☉", .kind = .citations,
        .sections = &.{.{ .level = 2, .title = "Target", .blocks = &.{.{ .kind = .paragraph, .spans = &.{.{ .text = "installed target" }} }} }},
    } });
    const bytes = try enc.blob_format.buildAlloc(fixture, .citations, "", &.{
        .{ .title = "M☉", .payload = installed }, .{ .title = "☉", .payload = sun },
    });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(fixture, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = try std.fmt.allocPrint(fixture, "{s}/sample", .{root});
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var db: store.Store = .{ .file = try @import("blob_storage").File.open(std.testing.io, a, path), .allocator = a };
    defer db.file.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    try reading.load(std.testing.io, root, "test");
    var state: State = .{ .io = std.testing.io, .a = a, .db = &db, .reading = &reading, .label = "test", .theme = .terminal,
        .color = false, .details = true, .screen = .{ .cols = 100, .rows = 40 } };
    defer state.deinit();
    try state.insert("☉");
    try state.openSelected();
    try state.prepare(63);
    const grouped_line = "\n" ++ GvSymbolActionsTest.notice ++ "    M_☉M_☉L_☉\n";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, state.text, grouped_line));
    try std.testing.expectEqual(@as(usize, 3), state.body_links.items.items.len);
    const panel: term.Event = .{ .key = .text, .bytes = .{ 'l', 0, 0, 0 }, .len = 1 };
    try std.testing.expect(try state.key(panel));
    const first = state.body_links.current().?;
    try std.testing.expectEqualStrings("M☉", first.label);
    try std.testing.expect(try state.key(.{ .key = .down }));
    const second = state.body_links.current().?;
    try std.testing.expectEqualStrings(first.target, second.target);
    try std.testing.expect(!body_actions.Identity.equal(first.id, second.id));
    try state.prepare(47);
    try std.testing.expect(body_actions.Identity.equal(second.id, state.body_links.current().?.id));
    var panel_text: std.Io.Writer.Allocating = .init(a);
    defer panel_text.deinit();
    try state.drawBodyLinks(&panel_text.writer);
    try std.testing.expect(std.mem.indexOf(u8, panel_text.written(), "Link 2 of 3") != null);
    try std.testing.expect(try state.key(.{ .key = .end }));
    try std.testing.expectEqualStrings("L☉", state.body_links.current().?.target);
    try std.testing.expect(try state.key(.{ .key = .enter }));
    try std.testing.expectEqualStrings("Linked entry is not installed in this dictionary.", state.notice);
    try std.testing.expectEqualStrings("☉", state.query[0..state.len]);
    try std.testing.expect(try state.key(.{ .key = .up }));
    try std.testing.expect(body_actions.Identity.equal(second.id, state.body_links.current().?.id));
    try std.testing.expect(try state.key(.{ .key = .enter }));
    try std.testing.expectEqualStrings("M☉", state.query[0..state.len]);
    try std.testing.expect(!state.body_links_open);
    try state.prepare(63);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "installed target") != null);
}

test "TUI Manx English definition link opens the installed Gaelg heading" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const f = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(f, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const manifest = try std.fs.path.join(f, &.{ root, store.catalog.manifest_filename });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest, .data = "heading\nEnglish\nGaelg\nListed\n" });
    const manx = @embedFile("testdata/manx-heading-link/gv.dpr");
    for ([_][]const u8{ "English", "Gaelg", "Listed" }, [_][]const u8{ "en", "gv", "xx" },
        [_][]const u8{ @embedFile("testdata/manx-heading-link/en.dpr"), manx, manx }) |name, code, payload_bytes| {
        const meta = try enc.blob_format.buildLanguageMetadataAlloc(f, code, name);
        const bytes = try enc.blob_format.buildAlloc(f, .language, meta, &.{.{ .title = "my", .payload = payload_bytes }});
        const path = try store.pathAlloc(f, root, .language, name);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    }
    var db = try store.Store.open(io, a, root, .language, "English");
    defer db.deinit();
    var reading = ReadingState.init(a);
    defer reading.deinit();
    var state: State = .{ .io = io, .a = a, .db = &db, .label = "English", .reading = &reading,
        .theme = .terminal, .color = false, .details = true, .screen = .{ .cols = 80, .rows = 30 } };
    defer state.deinit();
    try state.insert("my");
    try state.openSelected();
    try state.prepare(51);
    const index = (try db.find("my")).?;
    try std.testing.expect(try state.openLinkedLanguage("my", "Baarle", index) == null);
    try std.testing.expect(try state.openLinkedLanguage("my", "Listed", index) == null);
    try std.testing.expect(try state.openLinkedLanguage("absent", "Gaelg", null) == null);
    try std.testing.expectEqualStrings("English", db.heading().?);
    if (state.body_links.items.items.len == 0) {
        try HeadingFragmentTest.key(&state, ']');
        try state.prepare(51);
    }
    try std.testing.expectEqual(@as(usize, 2), state.body_links.items.items.len);
    try std.testing.expectEqualStrings("my#Gaelg", state.body_links.items.items[0].target);
    try std.testing.expect(state.body_links.items.items[0].fragment == null);
    try std.testing.expectEqualStrings("aym", state.body_links.items.items[1].target);
    try std.testing.expect(state.body_links.items.items[1].fragment == null);
    try HeadingFragmentTest.follow(&state, 0, 51);
    try std.testing.expectEqualStrings("Gaelg", db.heading().?);
    try std.testing.expectEqualStrings("my", try db.titleAt(state.recordIndex(state.selected)));
    try std.testing.expectEqual(@as(usize, 0), state.section);
    try std.testing.expectEqualStrings("", state.notice);
    try std.testing.expect(std.mem.indexOf(u8, state.text, "aym") == null);
}

const PlainEditionLinkTest = struct {
    fn writeMember(a: std.mem.Allocator, root: []const u8, heading: []const u8, code: []const u8, rows: []const enc.blob_format.RecordInput) !void {
        const meta = try enc.blob_format.buildLanguageMetadataAlloc(a, code, heading);
        const bytes = try enc.blob_format.buildAlloc(a, .language, meta, rows);
        const path = try store.pathAlloc(a, root, .language, heading);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    fn payload(a: std.mem.Allocator, title: []const u8, heading: []const u8, code: []const u8, spans: []const model.Span) ![]const u8 {
        return enc.presentation_codec.encodeAlloc(a, .{ .entry = .{ .title = title, .kind = .language,
            .language = heading, .language_code = code, .sections = &.{.{ .title = heading, .level = 2,
                .blocks = &.{.{ .kind = .definition, .depth = 1, .spans = spans }} }} } });
    }

    const Outcome = enum { local, sibling, ambiguous, missing, other_language, external, unavailable, unknown };
    const Case = struct { origin: []const u8, source: []const u8, target: []const u8, item: usize = 0, outcome: Outcome, choice: enum { open, library, changed_scope, paste } = .open };

    fn follow(root: []const u8, c: Case) !void {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var db = try store.Store.open(io, a, root, .language, c.origin);
        defer db.deinit();
        const origin_label = try db.labelAlloc(a);
        defer a.free(origin_label);
        var reading = ReadingState.init(a);
        defer reading.deinit();
        try reading.load(io, root, origin_label);
        var state: State = .{ .io = io, .a = a, .db = &db, .label = origin_label, .reading = &reading,
            .theme = .terminal, .color = false, .details = true, .screen = .{ .cols = 100, .rows = 30 } };
        defer state.deinit();
        try state.insert(c.source);
        try state.openSelected();
        try state.prepare(63);
        if (state.body_links.items.items.len == 0) {
            try HeadingFragmentTest.key(&state, ']');
            try state.prepare(63);
        }
        try HeadingFragmentTest.key(&state, 'l');
        _ = try state.key(.{ .key = .home });
        for (0..c.item) |_| _ = try state.key(.{ .key = .down });
        try std.testing.expectEqualStrings(c.target, state.body_links.current().?.target);
        _ = try state.key(.{ .key = .enter });
        switch (c.outcome) {
            .local, .sibling => {
                const owner = if (c.outcome == .local) c.origin else "Gaelg";
                try std.testing.expectEqualStrings(owner, db.heading().?);
                try std.testing.expectEqualStrings(c.target, state.query[0..state.len]);
                try std.testing.expectEqualStrings(c.target, try db.titleAt(state.recordIndex(state.selected)));
                try std.testing.expect(!state.body_links_open and state.focus == .entry);
                if (c.outcome == .sibling) {
                    try std.testing.expectEqualStrings("gv", db.metadata().?.code);
                    var source_reading = ReadingState.init(a);
                    defer source_reading.deinit();
                    try source_reading.load(io, root, origin_label);
                    try std.testing.expectEqualStrings(c.source, source_reading.data.last_title);
                    try std.testing.expect(!ReadingState.contains(source_reading.data.history, c.target));
                }
            },
            else => {
                const notice = switch (c.outcome) {
                    .ambiguous => "O opens edition match. L for other owners.",
                    .other_language => "Open the target language in Library (L).",
                    .external => external_notice,
                    .unknown => "O opens edition match. L for Library.",
                    .unavailable => "Could not verify the installed language dictionaries.",
                    .missing => "Linked entry is not installed in this dictionary.",
                    else => unreachable,
                };
                try std.testing.expectEqualStrings(notice, state.notice);
                try std.testing.expectEqualStrings(c.origin, db.heading().?);
                try std.testing.expectEqualStrings(c.source, state.query[0..state.len]);
                try std.testing.expectEqualStrings(c.target, state.body_links.current().?.target);
                try std.testing.expect(state.body_links_open and state.focus == .entry);
                try std.testing.expectEqualStrings(c.source, reading.data.last_title);
                if (c.outcome != .ambiguous and c.outcome != .unknown) {
                    try HeadingFragmentTest.key(&state, 'O');
                    try std.testing.expectEqualStrings(c.origin, db.heading().?);
                    try std.testing.expectEqualStrings(c.source, reading.data.last_title);
                    return;
                }
                try std.testing.expectEqualStrings("Gaelg", state.library_names.items[state.library_selected]);
                if (c.choice == .library) {
                    try HeadingFragmentTest.key(&state, 'L');
                    try std.testing.expectEqual(Page.library, state.nav);
                    try std.testing.expectEqualStrings("Gaelg", state.library_names.items[state.library_selected]);
                    _ = try state.key(.{ .key = .enter });
                    try std.testing.expectEqualStrings("Gaelg", db.heading().?);
                    try std.testing.expect(state.focus == .search and state.len == 0);
                    return;
                }
                // Ordinary movement cancels the offer, even on returning to the same occurrence.
                _ = try state.key(.{ .key = .home });
                try HeadingFragmentTest.key(&state, 'O');
                try std.testing.expectEqualStrings(c.origin, db.heading().?);
                try std.testing.expectEqualStrings(c.source, reading.data.last_title);
                try std.testing.expect(state.body_links_open and state.focus == .entry);
                _ = try state.key(.{ .key = .enter });
                try std.testing.expectEqualStrings(notice, state.notice);
                if (c.choice == .paste) {
                    _ = try state.key(.{ .key = .text, .bytes = .{ 'O', 0, 0, 0 }, .len = 1, .pasted = true });
                    try std.testing.expectEqualStrings(c.origin, db.heading().?);
                    try std.testing.expectEqualStrings(c.source, reading.data.last_title);
                    try std.testing.expect(state.focus == .search and state.edition_offer == null);
                    return;
                }
                if (c.choice == .changed_scope) {
                    const seal_path = try std.fs.path.join(a, &.{root, "complete.json"});
                    defer a.free(seal_path);
                    const dir = std.Io.Dir.cwd();
                    try dir.writeFile(io, .{ .sub_path = seal_path, .data = "{\"edition\":\"gvwiktionary\",\"date\":\"20261002\"}" });
                    try HeadingFragmentTest.key(&state, 'O');
                    try std.testing.expectEqualStrings("Edition match changed. Press Enter to check.", state.notice);
                    try std.testing.expectEqualStrings(c.origin, db.heading().?);
                    try std.testing.expectEqualStrings(c.source, reading.data.last_title);
                    try std.testing.expect(state.body_links_open and state.focus == .entry);
                    try dir.writeFile(io, .{ .sub_path = seal_path, .data = "{\"edition\":\"gvwiktionary\",\"date\":\"20261001\"}" });
                    return;
                }
                try HeadingFragmentTest.key(&state, 'O');
                try std.testing.expectEqualStrings("Gaelg", db.heading().?);
                try std.testing.expectEqualStrings("gv", db.metadata().?.code);
                try std.testing.expectEqualStrings(c.target, state.query[0..state.len]);
                try std.testing.expect(state.nav == .search and state.focus == .entry and !state.body_links_open);
                const index = state.recordIndex(state.selected);
                try std.testing.expectEqualStrings(c.target, try db.titleAt(index));
                try std.testing.expectEqualStrings(c.target, reading.data.last_title);
                var record = try db.recordAlloc(a, index);
                defer record.deinit();
                var doc = (try state.decodeEntry(&record)) orelse return error.TestUnexpectedResult;
                defer doc.deinit();
                try std.testing.expectEqualStrings("destination", doc.entry.sections[0].blocks[0].spans[0].text);
                var source_reading = ReadingState.init(a);
                defer source_reading.deinit();
                try source_reading.load(io, root, origin_label);
                try std.testing.expectEqualStrings(c.source, source_reading.data.last_title);
                try std.testing.expect(!ReadingState.contains(source_reading.data.history, c.target));
            },
        }
    }
};

test "terminal plain links open only a unique installed edition title and preserve source language history" {
    const T = PlainEditionLinkTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(io, try std.fs.path.join(a, &.{root, "languages"}));
    const catalog_path = try std.fs.path.join(a, &.{root, store.catalog.manifest_filename});
    try dir.writeFile(io, .{ .sub_path = catalog_path, .data = "heading\nGaelg\nVietnamese\nWelsh\n" });
    const seal = try std.fs.path.join(a, &.{root, "complete.json"});
    try dir.writeFile(io, .{ .sub_path = seal, .data = "{\"edition\":\"gvwiktionary\",\"date\":\"20261001\"}" });
    // Exact original Vietnamese and alias members. The other two members below are controlled.
    const vi_path = try store.pathAlloc(a, root, .language, "Vietnamese");
    try dir.writeFile(io, .{ .sub_path = vi_path, .data = @embedFile("testdata/manx-plain-links/vietnamese.wikblb") });
    try dir.writeFile(io, .{ .sub_path = try store.pathAlloc(a, root, .alias, ""), .data = @embedFile("testdata/manx-plain-links/aliases.wikblb") });
    const gv_titles = [_][]const u8{ "kayt", "local", "moddey", "shared", "ushag" };
    var gv: [gv_titles.len]enc.blob_format.RecordInput = undefined;
    for (gv_titles, &gv) |title, *row| row.* = .{ .title = title,
        .payload = try T.payload(a, title, "Gaelg", "gv", &.{.{ .text = "destination" }}) };
    try T.writeMember(a, root, "Gaelg", "gv", &gv);
    const links = [_]model.Span{
        .{ .kind = .link, .text = "local", .target = "local" },
        .{ .kind = .link, .text = "shared", .target = "shared" },
        .{ .kind = .link, .text = "scoped", .target = "moddey", .language = "cy" },
        .{ .kind = .link, .text = "foreign", .target = "moddey", .language = "gv" },
        .{ .kind = .link, .text = "legacy fragment", .target = "moddey#absent" },
        .{ .kind = .link, .text = "separate fragment", .target = "moddey", .target_fragment = "absent" },
        .{ .kind = .external_link, .text = "website", .target = "https://example.invalid" },
        .{ .kind = .link, .text = "alias", .target = "Yn Rank" },
        .{ .kind = .link, .text = "case variant", .target = "Moddey" },
    };
    try T.writeMember(a, root, "Welsh", "cy", &.{
        .{ .title = "Links", .payload = try T.payload(a,"Links","Welsh","cy",&links) },
        .{ .title = "local", .payload = try T.payload(a,"local","Welsh","cy",&.{.{ .text = "local body" }}) },
        .{ .title = "shared", .payload = try T.payload(a,"shared","Welsh","cy",&.{.{ .text = "Welsh body" }}) },
    });
    for ([_]T.Case{
        .{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .sibling },
        .{ .origin = "Vietnamese", .source = "chó", .target = "moddey", .outcome = .sibling },
        .{ .origin = "Vietnamese", .source = "mèo", .target = "kayt", .outcome = .sibling },
        .{ .origin = "Vietnamese", .source = "cà phê", .target = "caffee", .outcome = .missing },
        .{ .origin = "Welsh", .source = "Links", .target = "local", .outcome = .local },
        .{ .origin = "Welsh", .source = "Links", .target = "moddey", .item = 2, .outcome = .missing },
        .{ .origin = "Welsh", .source = "Links", .target = "moddey", .item = 3, .outcome = .other_language },
        .{ .origin = "Welsh", .source = "Links", .target = "moddey#absent", .item = 4, .outcome = .missing },
        .{ .origin = "Welsh", .source = "Links", .target = "moddey", .item = 5, .outcome = .missing },
        .{ .origin = "Welsh", .source = "Links", .target = "https://example.invalid", .item = 6, .outcome = .external },
        .{ .origin = "Welsh", .source = "Links", .target = "Yn Rank", .item = 7, .outcome = .local },
        .{ .origin = "Welsh", .source = "Links", .target = "Moddey", .item = 8, .outcome = .missing },
    }) |c| try T.follow(root,c);
    // Add a second physical owner of an actual target, keeping the source member byte-exact.
    try T.writeMember(a, root, "Welsh", "cy", &.{.{
        .title = "moddey", .payload = try T.payload(a,"moddey","Welsh","cy",&.{.{ .text = "another owner" }}),
    }});
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chó", .target = "moddey", .outcome = .ambiguous });
    // A missing candidate never builds an unrelated cold XZ title directory.
    // A viable candidate plus an unknown peer offers a manual choice. A normal
    // open of that peer builds its directory and makes the same lookup decidable.
    const welsh = try store.pathAlloc(a, root, .language, "Welsh");
    try dir.deleteFile(io, welsh);
    const compressed_path = try std.mem.concat(a, u8, &.{welsh, ".xz"});
    try dir.writeFile(io, .{ .sub_path = compressed_path, .data = @embedFile("testdata/manx-plain-links/welsh.wikblb.xz") });
    const cache = try std.fmt.allocPrint(a, "{s}/.dict-cache/{s}.idx", .{std.fs.path.dirname(compressed_path).?,std.fs.path.basename(compressed_path)});
    try T.follow(root,.{ .origin = "Vietnamese", .source = "cà phê", .target = "caffee", .outcome = .missing });
    try std.testing.expectError(error.FileNotFound,dir.access(io,cache,.{}));
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .unknown });
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .unknown, .choice = .changed_scope });
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .unknown, .choice = .library });
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .unknown, .choice = .paste });
    try std.testing.expectError(error.FileNotFound,dir.access(io,cache,.{}));
    {
        var warmed = try store.Store.open(io, a, root, .language, "Welsh");
        defer warmed.deinit();
        try std.testing.expect(warmed.file.cache_saved);
    }
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .sibling });
    // An unscoped import or conflicting metadata cannot authorize a cross-member choice.
    try dir.deleteFile(io, seal);
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .missing });
    try dir.writeFile(io, .{ .sub_path = seal, .data = "{\"edition\":\"gvwiktionary\",\"date\":\"20261001\"}" });
    try dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{root, ".desktop-edition"}), .data = "cywiktionary-20261001\n" });
    try T.follow(root,.{ .origin = "Vietnamese", .source = "chim", .target = "ushag", .outcome = .unavailable });
}
