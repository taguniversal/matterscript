const std = @import("std");
const core = @import("core.zig");
const network: type = @import("../network.zig");
const arguments = @import("arguments.zig");
const expressions = @import("expressions.zig");
const directives = @import("directives.zig");
const statements = @import("statements.zig");
const groups = @import("groups.zig");
const syntax = @import("syntax.zig");
const boundary = @import("../vhdl/export/boundary.zig");
const validate_args = @import("validate_args.zig");

const testing = std.testing;

// ----------------------------------------------------------------
// Definition and entry invocation
// ----------------------------------------------------------------

pub const ParseMode = enum { top_level, contained_entry };

/// Parses a top-level network definition. Anonymous-return synthesis is
/// enabled: a definition with no destination list and a resolution that
/// implies a return value gets a synthesized `ms_result` destination.
pub fn parseDefinition(p: *core.Parser) anyerror!network.Definition {
    return parseDefinitionInMode(p, .top_level);
}

/// Parses a contained entry (a row inside another definition's `[ ... ]`
/// block). Anonymous-return synthesis is disabled: a contained entry's
/// shape is key→value, not name→return, and the validation layer
/// (`isLookupEntry`) rejects any entry that has destinations of its own.
pub fn parseDefinitionAsContainedEntry(p: *core.Parser) anyerror!network.Definition {
    return parseDefinitionInMode(p, .contained_entry);
}

