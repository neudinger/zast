# Zig Abstract Syntax Tree

<p align="center">
  <img src="docs/assets/banner.png" alt="zast — Zig Abstract Syntax Tree. Write in Zig to emit Zig. A syntax tree becomes source code." width="100%">
</p>

<p align="center">
  <a href="build.zig"><img src="https://img.shields.io/badge/Zig-0.17.0-f3a642?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.17.0"></a>
  <a href="src/root.zig"><img src="https://img.shields.io/badge/API-documented-74988b?style=flat-square" alt="Documented API"></a>
  <a href="#runnable-examples-and-schema-input"><img src="https://img.shields.io/badge/examples-runnable-657d9d?style=flat-square" alt="Runnable examples"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-EUPL--1.2-8978a9?style=flat-square" alt="License: EUPL-1.2"></a>
</p>

Build Zig source with composable descriptions backed by `std.zig.Ast`.

<p align="center">
  <a href="docs/examples.md#complete-runner">Quick start</a> ·
  <a href="#reading-the-examples">Examples</a> ·
  <a href="#10-comments-and-documentation">Comments</a> ·
  <a href="src/root.zig">API</a> ·
  <a href="examples/flatbuf_json/README.md">FlatBuffers JSON</a> ·
  <a href="#license">License</a>
</p>

<p align="center">
  <a href="https://neudinger.github.io/zast-site/">
    <img src="https://img.shields.io/badge/website-zast-a1f0d0?style=flat-square&amp;labelColor=111e1a" alt="Website">
  </a>
  <a href="https://neudinger.github.io/zast-site/docs/">
    <img src="https://img.shields.io/badge/docs-read-a1f0d0?style=flat-square&amp;labelColor=111e1a" alt="Documentation">
  </a>
  <a href="https://neudinger.github.io/zast-site/docs/api/">
    <img src="https://img.shields.io/badge/API-reference-d29aef?style=flat-square&amp;labelColor=111e1a" alt="API reference">
  </a>
  <a href="https://neudinger.github.io/zast-site/examples/">
    <img src="https://img.shields.io/badge/playground-try_online-f4ba93?style=flat-square&amp;labelColor=111e1a" alt="Open playground">
  </a>
</p>


## Reading the examples

