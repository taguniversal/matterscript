// Builds an executable rule set from a parsed Definition and runs it to
// a fixed point, per Fant's completeness semantics (network.zig's own
// header comment): a destination place is null until something resolves
// it; nothing forces completion; a place with no available resolving
// rule stays null indefinitely — reported, not treated as an error.
//
// Scope (per the IPL Reference Runtime ticket): ordinary fills (literals
// and $name references) and value transform rules only.
// No ROM lookup tables, no @generate.
const build_options = @import("build_options");
const std = @import("std");
const network = @import("../network.zig");
const value_transform = @import("../value_transform.zig");
const environment = @import("environment.zig");
const lookup = @import("../vhdl/lookup.zig");
const sanitizer = @import("../vhdl/sanitizer.zig");
const bag_mod = @import("bag.zig");
pub const Binding = network.Binding;

const max_invocation_depth = 32;

pub const Environment = environment.Environment;
pub const PlaceState = environment.PlaceState;

pub const SelectAction = union(enum) {
    symbol: []const u8,
    copy_from: []const u8,
};

pub const SelectEntry = struct { key: []const u8, action: SelectAction };

pub const RuleAction = union(enum) {
    literal: u64,
    copy_from: []const u8,
    assert_symbol: []const u8,

    /// Conditional invocation `$a$b()`. The current VALUES of rule.inputs
    /// (in order) are joined with "," to form a name; the contained
    /// pure-value definition with that name supplies the symbol asserted
    /// into dest. No matching entry leaves dest null (missing entries
    /// stay NULL, per network.zig's completeness note).
    select: []const SelectEntry,

    /// Boundary crossing into a `@runtime(consumable)` callee. The
    /// caller seeds a bag from its bound source values, shakes it
    /// against `rules`, and reads back `boundary` assignments into
    /// the caller's bound destination wires.
    consumable_call: ConsumableCall,

    pub const ConsumableCall = struct {
        callee: network.Definition,
        rules: []const bag_mod.ConsumableRule,
        /// callee source name -> caller wire name
        source_bindings: []const Binding,
        /// callee dest name -> caller wire name
        dest_bindings: []const Binding,
    };
};

/// For a select rule whose source list includes mutex groups, one
/// entry per source group. The runtime's gate is "every group has
/// exactly one valid member"; the key is built from the member
/// names, not the member values. For select rules without mutex
/// sources, `input_groups` is null and the existing `inputs`-based
/// behavior applies.
pub const InputGroup = struct {
    members: []const []const u8,
};

pub const ExecutableRule = struct {
    inputs: []const []const u8, // all must be valid for this rule to fire
    dest: []const u8,
    action: RuleAction,
    /// Arbitration bindings for this rule, if any. When present,
    /// each entry's `caller` is a virtual wire that must be populated
    /// from the first valid member of `members` before the rule fires.
    arbitrations: []const Binding = &.{},
    /// Non-null only for select rules built from mutex-group
    /// sources. When set, the runtime uses group-gated resolution:
    /// every group must have exactly one valid member; the select
    /// key is built from those members' names. `inputs` is left
    /// empty for these rules and is not consulted.
    input_groups: ?[]const InputGroup = null,
};

/// A single symbol in a rule's pattern. In "S,U,W", each of the three
/// comma-separated symbols is one entry; in "0,0", the two digits are
/// two entries.
pub const PatternSymbol = []const u8;

/// A rule's LHS pattern, decomposed into per-source-place symbols in
/// order. The number of symbols equals the number of source places the
/// rule observes.
pub const Pattern = struct {
    symbols: []const PatternSymbol,
};

/// A rule's RHS, the thing the rule asserts when it fires.
///
/// Every name in a rule position is a token name. Digits are not
/// numbers; `0` and `K` are the same kind of thing. Interning assigns
/// them ids uniformly, and the ids are what appear in the emitted
/// VHDL as `data_value(N)`.
pub const Output = union(enum) {
    /// A single token, e.g. "0", "K", "SUM0".
    token: []const u8,
    /// A comma-separated composition of tokens, e.g. "K,M".
    tokens: []const []const u8,
    /// A destination-with-content form, e.g. "result<0>" or "Y<K>".
    /// The parser produces this as a `.fill` statement whose
    /// `dest_name` is the place and whose `expr` is the content.
    fill: Fill,

    pub const Fill = struct {
        dest: []const u8,
        content: Content,

        pub const Content = union(enum) {
            token: []const u8,
            tokens: []const []const u8,
        };
    };
};

/// One value-transform rule, in the neutral form both the runtime and
/// the VHDL emitter consume. Produced by `buildRules` from a parsed
/// definition; carries no encoding or execution information.
pub const Rule = struct {
    pattern: Pattern,
    output: Output,
};

/// A definition's source composition, in the form "$A$B$CI" (or the
/// equivalent "$A$B$CI()"). The `$` prefixes are stripped; each
/// remaining name is one source place the rule set observes.
pub const Inputs = struct {
    places: []const []const u8,
};

/// The complete decomposed form of a definition's rule set:
///   - `inputs`: the source places referenced by the outer resolution
///   - `rules`:  one Rule per contained definition, in source order
pub const RuleSet = struct {
    inputs: Inputs,
    rules: []const Rule,
};

/// Parse the content portion of a `dest<content>` fill into a token
/// or a comma-separated token composition.
///
/// Every name in this position is a token. `0`, `K`, and `$A` are the
/// same kind of thing — a name identifying what to assert on the
/// destination place. The `$` prefix is source-level decoration that
/// marks a place reference in the invocation syntax; it is stripped
/// here so downstream code sees the bare name, matching the
/// convention used elsewhere in the AST.
///
/// Comma-separated content, e.g. "K,M" or "$A,$B", becomes `.tokens`.
/// A single name becomes `.token`. No digit-vs-letter classification
/// is attempted; the spelling of a token name is not interpreted.
fn parseContent(
    allocator: std.mem.Allocator,
    raw: []const u8,
) !Output.Fill.Content {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");

    // Strip a leading "$" if present, so `Y<$A>` and `Y<A>` produce
    // the same content name. The parser uses `$` to mark place
    // references; the AST carries bare names.
    if (trimmed.len > 0 and trimmed[0] == '$') {
        trimmed = trimmed[1..];
    }

    if (std.mem.indexOfScalar(u8, trimmed, ',') != null) {
        const symbols = try splitPattern(allocator, trimmed);
        return .{ .tokens = symbols };
    }

    return .{ .token = trimmed };
}

fn dupeBindings(
    allocator: std.mem.Allocator,
    src: []const Binding,
    translate: bool,
) ![]const Binding {
    const out = try allocator.alloc(Binding, src.len);
    for (src, 0..) |b, i| {
        var members: []const []const u8 = &.{};
        if (b.members.len > 0) {
            const m = try allocator.alloc([]const u8, b.members.len);
            for (b.members, 0..) |name, j| {
                m[j] = if (translate) try sanitizer.translateMemberRef(allocator, name) else name;
            }
            members = m;
        }
        out[i] = .{
            .callee = b.callee,
            .caller = if (translate) try sanitizer.translateMemberRef(allocator, b.caller) else b.caller,
            .members = members,
        };
    }
    return out;
}

