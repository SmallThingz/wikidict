const std = @import("std");
const rt = @import("zig_runtime");
const host_api = @import("host.zig");
const stdlib = @import("zig_stdlib");
const Value = rt.Value;

pub const FrameArg = struct { key: Value, value: Value };

const FrameCtx = struct {
    table: *rt.Table,
    parent: ?*rt.Table,
    title: []const u8,
};

fn one(value: Value) ![]const Value {
    const out = try std.heap.smp_allocator.alloc(Value, 1);
    out[0] = value;
    return out;
}

fn getParentCall(raw: ?*anyopaque, _: *rt.Context, _: []const Value) ![]const Value {
    const ctx: *FrameCtx = @ptrCast(@alignCast(raw orelse return error.MissingFrameContext));
    return one(if (ctx.parent) |parent| .{ .table = parent } else .nil);
}

fn getTitleCall(raw: ?*anyopaque, _: *rt.Context, _: []const Value) ![]const Value {
    const ctx: *FrameCtx = @ptrCast(@alignCast(raw orelse return error.MissingFrameContext));
    return one(.{ .string = ctx.title });
}
fn preprocessCall(raw: ?*anyopaque, runtime: *rt.Context, args: []const Value) ![]const Value {
    const ctx: *FrameCtx = @ptrCast(@alignCast(raw orelse return error.MissingFrameContext));
    if (args.len < 2) return error.StringExpected;
    const source = if (args[1] == .table)
        try runtime.getIndex(args[1], .{ .string = "text" })
    else
        args[1];
    const host = host_api.get(runtime) orelse return error.MissingScribuntoHost;
    const call = host.frame_preprocess orelse return error.NotImplemented;
    const frame_args = ctx.table.rawGet(.{ .string = "args" }) orelse return error.MissingFrameArgs;
    if (frame_args != .table) return error.TableExpected;
    return one(.{ .string = try call(host.ctx, runtime.allocator, try valueToString(runtime, source), ctx.title, frame_args.table) });
}

// The module may call value.expand() without a receiver. Keep its
// originating frame even if a child frame is current at expansion time.
const ParserValue = struct {
    frame: *FrameCtx,
    source: []const u8,
    result: ?Value = null,
    expanding: bool = false,

    fn expand(raw: ?*anyopaque, runtime: *rt.Context, _: []const Value) ![]const Value {
        const self: *ParserValue = @ptrCast(@alignCast(raw orelse return error.MissingFrameContext));
        if (self.result) |result| return one(result);
        if (self.expanding) return error.RecursiveParserValue;
        self.expanding = true;
        defer self.expanding = false;
        const out = try preprocessCall(self.frame, runtime, &.{ .{ .table = self.frame.table }, .{ .string = self.source } });
        self.result = out[0];
        return out;
    }
};

fn newParserValueCall(raw: ?*anyopaque, runtime: *rt.Context, args: []const Value) ![]const Value {
    const frame: *FrameCtx = @ptrCast(@alignCast(raw orelse return error.MissingFrameContext));
    if (args.len < 2 or args[1] != .string) return error.StringExpected;
    const ctx = try runtime.allocator.create(ParserValue);
    ctx.* = .{ .frame = frame, .source = try runtime.allocator.dupe(u8, args[1].string) };
    const value = try runtime.newTable();
    try value.rawSet(runtime.allocator, .{ .string = "expand" }, try runtime.newNative(ctx, ParserValue.expand));
    return one(.{ .table = value });
}

fn expandTemplateCall(_: ?*anyopaque, runtime: *rt.Context, args: []const Value) ![]const Value {
    if (args.len < 2 or args[1] != .table) return error.TemplateSpecExpected;
    const host = host_api.get(runtime) orelse return error.MissingScribuntoHost;
    const call = host.frame_expand_template orelse return error.NotImplemented;
    const spec = args[1];
    const title_value = try runtime.getIndex(spec, .{ .string = "title" });
    if (title_value == .nil) return error.TemplateTitleExpected;
    var title = try valueToString(runtime, title_value);
    if (title_value == .table) {
        const namespace = try runtime.getIndex(title_value, .{ .string = "namespace" });
        if (namespace == .number and namespace.number == 0)
            title = try std.fmt.allocPrint(runtime.allocator, ":{s}", .{title});
    }
    const raw_args = try runtime.getIndex(spec, .{ .string = "args" });
    const template_args = switch (raw_args) {
        .nil => try runtime.newTable(),
        .table => |table| try checkedFrameArgs(runtime, table, false),
        else => return error.TemplateArgsExpected,
    };
    return one(.{ .string = try call(host.ctx, runtime.allocator, title, template_args) });
}

fn extensionTagCall(_: ?*anyopaque, runtime: *rt.Context, args: []const Value) ![]const Value {
    if (args.len < 2) return error.ExtensionTagNameExpected;
    var name = args[1];
    var content: Value = if (args.len > 2) args[2] else .nil;
    var raw_attrs: Value = if (args.len > 3) args[3] else .nil;
    if (name == .table) {
        const spec = name;
        name = try runtime.getIndex(spec, .{ .string = "name" });
        content = try runtime.getIndex(spec, .{ .string = "content" });
        raw_attrs = try runtime.getIndex(spec, .{ .string = "args" });
    }
    if (name != .string and name != .number) return error.ExtensionTagNameExpected;
    const name_text = try valueToString(runtime, name);
    const content_value: ?Value = switch (content) {
        .nil => null,
        .string, .number => .{ .string = try valueToString(runtime, content) },
        else => return error.ExtensionTagContentExpected,
    };
    const attrs: ?*rt.Table = switch (raw_attrs) {
        .nil => null,
        .table => |table| try checkedFrameArgs(runtime, table, false),
        else => return error.TableExpected,
    };
    const host = host_api.get(runtime) orelse return error.MissingScribuntoHost;
    const call = host.frame_extension_tag orelse return error.NotImplemented;
    return one(.{ .string = try call(host.ctx, runtime.allocator, name_text, content_value, attrs) });
}

const ParserCall = struct {
    name: []const u8,
    args: *rt.Table,
};

/// MediaWiki addresses numbered frame arguments by their canonical decimal name.
pub fn argumentKey(name: []const u8) Value {
    const string = Value{ .string = name };
    const number = std.fmt.parseInt(i64, name, 10) catch return string;
    const max_exact = 1 << 53;
    if (number < -max_exact or number > max_exact) return string;
    var storage: [21]u8 = undefined;
    const decimal = std.fmt.bufPrint(&storage, "{d}", .{number}) catch unreachable;
    if (!std.mem.eql(u8, name, decimal)) return string;
    return .{ .number = @floatFromInt(number) };
}

fn frameArgumentStorageKey(key: Value) Value {
    return if (key == .string) argumentKey(key.string) else key;
}

