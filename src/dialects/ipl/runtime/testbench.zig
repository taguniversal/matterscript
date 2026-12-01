// A generic testbench driving any parsed IPL Definition against
// per-port streams of NULL-delimited tokens, built on Environment/
// rules.run — Fant's single-valued, persistent-place completeness
// model, which is exactly what an ordinary definition's fixed port list
// needs (unlike bag.zig's multiset model, built for a different thing).
//
// Scope (TAG-202, "Coordinating Boundaries"): this is a first-pass
// approximation of Fant's registration-stage/domain-inversion
// coordination cycle (Figure 7.13), not the full mechanism. The real
// cycle is a strict two-phase handshake: present data, wait for full
// output completeness, present NULL, wait for full output
// nullification, THEN allow the next data wavefront. This version
// instead starts a fresh Environment for each wavefront — which gets
// the same functional effect (no stale state leaks into the next
// presentation) without modeling the NULL phase as its own explicit,
// observable step or enforcing strict alternation. Revisit once this is
// working end to end.

const std = @import("std");
const network = @import("../network.zig");
const rules_mod = @import("rules.zig");
const environment = @import("environment.zig");

pub const Environment = environment.Environment;
pub const ExecutableRule = rules_mod.ExecutableRule;

/// One NULL-delimited stream of tokens for a single source port. A
/// stream is exhausted when `index` reaches `tokens.len` — an exhausted
/// port simply never becomes valid again for the rest of the run.
///
/// When `arbitration_members` is non-null, the stream represents the
/// winner of an arbitration group. `current()` scans members in order
/// for the first non-empty token; `advance()` advances every member
/// in lockstep. `tokens` and `index` are unused in that mode.
///
/// Deterministic arbitration only: the first member with a live token
/// wins. Nondeterministic selection and cross-wavefront persistence
/// ("loser waits its turn") are deferred; advancing every member in
/// lockstep means a loser that didn't win this wavefront isn't a
/// candidate again — which is correct for one-row-per-wavefront test
/// vectors where each row re-feeds the group from scratch.
pub const PortStream = struct {
    port: []const u8,
    tokens: []const []const u8,
    nulls: ?[]const bool = null,
    index: usize = 0,
    /// When non-null, this stream represents the winner of an
    /// arbitration group. `current()` scans members in order for
    /// the first non-empty token; `advance()` advances every member
    /// in lockstep. `tokens` and `index` are unused in this mode.
    ///
    /// The slice is mutable because `advance` mutates each member's
    /// internal `index`; the members are copies made at construction
    /// time (in `runVectors`'s per-row stream-building loop), so
    /// advancing them does not affect the caller's original column
    /// streams.
    arbitration_members: ?[]PortStream = null,

    fn exhausted(self: *const PortStream) bool {
        if (self.arbitration_members) |members| {
            for (members) |m| if (!m.exhausted()) return false;
            return true;
        }
        return self.index >= self.tokens.len;
    }

    fn current(self: *const PortStream) ?[]const u8 {
        if (self.arbitration_members) |members| {
            for (members) |*m| {
                const tok = m.current() orelse continue;
                if (tok.len == 0) continue;
                return tok;
            }
            if (self.exhausted()) return null;
            return "";
        }
        if (self.exhausted()) return null;
        return self.tokens[self.index];
    }

    fn advance(self: *PortStream) void {
        if (self.arbitration_members) |members| {
            for (members) |*m| m.advance();
            return;
        }
        if (!self.exhausted()) self.index += 1;
    }
};

pub const Presentation = struct {
    /// Captured destination values for one completed data wavefront, by
    /// destination name, resolved to the actual symbol name string —
    /// NOT left as a raw interned index, since each wavefront gets its
    /// own fresh Environment with its own fresh symbol table, discarded
    /// once the wavefront completes. An index captured from one
    /// wavefront's env would be meaningless (or silently wrong) looked
    /// up against a different wavefront's table.
    outputs: std.StringHashMapUnmanaged([]const u8),
};

fn findEntrySourceForFormal(entry: network.EntryInvocation, def: network.Definition, formal_index: usize) ?network.Arg {
    if (formal_index >= entry.sources.len or formal_index >= def.sources.len) return null;
    return entry.sources[formal_index];
}

fn allStreamsExhausted(streams: []const PortStream) bool {
    for (streams) |s| {
        if (!s.exhausted()) return false;
    }
    return true;
}