fn rewriteBindings(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    outer_bindings: []const Binding,
    src: []const Binding,
) ![]const Binding {
    const out = try allocator.alloc(Binding, src.len);
    for (src, 0..) |b, i| {
        var members: []const []const u8 = &.{};
        if (b.members.len > 0) {
            const m = try allocator.alloc([]const u8, b.members.len);
            for (b.members, 0..) |name, j| {
                m[j] = try mapName(allocator, prefix, outer_bindings, name);
            }
            members = m;
        }
        out[i] = .{
            .callee = b.callee,
            .caller = try mapName(allocator, prefix, outer_bindings, b.caller),
            .members = members,
        };
    }
    return out;
}

/// Decompose a parsed Definition into a `RuleSet`.
///
/// Reads the shape the parser produces for value-transform rules:
///   - `def.resolution[0].pure_value` is the outer input composition,
///     e.g. "$A$B$CI" or "$A$B$CI()", possibly with trailing whitespace.
///   - Each `def.contained` entry is one rule. Its `name` is the
///     comma-separated pattern; its `resolution[0].pure_value` is the
///     output.
///
/// Returns null if the definition doesn't match this shape (no
/// resolution, non-pure_value outer statement, or a contained entry
/// that isn't a single pure_value). Callers that need to distinguish
/// "not a rule set" from "empty rule set" should check for null.
pub fn decomposeRules(
    allocator: std.mem.Allocator,
    def: network.Definition,
) !?RuleSet {
    // The outer resolution must be exactly one pure_value statement.
    if (def.resolution.len != 1) return null;
    if (std.meta.activeTag(def.resolution[0]) != .pure_value) return null;

    const inputs = try parseInputs(allocator, def.resolution[0].pure_value);

    var rules: std.ArrayListUnmanaged(Rule) = .empty;
    errdefer rules.deinit(allocator);

    for (def.contained) |cd| {
        if (cd.resolution.len != 1) continue;

        const symbols = try splitPattern(allocator, cd.name);
        const stmt = cd.resolution[0];

        const output: Output = switch (stmt) {
            .pure_value => |text| try parseOutput(allocator, text),
            .fill => |f| .{ .fill = .{
                .dest = try allocator.dupe(u8, f.dest_name),
                .content = try parseContent(allocator, f.expr),
            } },
            else => continue,
        };

        try rules.append(allocator, .{
            .pattern = .{ .symbols = symbols },
            .output = output,
        });
    }

    return .{
        .inputs = inputs,
        .rules = try rules.toOwnedSlice(allocator),
    };
}

/// Parse an outer-resolution string like "$A$B$CI" or "$A$B$CI()" into
/// the list of place names it names. Whitespace and a trailing "()"
/// are stripped; the "$" prefixes are removed.
fn parseInputs(
    allocator: std.mem.Allocator,
    raw: []const u8,
) !Inputs {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    // Strip a trailing "()" if present. Both "$A$B" and "$A$B()" name
    // the same composition; the doc calls them equivalent.
    var body = trimmed;
    if (body.len >= 2 and std.mem.endsWith(u8, body, "()")) {
        body = body[0 .. body.len - 2];
    }

    var places: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer places.deinit(allocator);

    var it = std.mem.splitScalar(u8, body, '$');
    // The first split yields the empty prefix before the leading '$'.
    // Skip it.
    _ = it.next();
    while (it.next()) |name| {
        if (name.len == 0) continue;
        try places.append(allocator, name);
    }

    return .{ .places = try places.toOwnedSlice(allocator) };
}

/// Split a pattern string like "0,0" or "S,U,W" into its symbols.
/// Whitespace around each symbol is trimmed.
fn splitPattern(
    allocator: std.mem.Allocator,
    raw: []const u8,
) ![]const []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    var symbols: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer symbols.deinit(allocator);

    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |sym| {
        const s = std.mem.trim(u8, sym, " \t");
        try symbols.append(allocator, s);
    }

    return try symbols.toOwnedSlice(allocator);
}

/// Parse a rule body into an Output.
///
/// The RHS of a rule names a token to assert — nothing more. `0`, `1`,
/// `K`, `SUM0` are all token names; the spelling carries no numeric or
/// symbolic meaning. Two structural forms are recognized:
///
///   - a comma-separated composition, e.g. "K,M"  -> .tokens
///   - a single token, e.g. "0", "K", "SUM0"      -> .token
///
/// Whitespace is trimmed. The `dest<content>` fill form is handled by
/// the caller (decomposeRules), which sees it as a `.fill` statement
/// rather than a `.pure_value`, so it never reaches this function.
///
/// Returns whatever the input says. Classification of a token — place
/// vs value, digit vs letter — is not attempted here and is not a
/// property the language has.
fn parseOutput(allocator: std.mem.Allocator, raw: []const u8) !Output {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    if (std.mem.indexOfScalar(u8, trimmed, ',') != null) {
        return .{ .tokens = try splitPattern(allocator, trimmed) };
    }

    return .{ .token = trimmed };
}

/// Runs `ConsumableRule`s against `bag` until a full pass produces no
/// change. Same fixed-point semantics as `shake`, but distinguishes
/// free-value reactions (add outputs to the bag) from boundary
/// assignments (record `dest -> symbol` without adding to the bag).
pub fn shakeConsumable(bag: *bag_mod.Bag, rules: []const bag_mod.ConsumableRule) !void {
    var changed = true;
    while (changed) {
        changed = false;
        for (rules) |rule| {
            const inputs = switch (rule) {
                .react => |r| r.inputs,
                .assign => |a| a.inputs,
            };
            if (!bag_mod.allPresent(bag, inputs)) continue;

            switch (rule) {
                .react => |r| {
                    for (r.inputs) |input| bag.consume(input);
                    for (r.outputs) |out| {
                        try bag.add(out);
                        try bag.recordEmission(out);
                    }
                    changed = true;
                },
                .assign => |a| {
                    // If the destination is already assigned to a
                    // different symbol, that's a conflicting boundary
                    // resolution — error rather than silently
                    // overwrite.
                    if (bag.boundary.get(a.dest)) |existing| {
                        if (!std.mem.eql(u8, existing, a.symbol)) {
                            return error.ConflictingBoundaryAssignment;
                        }
                        // Same symbol: idempotent, consume inputs and
                        // don't loop.
                        for (a.inputs) |input| bag.consume(input);
                        continue;
                    }
                    for (a.inputs) |input| bag.consume(input);
                    try bag.boundary.put(bag.allocator, a.dest, a.symbol);
                    try bag.recordEmission(a.dest);
                    changed = true;
                },
            }
        }
    }
}

fn findComposedDispatchHeader(allocator: std.mem.Allocator, def: network.Definition) !?[]const []const u8 {
    for (def.resolution) |stmt| {
        if (stmt != .pure_value) continue;
        if (try parseInvocationArgs(allocator, stmt.pure_value)) |args| return args;
    }
    return null;
}

