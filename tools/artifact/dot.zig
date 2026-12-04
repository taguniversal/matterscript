//! Network → Graphviz DOT. One node per AST element; identical
//! subterms get separate nodes (no CSE). Raw text lives in
//! tooltips so the diagram stays legible.
const std = @import("std");
const matterscript = @import("matterscript");
const parser = matterscript.ipl_parser;
const network = matterscript.network;

const walk = @import("ast_walk.zig");
const vocab = @import("vocabulary.zig");

const State = struct {
    writer: std.io.AnyWriter,
    next_id: usize = 0,
    // stack of "current parent id" for the edge we're about to draw
    parents: std.ArrayListUnmanaged(usize) = .empty,
    anon_counter: usize = 0,

    fn push(self: *State, id: usize) !void {
        try self.parents.append(self.writer.context.allocator orelse unreachable, id);
    }
    // NOTE: allocator handling is deferred to the caller; see emit().
    // (kept simple by passing an allocator explicitly below)
};
pub fn emit(
    scratch: std.mem.Allocator,
    writer: anytype,
    tag: []const u8,
    net: *const network.Network,
) !void {
    const w: *std.Io.Writer = switch (@typeInfo(@TypeOf(writer))) {
        .pointer => writer,
        else => @constCast(&writer),
    };
    try w.print("digraph \"{s}\" {{\n", .{tag});
    try w.writeAll("  rankdir=LR;\n");
    try w.writeAll("  node [shape=box, fontname=\"monospace\", fontsize=10];\n");

    var st = Emitter{
        .scratch = scratch,
        .w = w,
        .next_id = 0,
        .parent_stack = .empty,
        .anon_counter = 0,
    };
    defer st.parent_stack.deinit(scratch);

    try walk.walkNetwork(st.visitor(), net);
    try w.writeAll("}\n");
}