fn parseDefinitionInMode(p: *core.Parser, mode: ParseMode) anyerror!network.Definition {
    const name = try groups.readCommaSeparatedName(p);
    try p.expect('[');

    p.skipWhitespaceAndComments();
    const sources: []const network.Arg = if (p.peek() == '(')
        try arguments.parseArgList(p, ')')
    else
        &.{};

    p.skipWhitespaceAndComments();
    const raw_destinations: []const network.Arg = if (p.peek() == '(')
        try arguments.parseArgList(p, ')')
    else
        &.{};

    // NEW: validate the four direction rules for definition header lists.
    {
        var buf: [256]u8 = undefined;
        const desc_src = std.fmt.bufPrint(
            &buf,
            "definition '{s}' source list",
            .{name},
        ) catch "definition source list";
        try validate_args.validateArgList(sources, .{
            .description = desc_src,
            .direction = .definition_source,
        });
        const desc_dst = std.fmt.bufPrint(
            &buf,
            "definition '{s}' destination list",
            .{name},
        ) catch "definition destination list";
        try validate_args.validateArgList(raw_destinations, .{
            .description = desc_dst,
            .direction = .definition_destination,
        });
    }

    p.skipWhitespaceAndComments();

    var domain_spec: ?network.DomainSpec = null;
    var generate_block: ?network.GenerateBlock = null;
    var runtime_kind: ?network.RuntimeKind = null;
    while (p.peek() == '@') {
        p.pos += 1; // Consume '@'
        const directive = try p.readName();
        p.skipWhitespaceAndComments();

        if (std.mem.eql(u8, directive, "domain")) {
            domain_spec = try parseDomainSpec(p);
            p.skipWhitespaceAndComments();
        } else if (std.mem.eql(u8, directive, "generate")) {
            // parseNeighborhoodRuleBlock expects and consumes '{'
            const rules = try directives.parseNeighborhoodRulesBlock(p);
            generate_block = network.GenerateBlock{
                .domain = domain_spec,
                .rules = rules,
            };
            p.skipWhitespaceAndComments();
        } else if (std.mem.eql(u8, directive, "runtime")) {
            runtime_kind = try network.parseRuntimeAnnotation(p);
            p.skipWhitespaceAndComments();
        } else {
            return error.UnknownDirective;
        }
    }

    p.skipWhitespaceAndComments();
    const raw_resolution = try parseResolution(p);
    const resolution = if (mode == .top_level)
        try boundary.normalizeFillDestinations(p.allocator, raw_resolution)
    else
        raw_resolution;

    _ = p.tryConsume(':');
    const section = try parseContainedSection(p, composedKeySegmentCount(resolution));
    try p.expect(']');

    // §12.3.4 — anonymous return. Only top-level definitions synthesize
    // a return destination; contained entries (key→value rows) have no
    // return of their own, and synthesis there produces a spurious
    // destination that the validation layer rejects.
    const destinations = if (mode == .top_level)
        try resolveDestinations(p.allocator, raw_destinations, resolution)
    else
        raw_destinations;

    // TAG-229: bare `[N]` in a contained-row bracket means "emit symbol N
    // on the (sole) destination". With more than one destination — or a
    // single group destination with more than one member — that is
    // ambiguous: nothing says which destination receives the symbol.
    // Require `[dest<sym>]` (which parses as an ordinary .fill) whenever
    // the containing definition's destination is not a single place.
    //
    // A row's bracket contents parse to:
    //   [0]       -> .pure_value = "0"     (bare, ambiguous)
    //   [0<0>]    -> .fill { dest="0", expr="0" }  (explicit)
    // so "has a .pure_value resolution" == "used the bare bracket".
    //
    // Only run for top-level definitions. A contained entry's own
    // `destinations` is empty (`raw_destinations == &.{}`), so without
    // the mode guard the check would trivially fire for every bare-
    // bracket row inside a valid singleton-destination definition like
    // TAG-160/137/143/142/190. The containing definition catches the
    // same rows from outside, where the destination count is known.
    //
    // Runs after resolveDestinations because a top-level definition
    // with no explicit destination list gets a synthesized `ms_result`
    // place destination (TAG-160 shape) — bare `[N]` is unambiguous
    // there, and the check must see that single synthesized
    // destination before deciding.
    if (mode == .top_level and runtime_kind != .consumable) {
        const dest_is_ambiguous =
            destinations.len != 1 or
            (destinations.len == 1 and destinations[0].kind == .group);
        if (dest_is_ambiguous) {
            for (section.contained) |row| {
                for (row.resolution) |stmt| {
                    if (stmt == .pure_value) {
                        std.debug.print(
                            "[ambiguous] def='{s}' dests={d} row='{s}' pv='{s}'\n",
                            .{ name, destinations.len, row.name, stmt.pure_value },
                        );
                        std.debug.print("[ambiguous] def='{s}' @{x} row='{s}' stmt={s}\n", .{
                            name, @intFromPtr(&section), row.name, @tagName(stmt),
                        });
                        return core.ParseError.AmbiguousContainedDestination;
                    }
                }
            }
        }
    }

    //DEBUG
    if (std.ascii.eqlIgnoreCase(name, "OR")) {
        std.debug.print("[OR-debug] def='{s}' @{x} first_row='{s}' res[0]={s}\n", .{
            name,                                         @intFromPtr(&section), section.contained[0].name,
            @tagName(section.contained[0].resolution[0]),
        });
        std.debug.print("[OR-debug] contained.len={d}\n", .{section.contained.len});
        for (section.contained, 0..) |row, i| {
            std.debug.print("[OR-debug] row[{d}] name='{s}' res.len={d}\n", .{ i, row.name, row.resolution.len });
            for (row.resolution) |stmt| {
                std.debug.print("[OR-debug]   stmt={s}\n", .{@tagName(stmt)});
            }
        }
    }
    // END DEBUG
    return network.Definition{
        .name = name,
        .sources = sources,
        .destinations = destinations,
        .domain_spec = domain_spec,
        .runtime_kind = runtime_kind,
        .generateBlock = generate_block,
        .resolution = resolution,
        .constants = section.constants,
        .contained = section.contained,
    };
}