/// Builds a ConsumableRule list for a `@runtime(consumable)` definition.
/// Diverges from `buildRulesAtDepth` in how contained rows are
/// classified:
///
///   - A row whose resolution is `.pure_value` (e.g. S,U,W[K,M])
///     becomes `.react { inputs: [S,U,W], outputs: [K,M] }`.
///   - A row whose resolution is `.fill` (e.g. K[SUM<K>]) becomes
///     `.assign { inputs: [K], dest: "SUM", symbol: "K" }`.
///
/// The composed-key header (`$A $B $CI :`) is not turned into a select
/// rule — it just declares source names for the bag, which arrive via
/// invocation bindings. Non-contained resolution fills are also
/// ignored: they're the pattern of a non-consumable definition, not a
/// reaction.
fn buildConsumableRules(
    allocator: std.mem.Allocator,
    def: network.Definition,
) ![]const bag_mod.ConsumableRule {
    var rules: std.ArrayListUnmanaged(bag_mod.ConsumableRule) = .empty;
    errdefer rules.deinit(allocator);

    for (def.contained) |row| {
        if (row.sources.len != 0 or row.destinations.len != 0) continue;
        const inputs = try splitPattern(allocator, row.name);
        for (row.resolution) |stmt| {
            switch (stmt) {
                .pure_value => |text| {
                    const outputs = try splitPattern(allocator, text);
                    try rules.append(allocator, .{ .react = .{
                        .inputs = inputs,
                        .outputs = outputs,
                    } });
                },
                .fill => |f| {
                    const symbol = std.mem.trim(u8, f.expr, " \t\r\n");
                    try rules.append(allocator, .{ .assign = .{
                        .inputs = inputs,
                        .dest = f.dest_name,
                        .symbol = symbol,
                    } });
                },
                else => continue,
            }
        }
    }
    return rules.toOwnedSlice(allocator);
}

/// "$a$b$c()", "$select( )" -> ["a","b","c"]; null for anything that
/// isn't exactly this shape (a $-joined name chain followed by empty
/// parens). The parens are always empty — "()" is the marker, not an
/// arg list. Whitespace is tolerated around the whole expression and
/// inside the parens, but NOT inside the name chain itself: "$a $b()"
/// is rejected, because every name after the first must be introduced
/// by its own '$', not a space.
fn parseInvocationArgs(allocator: std.mem.Allocator, expr: []const u8) !?[]const []const u8 {
    const trimmed = std.mem.trim(u8, expr, " \t\r\n");
    if (trimmed.len < 2 or trimmed[trimmed.len - 1] != ')') return null;
    const open = std.mem.lastIndexOfScalar(u8, trimmed, '(') orelse return null;
    const inside = std.mem.trim(u8, trimmed[open + 1 .. trimmed.len - 1], " \t");
    if (inside.len != 0) return null; // only ever empty — "()" is the marker, not an arg list
    const body = std.mem.trim(u8, trimmed[0..open], " \t");
    if (body.len < 2 or body[0] != '$') return null;
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body[1..], '$');
    while (it.next()) |raw| {
        // A name must be a bare identifier run: no internal whitespace,
        // no empty segments. "$a $b" -> raw "a " fails here, so the
        // space-separated form is rejected rather than silently accepted.
        const name = raw;
        if (name.len == 0) return null;
        if (std.mem.indexOfAny(u8, name, " \t") != null) return null;
        try args.append(allocator, name);
    }
    return try args.toOwnedSlice(allocator);
}

/// Contained pure-value definitions (0,0[0] etc.): name -> value.
fn buildSelectTable(allocator: std.mem.Allocator, def: network.Definition) ![]const SelectEntry {
    var entries: std.ArrayListUnmanaged(SelectEntry) = .empty;
    for (def.contained) |c| {
        if (c.sources.len != 0 or c.destinations.len != 0) continue;
        for (c.resolution) |stmt| {
            switch (stmt) {
                .pure_value => |val| try entries.append(allocator, .{
                    .key = c.name,
                    .action = .{ .symbol = std.mem.trim(u8, val, " \t\r\n") },
                }),
                else => {},
            }
        }
    }
    return entries.toOwnedSlice(allocator);
}

fn findDefinition(defs: []const network.Definition, name: []const u8) ?network.Definition {
    for (defs) |d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

/// Slice 1: plain named places only. Bundles are Ticket 2.
fn scalarPlace(arg: network.Arg) ![]const u8 {
    if (arg.kind == .group) return error.BundleInvocationNotSupported;
    if (arg.kind != .place or arg.name.len == 0) return error.UnsupportedInvocationArgument;
    return arg.name;
}

fn mapName(allocator: std.mem.Allocator, prefix: []const u8, bindings: []const Binding, name: []const u8) ![]const u8 {
    const translated = try sanitizer.translateMemberRef(allocator, name);
    for (bindings) |b| if (std.mem.eql(u8, b.callee, translated)) return b.caller;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, translated });
}

fn isSourcePort(callee: network.Definition, name: []const u8) bool {
    return argListHasPlace(callee.sources, name);
}

fn argListHasPlace(args: []const network.Arg, name: []const u8) bool {
    for (args) |arg| {
        if (arg.kind == .group) {
            if (arg.group) |g| if (argListHasPlace(g.places, name)) return true;
            continue;
        }
        if (std.mem.eql(u8, arg.name, name)) return true;
    }
    return false;
}

fn producedBy(rules: []const ExecutableRule, name: []const u8) bool {
    for (rules) |r| {
        if (std.mem.eql(u8, r.dest, name)) return true;
        if (r.action == .consumable_call) {
            for (r.action.consumable_call.dest_bindings) |b| {
                if (std.mem.eql(u8, b.caller, name)) return true;
            }
        }
    }
    return false;
}

/// A place that is neither a port nor produced by any rule can only be
/// made valid by the environment seeding a token of that name. Inside an
/// inlined callee nothing seeds it, so it would silently stall. Fail
/// loudly instead. (This is the FULLADD case: S,U,W[K,M] and friends.)
/// "is this input token name reachable, either as a source port or as another rule's output?"
fn checkInvocable(callee: network.Definition, rules: []const ExecutableRule, name: []const u8) !void {
    if (callee.runtime_kind != null and callee.runtime_kind.? == .consumable) return;
    if (isSourcePort(callee, name) or producedBy(rules, name)) return;

    if (build_options.verbose_dumps) {
        std.debug.print("checkInvocable({s}) failed on name='{s}'\n", .{ callee.name, name });
        std.debug.print("  callee sources: ", .{});
        for (callee.sources) |s| std.debug.print("'{s}' ", .{s.name});
        std.debug.print("\n  rule dests: ", .{});
        for (rules) |r| std.debug.print("'{s}' ", .{r.dest});
        std.debug.print("\n", .{});
    }
    return error.ValueKeyedInvocationNotSupported;
}