const Emitter = struct {
    scratch: std.mem.Allocator,
    w: *std.Io.Writer,
    next_id: usize,
    parent_stack: std.ArrayListUnmanaged(usize),
    anon_counter: usize,

    fn newNode(self: *Emitter, label: []const u8, tooltip: ?[]const u8, style: ?[]const u8) !usize {
        const id = self.next_id;
        self.next_id += 1;
        try self.w.print("  n{d} [label=\"{s}\"", .{ id, label });
        if (tooltip) |t| try self.w.print(", tooltip=\"{s}\"", .{t});
        if (style) |s| try self.w.print(", {s}", .{s});
        try self.w.writeAll("];\n");
        return id;
    }

    fn edge(self: *Emitter, from: usize, to: usize) !void {
        try self.w.print("  n{d} -> n{d};\n", .{ from, to });
    }

    fn attach(self: *Emitter, id: usize) !void {
        if (self.parent_stack.items.len > 0) {
            try self.edge(self.parent_stack.items[self.parent_stack.items.len - 1], id);
        }
    }

    fn visitor(self: *Emitter) walk.Visitor {
        return .{
            .ctx = self,
            .on_network_enter = onNetworkEnter,
            .on_network_leave = noopNetwork,
            .on_definition_enter = onDefEnter,
            .on_definition_leave = onDefLeave,
            .on_invocation = onInvocation,
            .on_entry = onEntry,
            .on_statement_enter = onStmtEnter,
            .on_statement_leave = onStmtLeave,
            .on_arg = onArg,
            .on_expr_enter = onExprEnter,
            .on_expr_leave = onExprLeave,
            .on_free_destination = onFreeDest,
            .on_rule = onRule,
        };
    }

    fn onNetworkEnter(ctx: *anyopaque, n: *const network.Network) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const id = try self.newNode("net", null, null);
        try self.attach(id);
        try self.parent_stack.append(self.scratch, id);
        _ = n;
    }
    fn noopNetwork(_: *anyopaque, _: *const network.Network) !void {}

    fn onDefEnter(ctx: *anyopaque, d: *const network.Definition) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = try std.fmt.allocPrint(self.scratch, "def\\n{s}", .{d.name});
        const id = try self.newNode(label, null, "style=dashed");
        try self.attach(id);
        try self.parent_stack.append(self.scratch, id);
    }
    fn onDefLeave(ctx: *anyopaque, _: *const network.Definition) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        _ = self.parent_stack.pop();
    }

    fn onInvocation(ctx: *anyopaque, inv: *const network.Invocation) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = try std.fmt.allocPrint(self.scratch, "invoke\\n{s}", .{inv.name});
        const id = try self.newNode(label, null, null);
        try self.attach(id);
        // Group args under the invocation for readability, but they
        // arrive via the walker via on_arg; push onto stack so they
        // hang under the invocation node.
        try self.parent_stack.append(self.scratch, id);
        for (inv.sources) |*a| try onArg(self, a);
        for (inv.destinations) |*a| try onArg(self, a);
        _ = self.parent_stack.pop();
    }

    fn onEntry(ctx: *anyopaque, e: *const network.EntryInvocation) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = try std.fmt.allocPrint(self.scratch, "entry\\n{s}", .{e.name});
        const id = try self.newNode(label, null, "shape=doubleoctagon");
        try self.attach(id);
        try self.parent_stack.append(self.scratch, id);
        for (e.sources) |*a| try onArg(self, a);
        for (e.destinations) |*a| try onArg(self, a);
        _ = self.parent_stack.pop();
    }

    fn onStmtEnter(ctx: *anyopaque, s: *const network.Statement) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = switch (s.*) {
            .fill => "fill",
            .invoke => "invoke",
            .pure_value => "pure_value",
            .directive => "directive",
        };
        var tooltip: ?[]const u8 = null;
        switch (s.*) {
            .pure_value => |t| tooltip = t,
            .fill => |f| if (f.parsed_expr == null) {
                tooltip = f.expr;
            },
            else => {},
        }
        const id = try self.newNode(label, tooltip, null);
        try self.attach(id);
        try self.parent_stack.append(self.scratch, id);
        // For .invoke statements, args are walked by ast_walk via
        // on_arg while this node is current — good. For .fill, the
        // parsed_expr tree hangs off this node too.
    }
    fn onStmtLeave(ctx: *anyopaque, _: *const network.Statement) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        _ = self.parent_stack.pop();
    }

    fn onArg(ctx: *anyopaque, a: *const network.Arg) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        var name_buf: [128]u8 = undefined;
        const name = if (a.name.len == 0) blk: {
            const n = self.anon_counter;
            self.anon_counter += 1;
            break :blk std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ vocab.ArgOps.anon_prefix, n }) catch "anon";
        } else a.name;

        const label = switch (a.kind) {
            .place =>  switch (a.direction orelse .source) {
                .source => if (a.content) |c|
                    try std.fmt.allocPrint(self.scratch, "src\\n{s}<{s}>", .{ name, c })
                else
                    try std.fmt.allocPrint(self.scratch, "src\\n{s}<>", .{name}),
                .destination => try std.fmt.allocPrint(self.scratch, "dst\\n${s}", .{name}),
            },
            .literal => try std.fmt.allocPrint(self.scratch, "lit\\n{s}", .{a.text}),
            .expression => try std.fmt.allocPrint(self.scratch, "expr\\n{s}", .{a.text}),
            .group => blk: {
                const gk = if (a.group) |g| g.kind else .bundle;
                break :blk try std.fmt.allocPrint(self.scratch, "{s}", .{vocab.groupOp(gk)});
            },
        };
        const id = try self.newNode(label, a.text, null);
        try self.attach(id);
        // Recurse into groups so nested args hang under the group.
        if (a.group) |g| {
            try self.parent_stack.append(self.scratch, id);
            for (g.places) |*sub| try onArg(self, sub);
            _ = self.parent_stack.pop();
        }
    }

    fn onExprEnter(ctx: *anyopaque, e: *const network.Expr) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = switch (e.kind) {
            .integer => try std.fmt.allocPrint(self.scratch, "int\\n{d}", .{e.int_val}),
            .variable => try std.fmt.allocPrint(self.scratch, "var\\n${s}", .{e.name}),
            .constant => try std.fmt.allocPrint(self.scratch, "const\\n{s}", .{e.name}),
            .call => try std.fmt.allocPrint(self.scratch, "call\\n{s}", .{e.func}),
        };
        const id = try self.newNode(label, null, null);
        try self.attach(id);
        try self.parent_stack.append(self.scratch, id);
    }
    fn onExprLeave(ctx: *anyopaque, _: *const network.Expr) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        _ = self.parent_stack.pop();
    }

    fn onFreeDest(ctx: *anyopaque, name: []const u8) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = try std.fmt.allocPrint(self.scratch, "free_dest\\n${s}", .{name});
        const id = try self.newNode(label, null, "shape=ellipse");
        try self.attach(id);
    }

    fn onRule(ctx: *anyopaque, r: *const network.NeighborhoodRule) !void {
        const self: *Emitter = @ptrCast(@alignCast(ctx));
        const label = try std.fmt.allocPrint(self.scratch, "rule\\n-> {s}", .{r.value});
        const id = try self.newNode(label, null, "shape=note");
        try self.attach(id);
    }
};