fn resolveDestinations(
    allocator: std.mem.Allocator,
    raw: []const network.Arg,
    resolution: []const network.Statement,
) ![]const network.Arg {
    if (raw.len != 0) return raw;

    // Does the resolution provide a return value?
    var has_return_source = false;
    for (resolution) |stmt| {
        switch (stmt) {
            .fill => has_return_source = true,
            .pure_value => |v| {
                if (syntax.isKeyCompositionHeader(v)) has_return_source = true;
            },
            else => {},
        }
    }
    if (!has_return_source) return raw;

    const synthesized = try allocator.alloc(network.Arg, 1);
    synthesized[0] = .{ .kind = .place, .name = "ms_result" };
    return synthesized;
}

/// How many $-separated segments a contained row's composed key
/// is expected to have, derived from counting distinct $-referenced
/// names in a fill statement's expression (e.g. "$A$B()" → 2).
///
/// This is deliberately NOT def.sources.len: a definition can have
/// sources that aren't part of the lookup key at all — e.g. a
/// "steer"-selector pattern (fanout/fanin/dualfanin) where a single
/// $select()/$steer() reference picks between named cases like
/// "True"/"False" or "A"/"B"/"C"/"D", while the OTHER sources are
/// just data being routed, referenced inside the row bodies rather
/// than composed into the key. Using sources.len there would flag
/// those single-token case names as ambiguous multi-source keys when
/// they aren't keys at all in that sense. If no fill composes a key,
/// this returns 0 and AmbiguousComposedKey never fires for the row.
pub fn composedKeySegmentCount(resolution: []const network.Statement) usize {
    for (resolution) |stmt| {
        if (stmt != .fill) continue;
        var count: usize = 0;
        var i: usize = 0;
        const expr = stmt.fill.expr;
        while (i < expr.len) {
            if (expr[i] != '$') {
                i += 1;
                continue;
            }
            i += 1;
            const start = i;
            while (i < expr.len and (std.ascii.isAlphanumeric(expr[i]) or expr[i] == '_')) i += 1;
            if (i > start) count += 1;
        }
        if (count > 0) return count;
    }
    return 0;
}

/// Parses everything after a definition's resolution-terminating ':'
/// — Fant's "contained definitions" position (§12.3.2). Can hold
/// $-composed constant tables and/or genuine nested Definitions
/// (with their own sources/destinations/resolution), in any order.
///
/// `expected_segments` is the composed-key segment count derived by
/// composedKeySegmentCount above — NOT the enclosing definition's
/// source count. With more than one expected segment, a row name
/// must comma-separate each value (e.g. "0,0[0]"), since symbolic
/// values aren't fixed-width and a concatenated "00[0]" has no
/// reliable split point. See AmbiguousComposedKey.
pub fn parseContainedSection(p: *core.Parser, expected_segments: usize) anyerror!struct {
    constants: []const network.TableDef,
    contained: []const network.Definition,
} {
    var tables: std.ArrayListUnmanaged(network.TableDef) = .empty;
    var nested: std.ArrayListUnmanaged(network.Definition) = .empty;

    while (true) {
        p.skipWhitespaceAndComments();
        const c = p.peek() orelse break;
        if (c == ']') break;

        if (c == '$') {
            // Lookahead to distinguish constant table (`$a$b()`)
            // from contained row starting with `$` (`$A0,$B0[...]`).
            const save = p.pos;
            _ = p.advance();
            while (p.peek()) |ch| {
                if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$') {
                    _ = p.advance();
                } else break;
            }
            p.skipWhitespaceAndComments();
            const next = p.peek();
            p.pos = save;
            if (next == '(') {
                try tables.append(p.allocator, try parseOneConstantTable(p));
                continue;
            }
            // Otherwise fall through to the contained-row path below.
        }

        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$') {
            const save = p.pos;
            const names = groups.readCommaSeparatedName(p) catch {
                p.pos = save;
                break;
            };
            p.skipWhitespaceAndComments();
            if (p.peek() == '[') {
                // A contained-definition row: the composed key is
                // just the comma-joined name (or a bare token for a
                // single source) and the bracket holds the row's
                // value(s) as ordinary resolution statements — parsed
                // identically whether the key itself uses commas
                // ("0,0[0]", "S,U,W[SUM<S> CO<W>]") or not ("00[0]"
                // for a single source, "1[2]" for a bare constant).
                // There's no separate "declare fresh source names"
                // construct here — S, U, W above carry no $ or <>
                // designators, so they're composed-key tokens like
                // any other. (Routing comma rows to a separate
                // "declare fresh sources" parse used to misread
                // "0,0" as two source places both literally named
                // "0", which both collapsed to the same sanitized
                // "ms_0" name and produced a duplicate port
                // declaration on top of ghdl's "no declaration for
                // ab" from the resulting expression-fill fallback.)
                if (expected_segments > 1 and names.len > 1 and
                    std.mem.indexOfScalar(u8, names, ',') == null)
                {
                    p.pos = save;
                    return core.ParseError.AmbiguousComposedKey;
                }
                p.pos = save;
                const def = try parseDefinitionAsContainedEntry(p);
                //  std.debug.print("[contained] '{s}': sources={d} dests={d} res.len={d}\n", .{ def.name, def.sources.len, def.destinations.len, def.resolution.len });
                for (def.resolution) |stmt| {
                    //    std.debug.print("  res[{d}]: {s}\n", .{ i, @tagName(stmt) });
                    switch (stmt) {
                        .fill => |f| std.debug.print("    fill: dest='{s}' expr='{s}'\n", .{ f.dest_name, f.expr }),
                        .pure_value => |v| std.debug.print("    pure_value: '{s}'\n", .{v}),
                        else => {},
                    }
                }
                try nested.append(p.allocator, def);
                continue;
            }
            p.pos = save;
            break;
        }

        break;
    }

    return .{
        .constants = try tables.toOwnedSlice(p.allocator),
        .contained = try nested.toOwnedSlice(p.allocator),
    };
}