fn bindArgument(
    allocator: std.mem.Allocator,
    bindings: *std.ArrayListUnmanaged(Binding),
    formal: network.Arg,
    actual: network.Arg,
    /// Index of the invocation being bound, for synthesizing unique
    /// virtual wire names. Currently unused for non-arbitration
    /// bindings; used only when `actual` is an arbitration group.
    invocation_index: usize,
    /// Formal position (source vs. destination) — an arbitration
    /// group is only meaningful on the source side. If an
    /// arbitration appears in `inv.destinations`, error.
    is_source_side: bool,
) !void {
    // Arbitration group bound to a scalar formal: synthesize a
    // virtual wire and record the members.
    if (actual.kind == .group and actual.group != null and
        actual.group.?.kind == .arbitration)
    {
        if (!is_source_side) return error.ArbitrationOnDestinationSide;
        if (formal.kind == .group) return error.ArbitrationAgainstGroupFormal;

        const formal_name = try scalarPlace(formal);
        const virtual = try std.fmt.allocPrint(
            allocator,
            "arbiter{d}_{s}",
            .{ invocation_index, formal_name },
        );
        defer allocator.free(virtual);

        var members: std.ArrayListUnmanaged([]const u8) = .empty;
        for (actual.group.?.places) |m| {
            try members.append(allocator, try sanitizer.translateMemberRef(
                allocator,
                try scalarPlace(m),
            ));
        }

        try bindings.append(allocator, .{
            .callee = formal_name,
            .caller = try allocator.dupe(u8, virtual),
            .members = try members.toOwnedSlice(allocator),
        });
        return;
    }

    // Existing group-vs-group and scalar-vs-scalar cases unchanged.
    if (formal.kind == .group and actual.kind == .group) {
        const formal_group = formal.group orelse return error.InvocationArityMismatch;
        const actual_group = actual.group orelse return error.InvocationArityMismatch;
        if (formal_group.places.len != actual_group.places.len) return error.InvocationArityMismatch;
        for (formal_group.places, actual_group.places) |fp, ap| {
            try bindings.append(allocator, .{
                .callee = try scalarPlace(fp),
                .caller = try sanitizer.translateMemberRef(allocator, try scalarPlace(ap)),
            });
        }
        return;
    }
    try bindings.append(allocator, .{
        .callee = try scalarPlace(formal),
        .caller = try sanitizer.translateMemberRef(allocator, try scalarPlace(actual)),
    });
}

fn inlineInvocation(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(ExecutableRule),
    inv: network.Invocation,
    index: usize,
    definitions: []const network.Definition,
    bindings: *std.ArrayListUnmanaged(Binding), // ← pointer, mutable
    depth: usize,
) anyerror!void {
    if (build_options.verbose_dumps) {
        std.debug.print("\n[inline] === inlining '{s}' (index {d}, depth {d}) into caller ===\n", .{ inv.name, index, depth });
        std.debug.print("[inline] inv.sources ({d}):\n", .{inv.sources.len});
        for (inv.sources, 0..) |a, i| {
            std.debug.print("  src[{d}]: kind={s} name='{s}' text='{s}'\n", .{ i, @tagName(a.kind), a.name, a.text });
        }
        std.debug.print("[inline] inv.destinations ({d}):\n", .{inv.destinations.len});
        for (inv.destinations, 0..) |a, i| {
            std.debug.print("  dst[{d}]: kind={s} name='{s}' text='{s}'\n", .{ i, @tagName(a.kind), a.name, a.text });
        }
    }
    const callee = findDefinition(definitions, inv.name) orelse return error.UnknownCallee;
    if (build_options.verbose_dumps) {
        std.debug.print("[inline] callee '{s}': runtime_kind={s}\n", .{ callee.name, if (callee.runtime_kind) |rk| @tagName(rk) else "default" });
        std.debug.print("[inline] callee sources ({d}):\n", .{callee.sources.len});
        for (callee.sources, 0..) |a, i| {
            std.debug.print("  callee.src[{d}]: kind={s} name='{s}' direction={s}\n", .{ i, @tagName(a.kind), a.name, if (a.direction) |d| @tagName(d) else "null" });
        }
        std.debug.print("[inline] callee destinations ({d}):\n", .{callee.destinations.len});
        for (callee.destinations, 0..) |a, i| {
            std.debug.print("  callee.dst[{d}]: kind={s} name='{s}' direction={s}\n", .{ i, @tagName(a.kind), a.name, if (a.direction) |d| @tagName(d) else "null" });
        }
    }
    if (inv.sources.len != callee.sources.len or inv.destinations.len != callee.destinations.len)
        return error.InvocationArityMismatch;

    // Bind once, shared by both branches below. Every formal-to-actual
    // correspondence for this invocation is here; the consumable
    // branch partitions it, the non-consumable branch rewrites rules
    // through it.
    for (inv.sources, callee.sources) |actual, formal| {
        try bindArgument(allocator, bindings, formal, actual, index, true);
    }
    for (inv.destinations, callee.destinations) |actual, formal| {
        try bindArgument(allocator, bindings, formal, actual, index, false);
    }

    if (callee.runtime_kind != null and callee.runtime_kind.? == .consumable) {
        // Boundary rule fires when all the caller-side source wires
        // it reads from are valid. Source-side bindings are the
        // entries whose `caller` is a caller-scope wire the boundary
        // must wait on; destination-side bindings are outputs, not
        // inputs to wait for.
        //
        // We track which bindings came from sources vs destinations by
        // position: `inv.sources.len` source bindings are appended
        // first, then `inv.destinations.len` dest bindings. (This
        // works because neither arbitration nor group-vs-group splits
        // entries unevenly — arity is enforced above, and group-vs-
        // group binds pairwise.)
        const n_sources = inv.sources.len;
        const source_bindings = bindings.items[0..n_sources];
        const dest_bindings = bindings.items[n_sources..];

        // Boundary rule fires when all the caller-side source wires it
        // reads from are valid. Empty inputs would fire immediately on
        // a still-null environment and seed an empty bag, stalling the
        // callee without any signal to the caller's fixed-point loop.
        var caller_source_names: std.ArrayListUnmanaged([]const u8) = .empty;
        for (source_bindings) |b| {
            // Arbitration entries put the virtual wire in `caller`; the
            // boundary rule waits on the virtual wire's members, not
            // on the virtual wire itself (which is populated by
            // resolveArbitrations at fire time).
            if (b.members.len > 0) {
                for (b.members) |m| try caller_source_names.append(allocator, m);
            } else {
                try caller_source_names.append(allocator, b.caller);
            }
        }

        const callee_rules = try buildConsumableRules(allocator, callee);
        try out.append(allocator, .{
            .inputs = try caller_source_names.toOwnedSlice(allocator),
            .dest = "",
            .action = .{ .consumable_call = .{
                .callee = callee,
                .rules = callee_rules,
                .source_bindings = try allocator.dupe(Binding, source_bindings),
                .dest_bindings = try allocator.dupe(Binding, dest_bindings),
            } },
        });
        return;
    }

    if (build_options.verbose_dumps) {
        std.debug.print("[inline] bindings ({d}):\n", .{bindings.items.len});
        for (bindings.items) |b| {
            std.debug.print("  '{s}' -> '{s}'\n", .{ b.callee, b.caller });
        }
    }
    const callee_rules_raw = try buildRulesAtDepth(allocator, callee, definitions, depth + 1);

    // Canonicalize member refs (A.0 -> A0) once, up front, so that
    // checkInvocable, bindings matching, and nested inlining all see the
    // same names the callee's own ports use. Without this, a callee whose
    // contained rows are spelled with member refs fails checkInvocable
    // against its own formal ports.
    var callee_rules_list: std.ArrayListUnmanaged(ExecutableRule) = .empty;
    for (callee_rules_raw) |r| {
        const inputs = try allocator.alloc([]const u8, r.inputs.len);
        for (r.inputs, 0..) |input, k| {
            inputs[k] = try sanitizer.translateMemberRef(allocator, input);
        }
        const action: RuleAction = switch (r.action) {
            .literal => |v| .{ .literal = v },
            .assert_symbol => |s| .{ .assert_symbol = s },
            .copy_from => |src| .{ .copy_from = try sanitizer.translateMemberRef(allocator, src) },
            .select => |entries| blk: {
                const mapped = try allocator.alloc(SelectEntry, entries.len);
                for (entries, 0..) |e, i| {
                    mapped[i] = .{
                        .key = e.key,
                        .action = switch (e.action) {
                            .symbol => |s| .{ .symbol = s },
                            .copy_from => |src| .{ .copy_from = try sanitizer.translateMemberRef(allocator, src) },
                        },
                    };
                }
                break :blk .{ .select = mapped };
            },
            .consumable_call => |cc| .{ .consumable_call = .{
                .callee = cc.callee,
                .rules = cc.rules,
                .source_bindings = try dupeBindings(allocator, cc.source_bindings, true),
                .dest_bindings = try dupeBindings(allocator, cc.dest_bindings, true),
            } },
        };
        var canonical_groups: ?[]const InputGroup = null;
        if (r.input_groups) |groups| {
            const mapped = try allocator.alloc(InputGroup, groups.len);
            for (groups, 0..) |g, gi| {
                const members = try allocator.alloc([]const u8, g.members.len);
                for (g.members, 0..) |m, mi| {
                    members[mi] = try sanitizer.translateMemberRef(allocator, m);
                }
                mapped[gi] = .{ .members = members };
            }
            canonical_groups = mapped;
        }
        try callee_rules_list.append(allocator, .{
            .inputs = inputs,
            .dest = try sanitizer.translateMemberRef(allocator, r.dest),
            .action = action,
            .input_groups = canonical_groups,
        });
    }
    const callee_rules = callee_rules_list.items;

    if (build_options.verbose_dumps) {
        std.debug.print("\n--- rules for {s} (canonical) ---\n", .{callee.name});
        for (callee_rules, 0..) |r, i| {
            std.debug.print("rule[{d}] inputs=[", .{i});
            for (r.inputs, 0..) |inp, j| {
                if (j > 0) std.debug.print(",", .{});
                std.debug.print("{s}", .{inp});
            }
            std.debug.print("] dest={s} action={s}\n", .{ r.dest, @tagName(r.action) });
        }
    }
    for (callee_rules) |r| {
        for (r.inputs) |input| try checkInvocable(callee, callee_rules, input);
        switch (r.action) {
            .copy_from => |src| try checkInvocable(callee, callee_rules, src),
            .select => |entries| for (entries) |e| {
                if (e.action == .copy_from) try checkInvocable(callee, callee_rules, e.action.copy_from);
            },
            else => {},
        }
    }

    // Local index, not a global counter: nested prefixes compose
    // ("AND3#1.AND#0.") and stay unique. `inv.label` is ignored for now.
    const prefix = try std.fmt.allocPrint(allocator, "{s}#{d}.", .{ callee.name, index });

    for (callee_rules) |r| {
        const inputs = try allocator.alloc([]const u8, r.inputs.len);
        for (r.inputs, 0..) |input, k| {
            inputs[k] = try mapName(allocator, prefix, bindings.items, input);
        }

        const action: RuleAction = switch (r.action) {
            .literal => |v| .{ .literal = v },
            .assert_symbol => |s| .{ .assert_symbol = s },
            .copy_from => |src| blk: {
                break :blk .{ .copy_from = try mapName(allocator, prefix, bindings.items, src) };
            },
            .select => |entries| blk: {
                const mapped = try allocator.alloc(SelectEntry, entries.len);
                for (entries, 0..) |e, i| {
                    mapped[i] = .{
                        .key = e.key,
                        .action = switch (e.action) {
                            .symbol => |s| .{ .symbol = s },
                            .copy_from => |src| blk2: {
                                break :blk2 .{ .copy_from = try mapName(allocator, prefix, bindings.items, src) };
                            },
                        },
                    };
                }
                break :blk .{ .select = mapped };
            },
            .consumable_call => |cc| .{ .consumable_call = .{
                .callee = cc.callee,
                .rules = cc.rules,
                .source_bindings = try rewriteBindings(allocator, prefix, bindings.items, cc.source_bindings),
                .dest_bindings = try rewriteBindings(allocator, prefix, bindings.items, cc.dest_bindings),
            } },
        };

        try out.append(allocator, .{
            .inputs = inputs,
            .dest = try mapName(allocator, prefix, bindings.items, r.dest),
            .action = action,
            .input_groups = r.input_groups,
        });
    }
}