fn frameArgIndex(_: ?*anyopaque, _: *rt.Context, args: []const Value, result_buffer: ?[]Value) ![]const Value {
    if (args.len < 2 or args[0] != .table or args[1] != .string) return &.{};
    const key = argumentKey(args[1].string);
    if (key != .number) return &.{};
    const value = args[0].table.rawGetNumber(key.number) orelse return &.{};
    const out = try rt.returnBuffer(result_buffer, 1);
    rt.storeReturn(out, 0, value);
    return out;
}

fn setCheckedFrameArg(runtime: *rt.Context, out: *rt.Table, key: Value, value: Value) !void {
    if (key != .string and key != .number) return error.InvalidFrameArgKey;
    const text = switch (value) {
        .boolean => |v| if (v) "1" else "",
        .string, .number => try valueToString(runtime, value),
        else => return error.InvalidFrameArgValue,
    };
    try out.rawSet(runtime.allocator, key, .{ .string = text });
}

fn checkedFrameArgs(runtime: *rt.Context, source: *rt.Table, comptime frame_keys: bool) !*rt.Table {
    const out = try runtime.newFrameArgsTable();
    const object = Value{ .table = source };
    if (source.metatable) |mt| if (mt.rawGet(.{ .string = "__pairs" })) |method| {
        const triple = try runtime.callValue(method, &.{object});
        defer rt.freeResults(triple);
        const iter = if (triple.len > 0) triple[0] else Value.nil;
        const state = if (triple.len > 1) triple[1] else Value.nil;
        var key = if (triple.len > 2) triple[2] else Value.nil;
        while (true) {
            const result = try runtime.callValue(iter, &.{ state, key });
            defer rt.freeResults(result);
            if (result.len == 0 or result[0] == .nil) break;
            key = result[0];
            try setCheckedFrameArg(runtime, out, if (frame_keys) frameArgumentStorageKey(key) else key, if (result.len > 1) result[1] else .nil);
        }
        return out;
    };
    var it = source.iterator();
    while (it.next()) |entry| try setCheckedFrameArg(runtime, out, if (frame_keys) frameArgumentStorageKey(entry.key_ptr.*) else entry.key_ptr.*, entry.value_ptr.*);
    return out;
}

fn positionalParserArgs(runtime: *rt.Context, values: []const Value) !*rt.Table {
    const table = try runtime.newFrameArgsTable();
    for (values, 1..) |value, index| {
        if (value == .nil) continue;
        try setCheckedFrameArg(runtime, table, .{ .number = @floatFromInt(index) }, value);
    }
    return table;
}

fn decodeParserCall(runtime: *rt.Context, args: []const Value) !ParserCall {
    if (args.len < 2) return error.ParserFunctionNameExpected;
    if (args[1] == .string or args[1] == .number) return .{
        .name = try valueToString(runtime, args[1]),
        .args = if (args.len > 2 and args[2] == .table)
            try checkedFrameArgs(runtime, args[2].table, false)
        else
            try positionalParserArgs(runtime, args[2..]),
    };
    if (args[1] != .table) return error.ParserFunctionNameExpected;
    const spec = args[1];
    const name = try runtime.getIndex(spec, .{ .string = "name" });
    if (name != .string and name != .number) return error.ParserFunctionNameExpected;
    const raw_args = try runtime.getIndex(spec, .{ .string = "args" });
    return .{
        .name = try valueToString(runtime, name),
        .args = if (raw_args == .table) try checkedFrameArgs(runtime, raw_args.table, false) else try positionalParserArgs(runtime, &.{raw_args}),
    };
}

fn parserFunctionCall(_: ?*anyopaque, runtime: *rt.Context, args: []const Value) ![]const Value {
    const parsed = try decodeParserCall(runtime, args);
    const host = host_api.get(runtime) orelse return error.MissingScribuntoHost;
    const call = host.frame_parser_function orelse return error.NotImplemented;
    return one(.{ .string = try call(host.ctx, runtime.allocator, parsed.name, parsed.args) });
}

fn valueToString(runtime: *rt.Context, value: Value) ![]const u8 {
    // Frame titles/arguments may embed the default address-bearing object
    // representation. Such a result cannot be reused between page contexts.
    if (value == .table or value == .callable) rt.markLoadDataEffect();
    if (runtime.metamethod(value, "__tostring")) |mm| {
        const out = try runtime.callValue(mm, &.{value});
        defer rt.freeResults(out);
        if (out.len == 0 or out[0] != .string) return error.StringExpected;
        return out[0].string;
    }
    return switch (value) {
        .nil => "nil",
        .boolean => |v| if (v) "true" else "false",
        .number => |v| try rt.numberToString(runtime.allocator, v),
        .string => |v| v,
        .table => |v| try std.fmt.allocPrint(runtime.allocator, "table: 0x{x}", .{@intFromPtr(v)}),
        .callable => |v| try std.fmt.allocPrint(runtime.allocator, "function: 0x{x}", .{v.identity}),
    };
}

fn newChildCall(raw: ?*anyopaque, runtime: *rt.Context, args: []const Value) ![]const Value {
    const ctx: *FrameCtx = @ptrCast(@alignCast(raw orelse return error.MissingFrameContext));
    if (args.len < 2 or args[1] != .table) return error.FrameChildSpecExpected;
    const spec = args[1];
    const title_value = try runtime.getIndex(spec, .{ .string = "title" });
    const title: []const u8 = if (title_value == .nil) ctx.title else try valueToString(runtime, title_value);
    const raw_args = try runtime.getIndex(spec, .{ .string = "args" });
    const child_args = switch (raw_args) {
        .nil => try runtime.newFrameArgsTable(),
        .table => |table| try checkedFrameArgs(runtime, table, true),
        else => return error.FrameChildArgsExpected,
    };
    return one(try makeFrameWithArgs(runtime, title, child_args, .{ .table = ctx.table }));
}

fn currentFrameCall(_: ?*anyopaque, runtime: *rt.Context, _: []const Value) ![]const Value {
    if (runtime.page_stable_host_effects)
        rt.markInvokeTemplateEffect()
    else
        rt.markLoadDataEffect();
    return one(if (runtime.current_frame) |frame| .{ .table = frame } else .nil);
}
fn makeFrameWithArgs(runtime: *rt.Context, title: []const u8, arg_table: *rt.Table, parent: ?Value) !Value {
    const frame = try runtime.newNativeNamespace(.frame);
    const parent_table: ?*rt.Table = if (parent) |value| switch (value) {
        .nil => null,
        .table => |table| table,
        else => return error.ParentFrameExpected,
    } else null;
    const ctx = try runtime.allocator.create(FrameCtx);
    ctx.* = .{ .table = frame, .parent = parent_table, .title = try runtime.allocator.dupe(u8, title) };
    if (arg_table.metatable == null) {
        // Alias only on lookup so the argument still has a single storage and iteration key.
        const metatable = try runtime.newTable();
        try metatable.rawSet(runtime.allocator, .{ .string = "__index" }, try runtime.newNativeBuffered(null, frameArgIndex));
        try arg_table.setMetatable(metatable);
    }
    try frame.rawSetNativeField(.frame, "args", .{ .table = arg_table });
    try frame.rawSetNativeField(.frame, "getParent", try runtime.newNative(ctx, getParentCall));
    try frame.rawSetNativeField(.frame, "getTitle", try runtime.newNative(ctx, getTitleCall));
    try frame.rawSetNativeField(.frame, "preprocess", try runtime.newNative(ctx, preprocessCall));
    try frame.rawSetNativeField(.frame, "expandTemplate", try runtime.newNative(ctx, expandTemplateCall));
    try frame.rawSetNativeField(.frame, "extensionTag", try runtime.newNative(ctx, extensionTagCall));
    try frame.rawSetNativeField(.frame, "callParserFunction", try runtime.newNative(ctx, parserFunctionCall));
    try frame.rawSetNativeField(.frame, "newParserValue", try runtime.newNative(ctx, newParserValueCall));
    try frame.rawSetNativeField(.frame, "newChild", try runtime.newNative(ctx, newChildCall));
    return .{ .table = frame };
}