// ----------------------------------------------------------------
// Constants
// ----------------------------------------------------------------

/// Parses a single $-composed constant table: "$a$b() : entries" or
/// "$a$b() : generate { ... }".
fn parseOneConstantTable(p: *core.Parser) !network.TableDef {
    const start = p.pos;
    while (p.peek() == '$') {
        _ = p.advance();
        _ = try p.readName();
    }
    try p.expect('(');
    try p.expect(')');
    const composed = p.src[start..p.pos];
    try p.expect(':');
    p.skipWhitespaceAndComments();

    if (p.peekKeyword("generate")) {
        const gen = try parseGenerateBlock(p);
        return .{ .composed_name = composed, .kind = .{ .generate = gen } };
    }

    var entries: std.ArrayListUnmanaged(network.TableEntry) = .empty;
    while (p.pos < p.src.len) {
        p.skipWhitespaceAndComments();
        const d = p.peek() orelse break;
        if (d == ']' or d == '$') break;
        const key = try p.readName();
        try p.expect(':');
        const val = try p.readName();
        try entries.append(p.allocator, .{ .key = key, .value = val });
    }
    return .{ .composed_name = composed, .kind = .{ .explicit = try entries.toOwnedSlice(p.allocator) } };
}

/// True for "$X$Y()", "$select()", "$A()", etc.: a '$'-joined name
/// chain ending in "()". Same shape as parseInvocationArgs accepts.
fn isComposedKeyForm(expr: []const u8) bool {
    if (expr.len < 3) return false;
    if (expr[0] != '$') return false;
    if (!std.mem.endsWith(u8, expr, "()")) return false;
    // No whitespace inside the name chain.
    for (expr[0 .. expr.len - 2]) |ch| {
        if (ch == ' ' or ch == '\t') return false;
    }
    return true;
}