pub const Testbench = struct {
    allocator: std.mem.Allocator,
    def: network.Definition,
    rules: []const ExecutableRule,
    streams: []PortStream,

    pub fn init(
        allocator: std.mem.Allocator,
        def: network.Definition,
        streams: []PortStream,
    ) !Testbench {
        return initInNetwork(allocator, def, &.{}, streams);
    }

    /// `definitions` is the network's flat definition list, threaded
    /// through to buildRulesInNetwork so `.invoke` statements in `def`'s
    /// resolution can resolve their callees. Flat, no nesting (see
    /// README) — always just `net.definitions`, unchanged.
    pub fn initInNetwork(
        allocator: std.mem.Allocator,
        def: network.Definition,
        definitions: []const network.Definition,
        streams: []PortStream,
    ) !Testbench {
        const rules = try rules_mod.buildRulesInNetwork(allocator, def, definitions);
        return .{ .allocator = allocator, .def = def, .rules = rules, .streams = streams };
    }

    fn collectOutputs(
        allocator: std.mem.Allocator,
        env: *Environment,
        args: []const network.Arg,
        outputs: *std.StringHashMapUnmanaged([]const u8),
    ) !void {
        for (args) |arg| {
            if (arg.kind == .group) {
                if (arg.group) |g| try collectOutputs(allocator, env, g.places, outputs);
                continue;
            }

            switch (env.get(arg.name)) {
                .valid => |v| try outputs.put(allocator, arg.name, env.symbols.items[v]),
                .null_value => {},
            }
        }
    }

    /// Runs every queued token to completion, one data wavefront per
    /// captured Presentation, stopping once no further wavefront can
    /// complete (streams exhausted, or a genuinely stuck combination).
    pub fn run(self: *Testbench) ![]const Presentation {
        var presentations: std.ArrayListUnmanaged(Presentation) = .empty;

        outer: while (true) {
            var env = Environment{ .allocator = self.allocator };

            if (allStreamsExhausted(self.streams)) break :outer;

            const fed_this_wavefront = try self.allocator.alloc(bool, self.streams.len);
            @memset(fed_this_wavefront, false);
            defer self.allocator.free(fed_this_wavefront);
            // Pre-check: if all streams are exhausted, no more wavefronts can complete.
            var any_stream_live = false;
            for (self.streams) |*s| if (!s.exhausted()) {
                any_stream_live = true;
                break;
            };
            if (!any_stream_live) break :outer;

            var report = try rules_mod.run(self.allocator, &env, self.def, self.rules);
            std.debug.print("[tb.run] initial report.complete = {}, dests.len = {d}, dests[0].name='{s}'\n", .{ report.complete, self.def.destinations.len, if (self.def.destinations.len > 0) self.def.destinations[0].name else "" });

            if (report.complete and !allStreamsExhausted(self.streams)) {
                // A rule set that completes with no inputs seeded is suspicious:
                // either the definition has no inputs (testbench misuse), or
                // buildRules produced a spurious zero-input rule. Fail loudly
                // rather than silently producing zero-progress presentations
                // and looping forever.
                std.debug.print("[tb.run] WARNING: complete=true with unconsumed streams; " ++
                    "rule set likely contains a spurious zero-input rule\n", .{});
                // Optionally return an error, or just break to avoid the loop.
                break :outer;
            }

            while (!report.complete) {
                var fed_any = false;
                for (self.streams, 0..) |*stream, i| {
                    if (fed_this_wavefront[i]) continue;
                    const tok = stream.current() orelse continue;
                    // Two conventions coexist in real IPL sources: ordinary
                    // $portname references (Fant's standard model — see
                    // FULLADD's $X/$Y/$CI, and this example's $thenname/
                    // $elsename) need a place named after the PORT; joint-
                    // match / discriminator rules keyed on the arriving
                    // VALUE itself (AND2's p/q/r/s, this example's TRUE/
                    // FALSE) need a place named after the TOKEN. Seed both
                    // — harmless when only one is ever referenced (AND2's
                    // port-name places are simply never read), necessary
                    // when a single definition genuinely needs both, as
                    // this one does.
                    if (tok.len == 0) {
                        // Null token: consume the stream position, mark fed, but
                        // don't seed anything — this port is not presenting a token
                        // this wavefront (mutex selection, missing-input testing).
                        stream.advance();
                        fed_this_wavefront[i] = true;
                        fed_any = true;
                        continue;
                    }
                    try env.seed(stream.port, tok);
                    try env.seed(tok, tok);
                    stream.advance();
                    fed_this_wavefront[i] = true;
                    fed_any = true;
                }
                if (!fed_any) {
                    // All inputs consumed. If any destination resolved, this is
                    // a valid (partial) presentation; otherwise, it's a stall.
                    var any_resolved = false;
                    for (self.def.destinations) |d| {
                        if (rules_mod.destinationSatisfied(&env, d)) {
                            any_resolved = true;
                            break;
                        }
                    }
                    if (any_resolved) {
                        var outputs: std.StringHashMapUnmanaged([]const u8) = .empty;
                        try collectOutputs(self.allocator, &env, self.def.destinations, &outputs);
                        try presentations.append(self.allocator, .{ .outputs = outputs });
                    }
                    break :outer;
                }
                report = try rules_mod.run(self.allocator, &env, self.def, self.rules);
            }

            var outputs: std.StringHashMapUnmanaged([]const u8) = .empty;
            try collectOutputs(self.allocator, &env, self.def.destinations, &outputs);
            try presentations.append(self.allocator, .{ .outputs = outputs });
        }

        return presentations.toOwnedSlice(self.allocator);
    }
};