pub fn makeFrameFromTable(runtime: *rt.Context, title: []const u8, args: *rt.Table, parent: ?Value) !Value {
    return makeFrameWithArgs(runtime, title, args, parent);
}

pub fn makeFrame(runtime: *rt.Context, title: []const u8, args: []const FrameArg, parent: ?Value) !Value {
    const table = try runtime.newFrameArgsTable();
    for (args) |arg| try table.rawSet(runtime.allocator, frameArgumentStorageKey(arg.key), arg.value);
    return makeFrameWithArgs(runtime, title, table, parent);
}

pub fn install(runtime: *rt.Context, mw: *rt.Table) !void {
    try mw.rawSetNativeField(.mw, "getCurrentFrame", try runtime.newNative(null, currentFrameCall));
}

fn validateInvokeModule(module: Value) !void {
    if (module != .table) return error.InvokeModuleNotTable;
}

fn validateInvokeExport(value: Value) !void {
    // Scribunto requires a function export, including when a table has __call.
    // Keep these boundary failures distinct from errors inside a valid export.
    switch (value) {
        .nil => return error.InvokeFunctionMissing,
        .callable => {},
        else => return error.InvokeExportNotFunction,
    }
}

fn invokeValue(runtime: *rt.Context, module: Value, function_name: []const u8, frame: Value) anyerror![]const Value {
    if (function_name.len != 0) try validateInvokeModule(module);
    const callable = if (function_name.len == 0)
        module
    else
        try runtime.getIndex(module, .{ .string = function_name });
    if (function_name.len != 0) try validateInvokeExport(callable);
    return runtime.callValue(callable, &.{frame});
}

fn invokeValueFixed(runtime: *rt.Context, module: Value, function_name: []const u8, frame: Value, result_buffer: []Value) anyerror!rt.FixedCallResult {
    if (function_name.len != 0) try validateInvokeModule(module);
    const callable = if (function_name.len == 0)
        module
    else
        try runtime.getIndex(module, .{ .string = function_name });
    if (function_name.len != 0) try validateInvokeExport(callable);
    return runtime.callValueFixed(callable, &.{frame}, result_buffer);
}

fn enterInvoke(runtime: *rt.Context) !?*host_api.Host {
    const host = host_api.getForInvokeBookkeeping(runtime) orelse return null;
    if (host.invoke_depth == 0) try stdlib.resetMathRandom(runtime);
    host.invoke_depth +%= 1;
    return host;
}
fn leaveInvoke(host: ?*host_api.Host) void {
    if (host) |value| {
        std.debug.assert(value.invoke_depth != 0);
        value.invoke_depth -= 1;
    }
}

pub fn invokeModuleId(runtime: *rt.Context, module_id: u32, module_name: []const u8, function_name: []const u8, frame: Value) anyerror![]const Value {
    if (frame != .table) return error.FrameExpected;
    const invoke_host = try enterInvoke(runtime);
    defer leaveInvoke(invoke_host);
    const saved = runtime.current_frame;
    runtime.current_frame = frame.table;
    defer runtime.current_frame = saved;
    const module = try runtime.requireModuleId(module_id, module_name);
    if (function_name.len != 0) try validateInvokeModule(module);
    const callable = if (function_name.len == 0)
        module
    else if (runtime.moduleExportSlot(module_id, function_name)) |known|
        try runtime.getProgramShapeField(module, known.shape_id, known.slot, function_name)
    else
        try runtime.getIndex(module, .{ .string = function_name });
    if (function_name.len != 0) try validateInvokeExport(callable);
    return runtime.callValue(callable, &.{frame});
}

/// Scribunto's #invoke result conversion runs with the invocation frame alive.
/// The function call itself has ended before tostring, matching callFunction.
pub fn invokeText(runtime: *rt.Context, module_id: ?u32, module_name: []const u8, function_name: []const u8, frame: Value) anyerror![]const u8 {
    if (frame != .table) return error.FrameExpected;
    const saved = runtime.current_frame;
    runtime.current_frame = frame.table;
    defer runtime.current_frame = saved;
    const results = blk: {
        const invoke_host = try enterInvoke(runtime);
        defer leaveInvoke(invoke_host);
        const module = if (module_id) |id|
            try runtime.requireModuleId(id, module_name)
        else
            try runtime.requireByName(module_name);
        // This is the MediaWiki #invoke boundary: an empty name is an export
        // key, unlike the intentional direct-module APIs below and above.
        try validateInvokeModule(module);
        const callable = if (module_id) |id| slot: {
            if (runtime.moduleExportSlot(id, function_name)) |known|
                break :slot try runtime.getProgramShapeField(module, known.shape_id, known.slot, function_name);
            break :slot try runtime.getIndex(module, .{ .string = function_name });
        } else try runtime.getIndex(module, .{ .string = function_name });
        try validateInvokeExport(callable);
        break :blk try runtime.callValue(callable, &.{frame});
    };
    defer rt.freeResults(results);
    return stdlib.invokeResultsToString(runtime, results);
}

/// Invoke for callers that consume only the first result. Generated functions
/// write into result_buffer; legacy functions may return an owned result slice.
pub fn invokeModuleIdFixed(runtime: *rt.Context, module_id: u32, module_name: []const u8, function_name: []const u8, frame: Value, result_buffer: []Value) anyerror!rt.FixedCallResult {
    if (frame != .table) return error.FrameExpected;
    const invoke_host = try enterInvoke(runtime);
    defer leaveInvoke(invoke_host);
    const saved = runtime.current_frame;
    runtime.current_frame = frame.table;
    defer runtime.current_frame = saved;
    const module = try runtime.requireModuleId(module_id, module_name);
    if (function_name.len != 0) try validateInvokeModule(module);
    const callable = if (function_name.len == 0)
        module
    else if (runtime.moduleExportSlot(module_id, function_name)) |known|
        try runtime.getProgramShapeField(module, known.shape_id, known.slot, function_name)
    else
        try runtime.getIndex(module, .{ .string = function_name });
    if (function_name.len != 0) try validateInvokeExport(callable);
    return runtime.callValueFixed(callable, &.{frame}, result_buffer);
}