pub fn parseResolution(p: *core.Parser) ![]const network.Statement {
    var stmts: std.ArrayListUnmanaged(network.Statement) = .empty;
    errdefer stmts.deinit(p.allocator);

    while (true) {
        p.skipWhitespaceAndComments();
        const c = p.peek() orelse break;
        if (c == ':' or c == ']') break;

        // 1. Top-level Source Fill: "< $in >" (no destination variable prefix)
        if (c == '<') {
            const first = try statements.parseSourceFill(p, "");
            if (first == .fill and first.fill.expr.len == 0) {
                // Variant A - Bare '<>': the content may follow in a second '<...>'
                // (variant form). If so, merge into a single fill.
                p.skipWhitespaceAndComments();
                if (p.peek() == '<') {
                    const second = try statements.parseSourceFill(p, "");
                    try stmts.append(p.allocator, .{
                        .fill = .{ .dest_name = "", .expr = second.fill.expr },
                    });
                    continue;
                }

                // Variant B: bare '<>' followed by '$composed_key()'.
                if (p.peek() == '$') {
                    const expr = try expressions.parseILExpr(p);
                    // Only merge when the expression is a composed-key form
                    // ($X$Y() etc.) — a plain $name is a distinct statement
                    // the definition author meant as a pure value, and merging
                    // it would silently change its meaning.
                    const trimmed = std.mem.trim(u8, expr, " \t\r\n");
                    if (isComposedKeyForm(trimmed)) {
                        try stmts.append(p.allocator, .{
                            .fill = .{ .dest_name = first.fill.dest_name, .expr = trimmed },
                        });
                        continue;
                    }
                    // Not a composed key — leave the two statements
                    // independent, matching pre-existing behavior.
                    try stmts.append(p.allocator, first);
                    try stmts.append(p.allocator, .{ .pure_value = expr });
                    continue;
                }
            }
            try stmts.append(p.allocator, first);
            continue;
        }

        // 2. Pure Expression: "$expr"
        if (c == '$') {
            const expr = try expressions.parseILExpr(p);
            try stmts.append(p.allocator, .{ .pure_value = expr });
            continue;
        }

        const tok_start = p.pos;
        const name_start = p.pos;
        _ = p.readName() catch |err| {
            return err;
        };
        // Extend the destination name past any `.digit` member access,
        // so `X.0< $src >` parses as a fill whose dest is `X.0`.
        p.extendMemberAccess();
        const potential_name = p.src[name_start..p.pos];

        p.skipWhitespaceAndComments();

        var label: ?[]const u8 = null;
        var name: []const u8 = potential_name;

        if (p.peek() == ':') {
            p.pos += 1; // consume ':'
            label = potential_name;
            p.skipWhitespaceAndComments();
            name = try p.readName();
            p.skipWhitespaceAndComments();
        }

        const next = p.peek() orelse return core.ParseError.UnexpectedEnd;

        if (next == '<') {
            // Source Fill with destination variable: "dest < $in >"
            try stmts.append(p.allocator, try statements.parseSourceFill(p, name));
        } else if (next == '(') {
            // Component Invocation: "[label:] InstName(...)"
            try stmts.append(p.allocator, try statements.parseInvocation(p, label, name, null));
        } else if (next == ',') {
            // Multi-segment/Comma-separated keys
            p.pos = tok_start;
            const full = try groups.readCommaSeparatedName(p);
            try stmts.append(p.allocator, .{ .pure_value = full });
        } else if (next == ':' or next == ']' or std.ascii.isWhitespace(next)) {
            // Standalone identifier / pure value
            try stmts.append(p.allocator, .{ .pure_value = name });
        } else {
            return core.ParseError.UnexpectedChar;
        }
    }

    return stmts.toOwnedSlice(p.allocator);
}

/// Helper function to detect concatenated multi-source keys that introduce ambiguity (TAG-190).
fn isAmbiguousComposedKey(p: *core.Parser) !bool {
    const saved_pos = p.pos;
    defer p.pos = saved_pos;

    // Scan ahead across the current segment to detect un-delimited multi-source keys
    var segment_count: usize = 0;
    while (p.pos < p.src.len) : (p.pos += 1) {
        const ch = p.src[p.pos];
        if (ch == ',' or ch == ':' or ch == ']' or ch == '<' or ch == '(') break;
        if (ch == '$') segment_count += 1;
    }

    // A concatenated key with multiple source variables lacking explicit comma separators is ambiguous
    return segment_count > 1;
}

