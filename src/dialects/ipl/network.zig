// network.zig
// Abstract Syntax Tree for the MatterScript Invocation Language
// Based on Karl Fant's Invocation Language from Computer Science Reconsidered
//
// Authoritative grammar from Fant (2007) p.203:
//
//   Invocation:  NAME($place1 $place2)(placeA<> placeB<>)
//     - first list:  destination places — values flow IN from caller
//     - second list: source places — values flow OUT to caller
//
//   Definition:  NAME[(placeA<> placeB<>)($result1 $result2) ... : ... ]
//     - first list:  source places — values flow IN to the definition
//     - second list: destination places — values flow OUT of the definition
//
// This is the opposite order from a naive reading:
//   In a definition, source places RECEIVE tokens from the outside.
//   In a definition, destination places EMIT tokens to the outside.
//
// Completeness semantics:
//   A destination place is incomplete (NULL) until the resolving expression fills it.
//   A definition cannot emit until all its destination places are filled.
//   Missing table entries remain NULL indefinitely — no error, no completion.

const std = @import("std");

const core = @import("parser/core.zig");

pub const SpatialDomainKind = enum {
    spatial1d,
    spatial2d,
    spatial3d,
    // future domains: spatial1d, etc.
};

pub const RuntimeKind = enum {
    consumable,
    // the ordinary, persistent-signal model is the unmarked default —
    // untagged definitions need no @runtime directive at all
};

pub fn parseRuntimeAnnotation(p: *core.Parser) !RuntimeKind {
    try p.expect('(');
    p.skipWhitespaceAndComments();
    const kind_str = try p.readName();
    p.skipWhitespaceAndComments();
    try p.expect(')');

    if (std.mem.eql(u8, kind_str, "consumable")) return .consumable;
    return error.UnknownRuntimeKind;
}

pub const ValueBounds = struct {
    min: i64,
    max: i64,
};

pub const DomainSpec = struct {
    kind: SpatialDomainKind,
    /// 2D grid dimensions [width, height] or spatial sizes
    size: ?[2]usize = null,
    /// Output state clamping range for generator evaluation
    value_bounds: ?ValueBounds = null,
};

pub fn parseDomainSpec(p: *core.Parser) !DomainSpec {
    // 1. Consume opening parenthesis: '('
    try p.expect('(');
    p.skipWhitespaceAndComments();

    // 2. Read domain kind string: "spatial1d", "spatial2d", "spatial3d"
    const kind_str = try p.readName();
    const kind: SpatialDomainKind = if (std.mem.eql(u8, kind_str, "spatial1d"))
        .spatial1d
    else if (std.mem.eql(u8, kind_str, "spatial2d"))
        .spatial2d
    else if (std.mem.eql(u8, kind_str, "spatial3d"))
        .spatial3d
    else
        return error.UnknownDomainKind;

    p.skipWhitespaceAndComments();

    var size: ?[2]usize = null;
    var value_bounds: ?ValueBounds = null;

    // 3. Parse optional named parameters (e.g., `, size: [300, 500]` or `, range: [0, 15]`)
    while (p.peek() == ',') {
        p.pos += 1; // Consume ','
        p.skipWhitespaceAndComments();

        // Handle trailing comma before ')'
        if (p.peek() == ')') break;

        const param_name = try p.readName();
        p.skipWhitespaceAndComments();
        try p.expect(':');
        p.skipWhitespaceAndComments();

        if (std.mem.eql(u8, param_name, "size")) {
            try p.expect('[');
            p.skipWhitespaceAndComments();

            // Read X dimension (width)
            const x_str = try p.readName();
            const width = try std.fmt.parseInt(usize, x_str, 10);
            p.skipWhitespaceAndComments();

            try p.expect(',');
            p.skipWhitespaceAndComments();

            // Read Y dimension (height)
            const y_str = try p.readName();
            const height = try std.fmt.parseInt(usize, y_str, 10);
            p.skipWhitespaceAndComments();

            try p.expect(']');
            p.skipWhitespaceAndComments();

            size = .{ width, height };
        } else if (std.mem.eql(u8, param_name, "range")) {
            try p.expect('[');
            p.skipWhitespaceAndComments();

            // Read min bound
            const min_val = try p.readInteger();
            p.skipWhitespaceAndComments();

            try p.expect(',');
            p.skipWhitespaceAndComments();

            // Read max bound
            const max_val = try p.readInteger();
            p.skipWhitespaceAndComments();

            try p.expect(']');
            p.skipWhitespaceAndComments();

            value_bounds = .{ .min = min_val, .max = max_val };
        } else {
            return error.UnknownDomainParameter;
        }
    }

    try p.expect(')');

    return DomainSpec{
        .kind = kind,
        .size = size,
        .value_bounds = value_bounds,
    };
}