pub fn invokeFixed(runtime: *rt.Context, module_name: []const u8, function_name: []const u8, frame: Value, result_buffer: []Value) anyerror!rt.FixedCallResult {
    if (frame != .table) return error.FrameExpected;
    const invoke_host = try enterInvoke(runtime);
    defer leaveInvoke(invoke_host);
    const saved = runtime.current_frame;
    runtime.current_frame = frame.table;
    defer runtime.current_frame = saved;
    const module = try runtime.requireByName(module_name);
    return invokeValueFixed(runtime, module, function_name, frame, result_buffer);
}

pub fn invoke(runtime: *rt.Context, module_name: []const u8, function_name: []const u8, frame: Value) anyerror![]const Value {
    if (frame != .table) return error.FrameExpected;
    const invoke_host = try enterInvoke(runtime);
    defer leaveInvoke(invoke_host);
    const saved = runtime.current_frame;
    runtime.current_frame = frame.table;
    defer runtime.current_frame = saved;
    const module = try runtime.requireByName(module_name);
    return invokeValue(runtime, module, function_name, frame);
}

fn callField(runtime: *rt.Context, object: Value, name: []const u8, args: []const Value) ![]const Value {
    const callable = try runtime.getIndex(object, .{ .string = name });
    return runtime.callValue(callable, args);
}

test "Scribunto frame args resolve decimal names without filling missing arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.init(arena.allocator(), 0);
    defer runtime.deinit();

    const table = try runtime.newTable();
    try table.rawSet(runtime.allocator, .{ .number = 1 }, .{ .string = "conmemorans" });
    try table.rawSet(runtime.allocator, .{ .string = "01" }, .{ .string = "named" });
    const object = Value{ .table = table };
    try std.testing.expect((try runtime.getIndex(object, .{ .string = "1" })) == .nil);

    const frame = try makeFrameFromTable(&runtime, "Modulo:La-decl-part", table, null);
    const args = try runtime.getIndex(frame, .{ .string = "args" });
    const positional = try runtime.getIndex(args, .{ .number = 1 });
    const decimal_name = try runtime.getHashedField(args, "1", rt.stringValueHash("1"));
    try std.testing.expectEqualStrings("conmemorans", positional.string);
    try std.testing.expect(decimal_name == .string);
    try std.testing.expectEqualStrings("conmemorans", decimal_name.string);
    try std.testing.expectEqualStrings("named", (try runtime.getIndex(args, .{ .string = "01" })).string);
    try std.testing.expect((try runtime.getIndex(args, .{ .string = "2" })) == .nil);
    try std.testing.expect((try runtime.getIndex(args, .{ .string = "+1" })) == .nil);
    try std.testing.expect(table.rawGet(.{ .string = "1" }) == null);

    const child_args = try runtime.newTable();
    try child_args.rawSet(runtime.allocator, .{ .string = "1" }, .{ .string = "child" });
    const host_args = try checkedFrameArgs(&runtime, child_args, false);
    try std.testing.expectEqualStrings("child", host_args.rawGet(.{ .string = "1" }).?.string);
    try std.testing.expect(host_args.rawGet(.{ .number = 1 }) == null);
    const child_spec = try runtime.newTable();
    try child_spec.rawSet(runtime.allocator, .{ .string = "args" }, .{ .table = child_args });
    const child = try runtime.callValueFirst(try runtime.getIndex(frame, .{ .string = "newChild" }), &.{ frame, .{ .table = child_spec } });
    const args_from_child = try runtime.getIndex(child, .{ .string = "args" });
    try std.testing.expectEqualStrings("child", (try runtime.getIndex(args_from_child, .{ .number = 1 })).string);
    try std.testing.expectEqualStrings("child", (try runtime.getIndex(args_from_child, .{ .string = "1" })).string);
}

const Probe = struct {
    var preprocess_seen: bool = false;
    var template_seen: bool = false;
    var extension_seen: bool = false;
    var parser_seen: bool = false;

    fn preprocess(_: ?*anyopaque, a: std.mem.Allocator, source: []const u8, title: []const u8, args: *rt.Table) ![]const u8 {
        preprocess_seen = std.mem.eql(u8, source, "{{x}}") and std.mem.eql(u8, title, "Module:Probe") and args.rawGet(.{ .string = "x" }) != null;
        return try a.dupe(u8, "preprocessed");
    }
    fn expandTemplate(_: ?*anyopaque, a: std.mem.Allocator, title: []const u8, args: *rt.Table) ![]const u8 {
        const flag = args.rawGet(.{ .string = "flag" });
        template_seen = std.mem.eql(u8, title, "T") and args.rawGet(.{ .number = 1 }) != null and
            flag != null and flag.? == .string and std.mem.eql(u8, flag.?.string, "1");
        return try a.dupe(u8, "expanded");
    }

    fn extensionTag(_: ?*anyopaque, a: std.mem.Allocator, name: []const u8, content: ?Value, attrs: ?*rt.Table) ![]const u8 {
        const enabled = if (attrs) |table| table.rawGet(.{ .string = "enabled" }) else null;
        extension_seen = std.mem.eql(u8, name, "ref") and content != null and content.? == .string and
            std.mem.eql(u8, content.?.string, "body") and enabled != null and enabled.? == .string and
            std.mem.eql(u8, enabled.?.string, "1");
        return try a.dupe(u8, "<ref>body</ref>");
    }

    fn parser(_: ?*anyopaque, a: std.mem.Allocator, name: []const u8, args: *rt.Table) ![]const u8 {
        const first = args.rawGet(.{ .number = 1 });
        const second = args.rawGet(.{ .number = 2 });
        const third = args.rawGet(.{ .number = 3 });
        const named = args.rawGet(.{ .string = "named" });
        const flag = args.rawGet(.{ .string = "flag" });
        parser_seen = std.mem.eql(u8, name, "#if") and first != null and first.? == .string and std.mem.eql(u8, first.?.string, "x") and
            second != null and third != null and named != null and named.? == .string and std.mem.eql(u8, named.?.string, "attr") and
            flag != null and flag.? == .string and std.mem.eql(u8, flag.?.string, "1");
        return try a.dupe(u8, if (named != null and named.? == .string and std.mem.eql(u8, named.?.string, "attr")) "parser-named" else "parser");
    }
};

