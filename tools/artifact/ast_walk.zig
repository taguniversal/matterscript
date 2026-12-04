//! Hand-written structural walk over network.Network. Each `walk*`
//! function calls `v.*` hooks in a fixed, documented order. Adding a
//! new AST field means adding a call here and a hook in the Visitor.
const std = @import("std");
const matterscript = @import("matterscript");
const parser = matterscript.ipl_parser;
const network = matterscript.network;

pub const Visitor = struct {
    ctx: *anyopaque,

    on_network_enter: *const fn (ctx: *anyopaque, n: *const network.Network) anyerror!void,
    on_network_leave: *const fn (ctx: *anyopaque, n: *const network.Network) anyerror!void,

    on_definition_enter: *const fn (ctx: *anyopaque, d: *const network.Definition) anyerror!void,
    on_definition_leave: *const fn (ctx: *anyopaque, d: *const network.Definition) anyerror!void,

    on_invocation: *const fn (ctx: *anyopaque, inv: *const network.Invocation) anyerror!void,
    on_entry: *const fn (ctx: *anyopaque, e: *const network.EntryInvocation) anyerror!void,

    on_statement_enter: *const fn (ctx: *anyopaque, s: *const network.Statement) anyerror!void,
    on_statement_leave: *const fn (ctx: *anyopaque, s: *const network.Statement) anyerror!void,

    on_arg: *const fn (ctx: *anyopaque, a: *const network.Arg) anyerror!void,

    on_expr_enter: *const fn (ctx: *anyopaque, e: *const network.Expr) anyerror!void,
    on_expr_leave: *const fn (ctx: *anyopaque, e: *const network.Expr) anyerror!void,

    on_free_destination: *const fn (ctx: *anyopaque, name: []const u8) anyerror!void,
    on_rule: *const fn (ctx: *anyopaque, r: *const network.NeighborhoodRule) anyerror!void,
};

pub fn walkNetwork(v: Visitor, n: *const network.Network) !void {
    try v.on_network_enter(v.ctx, n);

    for (n.definitions) |*d| try walkDefinition(v, d);
    for (n.invocations) |*inv| try v.on_invocation(v.ctx, inv);
    for (n.entries) |*e| try v.on_entry(v.ctx, e);
    for (n.free_destinations) |name| try v.on_free_destination(v.ctx, name);
    for (n.rules) |*r| try v.on_rule(v.ctx, r);

    try v.on_network_leave(v.ctx, n);
}

pub fn walkDefinition(v: Visitor, d: *const network.Definition) !void {
    try v.on_definition_enter(v.ctx, d);
    for (d.sources) |*a| try v.on_arg(v.ctx, a);
    for (d.destinations) |*a| try v.on_arg(v.ctx, a);
    for (d.resolution) |*s| try walkStatement(v, s);
    for (d.contained) |*c| try walkDefinition(v, c);
    try v.on_definition_leave(v.ctx, d);
}

pub fn walkStatement(v: Visitor, s: *const network.Statement) !void {
    try v.on_statement_enter(v.ctx, s);
    switch (s.*) {
        .fill => |f| {
            if (f.parsed_expr) |e| try walkExpr(v, e);
        },
        .invoke => |inv| {
            for (inv.sources) |*a| try v.on_arg(v.ctx, a);
            for (inv.destinations) |*a| try v.on_arg(v.ctx, a);
        },
        .pure_value => {},
        .directive => |dir| {
            for (dir.rules) |*r| try v.on_rule(v.ctx, r);
        },
    }
    try v.on_statement_leave(v.ctx, s);
}

pub fn walkExpr(v: Visitor, e: *const network.Expr) !void {
    try v.on_expr_enter(v.ctx, e);
    if (e.kind == .call) {
        for (e.args) |arg| try walkExpr(v, arg);
    }
    try v.on_expr_leave(v.ctx, e);
}