pub const PlaceKind = enum {
    /// source place: name<>
    /// In a definition: receives tokens from outside (input to the definition)
    /// In an invocation: receives tokens from the definition (output from invocation)
    source,
    /// destination place: $name
    /// In a definition: emits tokens to outside (output of the definition)
    /// In an invocation: provides tokens to the definition (input to invocation)
    destination,
};

pub const Place = struct {
    name: []const u8, // "" means unnamed — the abbreviated single-return
    // form (Fant §12.3.4), associates implicitly to
    // the invocation's own place
    kind: PlaceKind,
    content: ?[]const u8 = null, // literal content between < and >, if
    // present (e.g. state<S0>, value<0>)
    group: ?*const PlaceGroup = null,
};

pub const PlaceGroupKind = enum {
    bundle, // signal groups [..]
    mutex, // Mutually exclusive signals {..}
    arbitration, // Expresses nondeterministic flow competition {{...}}
};

pub const PlaceGroup = struct {
    kind: PlaceGroupKind,
    places: []const Arg, // Recursive / composite support
};

/// A formal-to-actual correspondence for one invocation argument.
/// For an ordinary scalar binding, `caller` is the caller-scope
/// wire name and `members` is empty. For an arbitration binding,
/// `caller` is a synthesized virtual wire name (arbiter_N_formal)
/// and `members` holds the caller-scope wires that compete to feed
/// it; at fire time, whichever member is valid is copied to the
/// virtual wire.
pub const Binding = struct {
    callee: []const u8,
    caller: []const u8,
    /// Caller-scope places competing for this formal. Empty for
    /// ordinary bindings. When non-empty, `caller` is the synthesized
    /// virtual wire's name, and the runtime must resolve one member
    /// onto it before the rule fires.
    members: []const []const u8 = &.{},
};

pub const Directive = struct {
    name: []const u8,
    args: []const u8, // raw text; empty if this directive used {} instead of ()
    rules: []const NeighborhoodRule = &.{}, // populated only for @name { ... } blocks
};
/// A single entry in an explicit key:value constant table.
pub const TableEntry = struct {
    key: []const u8,
    value: []const u8,
};

/// Input variable declaration in a generate block.
pub const InputDecl = struct {
    name: []const u8,
    min: i64,
    max: i64,
};

/// Named integer constant in a generate block.
pub const ConstDecl = struct {
    name: []const u8,
    value: i64,
};

pub const BinaryOp = enum { add, sub, mul, div };

pub const ExprKind = enum {
    integer,
    variable, // $name — references a source place value
    constant, // name  — references a const decl
    call,
};

pub const Expr = struct {
    kind: ExprKind,
    int_val: i64 = 0,
    name: []const u8 = "",
    op: BinaryOp = .add,
    left: ?*Expr = null,
    right: ?*Expr = null,
    func: []const u8 = "",
    args: []const *Expr = &.{},
};

pub const NeighborhoodRule = struct {
    pattern: []const []const u8, // e.g. ["*", "1", "5"] — "*" is wildcard
    value: []const u8,
};

pub const GenerateBlock = struct {
    expr: ?*Expr = null,
    domain: ?DomainSpec = null,
    rules: []const NeighborhoodRule = &.{},
};

pub const TableKind = union(enum) {
    explicit: []const TableEntry,
    generate: GenerateBlock,
};

pub const TableDef = struct {
    composed_name: []const u8,
    kind: TableKind,
};

pub const SourceFill = struct {
    /// The destination place being filled (output of definition)
    dest_name: []const u8,
    /// The expression whose value fills the place
    expr: []const u8,
    /// Parsed expression when the fill contains an unresolved invocation.
    parsed_expr: ?*const Expr = null,
};

pub const ArgKind = enum {
    place,
    literal,
    expression,
    group,
};