test "Scribunto parser value defers preprocessing and caches the originating frame result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.init(arena.allocator(), 0);
    defer runtime.deinit();
    var host = host_api.Host{ .frame_preprocess = Probe.preprocess };
    host_api.set(&runtime, &host);
    const frame = try makeFrame(&runtime, "Module:Probe", &.{.{ .key = .{ .string = "x" }, .value = .{ .string = "y" } }}, null);
    Probe.preprocess_seen = false;
    const lazy = try callField(&runtime, frame, "newParserValue", &.{ frame, .{ .string = "{{x}}" } });
    defer rt.freeResults(lazy);
    try std.testing.expect(!Probe.preprocess_seen);
    runtime.current_frame = (try makeFrame(&runtime, "Child", &.{}, frame)).table;
    const first = try callField(&runtime, lazy[0], "expand", &.{});
    defer rt.freeResults(first);
    try std.testing.expect(Probe.preprocess_seen);
    try std.testing.expectEqualStrings("preprocessed", first[0].string);
    host.frame_preprocess = null;
    const again = try callField(&runtime, lazy[0], "expand", &.{lazy[0]});
    defer rt.freeResults(again);
    try std.testing.expectEqualStrings("preprocessed", again[0].string);
    try std.testing.expectError(error.AotCallFailed, callField(&runtime, frame, "newParserValue", &.{frame}));
}

test "AOT frame exposes parent title and typed host callbacks" {
    Probe.preprocess_seen = false;
    Probe.template_seen = false;
    Probe.extension_seen = false;
    Probe.parser_seen = false;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.init(arena.allocator(), 0);
    defer runtime.deinit();
    var host = host_api.Host{
        .frame_preprocess = Probe.preprocess,
        .frame_expand_template = Probe.expandTemplate,
        .frame_extension_tag = Probe.extensionTag,
        .frame_parser_function = Probe.parser,
    };
    host_api.set(&runtime, &host);
    const mw = try runtime.newNativeNamespace(.mw);
    try install(&runtime, mw);
    const parent = try makeFrame(&runtime, "Parent", &.{}, null);
    const frame = try makeFrame(&runtime, "Module:Probe", &.{.{ .key = .{ .string = "x" }, .value = .{ .string = "y" } }}, parent);

    const title = try callField(&runtime, frame, "getTitle", &.{frame});
    defer rt.freeResults(title);
    try std.testing.expectEqualStrings("Module:Probe", title[0].string);
    const got_parent = try callField(&runtime, frame, "getParent", &.{frame});
    defer rt.freeResults(got_parent);
    try std.testing.expect(got_parent[0] == .table and got_parent[0].table == parent.table);

    const child_args = try runtime.newTable();
    try child_args.rawSet(runtime.allocator, .{ .string = "name" }, .{ .string = "value" });
    try child_args.rawSet(runtime.allocator, .{ .number = 1 }, .{ .number = 42 });
    try child_args.rawSet(runtime.allocator, .{ .string = "flag" }, .{ .boolean = false });
    const child_spec = try runtime.newTable();
    try child_spec.rawSet(runtime.allocator, .{ .string = "args" }, .{ .table = child_args });
    const child_result = try callField(&runtime, frame, "newChild", &.{ frame, .{ .table = child_spec } });
    defer rt.freeResults(child_result);
    const child = child_result[0];
    const child_title = try callField(&runtime, child, "getTitle", &.{child});
    defer rt.freeResults(child_title);
    try std.testing.expectEqualStrings("Module:Probe", child_title[0].string);
    const child_parent = try callField(&runtime, child, "getParent", &.{child});
    defer rt.freeResults(child_parent);
    try std.testing.expect(child_parent[0] == .table and child_parent[0].table == frame.table);
    const child_frame_args = (try runtime.getIndex(child, .{ .string = "args" })).table;
    try std.testing.expectEqualStrings("value", child_frame_args.rawGet(.{ .string = "name" }).?.string);
    try std.testing.expectEqualStrings("42", child_frame_args.rawGet(.{ .number = 1 }).?.string);
    try std.testing.expectEqualStrings("", child_frame_args.rawGet(.{ .string = "flag" }).?.string);
    const titled_spec = try runtime.newTable();
    try titled_spec.rawSet(runtime.allocator, .{ .string = "title" }, .{ .number = 123 });
    const titled_child = try callField(&runtime, frame, "newChild", &.{ frame, .{ .table = titled_spec } });
    defer rt.freeResults(titled_child);
    const titled_name = try callField(&runtime, titled_child[0], "getTitle", &.{titled_child[0]});
    defer rt.freeResults(titled_name);
    try std.testing.expectEqualStrings("123", titled_name[0].string);

    runtime.current_frame = frame.table;
    const current = try callField(&runtime, .{ .table = mw }, "getCurrentFrame", &.{});
    defer rt.freeResults(current);
    try std.testing.expect(current[0] == .table and current[0].table == frame.table);
    const preprocessed = try callField(&runtime, frame, "preprocess", &.{ frame, .{ .string = "{{x}}" } });
    defer rt.freeResults(preprocessed);
    try std.testing.expectEqualStrings("preprocessed", preprocessed[0].string);
    const preprocess_spec = try runtime.newTable();
    try preprocess_spec.rawSet(runtime.allocator, .{ .string = "text" }, .{ .string = "{{x}}" });
    const preprocessed_spec = try callField(&runtime, frame, "preprocess", &.{ frame, .{ .table = preprocess_spec } });
    defer rt.freeResults(preprocessed_spec);
    try std.testing.expectEqualStrings("preprocessed", preprocessed_spec[0].string);

    const spec_args = try runtime.newTable();
    try spec_args.rawSet(runtime.allocator, .{ .number = 1 }, .{ .string = "a" });
    try spec_args.rawSet(runtime.allocator, .{ .string = "flag" }, .{ .boolean = true });
    const spec = try runtime.newTable();
    try spec.rawSet(runtime.allocator, .{ .string = "title" }, .{ .string = "T" });
    try spec.rawSet(runtime.allocator, .{ .string = "args" }, .{ .table = spec_args });
    const expanded = try callField(&runtime, frame, "expandTemplate", &.{ frame, .{ .table = spec } });
    defer rt.freeResults(expanded);
    try std.testing.expectEqualStrings("expanded", expanded[0].string);

    const attrs = try runtime.newTable();
    try attrs.rawSet(runtime.allocator, .{ .string = "name" }, .{ .string = "n" });
    try attrs.rawSet(runtime.allocator, .{ .string = "enabled" }, .{ .boolean = true });
    const tag = try callField(&runtime, frame, "extensionTag", &.{ frame, .{ .string = "ref" }, .{ .string = "body" }, .{ .table = attrs } });
    defer rt.freeResults(tag);
    try std.testing.expectEqualStrings("<ref>body</ref>", tag[0].string);
    const tag_spec = try runtime.newTable();
    try tag_spec.rawSet(runtime.allocator, .{ .string = "name" }, .{ .string = "ref" });
    try tag_spec.rawSet(runtime.allocator, .{ .string = "content" }, .{ .string = "body" });
    try tag_spec.rawSet(runtime.allocator, .{ .string = "args" }, .{ .table = attrs });
    const table_tag = try callField(&runtime, frame, "extensionTag", &.{ frame, .{ .table = tag_spec } });
    defer rt.freeResults(table_tag);
    try std.testing.expectEqualStrings("<ref>body</ref>", table_tag[0].string);
    const parser = try callField(&runtime, frame, "callParserFunction", &.{ frame, .{ .string = "#if" }, .{ .string = "x" }, .{ .string = "yes" }, .{ .string = "tail" } });
    defer rt.freeResults(parser);
    try std.testing.expectEqualStrings("parser", parser[0].string);
    const parser_args = try runtime.newTable();
    try parser_args.rawSet(runtime.allocator, .{ .number = 1 }, .{ .string = "x" });
    try parser_args.rawSet(runtime.allocator, .{ .number = 2 }, .{ .string = "yes" });
    try parser_args.rawSet(runtime.allocator, .{ .number = 3 }, .{ .string = "tail" });
    try parser_args.rawSet(runtime.allocator, .{ .string = "named" }, .{ .string = "attr" });
    try parser_args.rawSet(runtime.allocator, .{ .string = "flag" }, .{ .boolean = true });
    const direct_table_parser = try callField(&runtime, frame, "callParserFunction", &.{ frame, .{ .string = "#if" }, .{ .table = parser_args } });
    defer rt.freeResults(direct_table_parser);
    try std.testing.expectEqualStrings("parser-named", direct_table_parser[0].string);
    const parser_spec = try runtime.newTable();
    try parser_spec.rawSet(runtime.allocator, .{ .string = "name" }, .{ .string = "#if" });
    try parser_spec.rawSet(runtime.allocator, .{ .string = "args" }, .{ .table = parser_args });
    const named_parser = try callField(&runtime, frame, "callParserFunction", &.{ frame, .{ .table = parser_spec } });
    defer rt.freeResults(named_parser);
    try std.testing.expectEqualStrings("parser-named", named_parser[0].string);
    try std.testing.expect(Probe.preprocess_seen and Probe.template_seen and Probe.extension_seen and Probe.parser_seen);
}

