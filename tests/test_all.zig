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
//! | `test_ast_context.zig` | Finalization, transferred buffers, and cleanup |
//! | `test_container.zig` | Shared enum/union member storage |
//! | `test_declaration.zig` | Type aliases, `const`/`var`, and pointer bindings |
//! | `test_enum_declaration.zig` | Borrowed fields, backing types, and schema values |
//! | `test_expression.zig` | Optional, pointer, array, and error types |
//! | `test_call_expression.zig` | Ordinary and builtin calls |
//! | `test_initializer_expression.zig` | Enum literals and value initializers |
//! | `test_operator_expression.zig` | Binary/unary operators, precedence, and compiled smoke |
//! | `test_access_expression.zig` | Indexing, slicing, dereference, unwrap, and lvalue smoke |
//! | `test_control_flow.zig` | Block termination, `if`, `for`, `while`, `break`, `continue` |
//! | `test_extended_control_flow.zig` | Compound assign, `comptime`, labels, `switch`, `defer` |
//! | `test_type_composition.zig` | Nested and borrowed type descriptions |
//! | `test_function_declaration.zig` | Parameters, bodies, methods, and error propagation |
//! | `test_generic_function.zig` | Generic `anytype` parameters, AST layouts, validation, smoke |
//! | `test_struct_declaration.zig` | Layouts, members, and struct validation |
//! | `test_union_declaration.zig` | Borrowed fields and the four union headers |
//! | `test_flatbuf_json.zig` | Small JSON example and compiled native output |
//! | `test_generated_evaluator.zig` | Gate A compiled computational evaluator reference tests |
//! | `test_builder.zig` | Safe identifiers, `NameScope`, typed literals, and `Builder` |
//! | `test_validation.zig` | Preflight DAG validation, diagnostics, and AST invariants |
//! | `test_syntax_roadmap.zig` | Doc comments, tests, decl/fn/ptr/field qualifiers, literals |
//! | `test_stress.zig` | Stress, determinism, property, and bench suite (`test-stress`/`bench`) |
//!
//! `test_stress.zig` is kept opt-in (`zig build test-stress`, `zig build bench`) so
//! `zig build test` stays fast, while `zig build check` compile-checks both suites.
//!
//! ## Reading the assertions
//!
//! `helpers.zig` centralizes rendering, actual-source parsing, normalized AST
//! comparison, and independently parsed expectations.
//! Individual tests also inspect AST links, validation errors, borrowed storage,
//! or allocation failures where relevant. Parsing and formatting do not establish
//! semantic validity; generated code must be compiled separately for that check.
//!
//! The string-named tests below the imported modules' overviews are executable
//! examples and regression checks, not API doctests. `zig build docs` currently
//! documents `src/root.zig`; it does not publish this directory as API pages.

test {
    _ = @import("test_helpers.zig");
    _ = @import("test_ast_context.zig");
    _ = @import("test_container.zig");
    _ = @import("test_declaration.zig");
    _ = @import("test_enum_declaration.zig");
    _ = @import("test_expression.zig");
    _ = @import("test_call_expression.zig");
    _ = @import("test_initializer_expression.zig");
    _ = @import("test_operator_expression.zig");
    _ = @import("test_access_expression.zig");
    _ = @import("test_control_flow.zig");
    _ = @import("test_extended_control_flow.zig");
    _ = @import("test_type_composition.zig");
    _ = @import("test_function_declaration.zig");
    _ = @import("test_generic_function.zig");
    _ = @import("test_struct_declaration.zig");
    _ = @import("test_union_declaration.zig");
    _ = @import("test_flatbuf_json.zig");
    _ = @import("test_generated_evaluator.zig");
    _ = @import("test_builder.zig");
    _ = @import("test_validation.zig");
    _ = @import("test_syntax_roadmap.zig");
}