pub const Arg = struct {
    kind: ArgKind,
    name: []const u8 = "",
    text: []const u8 = "",
    group: ?*const PlaceGroup = null,
    /// Direction marker for .place args: .source for `name<>`,
    /// .destination for `$name`, null for literals/groups/expressions
    /// and for the bare-identifier fallback (which the validator
    /// treats as an error).
    direction: ?PlaceKind = null,
    /// Initial content for a source place, written `name<content>`.
    /// Only meaningful when .kind = .place and .direction = .source.
    /// The content is a single token (numeric or symbolic — IPL
    /// makes no distinction), matching the insert-content grammar
    /// used elsewhere.
    content: ?[]const u8 = null,
};

pub const Invocation = struct {
    label: ?[]const u8 = null,
    name: []const u8,
    sources: []const Arg,
    destinations: []const Arg,
};

pub const Statement = union(enum) {
    fill: SourceFill,
    invoke: Invocation,
    pure_value: []const u8, // a bare name-composition or literal with no
    // explicit fill/invocation syntax — Fant's "Pure Value
    // Expression" and the abbreviated "Constant Definition" form
    // (e.g. the "1" inside "0[1]"). Semantics/resolution deferred.
    directive: Directive,
};

pub const Definition = struct {
    name: []const u8,
    sources: []const Arg,
    destinations: []const Arg,
    domain_spec: ?DomainSpec = null,
    runtime_kind: ?RuntimeKind = null,
    generateBlock: ?GenerateBlock = null,
    resolution: []const Statement,
    constants: []const TableDef,
    contained: []const Definition = &.{}, // definitions nested inside
    // this one's brackets, after the resolution's ':' separator
    // (§12.3.2) — ranges from full sub-networks (FULLADD's nested
    // OR/AND/NOT) down to bare constant definitions (0[1], 1[2]).
    // Name resolution and VHDL emission are deliberately deferred.
};

/// Top-level entry invocation.
/// NAME($arg1 $arg2)(output1<> output2<>)
pub const EntryInvocation = struct {
    name: []const u8,
    label: ?[]const u8 = null,
    sources: []const Arg,
    destinations: []const Arg,
};

pub const Network = struct {
    definitions: []const Definition = &.{},
    invocations: []const Invocation = &.{},
    entries: []const EntryInvocation = &.{},
    free_destinations: []const []const u8 = &.{}, // bare $name references
    // appearing at the top level of the network, outside any
    // invocation or definition syntax — Fant's "outlying
    // destination places" (§12.7). Zero or more may appear,
    // anywhere in the string. Each participates through name
    // correspondence with a source place of the same name
    // elsewhere — including, in feedback cases like Example 12.41's
    // value<>/$value, the very invocation that precedes it.
    // Semantics/VHDL emission are deliberately deferred here —
    // this only captures the syntax.
    rules: []const NeighborhoodRule = &.{},
};


pub fn dumpAst(def: Definition) void {
    std.debug.print("\n=== AST DUMP FOR: {s} ===\n", .{def.name});
    std.debug.print("Sources ({d}):\n", .{def.sources.len});
    for (def.sources, 0..) |s, i| {
        std.debug.print("  [{d}] kind={s}, name='{s}', text='{s}'\n", .{ i, @tagName(s.kind), s.name, s.text });
    }
    std.debug.print("Destinations ({d}):\n", .{def.destinations.len});
    for (def.destinations, 0..) |d, i| {
        std.debug.print("  [{d}] kind={s}, name='{s}', text='{s}'\n", .{ i, @tagName(d.kind), d.name, d.text });
    }
    std.debug.print("Resolution ({d}):\n", .{def.resolution.len});
    for (def.resolution, 0..) |stmt, i| {
        std.debug.print("  [{d}] tag={s}\n", .{ i, @tagName(stmt) });
        switch (stmt) {
            .fill => |f| std.debug.print("      fill: dest='{s}', expr='{s}'\n", .{ f.dest_name, f.expr }),
            .pure_value => |v| std.debug.print("      pure_value: '{s}'\n", .{v}),
            .invoke => |inv| std.debug.print("      invoke: name='{s}', label='{s}'\n", .{ inv.name, inv.label orelse "none" }),
            else => {},
        }
    }
    std.debug.print("Contained ({d}):\n", .{def.contained.len});
    for (def.contained, 0..) |c, i| {
        std.debug.print("  [{d}] name='{s}', resolution.len={d}\n", .{ i, c.name, c.resolution.len });
    }
    std.debug.print("===============================\n", .{});
}