const InvokeProbe = struct {
    fn lookup(_: ?*const anyopaque, raw_name: []const u8) ?u32 {
        return if (std.mem.eql(u8, raw_name, "Module:X")) 0 else null;
    }
    fn name(_: ?*const anyopaque, id: u32) ?[]const u8 {
        return if (id == 0) "Module:X" else null;
    }
    fn root(runtime: *rt.Context, _: rt.Captures, _: []const Value) ![]const Value {
        const module = try runtime.newTable();
        try module.rawSet(runtime.allocator, .{ .string = "run" }, try runtime.makeFunctionKnown(1, run, &.{}));
        try module.rawSet(runtime.allocator, .{ .string = "buffered" }, try runtime.makeFunction(2, rt.stabilizeBuffered(runBuffered), &.{}));
        try module.rawSet(runtime.allocator, .{ .string = "empty" }, try runtime.makeFunction(3, rt.stabilizeBuffered(runEmpty), &.{}));
        try module.rawSet(runtime.allocator, .{ .string = "nil_return" }, try runtime.makeFunction(4, rt.stabilizeBuffered(runNil), &.{}));
        try module.rawSet(runtime.allocator, .{ .string = "error_nil" }, try runtime.makeFunction(5, rt.stabilizeBuffered(runErrorNil), &.{}));
        try module.rawSet(runtime.allocator, .{ .string = "value" }, .{ .number = 17 });
        const callable_table = try runtime.newTable();
        const metatable = try runtime.newTable();
        try metatable.rawSet(runtime.allocator, .{ .string = "__call" }, try runtime.makeFunctionKnown(1, run, &.{}));
        callable_table.metatable = metatable;
        try module.rawSet(runtime.allocator, .{ .string = "callable_table" }, .{ .table = callable_table });
        const out = try std.heap.smp_allocator.alloc(Value, 1);
        out[0] = .{ .table = module };
        return out;
    }
    fn run(runtime: *rt.Context, _: rt.Captures, args: []const Value) ![]const Value {
        const ok = args.len != 0 and args[0] == .table and runtime.current_frame == args[0].table;
        const out = try std.heap.smp_allocator.alloc(Value, 1);
        out[0] = .{ .boolean = ok };
        return out;
    }
    fn runBuffered(runtime: *rt.Context, _: rt.Captures, args: []const Value, buffer: ?[]Value) ![]const Value {
        const ok = args.len == 1 and args[0] == .table and runtime.current_frame == args[0].table and
            buffer != null and buffer.?.len == 1;
        const out = try rt.returnBuffer(buffer, 2);
        rt.storeReturn(out, 0, .{ .boolean = ok });
        rt.storeReturn(out, 1, .{ .number = 9 });
        return out;
    }
    fn runEmpty(_: *rt.Context, _: rt.Captures, _: []const Value, buffer: ?[]Value) ![]const Value {
        return try rt.returnBuffer(buffer, 0);
    }
    fn runNil(_: *rt.Context, _: rt.Captures, _: []const Value, buffer: ?[]Value) ![]const Value {
        const out = try rt.returnBuffer(buffer, 1);
        rt.storeReturn(out, 0, .nil);
        return out;
    }
    fn runErrorNil(runtime: *rt.Context, _: rt.Captures, _: []const Value, _: ?[]Value) ![]const Value {
        runtime.setLuaError(.nil);
        return error.LuaRaised;
    }
};

test "AOT frame invoke binds current frame around numeric module call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
    defer runtime.deinit();
    const functions = [_]rt.FunctionFn{ rt.stabilize(InvokeProbe.root), rt.stabilize(InvokeProbe.run) };
    runtime.module_root_entries = &functions;
    runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
    const frame = try makeFrame(&runtime, "Module:X", &.{}, null);
    try std.testing.expect(runtime.current_frame == null);
    const out = try invoke(&runtime, "Module:X", "run", frame);
    defer rt.freeResults(out);
    try std.testing.expect(out.len == 1 and out[0] == .boolean and out[0].boolean);
    try std.testing.expect(runtime.current_frame == null);

    var slot: [1]Value = undefined;
    const legacy = try invokeFixed(&runtime, "Module:X", "run", frame, &slot);
    defer legacy.deinit();
    try std.testing.expect(legacy.owned and legacy.values.len == 1 and legacy.values[0].boolean);
    try std.testing.expect(runtime.current_frame == null);

    const buffered = try invokeModuleIdFixed(&runtime, 0, "Module:X", "buffered", frame, &slot);
    defer buffered.deinit();
    try std.testing.expect(!buffered.owned and buffered.values.len == 1 and buffered.values.ptr == slot[0..].ptr);
    try std.testing.expect(buffered.values[0].boolean);
    try std.testing.expect(runtime.current_frame == null);

    const empty = try invokeFixed(&runtime, "Module:X", "empty", frame, &slot);
    defer empty.deinit();
    try std.testing.expect(!empty.owned and empty.values.len == 0);
    const nil_result = try invokeFixed(&runtime, "Module:X", "nil_return", frame, &slot);
    defer nil_result.deinit();
    try std.testing.expect(!nil_result.owned and nil_result.values.len == 1 and nil_result.values[0] == .nil);
    try std.testing.expect(runtime.current_frame == null);

    try std.testing.expectError(error.AotCallFailed, invokeFixed(&runtime, "Module:X", "error_nil", frame, &slot));
    try std.testing.expect(runtime.last_error_present and runtime.last_error == .nil);
    try std.testing.expect(runtime.current_frame == null);
    runtime.clearLuaError();
    runtime.clearAotErrorName();
    const old_limit = runtime.max_depth;
    runtime.max_depth = 0;
    try std.testing.expectError(error.CallDepth, invokeFixed(&runtime, "Module:X", "buffered", frame, &slot));
    runtime.max_depth = old_limit;
    try std.testing.expect(runtime.depth == 0 and runtime.current_frame == null);
}

