//! Entry point for the complete generator test suite.
//!
//! ## Run the suite
//!
//! Run `zig build test` from the `zast` directory. The build supplies the `zast`
//! library, JSON example modules, the generated Reading declarations, and the
//! generated smoke module.
//!
//! ## Coverage map
//!
//! | Test module | Main responsibility |
//! | --- | --- |
//! | `test_helpers.zig` | Parser differential oracle and normalized AST comparison |
//! | `test_ast_context.zig` | Lifecycle, `emitRoot`/`emitChild`, finalization, bounds, cleanup |
//! | `test_container.zig` | Unified `struct`, `enum`, and `union` layouts, members, qualifiers |
//! | `test_declaration.zig` | Type aliases, `const`/`var`, qualifiers, doc comments, `test` decls |
//! | `test_expression.zig` | Types, operators, postfix access, calls, initializers, W6 literals |
//! | `test_control_flow.zig` | Blocks, `if`, `for`, `while`, `switch`, `defer`, `comptime`, labels |
//! | `test_type_composition.zig` | Nested and borrowed type descriptions |
//! | `test_function_declaration.zig` | Params, `anytype`, modifiers, clauses, bodies, AstGen |
//! | `test_flatbuf_json.zig` | Small JSON example and compiled native output |
//! | `test_generated_evaluator.zig` | Gate A compiled computational evaluator reference tests |
//! | `test_builder.zig` | Safe identifiers, `NameScope`, typed literals, concrete `Builder` |
//! | `test_validation.zig` | Preflight DAG validation, diagnostics, and AST invariants |
//! | `test_stress.zig` | Stress, determinism, property, and bench suite (`test-stress`/`bench`) |
//!
//! `test_stress.zig` is kept opt-in (`zig build test-stress`, `zig build bench`) so
//! `zig build test` stays fast, while `zig build check` compile-checks both suites.
//! Negative compile-time cases in `compile_fail.zig` run under both `check` and `test`.
//!
//! ## Reading the assertions
//!
//! `helpers.zig` centralizes rendering, actual-source parsing, normalized AST
//! comparison, and independently parsed expectations; `dsl.zig` provides shared
//! comptime descriptor constructors. Individual tests also inspect AST links,
//! validation errors, borrowed storage, or allocation failures where relevant.
//! Parsing and formatting do not establish semantic validity; generated code must
//! be compiled separately for that check.
//!
//! The string-named tests below the imported modules' overviews are executable
//! examples and regression checks, not API doctests. `zig build docs` currently
//! documents `src/root.zig`; it does not publish this directory as API pages.

test {
    _ = @import("test_helpers.zig");
    _ = @import("test_ast_context.zig");
    _ = @import("test_container.zig");
    _ = @import("test_declaration.zig");
    _ = @import("test_expression.zig");
    _ = @import("test_control_flow.zig");
    _ = @import("test_type_composition.zig");
    _ = @import("test_function_declaration.zig");
    _ = @import("test_flatbuf_json.zig");
    _ = @import("test_generated_evaluator.zig");
    _ = @import("test_builder.zig");
    _ = @import("test_validation.zig");
}
