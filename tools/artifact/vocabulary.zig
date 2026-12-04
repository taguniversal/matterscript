//! Central Maude/DOT vocabulary. One entry per AST constructor we
//! currently emit. Kept intentionally boring so growing it is
//! mechanical: add an op name here, then a case in maude.zig/dot.zig.
const std = @import("std");

pub const Sorts = struct {
    pub const arg = "Arg";
    pub const arg_list = "ArgList";
    pub const statement = "Statement";
    pub const stmt_list = "StmtList";
    pub const def = "Def";
    pub const def_list = "DefList";
    pub const program = "Program";
    pub const qid = "Qid";
};

/// Arg constructors. Names double as DOT labels' prefix, so keep them
/// short. `anon_prefix` is used to synth ids for unnamed places.
pub const ArgOps = struct {
    pub const src_place = "src_place";     // name<>
    pub const src_place_c = "src_place_c"; // name<content>
    pub const dst_place = "dst_place";     // $name
    pub const lit = "lit";                 // literal text
    pub const expr_arg = "expr_arg";       // raw expression text
    pub const group_bundle = "group_bundle";
    pub const group_mutex = "group_mutex";
    pub const group_arb = "group_arb";
    pub const anon_prefix = "anon";        // anon_0, anon_1, ...
};

pub const ExprOps = struct {
    pub const e_var = "e_var";     // $name
    pub const e_const = "e_const"; // opaque token (numeric OR named)
    pub const e_call = "e_call";   // func(arg, ...)
    pub const e_raw = "e_raw";     // unparsed fallback
};

pub const StmtOps = struct {
    pub const fill = "fill";             // dest <- parsed expr
    pub const fill_raw = "fill_raw";     // dest <- raw expr
    pub const invoke = "invoke";         // name(sources)(dests)
    pub const pure_value = "pure_value";
    pub const directive = "directive";
};

pub const DefOps = struct {
    pub const def = "def";
    pub const net = "net";
    pub const entry = "entry";
};

/// Return the op name for a group kind. Kept here (not in maude.zig)
/// so DOT and Maude agree on labels.
pub fn groupOp(kind: anytype) []const u8 {
    return switch (kind) {
        .bundle => ArgOps.group_bundle,
        .mutex => ArgOps.group_mutex,
        .arbitration => ArgOps.group_arb,
    };
}