test "invoke validates named exports before every dispatch path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
    defer runtime.deinit();
    const functions = [_]rt.FunctionFn{ rt.stabilize(InvokeProbe.root), rt.stabilize(InvokeProbe.run) };
    runtime.module_root_entries = &functions;
    runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
    const frame = try makeFrame(&runtime, "Module:X", &.{}, null);
    var slot: [1]Value = undefined;
    const cases = [_]struct { name: []const u8, failure: anyerror }{
        .{ .name = "missing", .failure = error.InvokeFunctionMissing },
        .{ .name = "value", .failure = error.InvokeExportNotFunction },
        .{ .name = "callable_table", .failure = error.InvokeExportNotFunction },
    };
    for (cases) |case| {
        try std.testing.expectError(case.failure, invoke(&runtime, "Module:X", case.name, frame));
        try std.testing.expectError(case.failure, invokeFixed(&runtime, "Module:X", case.name, frame, &slot));
        try std.testing.expectError(case.failure, invokeModuleId(&runtime, 0, "Module:X", case.name, frame));
        try std.testing.expectError(case.failure, invokeModuleIdFixed(&runtime, 0, "Module:X", case.name, frame, &slot));
        try std.testing.expect(runtime.current_frame == null and runtime.depth == 0);
        try std.testing.expect(!runtime.last_error_present and runtime.aotErrorName() == null);
    }
    const valid = try invokeModuleIdFixed(&runtime, 0, "Module:X", "run", frame, &slot);
    defer valid.deinit();
    try std.testing.expect(valid.values.len == 1 and valid.values[0].boolean);
}

test "current frame access is page-sensitive for reusable module roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.init(arena.allocator(), 0);
    defer runtime.deinit();
    const frame = try makeFrame(&runtime, "Module:X", &.{}, null);
    runtime.current_frame = frame.table;

    var observed = false;
    const previous = rt.beginLoadDataEffectProbe(&observed);
    defer rt.endLoadDataEffectProbe(previous);
    const out = try currentFrameCall(null, &runtime, &.{});
    defer rt.freeResults(out);
    try std.testing.expect(observed);
}

const InvokeModuleBoundaryProbe = struct {
    fn result(value: Value) ![]const Value {
        const out = try std.heap.smp_allocator.alloc(Value, 1);
        out[0] = value;
        return out;
    }
    fn scalar(comptime value: Value) rt.FunctionFn {
        return rt.stabilize(struct {
            fn root(_: *rt.Context, _: rt.Captures, _: []const Value) ![]const Value {
                return result(value);
            }
        }.root);
    }
    fn failure(comptime err: anyerror) rt.FunctionFn {
        return rt.stabilize(struct {
            fn fail(_: *rt.Context, _: rt.Captures, _: []const Value) ![]const Value {
                return err;
            }
        }.fail);
    }
    fn callableRoot(runtime: *rt.Context, _: rt.Captures, _: []const Value) ![]const Value {
        return result(try runtime.makeFunctionKnown(1, InvokeProbe.run, &.{}));
    }
    fn indexRoot(runtime: *rt.Context, _: rt.Captures, _: []const Value) ![]const Value {
        const exports = try runtime.newTable();
        const meta = try runtime.newTable();
        const inherited = try runtime.newTable();
        try inherited.rawSet(runtime.allocator, .{ .string = "run" }, try runtime.makeFunctionKnown(1, InvokeProbe.run, &.{}));
        try meta.rawSet(runtime.allocator, .{ .string = "__index" }, .{ .table = inherited });
        exports.metatable = meta;
        return result(.{ .table = exports });
    }
    fn failedExport(comptime err: anyerror, comptime index: bool) rt.FunctionFn {
        return rt.stabilize(struct {
            fn root(runtime: *rt.Context, _: rt.Captures, _: []const Value) ![]const Value {
                const exports = try runtime.newTable();
                const call = try runtime.makeFunction(1, failure(err), &.{});
                if (index) {
                    const meta = try runtime.newTable();
                    try meta.rawSet(runtime.allocator, .{ .string = "__index" }, call);
                    exports.metatable = meta;
                } else try exports.rawSet(runtime.allocator, .{ .string = "run" }, call);
                return result(.{ .table = exports });
            }
        }.root);
    }
    fn expectFailure(runtime: *rt.Context, frame: Value, expected: anyerror) !void {
        var slot: [1]Value = undefined;
        try std.testing.expectError(expected, invoke(runtime, "Module:X", "run", frame));
        try std.testing.expectError(expected, invokeFixed(runtime, "Module:X", "run", frame, &slot));
        try std.testing.expectError(expected, invokeModuleId(runtime, 0, "Module:X", "run", frame));
        try std.testing.expectError(expected, invokeModuleIdFixed(runtime, 0, "Module:X", "run", frame, &slot));
        try std.testing.expectError(expected, invokeText(runtime, null, "Module:X", "run", frame));
        try std.testing.expectError(expected, invokeText(runtime, 0, "Module:X", "run", frame));
        try std.testing.expect(runtime.current_frame == null and runtime.depth == 0);
    }
    fn expectSuccess(runtime: *rt.Context, frame: Value, name: []const u8) !void {
        const direct = try invoke(runtime, "Module:X", name, frame);
        defer rt.freeResults(direct);
        try std.testing.expect(direct.len == 1 and direct[0] == .boolean and direct[0].boolean);
        const numeric = try invokeModuleId(runtime, 0, "Module:X", name, frame);
        defer rt.freeResults(numeric);
        try std.testing.expect(numeric.len == 1 and numeric[0] == .boolean and numeric[0].boolean);
        var slot: [1]Value = undefined;
        const fixed = try invokeFixed(runtime, "Module:X", name, frame, &slot);
        defer fixed.deinit();
        try std.testing.expect(fixed.values.len == 1 and fixed.values[0].boolean);
        const numeric_fixed = try invokeModuleIdFixed(runtime, 0, "Module:X", name, frame, &slot);
        defer numeric_fixed.deinit();
        try std.testing.expect(numeric_fixed.values.len == 1 and numeric_fixed.values[0].boolean);
        if (name.len == 0) {
            // The four direct-call APIs above retain callable module values;
            // #invoke requires an export table even for an empty export key.
            try std.testing.expectError(error.InvokeModuleNotTable, invokeText(runtime, null, "Module:X", name, frame));
            try std.testing.expectError(error.InvokeModuleNotTable, invokeText(runtime, 0, "Module:X", name, frame));
        } else {
            const text = try invokeText(runtime, null, "Module:X", name, frame);
            const numeric_text = try invokeText(runtime, 0, "Module:X", name, frame);
            try std.testing.expectEqualStrings("true", text);
            try std.testing.expectEqualStrings("true", numeric_text);
        }
        try std.testing.expect(runtime.current_frame == null and runtime.depth == 0);
    }
};