pub fn buildRules(allocator: std.mem.Allocator, def: network.Definition) ![]const ExecutableRule {
    return buildRulesInNetwork(allocator, def, &.{});
}

/// `definitions` is the network's flat definition list, used to resolve
/// callee names for `.invoke` statements.
pub fn buildRulesInNetwork(
    allocator: std.mem.Allocator,
    def: network.Definition,
    definitions: []const network.Definition,
) ![]const ExecutableRule {
    return buildRulesAtDepth(allocator, def, definitions, 0);
}

/// Builds select rules for a definition whose source list contains
/// one or more mutex groups. One rule per destination, gated on
/// every group having exactly one valid member. The select key is
/// built from the names of the valid members (not their values),
/// matching the contained-row names.fn appendSelectRulesMutex(
fn appendSelectRulesMutex(
    allocator: std.mem.Allocator,
    rules: *std.ArrayListUnmanaged(ExecutableRule),
    sources: []const network.Arg,
    def: network.Definition,
) !void {
    std.debug.print("[asm] entering, {d} source args, {d} contained rows\n", .{
        sources.len, def.contained.len,
    });
    // One InputGroup per source formal (scalar → single-member group).
    var groups: std.ArrayListUnmanaged(InputGroup) = .empty;
    for (sources) |src| {
        switch (src.kind) {
            .place => {
                if (src.name.len == 0) continue;
                const members = try allocator.alloc([]const u8, 1);
                members[0] = src.name;
                try groups.append(allocator, .{ .members = members });
            },
            .group => if (src.group) |g| {
                if (g.kind != .mutex) return error.UnsupportedGroupKindInMutexSelect;
                var members: std.ArrayListUnmanaged([]const u8) = .empty;
                for (g.places) |p| {
                    if (p.kind == .place and p.name.len > 0) {
                        try members.append(allocator, p.name);
                    }
                }
                try groups.append(allocator, .{ .members = try members.toOwnedSlice(allocator) });
            },
            else => {},
        }
    }
    const groups_slice = try groups.toOwnedSlice(allocator);

    var by_dest: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(SelectEntry)) = .empty;
    for (def.contained) |contained| {
        if (contained.sources.len != 0 or contained.destinations.len != 0) continue;
        for (contained.resolution) |stmt| {
            if (stmt != .fill) continue;
            const f = stmt.fill;
            const expr = std.mem.trim(u8, f.expr, " \t\r\n");
            const action: SelectAction = if (expr.len > 0 and expr[0] == '$')
                .{ .copy_from = expr[1..] }
            else
                .{ .symbol = expr };

            // Strip `$` from the row name so the key matches what
            // allGroupsSingularValid produces at runtime (member
            // names without markers).
            const clean_key = try stripDollarMarkers(allocator, contained.name);

            const gop = try by_dest.getOrPut(allocator, f.dest_name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{ .key = clean_key, .action = action });
        }
    }
    var it = by_dest.iterator();
    while (it.next()) |entry| {
        try rules.append(allocator, .{
            .inputs = &.{},
            .dest = entry.key_ptr.*,
            .action = .{ .select = try entry.value_ptr.toOwnedSlice(allocator) },
            .input_groups = groups_slice,
        });
    }
    std.debug.print("[asm] built {d} rules, {d} groups\n", .{ rules.items.len, groups_slice.len });
}