Click an illustration or its **Copy code** link to open the matching example
in [Copyable examples](docs/examples.md). The Zig snippets use the shared
[complete runner](docs/examples.md#complete-runner). The JSON sections use
their linked generators and inputs.

Descriptions provide values and types; `emit` adds a named declaration to the
file. The runner calls `finishOwned` and `renderAlloc` once after generation.

```mermaid
flowchart LR
    descriptions["zast descriptions"] --> emit["emit tokens and nodes"]
    emit --> render["render"]
    render --> source["formatted Zig source"]
```

## 1. A constant

[![A zast constant description on the left and its formatted Zig source on the right.](docs/assets/constant-preview.svg)](docs/examples.md#1-a-constant)

[Copy code](docs/examples.md#1-a-constant) ·
[Runnable example](examples/declarations.zig) · [Related tests](tests/test_declaration.zig)

The name and visibility belong to the declaration. Its type and value are
expressions. Set `.kind = .variable` to emit `var` instead of `const`.

## 2. Compose types

[![A byte slice wrapped in an optional type on the left and its formatted Zig alias on the right.](docs/assets/types-preview.svg)](docs/examples.md#2-compose-types)

[Copy code](docs/examples.md#2-compose-types) ·
[Runnable example](examples/compound_types.zig) · [Related tests](tests/test_declaration.zig)

The child expressions remain alive until emission finishes. Arrays, pointers,
sentinels, qualifiers, and error unions compose in the same way; see
[compound_types.zig](examples/compound_types.zig).

## 3. An enum

[![A zast enum description on the left and its formatted Zig source on the right.](docs/assets/enum-preview.svg)](docs/examples.md#3-an-enum)

[Copy code](docs/examples.md#3-an-enum) ·
[Runnable example](examples/enum.zig) · [Related tests](tests/test_enum_declaration.zig)

Copyable code includes the inferred enum shown here and a variant with an
explicit backing type, numeric values, and a catch-all field.

`non_exhaustive` adds `_`. For an inferred `enum { ... }`, use a null backing
type, set `non_exhaustive` to false, and omit explicit field values.

## 4. A tagged union

[![A zast tagged union description on the left and its formatted Zig source on the right.](docs/assets/union-preview.svg)](docs/examples.md#4-a-tagged-union)

[Copy code](docs/examples.md#4-a-tagged-union) ·
[Runnable example](examples/union.zig) · [Related tests](tests/test_union_declaration.zig)

Enum and union descriptions share `Field`. For this tagged union, a field
without a type has a `void` payload.

## 5. A function

[![A zast function signature and body on the left and the formatted identity function on the right.](docs/assets/function-preview.svg)](docs/examples.md#5-a-function)

[Copy code](docs/examples.md#5-a-function) ·
[Runnable example](examples/function.zig) · [Related tests](tests/test_function_declaration.zig)

Parameters describe the signature. `Block.Statement` describes the function
body: returns, declarations, assignments, calls, and nested blocks.

## 6. Reuse a function inside a struct

[![A function composed into a zast struct on the left and the formatted Reading struct with its get method on the right.](docs/assets/struct-preview.svg)](docs/examples.md#6-reuse-a-function-inside-a-struct)

[Copy code](docs/examples.md#6-reuse-a-function-inside-a-struct) ·
[Runnable example](examples/struct.zig) · [Related tests](tests/test_struct_declaration.zig)

The same `FunctionDeclaration` describes a top-level function or a struct
member. The explicit `self` parameter makes this function usable as a method.
The struct emits the member; do not also emit `getter` at the file root.

## 7. Embed an anonymous type

[![An enum description embedded in a struct field on the left and the formatted Response struct on the right.](docs/assets/anonymous-type-preview.svg)](docs/examples.md#7-embed-an-anonymous-type)

[Copy code](docs/examples.md#7-embed-an-anonymous-type) ·
[Runnable example](examples/type_composition.zig) · [Related tests](tests/test_type_composition.zig)

`Expression.fromType` borrows the descriptor and delegates to its `emitType`
method. The enclosing field supplies the name and default value. To refer to
an already declared type, use `.identifier = "Status"` instead; embedding the
same description again creates another type expression.

## 8. A builtin call

[![A zast builtin call expression on the left and the formatted sizeOf declaration on the right.](docs/assets/builtin-call-preview.svg)](docs/examples.md#8-a-builtin-call)

[Copy code](docs/examples.md#8-a-builtin-call) ·
[Runnable example](examples/calls.zig) · [Related tests](tests/test_call_expression.zig)

This emits a call for the generated program. Zig evaluates it when that program
is compiled; `scalar_size` is 4. Ordinary calls use `.call` with a callee
expression; [calls.zig](examples/calls.zig) also composes imports and member access.

## 9. A value initializer

[![A zast value initializer on the left and the formatted options value on the right.](docs/assets/initializer-preview.svg)](docs/examples.md#9-a-value-initializer)

[Copy code](docs/examples.md#9-a-value-initializer) ·
[Runnable example](examples/initializers.zig) · [Related tests](tests/test_initializer_expression.zig)

`struct_init` describes a value. Set its `type_expression` to generate a typed
initializer such as `Options{ ... }`. See [initializers.zig](examples/initializers.zig)
for empty, nested, and positional initializers.

## 10. Comments and documentation

[![Comments and documentation: input and generated Zig source.](docs/assets/comments-and-documentation-preview.svg)](docs/examples.md#10-comments-and-documentation)

[Copy code](docs/examples.md#10-comments-and-documentation) ·
[Runnable example](examples/comments.zig) · [AST lifecycle tests](tests/test_ast_context.zig)

Generate a file header, file documentation, and documentation for the following
declaration:

| Generated syntax | Purpose | Emit with |
| --- | --- | --- |
| `// Generated by zast.` | Ordinary comment or file header | `context.source.appendSlice` |
| `//! Documented declarations.` | File or container documentation | `context.token` with `.container_doc_comment` |
| `/// The default answer.` | Documentation for the following declaration | `context.token` with `.doc_comment` |

End every comment with a newline. `context.token` adds a separating space, so
append `'\n'` after each documentation token. Comments do not need AST nodes.

Run the complete example with `zig build run-comments`. The illustration's
[copyable code](docs/examples.md#10-comments-and-documentation) uses the shared
runner; [comments.zig](examples/comments.zig) includes its own setup and cleanup.

## 11. A function pointer type

[![A function pointer type: input and generated Zig source.](docs/assets/a-function-pointer-type-preview.svg)](docs/examples.md#11-a-function-pointer-type)

[Copy code](docs/examples.md#11-a-function-pointer-type) ·
[Runnable example](examples/function_types.zig) · [Related tests](tests/test_function_declaration.zig)

Function type parameters can omit names. `Expression.fromType` emits the
signature without a body; wrapping it in a const pointer creates a callable
callback type.

## 12. Nested blocks

[![Nested blocks: input and generated Zig source.](docs/assets/nested-blocks-preview.svg)](docs/examples.md#12-nested-blocks)

[Copy code](docs/examples.md#12-nested-blocks) ·
[Runnable example](examples/blocks.zig) · [Related tests](tests/test_function_declaration.zig)

`Block.Statement.block` nests a borrowed block. Assignment to `_` discards a
value, and a null `return_value` emits a bare `return;`. The default function
return type is `void`.

## 13. Comptime parameters and error propagation

[![Comptime parameters and error propagation: input and generated Zig source.](docs/assets/comptime-parameters-and-error-propagation-preview.svg)](docs/examples.md#13-comptime-parameters-and-error-propagation)

[Copy code](docs/examples.md#13-comptime-parameters-and-error-propagation) ·
[Runnable example](examples/rich_functions.zig) · [Related tests](tests/test_function_declaration.zig)

A `comptime` type parameter determines the error-union parameter and return
types. The body combines a local `var`, assignment, and `try`; errors return
before the uninitialized local is read. The runnable example emits this
standalone function.

## 14. JSON schema playground

[![JSON schema playground: input and generated Zig source.](docs/assets/json-schema-preview.svg)](docs/examples.md#14-json-schema-playground)

[Copy code](docs/examples.md#14-json-schema-playground) ·
[Runnable example](examples/json_schema/main.zig) · [Struct tests](tests/test_struct_declaration.zig) · [Enum tests](tests/test_enum_declaration.zig)

Map a JSON schema field to a native Zig field and preserve its default. The
playground also adds a fixed example method.
The illustration shows excerpts; the linked guide provides full inputs and output.

## 15. FlatBuffers JSON

[![FlatBuffers JSON: input and generated Zig source.](docs/assets/flatbuf-json-preview.svg)](docs/examples.md#15-flatbuffers-json)

[Copy code](docs/examples.md#15-flatbuffers-json) ·
[Runnable example](examples/flatbuf_json/main.zig) · [Related tests](tests/test_flatbuf_json.zig)

Read a small compiler-generated FlatBuffers schema JSON describing an enum
and a table, then emit ordinary Zig declarations. This demonstrates one use
of `zast`; the linked guide contains the complete input and output.

## 16. Operators and precedence

[Copyable guide](docs/examples.md#16-operators-and-precedence) ·
[Runnable example](examples/operators.zig) · [Related tests](tests/test_operator_expression.zig)

Compose binary and unary operators (`BinaryOperator`, `UnaryOperator`) without
manual parentheses. `zast` groups lower-precedence operands automatically,
including merged error sets (`error{Invalid} || error{Missing}`) inside function return types.

## 17. Indexing, slicing, and dereference

[Copyable guide](docs/examples.md#17-indexing-slicing-and-dereference) ·
[Runnable example](examples/access.zig) · [Related tests](tests/test_access_expression.zig)

Index arrays, emit open, bounded, and sentinel-terminated slices, unwrap
optionals (`.?`), and dereference pointers (`.*`) at suffix precedence,
including chained writable assignment targets (`maybe_out.?.* = first;`;
bare slices cannot be assigned directly).

## 18. Control flow

[Copyable guide](docs/examples.md#18-control-flow) ·
[Runnable example](examples/control_flow.zig) · [Related tests](tests/test_control_flow.zig)

Emit statement `if`/`else`, value-producing `if`, multi-input `for` with
pointer captures, `inline for`, `while` with a `: (...)` continue clause,
`break`, and `continue` with Zig-accurate statement termination.

## 19. Generic anytype functions

[Copyable guide](docs/examples.md#19-generic-anytype-functions) ·
[Runnable example](examples/generics.zig) · [Related tests](tests/test_generic_function.zig)

Combine `comptime` type parameters, `anytype` parameters (`.is_anytype = true`),
and dependent parameter or return types in generic function signatures.

## 20. Computational evaluator

[Copyable guide](docs/examples.md#20-computational-evaluator) ·
[Runnable example](examples/computational_evaluator.zig) · [Related tests](tests/test_generated_evaluator.zig)

Generate generic computational evaluators (`evaluateTransition` and
`evaluateGenericBatch`) from pure `zast` descriptors using checked `AstContext`
emission, binary operators, array indexing, slices, pointer dereference,
`inline for`, `for` with pointer captures, value `if`, and `anytype` parameters.
`build.zig` captures the host generator's stdout and compiles it as a target
module tested against an independent mod-17 reference fixture. This is an
illustrative code-generation example, not a proof system or cryptographic
implementation.

## 21. Owning builder, safe identifiers, and wide literals

[Copyable guide](docs/examples.md#21-owning-builder-safe-identifiers-and-wide-literals) ·
[Runnable example](examples/builder.zig) · [Related tests](tests/test_builder.zig)

Use `Builder` when constructing AST descriptions dynamically in loops. It owns
copied descriptors in an arena, escapes keywords and punctuation via `Identifier`,
formats wide hex, signed `minInt`, string, and char values via `Literal`, and
generates deterministic collision-free names via `NameScope` (`reserveName`,
`freshName`, `stmtDeclRaw`, `identRaw`).

## 22. Preflight validation and diagnostics

[Copyable guide](docs/examples.md#22-preflight-validation-and-diagnostics) ·
[Runnable example](examples/validation.zig) · [Related tests](tests/test_validation.zig)

Inspect shared expression DAGs with `Validation.validate`, catch cycles,
depth/node-budget blowup, malformed spellings, and structural errors before any
AST writes via `AstContext.emitChecked` / `emitCheckedWithOptions` (leaving the
context untouched on preflight failure and formatting exact graph paths through
`Diagnostics.Diagnostic`), and rely on automatic zero-allocation
`Validation.validateAstInvariants` during `finishOwned` / `finish`. Default
preflight limits (`max_depth = 512`, `max_emitted_nodes = 1_000_000`,
integer-only `.integer_literal`, `[*c]allowzero` rejection) can be tuned via
`Validation.Options` or bypassed with raw `emit`.

## 23. Extended control flow and statements

[Copyable guide](docs/examples.md#23-extended-control-flow-and-statements) ·
[Runnable example](examples/extended_control_flow.zig) · [Related tests](tests/test_extended_control_flow.zig)

Combine compound assignments (`+=`, `+%=`, `|=`, etc.), `comptime` blocks and
local `comptime var`, labeled blocks and loops with break values, `switch`
expressions and statements (ranges, `inline`, captures, labels), `orelse`,
`catch |err|`, `defer`, and `errdefer` in one checked `Builder` pipeline.

## 24. Function modifiers and packed struct backing

[Copyable guide](docs/examples.md#24-function-modifiers-and-packed-struct-backing) ·
[Runnable example](examples/function_modifiers.zig) · [Function tests](tests/test_function_declaration.zig) · [Struct tests](tests/test_struct_declaration.zig)

Emit explicit `packed struct(T)` backing integers alongside function modifiers
(`inline`, `noinline`, `export`, `extern`, `extern "lib"`), `noalias`
parameters, inferred error sets (`!T`), `align(...)`, and `callconv(...)` via
`FunctionDeclaration`, `StructDeclaration`, `Builder.funcWithOptions`, and
`Builder.packedStructDecl`.

## Complete runner

[Runnable example](examples/declarations.zig) · [AST lifecycle tests](tests/test_ast_context.zig)

The [complete runner](docs/examples.md#complete-runner) includes the imports,
allocator and AST setup, rendering, cleanup, and command to run an example.
Replace its `generate` body with one of the copyable Zig snippets.

## Ownership and formatting

The Zig snippets use stack descriptions and need no descriptor cleanup. Components
also provide `init` for descriptions allocated in a parent arena; their fields,
names, and child expressions remain borrowed. Keep all borrowed data alive
until emission completes, and release the arena afterwards.

AST buffers use the allocator passed to `emit`. Token spelling is copied into
the context. The renderer formats the finished AST; it does not type-check the
generated program. Compile generated output to verify name resolution and
semantics. Borrowed descriptors expect already-valid Zig identifier and literal
spellings; use `Identifier`, `Literal`, and `Builder` (or `std.zig.fmtId`) when
converting external names or building expressions dynamically in loops.

## Runnable examples and schema input

Run these commands from this directory:

| Command | Example | Related tests |
| --- | --- | --- |
| `zig build run-declarations` | [Constants, variables, strings, optionals, and address-of](examples/declarations.zig) | [Declarations](tests/test_declaration.zig) |
| `zig build run-comments` | [Generated headers, file documentation, and declaration documentation](examples/comments.zig) | [AST lifecycle](tests/test_ast_context.zig) |
| `zig build run-struct` | [Fields, defaults, a receiver method, and struct layouts](examples/struct.zig) | [Structs](tests/test_struct_declaration.zig) |
| `zig build run-enum` | [Enum with arena-backed initialization](examples/enum.zig) | [Enums](tests/test_enum_declaration.zig) |
| `zig build run-union` | [Union tag variants](examples/union.zig) | [Unions](tests/test_union_declaration.zig) |
| `zig build run-function` | [Function](examples/function.zig) | [Functions](tests/test_function_declaration.zig) |
| `zig build run-function-types` | [Anonymous function signatures and callback pointers](examples/function_types.zig) | [Prototypes](tests/test_function_declaration.zig), [type composition](tests/test_type_composition.zig) |
| `zig build run-blocks` | [Nested blocks, expression statements, and bare returns](examples/blocks.zig) | [Functions and blocks](tests/test_function_declaration.zig) |
| `zig build run-compound-types` | [Arrays, pointers, slices, optionals, and errors](examples/compound_types.zig) | [Type expressions](tests/test_expression.zig) |
| `zig build run-calls` | [Ordinary and builtin calls](examples/calls.zig) | [Calls](tests/test_call_expression.zig) |
| `zig build run-initializers` | [Named and positional initializers](examples/initializers.zig) | [Initializers](tests/test_initializer_expression.zig) |
| `zig build run-type-composition` | [Nested types and type-returning functions](examples/type_composition.zig) | [Type composition](tests/test_type_composition.zig) |
| `zig build run-rich-functions` | [Comptime parameters, assignments, and error propagation](examples/rich_functions.zig) | [Function bodies](tests/test_function_declaration.zig), [calls](tests/test_call_expression.zig) |
| `zig build run-operators` | [Binary/unary operators, precedence grouping, and error-set merges](examples/operators.zig) | [Operators](tests/test_operator_expression.zig) |
| `zig build run-access` | [Indexing, slicing, optional unwrap, and pointer dereference](examples/access.zig) | [Access expressions](tests/test_access_expression.zig) |
| `zig build run-control-flow` | [Conditionals, value `if`, `for`/`inline for`, `while`, `break`, and `continue`](examples/control_flow.zig) | [Control flow](tests/test_control_flow.zig) |
| `zig build run-generics` | [Generic `comptime` and `anytype` function signatures](examples/generics.zig) | [Generic functions](tests/test_generic_function.zig) |
| `zig build run-builder` | [Arena-backed `Builder`, safe identifiers, wide literals, and `NameScope`](examples/builder.zig) | [Builder and identifiers](tests/test_builder.zig) |
| `zig build run-validation` | [Preflight DAG validation, structured diagnostics, and untouched-context recovery](examples/validation.zig) | [Validation and diagnostics](tests/test_validation.zig) |
| `zig build run-extended-control-flow` | [Compound assignments, `comptime`, labels, `switch`, `orelse`/`catch`, and `defer`/`errdefer`](examples/extended_control_flow.zig) | [Extended control flow](tests/test_extended_control_flow.zig) |
| `zig build run-function-modifiers` | [Function modifiers (`inline`, `export`, `callconv`), `noalias`, `!T`, and `packed struct(T)`](examples/function_modifiers.zig) | [Functions](tests/test_function_declaration.zig), [structs](tests/test_struct_declaration.zig) |
| `zig build run-json-schema` | [Original JSON playground](examples/json_schema/main.zig) | [Schema enums](tests/test_enum_declaration.zig) |
| `zig build run-flatbuf-json` | [Small FlatBuffers schema JSON example](examples/flatbuf_json/README.md) | [JSON example](tests/test_flatbuf_json.zig) |
| `zig build run-computational-evaluator` | [Generic computational evaluator](examples/computational_evaluator.zig) | [Generated evaluator](tests/test_generated_evaluator.zig) (`zig build test-generated`) |

## Stress testing and benchmarks

Run the opt-in stress, determinism, seeded property, and compiled 1,000-statement
qualification suite or print fresh local performance baselines:

```sh
zig build test-stress
zig build test-stress -Doptimize=ReleaseSafe
zig build bench -Doptimize=ReleaseFast
```

See [docs/benchmarks.md](docs/benchmarks.md) for measured `Debug`, `ReleaseSafe`,
and `ReleaseFast` baselines, scaling notes, and configured `Validation.Options`
limits (`tests/test_stress.zig` is also compile-checked by `zig build check`).