test "named invoke rejects non table module returns before every export lookup" {
    const P = InvokeModuleBoundaryProbe;
    for ([_]rt.FunctionFn{
        rt.stabilizeBuffered(InvokeProbe.runEmpty), P.scalar(.nil),
        P.scalar(.{ .boolean = true }), P.scalar(.{ .boolean = false }),
        P.scalar(.{ .number = 17 }), P.scalar(.{ .string = "not exports" }),
        rt.stabilize(P.callableRoot),
    }, 0..) |root, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
        defer runtime.deinit();
        const functions = [_]rt.FunctionFn{root};
        runtime.module_root_entries = &functions;
        runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
        const frame = try makeFrame(&runtime, "Module:X", &.{}, null);
        const required = try runtime.requireByName("Module:X");
        // Generic require retains the normal no-return/nil sentinel.
        if (i < 2) try std.testing.expect(required == .boolean and required.boolean);
        if (i == 3) try std.testing.expect(required == .boolean and !required.boolean);
        try P.expectFailure(&runtime, frame, error.InvokeModuleNotTable);
        try std.testing.expect(!runtime.last_error_present and runtime.aotErrorName() == null);
        try std.testing.expectError(error.IndexType, runtime.getIndex(.{ .boolean = true }, .{ .string = "run" }));
    }
}

test "invoke module validation preserves table index and empty name direct calls" {
    const P = InvokeModuleBoundaryProbe;
    for ([_]rt.FunctionFn{ rt.stabilize(P.indexRoot), rt.stabilize(P.callableRoot) }, 0..) |root, i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
        defer runtime.deinit();
        const functions = [_]rt.FunctionFn{root};
        runtime.module_root_entries = &functions;
        runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
        const frame = try makeFrame(&runtime, "Module:X", &.{}, null);
        try P.expectSuccess(&runtime, frame, if (i == 0) "run" else "");
    }
}

test "invoke module validation preserves initialization index and export failures" {
    const P = InvokeModuleBoundaryProbe;
    inline for (.{ error.IndexType, error.OutOfMemory, error.Timeout }) |failure| {
        for ([_]rt.FunctionFn{ P.failure(failure), P.failedExport(failure, false), P.failedExport(failure, true) }) |root| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
            defer runtime.deinit();
            const functions = [_]rt.FunctionFn{root};
            runtime.module_root_entries = &functions;
            runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
            const frame = try makeFrame(&runtime, "Module:X", &.{}, null);
            try P.expectFailure(&runtime, frame, error.AotCallFailed);
            try std.testing.expectEqualStrings(@errorName(failure), runtime.aotErrorName().?);
            try std.testing.expect(!runtime.last_error_present);
        }
    }
}

test "Scribunto text invocation resolves empty exports and rechecks mutation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
    defer runtime.deinit();
    const functions = [_]rt.FunctionFn{rt.stabilize(InvokeProbe.root)};
    runtime.module_root_entries = &functions;
    runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
    const current = try makeFrame(&runtime, "Module:X", &.{}, null);
    const exports = (try runtime.requireByName("Module:X")).table;
    const call = exports.rawGet(.{ .string = "run" }).?;
    const callable_table = exports.rawGet(.{ .string = "callable_table" }).?;
    for ([_]?u32{ null, 0 }) |module_id| {
        try exports.rawSet(runtime.allocator, .{ .string = "" }, call);
        try std.testing.expectEqualStrings("true", try invokeText(&runtime, module_id, "Module:X", "", current));
        // Empty export identity is not cached across mutation, and a table
        // with __call is not a Scribunto function export.
        for ([_]struct { value: Value, failure: anyerror }{
            .{ .value = .{ .number = 17 }, .failure = error.InvokeExportNotFunction },
            .{ .value = callable_table, .failure = error.InvokeExportNotFunction },
            .{ .value = .nil, .failure = error.InvokeFunctionMissing },
        }) |case| {
            try exports.rawSet(runtime.allocator, .{ .string = "" }, case.value);
            try std.testing.expectError(case.failure, invokeText(&runtime, module_id, "Module:X", "", current));
            try std.testing.expect(runtime.current_frame == null and runtime.depth == 0);
        }
        // Normal Lua __index lookup also applies to the exact empty key.
        const inherited = try runtime.newTable();
        try inherited.rawSet(runtime.allocator, .{ .string = "" }, call);
        const meta = try runtime.newTable();
        try meta.rawSet(runtime.allocator, .{ .string = "__index" }, .{ .table = inherited });
        exports.metatable = meta;
        try std.testing.expectEqualStrings("true", try invokeText(&runtime, module_id, "Module:X", "", current));
        exports.metatable = null;
        try std.testing.expectError(error.InvokeFunctionMissing, invokeText(&runtime, module_id, "Module:X", "", current));
        try std.testing.expect(!runtime.last_error_present and runtime.aotErrorName() == null);
    }
}

test "Scribunto empty export preserves module and index error boundaries" {
    const P = InvokeModuleBoundaryProbe;
    for ([_]rt.FunctionFn{ P.scalar(.{ .number = 17 }), rt.stabilize(P.callableRoot) }) |root| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
        defer runtime.deinit();
        const functions = [_]rt.FunctionFn{root};
        runtime.module_root_entries = &functions;
        runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
        const current = try makeFrame(&runtime, "Module:X", &.{}, null);
        for ([_]?u32{ null, 0 }) |module_id|
            try std.testing.expectError(error.InvokeModuleNotTable, invokeText(&runtime, module_id, "Module:X", "", current));
        try std.testing.expect(runtime.current_frame == null and runtime.depth == 0);
    }
    inline for (.{ error.IndexType, error.OutOfMemory, error.Timeout }) |failure| {
        for ([_]rt.FunctionFn{ P.failure(failure), P.failedExport(failure, true) }) |root| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var runtime = try rt.Context.initProgram(arena.allocator(), 0, 1);
            defer runtime.deinit();
            const functions = [_]rt.FunctionFn{root};
            runtime.module_root_entries = &functions;
            runtime.configureModules(null, InvokeProbe.lookup, InvokeProbe.name);
            const current = try makeFrame(&runtime, "Module:X", &.{}, null);
            for ([_]?u32{ null, 0 }) |module_id| {
                try std.testing.expectError(error.AotCallFailed, invokeText(&runtime, module_id, "Module:X", "", current));
                try std.testing.expectEqualStrings(@errorName(failure), runtime.aotErrorName().?);
                try std.testing.expect(runtime.current_frame == null and runtime.depth == 0);
                runtime.clearLuaError();
                runtime.clearAotErrorName();
            }
        }
    }
}