pub fn parseDomainSpec(p: *core.Parser) !network.DomainSpec {
    // 1. Consume opening parenthesis: '('
    try p.expect('(');
    p.skipWhitespaceAndComments();

    // 2. Read domain kind string: "spatial1d", "spatial2d", "spatial3d"
    const kind_str = try p.readName();
    const kind: network.SpatialDomainKind = if (std.mem.eql(u8, kind_str, "spatial1d"))
        .spatial1d
    else if (std.mem.eql(u8, kind_str, "spatial2d"))
        .spatial2d
    else if (std.mem.eql(u8, kind_str, "spatial3d"))
        .spatial3d
    else
        return error.UnknownDomainKind;

    p.skipWhitespaceAndComments();

    var size: ?[2]usize = null;
    var value_bounds: ?network.ValueBounds = null;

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

            // Read width (X dimension)
            const x_str = try p.readName();
            const width = try std.fmt.parseInt(usize, x_str, 10);
            p.skipWhitespaceAndComments();

            try p.expect(',');
            p.skipWhitespaceAndComments();

            // Read height (Y dimension)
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
            const min_str = try p.readName();
            const min_val = try std.fmt.parseInt(i64, min_str, 10);
            p.skipWhitespaceAndComments();

            try p.expect(',');
            p.skipWhitespaceAndComments();

            // Read max bound
            const max_str = try p.readName();
            const max_val = try std.fmt.parseInt(i64, max_str, 10);
            p.skipWhitespaceAndComments();

            try p.expect(']');
            p.skipWhitespaceAndComments();

            value_bounds = .{ .min = min_val, .max = max_val };
        } else {
            return error.UnknownDomainParameter;
        }
    }

    try p.expect(')');

    return network.DomainSpec{
        .kind = kind,
        .size = size,
        .value_bounds = value_bounds,
    };
}

// ----------------------------------------------------------------
// Generate block
// ----------------------------------------------------------------
// Inside src/dialects/ipl/parser.zig

pub fn parseGenerateBlock(p: *core.Parser) !network.GenerateBlock {
    try p.consumeKeyword("generate");
    p.skipWhitespaceAndComments();
    try p.expect('{');

    var rules: std.ArrayListUnmanaged(network.NeighborhoodRule) = .empty;

    while (true) {
        p.skipWhitespaceAndComments();
        if (p.peek() == '}' or p.pos >= p.src.len) break;

        // Parse rule pattern: [ Left, Center, Right ]
        if (p.peek() == '[') {
            _ = p.advance(); // consume '['
            var pattern_tokens: std.ArrayListUnmanaged([]const u8) = .empty;

            while (true) {
                p.skipWhitespaceAndComments();
                if (p.peek() == ']') break;

                const token = try p.readName();
                try pattern_tokens.append(p.allocator, token);

                p.skipWhitespaceAndComments();
                if (p.peek() == ',') {
                    _ = p.advance();
                }
            }
            try p.expect(']');
            p.skipWhitespaceAndComments();

            // Parse rule output delimiter (':' or '->')
            if (p.peek() == ':') {
                _ = p.advance();
            } else if (p.peek() == '-' and p.peekNext() == '>') {
                p.pos += 2;
            }
            p.skipWhitespaceAndComments();

            // Parse new state value
            const target_val = try p.readName();

            try rules.append(p.allocator, .{
                .pattern = try pattern_tokens.toOwnedSlice(p.allocator),
                .value = target_val,
            });
        } else {
            // Handle unexpected tokens inside @generate block
            return error.InvalidGenerateRule;
        }
    }

    try p.expect('}');

    return network.GenerateBlock{
        .rules = try rules.toOwnedSlice(p.allocator),
    };
}