fn stripDollarMarkers(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, name, '$') == null) return name;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (name) |c| {
        if (c != '$') try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

fn appendSelectRulesForSources(
    allocator: std.mem.Allocator,
    rules: *std.ArrayListUnmanaged(ExecutableRule),
    sources: []const network.Arg,
    def: network.Definition,
) !void {
    // Walk the source list. If any formal is a mutex group, build
    // group-gated select rules. If all are scalar, fall back to the
    // existing inputs-only path.
    std.debug.print("[asrfs] def='{s}' sources={d} has_dollar={}\n", .{
        def.name, sources.len, anyRowNameHasDollar(def),
    });
    var any_group = false;
    for (sources) |src| {
        if (src.kind == .group) {
            if (src.group) |g| {
                if (g.kind == .mutex) {
                    any_group = true;
                    break;
                }
            }
        }
    }
    if (any_group) {
        try appendSelectRulesMutex(allocator, rules, sources, def);
    } else {
        var source_names: std.ArrayListUnmanaged([]const u8) = .empty;
        for (sources) |arg| {
            if (arg.kind == .place) try source_names.append(allocator, arg.name);
        }
        try appendSelectRules(allocator, rules, source_names.items, def);
    }
}

fn buildRulesAtDepth(
    allocator: std.mem.Allocator,
    def: network.Definition,
    definitions: []const network.Definition,
    depth: usize,
) anyerror![]const ExecutableRule {
    if (depth > max_invocation_depth) return error.InvocationDepthExceeded;
    var rules: std.ArrayListUnmanaged(ExecutableRule) = .empty;

    // Value transform rules — reusing the exact same parsing/grouping/
    // validation the VHDL emitter and validate.zig share, so there is
    // only ever one implementation of "what is a value transform rule."
    const vt_rules = try value_transform.collectValueTransformRules(allocator, def);

    var non_dest_ports_def = def;
    non_dest_ports_def.destinations = &.{};
    try value_transform.assertNoTransformRuleSymbolCollidesWithPort(non_dest_ports_def, vt_rules);

    const rule_groups = try value_transform.groupRulesByTarget(allocator, vt_rules);
    for (rule_groups) |group| {
        for (group.contributing_inputs.items) |inputs| {
            try rules.append(allocator, .{
                .inputs = inputs,
                .dest = group.target,
                .action = .{ .assert_symbol = group.target },
            });
        }
    }
    std.debug.print("[build] after vt rules: {d} rules\n", .{rules.items.len});

    if (try findComposedDispatchHeader(allocator, def)) |dispatch_inputs| {
        std.debug.print("[build] {s}: dispatch_inputs.len = {d}\n", .{ def.name, dispatch_inputs.len });
        for (dispatch_inputs) |d| std.debug.print("  dispatch input: '{s}'\n", .{d});
        // Bare "$a$b$c()" header, no fill wrapper — e.g. fanin's
        // "$select( )" or FULLADD's "$X$Y$C()". Compiles to the same
        // .select mechanism a fill-embedded "$a$b()" already uses:
        // read the actual VALUES of dispatch_inputs, join with ","
        // match against each branch's own name.
        try appendSelectRules(allocator, &rules, dispatch_inputs, def);
        std.debug.print("[build] after dispatch header block: {d} rules\n", .{rules.items.len});
    } else if (def.sources.len > 0 and vt_rules.len == 0) {
        // Bare source clause ($A : or $A $B $CI :) with no value-transform
        // rules — the contained entries are token-named dispatch cases
        // (K[Y<K>], 0,S0[detect<no> state<S1>]) keyed by the VALUES of the
        // source places. Watch the source places, key the select entries
        // by the case name. Distinct from the composed-header path only
        // in where the input place names come from: there, from the
        // $a$b() header; here, from def.sources directly.
        try appendSelectRulesForSources(allocator, &rules, def.sources, def);
    } else {
        // Fill-shaped children of def.contained (Z0[OUT<$Z0>],
        // RXN[WATER<w1>]) are a separate, one-input hop off whatever place
        // the joint match above just asserted — gated on the target name
        // alone, not the raw joint-match inputs.
        for (def.contained) |contained| {
            if (contained.sources.len != 0 or contained.destinations.len != 0) continue;
            for (contained.resolution) |stmt| {
                if (stmt != .fill) continue;
                const f = stmt.fill;
                const expr = std.mem.trim(u8, f.expr, " \t\r\n");
                if (expr.len == 0) continue;
                const inputs = try allocator.alloc([]const u8, 1);
                inputs[0] = contained.name;

                const action: RuleAction = if (expr.len > 0 and expr[0] == '$')
                    .{ .copy_from = expr[1..] }
                else
                    .{ .assert_symbol = expr };

                try rules.append(allocator, .{ .inputs = inputs, .dest = f.dest_name, .action = action });
            }
        }
    }
    std.debug.print("[build] after contained fill loop: {d} rules\n", .{rules.items.len});

    // Ordinary fills — a literal is a zero-input rule (fires
    // immediately); "$name" is a one-input rule copying that place's
    // value once valid.
    for (def.resolution) |stmt| {
        if (stmt != .fill) continue;
        const f = stmt.fill;
        const expr = std.mem.trim(u8, f.expr, " \t\r\n");

        if (try parseInvocationArgs(allocator, expr)) |args| {
            const translated = try allocator.alloc([]const u8, args.len);
            for (args, 0..) |arg, i| {
                translated[i] = try sanitizer.translateMemberRef(allocator, arg);
            }
            try rules.append(allocator, .{
                .inputs = translated,
                .dest = f.dest_name,
                .action = .{ .select = try buildSelectTable(allocator, def) },
            });
            continue;
        }

        if (expr.len > 0 and expr[0] == '$') {
            const ref = expr[1..];
            const inputs = try allocator.alloc([]const u8, 1);
            inputs[0] = ref;
            try rules.append(allocator, .{ .inputs = inputs, .dest = f.dest_name, .action = .{ .copy_from = ref } });
        } else {
            try rules.append(allocator, .{ .inputs = &.{}, .dest = f.dest_name, .action = .{ .assert_symbol = expr } });
        }
    }
    std.debug.print("[build] after resolution fills: {d} rules\n", .{rules.items.len});

    var invoke_index: usize = 0;
    for (def.resolution) |stmt| {
        if (stmt != .invoke) continue;
        var bindings: std.ArrayListUnmanaged(Binding) = .empty;
        errdefer bindings.deinit(allocator);
        try inlineInvocation(allocator, &rules, stmt.invoke, invoke_index, definitions, &bindings, depth);
        // After inlineInvocation returns, `bindings` is no longer needed;
        // its contents were either copied into `ConsumableCall` or used
        // transiently by the non-consumable path. Free the list.
        bindings.deinit(allocator);
        invoke_index += 1;
    }

    for (rules.items, 0..) |r, i| {
        std.debug.print("[build:{s}] rule[{d}] dest='{s}' inputs.len={d} action={s}\n", .{ def.name, i, r.dest, r.inputs.len, @tagName(r.action) });
    }

    return rules.toOwnedSlice(allocator);
}

/// Builds `.select` rules watching `inputs` (place names), one per
/// distinct destination place named in `def.contained`'s fills, with
/// select entries keyed by the contained row's name. Shared between
/// the composed-header path and the bare-source-clause path — the
/// only difference between them is where `inputs` comes from.
fn appendSelectRules(
    allocator: std.mem.Allocator,
    rules: *std.ArrayListUnmanaged(ExecutableRule),
    inputs: []const []const u8,
    def: network.Definition,
) !void {
    var by_dest: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(SelectEntry)) = .empty;
    for (def.contained) |contained| {
        if (contained.sources.len != 0 or contained.destinations.len != 0) continue;
        for (contained.resolution) |stmt| {
            if (stmt != .fill) continue;
            const f = stmt.fill;
            const expr = std.mem.trim(u8, f.expr, " \t\r\n");
            const action: SelectAction = if (expr.len > 0 and expr[0] == '$')
                .{ .copy_from = expr[1..] }
            else
                .{ .symbol = expr };

            const gop = try by_dest.getOrPut(allocator, f.dest_name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{ .key = contained.name, .action = action });
        }
    }
    var it = by_dest.iterator();
    while (it.next()) |entry| {
        try rules.append(allocator, .{
            .inputs = inputs,
            .dest = entry.key_ptr.*,
            .action = .{ .select = try entry.value_ptr.toOwnedSlice(allocator) },
        });
    }
}

