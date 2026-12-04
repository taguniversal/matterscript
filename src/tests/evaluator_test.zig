const std = @import("std");
const testing = std.testing;

const matterscript = @import("matterscript");
const network = matterscript.network;
const evaluator = matterscript.evaluator;

// ============================================================================
// 1. AST Expression Evaluation (`evalExpr`)
// ============================================================================

test "evalExpr: literal integers" {
    var var_map = std.StringHashMap(i64).init(testing.allocator);
    defer var_map.deinit();
    const const_map = std.StringHashMap(i64).init(testing.allocator);

    // Literal integer: 42
    var int_expr = network.Expr{ .kind = .integer, .int_val = 42 };
    try testing.expectEqual(@as(i64, 42), try evaluator.evalExpr(&int_expr, var_map, const_map));
}

test "evalExpr: variable and constant lookups" {
    var var_map = std.StringHashMap(i64).init(testing.allocator);
    defer var_map.deinit();
    try var_map.put("x", 15);

    var const_map = std.StringHashMap(i64).init(testing.allocator);
    defer const_map.deinit();
    try const_map.put("OFFSET", 5);

    // Variable lookup ($x)
    var var_expr = network.Expr{ .kind = .variable, .name = "x" };
    try testing.expectEqual(@as(i64, 15), try evaluator.evalExpr(&var_expr, var_map, const_map));

    // Constant lookup (OFFSET)
    var const_expr = network.Expr{ .kind = .constant, .name = "OFFSET" };
    try testing.expectEqual(@as(i64, 5), try evaluator.evalExpr(&const_expr, var_map, const_map));
}

test "evalExpr: built-in function call 'clamp'" {
    var var_map = std.StringHashMap(i64).init(testing.allocator);
    defer var_map.deinit();
    const const_map = std.StringHashMap(i64).init(testing.allocator);

    // clamp(val=150, min=0, max=100) -> should clamp to 100
    var val_expr = network.Expr{ .kind = .integer, .int_val = 150 };
    var min_expr = network.Expr{ .kind = .integer, .int_val = 0 };
    var max_expr = network.Expr{ .kind = .integer, .int_val = 100 };
    var args = [_]*network.Expr{ &val_expr, &min_expr, &max_expr };

    var clamp_call = network.Expr{
        .kind = .call,
        .func = "clamp",
        .args = &args,
    };

    try testing.expectEqual(@as(i64, 100), try evaluator.evalExpr(&clamp_call, var_map, const_map));
}

test "evalExpr: built-in function call 'avg'" {
    var var_map = std.StringHashMap(i64).init(testing.allocator);
    defer var_map.deinit();
    const const_map = std.StringHashMap(i64).init(testing.allocator);

    // avg(10, 20, 30) -> 20
    var e1 = network.Expr{ .kind = .integer, .int_val = 10 };
    var e2 = network.Expr{ .kind = .integer, .int_val = 20 };
    var e3 = network.Expr{ .kind = .integer, .int_val = 30 };
    var args = [_]*network.Expr{ &e1, &e2, &e3 };

    var avg_call = network.Expr{
        .kind = .call,
        .func = "avg",
        .args = &args,
    };

    try testing.expectEqual(@as(i64, 20), try evaluator.evalExpr(&avg_call, var_map, const_map));
}

// ============================================================================
// 2. Symbolic Rules Enumeration (`enumerateGenerate`)
// ============================================================================

test "enumerateGenerate: converts rule pattern tokens into entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const pattern1 = [_][]const u8{ "DE", "AK" };
    const pattern2 = [_][]const u8{ "1", "0" };

    const gen_block = network.GenerateBlock{
        .rules = &.{
            .{ .pattern = &pattern1, .value = "JC" },
            .{ .pattern = &pattern2, .value = "HIGH" },
        },
        .expr = null,
        .domain = null,
    };

    const entries = try evaluator.enumerateGenerate(allocator, gen_block);

    try testing.expectEqual(@as(usize, 2), entries.len);

    // Rule 0
    try testing.expectEqualSlices([]const u8, &pattern1, entries[0].pattern);
    try testing.expectEqualStrings("JC", entries[0].target_state);

    // Rule 1
    try testing.expectEqualSlices([]const u8, &pattern2, entries[1].pattern);
    try testing.expectEqualStrings("HIGH", entries[1].target_state);
}