pub fn destinationSatisfied(env: *Environment, arg: network.Arg) bool {
    if (arg.kind == .group) {
        const g = arg.group orelse return false;
        return switch (g.kind) {
            .bundle => for (g.places) |p| {
                if (!destinationSatisfied(env, p)) break false;
            } else true,
            .mutex, .arbitration => for (g.places) |p| {
                if (destinationSatisfied(env, p)) break true;
            } else false,
        };
    }

    return env.isValid(arg.name);
}

pub const StuckPlace = struct {
    place: []const u8,
    /// Unresolved inputs of whichever rule(s) target this place — one
    /// level deep, not a transitive trace back to the ultimate cause.
    /// If "L" shows up here because it's itself waiting on something
    /// else, that's a natural next enhancement, not attempted yet.
    waiting_on: []const []const u8,
};

pub const CompletionReport = struct {
    complete: bool,
    stuck: []const StuckPlace, // empty when complete
};

/// Resolves each arbitration binding by consuming the first valid
/// member's value and copying it to the binding's virtual wire. The
/// winner's original wire is invalidated so its value doesn't
/// continue to compete; the losers are left untouched, per Fant's
/// arbitration model ("contents that lose the competition will
/// remain and wait their turn"). Each call resolves each arbitration
/// at most once, so subsequent run loops on the same environment
/// are free to pick the next valid member.
///
/// This is the atomic arbitration operation: N inputs, one winner
/// per call. Synchronization (when the caller decides to allow the
/// next wavefront to flow into the arbiter) is a caller-side concern
/// and not modeled here.
pub fn resolveArbitrations(env: *Environment, arbitrations: []const Binding) !void {
    for (arbitrations) |arb| {
        if (env.isValid(arb.caller)) continue; // virtual wire already resolved this pass
        for (arb.members) |member| {
            if (env.isValid(member)) {
                try env.copyFrom(arb.caller, member);
                try env.invalidate(member); // consume the winner
                break;
            }
        }
    }
}

/// Returns true if every group has exactly one valid member. Returns
/// the member names via `out_names` (caller-allocated, same length
/// as groups). Returns false if any group has zero or more than one
/// valid member — the rule should not fire in that case.
fn allGroupsSingularValid(
    env: *Environment,
    groups: []const InputGroup,
    out_names: [][]const u8,
) bool {
    for (groups, 0..) |group, gi| {
        for (group.members) |member| {
            std.debug.print("[agsv] member='{s}' valid={}\n", .{ member, env.isValid(member) });
        }
        var valid_name: ?[]const u8 = null;
        var valid_count: usize = 0;
        for (group.members) |member| {
            if (env.isValid(member)) {
                valid_count += 1;
                valid_name = member;
            }
        }
        if (valid_count != 1) return false;
        out_names[gi] = valid_name.?;
    }
    return true;
}

fn anyRowNameHasDollar(def: network.Definition) bool {
    for (def.contained) |c| {
        if (std.mem.indexOfScalar(u8, c.name, '$') != null) return true;
    }
    return false;
}

pub fn run(
    allocator: std.mem.Allocator,
    env: *Environment,
    def: network.Definition,
    rules: []const ExecutableRule,
) !CompletionReport {
    var changed = true;
    while (changed) {
        changed = false;
        for (rules) |rule| {
            if (rule.action != .consumable_call and env.isValid(rule.dest)) continue;

            if (rule.arbitrations.len > 0) {
                try resolveArbitrations(env, rule.arbitrations);
            }

            // Gate: either ordinary all-valid, or mutex-group-singular-valid.
            var group_key_names: ?[][]const u8 = null;
            defer if (group_key_names) |g| allocator.free(g);

            if (rule.input_groups) |groups| {
                const names = try allocator.alloc([]const u8, groups.len);
                if (!allGroupsSingularValid(env, groups, names)) {
                    allocator.free(names);
                    continue;
                }
                group_key_names = names;
            } else {
                if (!env.allValid(rule.inputs)) continue;
            }

            std.debug.print("[rules.run] firing rule dest='{s}' inputs.len={d} action={s}\n", .{ rule.dest, rule.inputs.len, @tagName(rule.action) });

            switch (rule.action) {
                .literal => |v| try env.assertLiteral(rule.dest, v),
                .copy_from => |src| try env.copyFrom(rule.dest, src),
                .assert_symbol => |sym| try env.assertSymbol(rule.dest, sym),
                .select => |entries| {
                    std.debug.print("[select] rule dest='{s}' has_groups={} inputs.len={d}\n", .{
                        rule.dest, rule.input_groups != null, rule.inputs.len,
                    });
                    const names: []const []const u8 = if (group_key_names) |g| g else blk: {
                        const arr = try allocator.alloc([]const u8, rule.inputs.len);
                        for (rule.inputs, 0..) |input, i| {
                            arr[i] = switch (env.get(input)) {
                                .valid => |v| env.symbols.items[v],
                                .null_value => unreachable,
                            };
                        }
                        break :blk arr;
                    };
                    defer if (group_key_names == null) allocator.free(names);

                    const key = try std.mem.join(allocator, ",", names);
                    defer allocator.free(key);

                    for (entries) |e| {
                        if (std.mem.eql(u8, e.key, key)) {
                            switch (e.action) {
                                .symbol => |sym| try env.assertSymbol(rule.dest, sym),
                                .copy_from => |src| try env.copyFrom(rule.dest, src),
                            }
                            break;
                        }
                    }
                },

                .consumable_call => |cc| {
                    var bag = bag_mod.Bag{ .allocator = allocator };
                    defer bag.deinit();
                    std.debug.print("[rules.run] consumable_call: {s}\n", .{cc.callee.name});
                    for (cc.source_bindings) |b| {
                        switch (env.get(b.caller)) {
                            .valid => |v| {
                                const sym = env.symbols.items[v];
                                std.debug.print("[consumable] seeding '{s}' (from {s}) with symbol '{s}'\n", .{ b.callee, b.caller, sym });
                                try bag.add(sym);
                            },
                            .null_value => {
                                std.debug.print("[consumable] skipping '{s}' (from {s}): null\n", .{ b.callee, b.caller });
                            },
                        }
                    }

                    try shakeConsumable(&bag, cc.rules);

                    for (cc.dest_bindings) |b| {
                        if (bag.boundary.get(b.callee)) |symbol| {
                            if (!env.isValid(b.caller)) {
                                try env.assertSymbol(b.caller, symbol);
                                changed = true;
                            }
                        }
                    }
                    // `changed` was set inside the loop if any wire was
                    // actually transitioned from null to valid.
                    std.debug.print("[rules.run] consumable_call done: boundary={d}\n", .{bag.boundary.count()});
                },
            }
            // Only a real state transition counts as progress. A
            // copy_from whose source turns out not to be valid yet
            // no-ops — that must not read as "changed", or a rule whose
            // source can never become valid spins the fixed-point loop
            // forever instead of correctly settling into a stuck report.
            if (env.isValid(rule.dest)) changed = true;
        }
    }

    var stuck: std.ArrayListUnmanaged(StuckPlace) = .empty;
    var incomplete = false;
    for (def.destinations) |dest| {
        std.debug.print("[rules.run] checking dest kind={s} name='{s}' satisfied={}\n", .{ @tagName(dest.kind), dest.name, destinationSatisfied(env, dest) });
        if (destinationSatisfied(env, dest)) continue;
        incomplete = true;

        if (dest.kind == .group) {
            // Coarse for now: names the group by its raw source text
            // rather than tracing which member(s) are still unresolved.
            // Refine once group-aware stuck diagnostics are needed.
            try stuck.append(allocator, .{ .place = dest.text, .waiting_on = &.{} });
            continue;
        }

        var waiting: std.ArrayListUnmanaged([]const u8) = .empty;
        for (rules) |rule| {
            if (!std.mem.eql(u8, rule.dest, dest.name)) continue;
            for (rule.inputs) |input| {
                if (env.isValid(input)) continue;
                var already_listed = false;
                for (waiting.items) |w| {
                    if (std.mem.eql(u8, w, input)) {
                        already_listed = true;
                        break;
                    }
                }
                if (!already_listed) try waiting.append(allocator, input);
            }
        }
        try stuck.append(allocator, .{ .place = dest.name, .waiting_on = try waiting.toOwnedSlice(allocator) });
    }

    return .{ .complete = !incomplete, .stuck = try stuck.toOwnedSlice(allocator) };
}

/// A per-definition symbol table. Assigns each distinct token name a
/// small integer id, in first-seen order across the definition's rule
/// set. The id is what travels as a payload on the wire; the name is
/// what the source refers to. This is the interning step the Symbols
/// and Encoding chapter describes.
pub const SymbolTable = struct {
    entries: []const []const u8,

    /// Return the id assigned to `name`, or null if `name` isn't in
    /// the table.
    pub fn lookup(self: SymbolTable, name: []const u8) ?u64 {
        for (self.entries, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, name)) return @intCast(i);
        }
        return null;
    }

    /// Reverse lookup: return the name for a given id, or null if the
    /// id is out of range.
    pub fn nameOf(self: SymbolTable, id: u64) ?[]const u8 {
        if (id >= self.entries.len) return null;
        return self.entries[@intCast(id)];
    }
};

/// Build the symbol table for a rule set.
///
/// Walks rules in source order. For each rule: intern each pattern
/// symbol, then intern the rule's output content (if it names a
/// symbol or composition). First-seen order is the interning order.
///
/// Literals (`.literal = 0`) are interned by their decimal-string
/// form ("0"), so a pattern symbol "0" and an output content
/// `.literal = 0` intern to the same id. This is what makes a rule
/// like `0,0[result<0>]` self-consistent: the pattern tests for
/// token "0" and the output writes token "0", and both resolve to
/// the same integer.
///
/// Input place names (from `rule_set.inputs.places`) are NOT interned.
/// They name wires, not tokens. A wire's payload is the id of whatever
/// token is currently on it; the wire itself has no id.
pub fn buildSymbolTable(
    allocator: std.mem.Allocator,
    rule_set: RuleSet,
) !SymbolTable {
    var entries: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (entries.items) |e| allocator.free(e);
        entries.deinit(allocator);
    }

    for (rule_set.rules) |rule| {
        for (rule.pattern.symbols) |sym| {
            _ = try lookup.internSymbol(&entries, allocator, sym);
        }
        try internOutputContent(allocator, &entries, rule.output);
    }

    return .{ .entries = try entries.toOwnedSlice(allocator) };
}

/// Intern every token name an Output mentions.
///
/// Every name in a rule position is a token name — `0` and `K` are
/// the same kind of thing. This function walks the Output, interns
/// each name, and ignores the structural variant it appeared in.
/// The interning order is: names as encountered in the Output's
/// natural reading order.
///
/// Called by `buildSymbolTable` after the rule's pattern symbols
/// have already been interned, so output tokens land in the table
/// after the pattern tokens of the same rule.
fn internOutputContent(
    allocator: std.mem.Allocator,
    entries: *std.ArrayListUnmanaged([]const u8),
    output: Output,
) !void {
    switch (output) {
        .token => |s| _ = try lookup.internSymbol(entries, allocator, s),
        .tokens => |syms| {
            for (syms) |s| _ = try lookup.internSymbol(entries, allocator, s);
        },
        .fill => |f| {
            switch (f.content) {
                .token => |s| _ = try lookup.internSymbol(entries, allocator, s),
                .tokens => |syms| {
                    for (syms) |s| _ = try lookup.internSymbol(entries, allocator, s);
                },
            }
        },
    }
}
