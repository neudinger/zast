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
  <a href="LICENSE">License</a>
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
in [Examples guide](docs/examples.md). Sections 1–13 include copyable **zast**
snippets for the shared [complete runner](docs/examples.md#complete-runner),
sections 14–15 use their linked JSON generators and inputs, and sections 16–30
document standalone runnable examples (`examples/*.zig`) with their expected
output and `zig build run-...` commands.

Descriptions provide values and types; `AstContext.emitChecked` (or
`AstContext.emitRoot` for `.decl`, `.@"test"`, and `.doc`, `AstContext.emitComment`
for ordinary `//` lines, and `AstContext.emitChild` for `.node`, `.type_expr`,
and `.member`) adds declarations, tests, comments, and doc comments to the file,
and `FileBuilder` layers a single-file facade (`Builder` + `AstContext` +
deduplicated `importDecl`) on top. `Validation.Diagnostics` (re-exported as
`zast.Diagnostics`) provides structured diagnostic codes and graph paths. Call
`finishRenderAlloc` for one-shot finalization and formatting, or `finishOwned` +
`renderAlloc` to inspect the AST.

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
[Runnable example](examples/compound_types.zig) · [Related tests](tests/test_expression.zig)

The child expressions remain alive until emission finishes. Arrays, pointers,
sentinels, qualifiers, and error unions compose in the same way; see
[compound_types.zig](examples/compound_types.zig).

## 3. An enum

[![A zast enum description on the left and its formatted Zig source on the right.](docs/assets/enum-preview.svg)](docs/examples.md#3-an-enum)

[Copy code](docs/examples.md#3-an-enum) ·
[Runnable example](examples/enum.zig) · [Related tests](tests/test_container.zig)

Copyable code includes the inferred enum shown here and a variant with an
explicit backing type, numeric values, and a catch-all field.

`non_exhaustive` adds `_`. For an inferred `enum { ... }`, use a null backing
type, set `non_exhaustive` to false, and omit explicit field values.

## 4. A tagged union

[![A zast tagged union description on the left and its formatted Zig source on the right.](docs/assets/union-preview.svg)](docs/examples.md#4-a-tagged-union)

[Copy code](docs/examples.md#4-a-tagged-union) ·
[Runnable example](examples/union.zig) · [Related tests](tests/test_container.zig)

Enum and union descriptions share `Field`. For this tagged union, a field
without a type has a `void` payload.

## 5. A function

[![A zast function signature and body on the left and the formatted identity function on the right.](docs/assets/function-preview.svg)](docs/examples.md#5-a-function)

[Copy code](docs/examples.md#5-a-function) ·
[Runnable example](examples/function.zig) · [Related tests](tests/test_function_declaration.zig)

Parameters describe the signature. `Block.Statement` models 10 block statement
forms (expressions, declarations, assignments, `if`, `for`, `while`, `comptime`,
`defer`, `errdefer`, and inline `//` `.comment` lines); `return`, `break`,
`continue`, nested blocks, and `switch` are `Expression` variants embedded via
`Block.Statement.expression`.

## 6. Reuse a function inside a struct

[![A function composed into a zast struct on the left and the formatted Reading struct with its get method on the right.](docs/assets/struct-preview.svg)](docs/examples.md#6-reuse-a-function-inside-a-struct)

[Copy code](docs/examples.md#6-reuse-a-function-inside-a-struct) ·
[Runnable example](examples/struct.zig) · [Related tests](tests/test_container.zig)

The same `FunctionDeclaration` describes a top-level function or a struct
member. The explicit `self` parameter makes this function usable as a method.
The struct emits the member; do not also emit `getter` at the file root.

## 7. Embed an anonymous type

[![An enum description embedded in a struct field on the left and the formatted Response struct on the right.](docs/assets/anonymous-type-preview.svg)](docs/examples.md#7-embed-an-anonymous-type)

[Copy code](docs/examples.md#7-embed-an-anonymous-type) ·
[Runnable example](examples/type_composition.zig) · [Related tests](tests/test_type_composition.zig)

`.container` borrows a `Container` directly as a first-class type expression
(validated alongside the rest of the graph); `Expression.fromType` also accepts
custom type emitters that define `emitType`. The enclosing field supplies the
name and default value. To refer to an already declared type, use
`.identifier = "Status"` instead; embedding the same description again creates
another type expression.

## 8. A builtin call

[![A zast builtin call expression on the left and the formatted sizeOf declaration on the right.](docs/assets/builtin-call-preview.svg)](docs/examples.md#8-a-builtin-call)

[Copy code](docs/examples.md#8-a-builtin-call) ·
[Runnable example](examples/calls.zig) · [Related tests](tests/test_expression.zig)

This emits a call for the generated program. Zig evaluates it when that program
is compiled; `scalar_size` is 4. Ordinary calls use `.call` with a callee
expression; [calls.zig](examples/calls.zig) also composes imports and member access.

## 9. A value initializer

[![A zast value initializer on the left and the formatted options value on the right.](docs/assets/initializer-preview.svg)](docs/examples.md#9-a-value-initializer)

[Copy code](docs/examples.md#9-a-value-initializer) ·
[Runnable example](examples/initializers.zig) · [Related tests](tests/test_expression.zig)

`.initializer` describes struct and array values (with `.entries = .{ .fields = ... }`
or `.{ .elements = ... }`). Set its `type_expression` to generate a typed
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
| `// Generated by zast.` | Ordinary comment or file header | `context.emitComment(allocator, ...)` |
| `//! Documented declarations.` | File or container documentation | `context.emitRoot(allocator, .doc, ..., .{})` or `Container.doc_comment` |
| `/// The default answer.` | Documentation for the following declaration | `Declaration.doc_comment`, `Field.doc_comment`, or `FunctionDeclaration.doc_comment` |

`emitComment` validates line bytes and handles newlines automatically without
mutating `context.source` directly; `emitRoot(.doc, ...)` and `doc_comment`
fields validate and emit `//!` and `///` tokens. Comments do not need AST nodes.

Run the complete example with `zig build run-comments`. The illustration's
[copyable code](docs/examples.md#10-comments-and-documentation) uses the shared
runner; [comments.zig](examples/comments.zig) includes its own setup and cleanup.
For validated first-class `//!` and `///` doc comments attached directly to
descriptors (`AstContext.emitRoot(.doc, ...)`, `Container.doc_comment`,
`Declaration.doc_comment`, `Field.doc_comment`, `FunctionDeclaration.doc_comment`),
see [section 28](#28-doc-comments-tests-and-literal-expressions).

## 11. A function pointer type

[![A function pointer type: input and generated Zig source.](docs/assets/a-function-pointer-type-preview.svg)](docs/examples.md#11-a-function-pointer-type)

[Copy code](docs/examples.md#11-a-function-pointer-type) ·
[Runnable example](examples/function_types.zig) · [Related tests](tests/test_function_declaration.zig)

Function type parameters can omit names. `.function_type` embeds a
`FunctionDeclaration` signature without a body as a first-class validated
expression (`Expression.fromType` also supports custom `emitType` emitters);
wrapping it in a const pointer creates a callable callback type.

## 12. Nested blocks

[![Nested blocks: input and generated Zig source.](docs/assets/nested-blocks-preview.svg)](docs/examples.md#12-nested-blocks)

[Copy code](docs/examples.md#12-nested-blocks) ·
[Runnable example](examples/blocks.zig) · [Related tests](tests/test_function_declaration.zig)

`Block.Statement.expression` embeds `.block` (a borrowed `Block`) and
`.@"return" = null` (a bare `return;`). Assignment to `_` discards a value. The
default function return type is `void`.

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
[Runnable example](examples/json_schema/main.zig) · [Container tests](tests/test_container.zig)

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

## 16. Checked AST lifecycle and errors

[Example guide](docs/examples.md#16-checked-ast-lifecycle-and-errors) ·
[Runnable example](examples/checked_lifecycle.zig) · [AST lifecycle tests](tests/test_ast_context.zig)

Initialize a checked `AstContext` (`AstContext.init`), guard `u32` buffer limits
(`checkedEnd`, `checkedSourceEnd`, `max_*` constants), inspect `LifecycleState`
transitions across untouched preflight failures (`.building`), mid-emission
poisoning (`.failed`), and `OwnedAst` transfer via `finishOwned` (`.finalized`),
use direct `emitRoot` / `emitChild` emission and `Emitter.addDeclaration`, and
handle centralized error sets (`IndexError`, `ContextError`, `Error`).

## 17. Operators and precedence

[Example guide](docs/examples.md#17-operators-and-precedence) ·
[Runnable example](examples/operators.zig) · [Related tests](tests/test_expression.zig)

Compose binary and unary operators (`Expression.BinaryOperator`,
`Expression.UnaryOperator`), including wrapping negation (`-%`), logical `or`,
explicit `.grouped` parentheses, and automatic precedence grouping such as merged
error sets (`error{Invalid} || error{Missing}`) inside function return types.

## 18. Indexing, slicing, and dereference

[Example guide](docs/examples.md#18-indexing-slicing-and-dereference) ·
[Runnable example](examples/access.zig) · [Related tests](tests/test_expression.zig)

Index arrays, emit all four `.slice` layouts (bounded, open, bounded sentinel,
and open sentinel), unwrap optionals (`.?`), and dereference pointers (`.*`)
through unified `Expression.Postfix` at suffix precedence, including chained
writable assignment targets (`maybe_out.?.* = first;`; bare slices cannot be
assigned directly).

## 19. Control flow

[Example guide](docs/examples.md#19-control-flow) ·
[Runnable example](examples/control_flow.zig) · [Related tests](tests/test_control_flow.zig)

Emit statement `if`/`else if`/`else` with optional payload capture,
value-producing `if` (with and without payload/error captures), multi-input
`for` with pointer captures and `else`, `inline for`, `while` and `inline while`
with payload/error captures, assignment and expression `: (...)` continue
clauses, `else`, `break`, and `continue` with Zig-accurate statement termination.

## 20. Generic anytype functions

[Example guide](docs/examples.md#20-generic-anytype-functions) ·
[Runnable example](examples/generics.zig) · [Related tests](tests/test_function_declaration.zig)

Combine `comptime` type parameters, `anytype` parameters (including `comptime`
and `noalias` `anytype`), and dependent parameter or return types in generic
function signatures.

## 21. Computational evaluator

[Example guide](docs/examples.md#21-computational-evaluator) ·
[Runnable example](examples/computational_evaluator.zig) · [Related tests](tests/test_generated_evaluator.zig)

Generate generic computational evaluators (`evaluateTransition` and
`evaluateGenericBatch`) from pure `zast` descriptors using checked `AstContext`
emission, binary operators, array indexing, slices, pointer dereference,
`inline for`, `for` with pointer captures, value `if`, and `anytype` parameters.
`build.zig` captures the host generator's stdout and compiles it as a target
module tested against an independent mod-17 reference fixture. This is an
illustrative code-generation example, not a proof system or cryptographic
implementation.

## 22. Standalone identifiers, NameScope, and literals

[Example guide](docs/examples.md#22-standalone-identifiers-namescope-and-literals) ·
[Runnable example](examples/identifiers_and_literals.zig) · [Related tests](tests/test_builder.zig)

Call `Identifier` (`escape`, `validateRaw`, `decode`, `validate`),
`Identifier.NameScope` (`reserve`, `reserveRaw`, `contains`, `fresh`),
`Literal` (`uint`, `int`, `float`, `bigUint`, `string`, `char`, `boolean`,
`null_value`, `undefined_value`, and `validate`), and zero-allocation comptime
helpers (`Expression.ident`/`identPtr`/`int`/`intPtr`/`tag`/`tagPtr`/`str`/
`strPtr`/`err`/`ptrTo`/`constPtrTo`/`sliceOf`/`constSliceOf`,
`FunctionDeclaration.Parameter`, `Block.Statement`, and `Container.Member`)
directly with borrowed descriptors without `Builder`.

## 23. Owning builder

[Example guide](docs/examples.md#23-owning-builder) ·
[Runnable example](examples/builder.zig) · [Related tests](tests/test_builder.zig)

Use `Builder` (or `FileBuilder`, which unifies `Builder`, `AstContext`, and
deduplicated `@import` declarations) when constructing AST descriptions
dynamically in loops. `Builder` owns copied descriptors in an arena via
concrete `create`, `make`, `expr`, `stmt`, scoped `blockBuilder` /
`containerBuilder` / `switchBuilder` cursors, type/postfix/control-flow
combinators (`ptr`, `slice`, `manyPtr`, `cPtr`, `array`, `arraySentinel`,
`opt`, `errSet`, `errUnion`, `fnType`, `binary`, `unary`, `field`, `fieldPath`,
`index`, `deref`, `unwrap`, `subslice`, `call`, `builtinCall`, `callField`,
`path`, `foldBinary`, `structInit` with anonymous structs or pairs, `arrayInit`,
`ifExpr`, `tryExpr`, `orelseExpr`, `catchExpr`, `breakExpr`, `continueExpr`,
`errorVal`, `unreachableExpr`, `comptimeExpr`, `blockExpr`, `importExpr`,
`thisExpr`, `stmt*` (including `stmtComment` and `BlockBuilder.comment` for
inline `//` block comments), `body`, `cap`, `contAssign`, `contOpAssign`,
`forExpr`, `forRange`, `param`, `decl`, `func`, `testDecl`, `externLib`),
comptime `typeOf`, `reset`, and leaf helpers (`float`, `int`, `uint`,
`bigUint*`, `string`, `char`). It escapes keywords, punctuation, and captures
via `escape`/`escapeCapture` (note: `Builder.ident("u32")` escapes primitives to
`@"u32"`; use `Expression.ident("u32")`, `Builder.identRaw("u32")`, or
`Builder.typeOf(u32)` for primitive types) and generates deterministic
collision-free names via `NameScope` (`reserveName`, `freshName`, `identRaw`).

## 24. Preflight validation and diagnostics

[Example guide](docs/examples.md#24-preflight-validation-and-diagnostics) ·
[Runnable example](examples/validation.zig) · [Related tests](tests/test_validation.zig)

Inspect shared expression DAGs, opaque `Expression.fromType` descriptors
(using `AstContext.emitChild(.type_expr, ...)`), and relaxed token checks
(`validate_token_spellings = false`) with `Validation.validate` (taking a
concrete `Validation.Target` and `Options.declaration_name` for named root
declarations), reject cycles, malformed spellings, invalid declaration/field
qualifiers (`InvalidDeclaration`, `InvalidFieldQualifier`), custom `max_depth` /
`max_emitted_nodes` / `max_emitted_bytes` (64 MiB default, `ByteBudgetExceeded`)
limits, optional `strict_unicode` (rejecting raw invalid UTF-8 and Trojan-Source
Bidi controls), and `.reject` opaque policies (recommended for untrusted-input
pipelines) through `AstContext.emitRoot` with
`Validation.Diagnostics.Diagnostic.formatAlloc`, `codeFromError`, and
`errorDetail` without mutating `AstContext`, and verify AST buffers via
`Validation.validateAstInvariants` before `finishOwned`.

## 25. Extended control flow and statements

[Example guide](docs/examples.md#25-extended-control-flow-and-statements) ·
[Runnable example](examples/extended_control_flow.zig) · [Related tests](tests/test_control_flow.zig)

Combine native compound assignments (`+=`, `+%=`, `|=`, including in a `while`
continue clause), `comptime` blocks, `comptime` expressions, and local
`comptime var`, labeled block expressions (`break :step_blk value`), `orelse`,
captureless and capturing `catch`, single-statement `defer`, and block-bodied
`errdefer` in one checked `Builder` pipeline.

## 26. Switch and labeled control flow

[Example guide](docs/examples.md#26-switch-and-labeled-control-flow) ·
[Runnable example](examples/switch_and_labels.zig) · [Related tests](tests/test_control_flow.zig)

Emit labeled `switch` expressions with multi-item prongs, inclusive ranges,
value captures, and `continue :label value`, `switch` statements with `inline`
multi-item prongs, pointer captures (`|*amount|`), and `inline else =>`, labeled
`for` and `while` loops, labeled block statements, labeled `continue`/`break`
statements, and `orelse break :label` via `Builder`.

## 27. Function modifiers and packed struct backing

[Example guide](docs/examples.md#27-function-modifiers-and-packed-struct-backing) ·
[Runnable example](examples/function_modifiers.zig) · [Function tests](tests/test_function_declaration.zig) · [Container tests](tests/test_container.zig)

Emit explicit `packed struct(u32)` backing integers alongside `inline`,
`noinline`, `export`, bare `extern`, and `extern "c"` functions, `noalias`
parameters, inferred error sets (`!T`), `align(16)`, and `callconv(.c)` on both
declarations and function pointer types via `Builder.containerBuilder`,
`Builder.blockBuilder`, `Builder.typeOf`, `Builder.ptr`, and `Builder.func`.

## 28. Doc comments, tests, and literal expressions

[Example guide](docs/examples.md#28-doc-comments-tests-and-literal-expressions) ·
[Runnable example](examples/doc_comments_and_tests.zig) · [Declaration tests](tests/test_declaration.zig) · [Container tests](tests/test_container.zig)

Emit validated first-class `//!` and `///` doc comments (`AstContext.emitRoot(.doc, ...)`,
`Container.doc_comment`, `Declaration.doc_comment`, `Field.doc_comment`,
`FunctionDeclaration.doc_comment`), `test` declarations (unnamed, string-named,
and identifier-named via `Container.Member.@"test"` and `AstContext.emitRoot(.@"test", ...)`),
unified `Container` constants and methods inside an `enum`, and
`multiline_string_literal`, `error_value`, and `unreachable_literal`
expressions in one compiled, runnable Zig test file.

## 29. Qualifiers, address spaces, and ABI declarations

[Example guide](docs/examples.md#29-qualifiers-address-spaces-and-abi-declarations) ·
[Runnable example](examples/qualifiers_and_abi.zig) · [Declaration tests](tests/test_declaration.zig) · [Function tests](tests/test_function_declaration.zig)

Combine `Field` `comptime` and `align(expr)` qualifiers, pointer `addrspace(...)`,
`Declaration` `export`/`extern "c"`/`threadlocal`/`align`/`addrspace`/`linksection`
layouts (global and local aligned bindings), and `FunctionDeclaration` variadic
(`...`), `addrspace(...)`, `linksection(...)`, and `doc_comment` clauses via
`Builder` (`containerBuilder`, `blockBuilder`, `typeOf`, `ptr`, `decl`, and `func`).

## 30. FileBuilder one-stop file generation

[Example guide](docs/examples.md#30-filebuilder-one-stop-file-generation) ·
[Runnable example](examples/file_builder.zig) · [Builder tests](tests/test_builder.zig)

Unify `Builder` and `AstContext` in one single-file facade (`FileBuilder`) with
header `comment`/`doc`, deduplicated `importDecl`, documented `container`,
`errSet`, `errUnion`, `fieldPath`, `unwrap`, anonymous-struct `structInit`,
inline block `//` comments (`BlockBuilder.comment`), `testDecl`,
`testDeclIdent`, and `finishRenderAlloc`.

## Complete runner

[Runnable example](examples/declarations.zig) · [AST lifecycle tests](tests/test_ast_context.zig)

The [complete runner](docs/examples.md#complete-runner) includes the imports,
allocator and AST setup, rendering, cleanup, and command to run an example.
Replace its `generate` body with one of the copyable Zig snippets.

## Ownership and formatting

The Zig snippets use stack descriptions and need no descriptor cleanup.
Arena-allocated descriptions can be created with `arena.create(T)` or through
`Builder`; borrowed fields, names, and child expressions remain borrowed until
emission completes, and the arena can be released afterwards.

AST buffers use the allocator passed to `AstContext` emission methods
(`emitChecked`, `emitRoot`, `emitChild`, and `emitter`). Token spelling is
copied into
the context. The renderer formats the finished AST; it does not type-check the
generated program. Compile generated output to verify name resolution and
semantics. Borrowed descriptors expect already-valid Zig identifier and literal
spellings; use `Identifier`, `Literal`, and `Builder` (or `std.zig.fmtId`) when
converting external names or building expressions dynamically in loops.

## Runnable examples and schema input

Run these commands from this directory (or `zig build install-examples` to
install all 30 binaries):

| Command | Example | Related tests |
| --- | --- | --- |
| `zig build run-declarations` | [Constants, variables, strings, optionals, and address-of](examples/declarations.zig) | [Declarations](tests/test_declaration.zig) |
| `zig build run-comments` | [Generated headers, file documentation, and declaration documentation](examples/comments.zig) | [AST lifecycle](tests/test_ast_context.zig) |
| `zig build run-struct` | [Fields, defaults, a receiver method, and struct layouts](examples/struct.zig) | [Containers](tests/test_container.zig) |
| `zig build run-enum` | [Non-exhaustive enum with explicit backing type and values](examples/enum.zig) | [Containers](tests/test_container.zig) |
| `zig build run-union` | [Union tag variants and explicit `union(enum(u8))` tag values](examples/union.zig) | [Containers](tests/test_container.zig) |
| `zig build run-function` | [Function](examples/function.zig) | [Functions](tests/test_function_declaration.zig) |
| `zig build run-function-types` | [Anonymous function signatures and callback pointers](examples/function_types.zig) | [Prototypes](tests/test_function_declaration.zig), [type composition](tests/test_type_composition.zig) |
| `zig build run-blocks` | [Nested blocks, expression statements, and bare returns](examples/blocks.zig) | [Functions and blocks](tests/test_function_declaration.zig) |
| `zig build run-compound-types` | [Arrays, pointers, slices, optionals, and errors](examples/compound_types.zig) | [Expressions](tests/test_expression.zig) |
| `zig build run-calls` | [Ordinary and builtin calls](examples/calls.zig) | [Expressions](tests/test_expression.zig) |
| `zig build run-initializers` | [Typed and anonymous struct and array initializers](examples/initializers.zig) | [Expressions](tests/test_expression.zig) |
| `zig build run-type-composition` | [Nested types and type-returning functions](examples/type_composition.zig) | [Type composition](tests/test_type_composition.zig) |
| `zig build run-rich-functions` | [Comptime parameters, assignments, and error propagation](examples/rich_functions.zig) | [Function bodies](tests/test_function_declaration.zig), [expressions](tests/test_expression.zig) |
| `zig build run-checked-lifecycle` | [Checked `AstContext` lifecycle, bounds guards, `.failed` poisoning, `emitRoot`/`emitChild`, and `errors.zig`](examples/checked_lifecycle.zig) | [AST lifecycle](tests/test_ast_context.zig) |
| `zig build run-operators` | [Binary/unary operators, `-%`, `.grouped`, precedence grouping, and error-set merges](examples/operators.zig) | [Expressions](tests/test_expression.zig) |
| `zig build run-access` | [Indexing, all four slice layouts, optional unwrap, and pointer dereference](examples/access.zig) | [Expressions](tests/test_expression.zig) |
| `zig build run-control-flow` | [Conditionals and value `if` with captures, `for`/`for ... else`/`inline for`, `while`/`inline while` with captures and continue clauses](examples/control_flow.zig) | [Control flow](tests/test_control_flow.zig) |
| `zig build run-generics` | [Generic `comptime`, `noalias`, and `anytype` function signatures](examples/generics.zig) | [Functions](tests/test_function_declaration.zig) |
| `zig build run-identifiers-and-literals` | [Standalone `Identifier`, `Identifier.NameScope`, and `Literal` APIs without `Builder`](examples/identifiers_and_literals.zig) | [Builder and identifiers](tests/test_builder.zig) |
| `zig build run-builder` | [Arena-backed `Builder` (combinators, scoped builders, `typeOf`, `create`/`make`/`reset`), escaping, literals, and `NameScope`](examples/builder.zig) | [Builder and identifiers](tests/test_builder.zig) |
| `zig build run-file-builder` | [One-stop `FileBuilder` with deduplicated `importDecl`, `structInit`, `fieldPath`, `errUnion`, `unwrap`, block `//` comments, `testDecl`, and `testDeclIdent`](examples/file_builder.zig) | [Builder and identifiers](tests/test_builder.zig) |
| `zig build run-validation` | [Preflight DAG validation, `Validation.Target`, `max_emitted_bytes`, `strict_unicode`, formatted diagnostics, qualifier errors, and `validateAstInvariants`](examples/validation.zig) | [Validation and diagnostics](tests/test_validation.zig) |
| `zig build run-extended-control-flow` | [Compound assignments, `comptime` blocks/exprs/vars, labeled blocks, `orelse`/`catch`, `defer`/`errdefer`](examples/extended_control_flow.zig) | [Control flow](tests/test_control_flow.zig) |
| `zig build run-switch-and-labels` | [Labeled `switch`, `switch` statements with `inline`/`inline else`/captures, labeled loops, and labeled jumps](examples/switch_and_labels.zig) | [Control flow](tests/test_control_flow.zig) |
| `zig build run-function-modifiers` | [`inline`/`noinline`/`export`/`extern`, `noalias`, `!T`, `align`, `callconv`, and `packed struct(T)`](examples/function_modifiers.zig) | [Functions](tests/test_function_declaration.zig), [containers](tests/test_container.zig) |
| `zig build run-doc-comments-and-tests` | [Validated `//!`/`///` doc comments, `test` decls, `enum` methods/consts, multiline strings, `error.Name`, and `unreachable`](examples/doc_comments_and_tests.zig) | [Declarations](tests/test_declaration.zig), [containers](tests/test_container.zig) |
| `zig build run-qualifiers-and-abi` | [Field `comptime`/`align`, pointer `addrspace`, declaration `export`/`extern`/`threadlocal`/`linksection`, and variadic/section functions](examples/qualifiers_and_abi.zig) | [Declarations](tests/test_declaration.zig), [functions](tests/test_function_declaration.zig) |
| `zig build run-json-schema` (or `zig build run`) | [Original JSON playground](examples/json_schema/main.zig) | [Containers](tests/test_container.zig) |
| `zig build run-flatbuf-json` | [Small FlatBuffers schema JSON example](examples/flatbuf_json/README.md) | [JSON example](tests/test_flatbuf_json.zig) |
| `zig build run-computational-evaluator` | [Generic computational evaluator](examples/computational_evaluator.zig) | [Generated evaluator](tests/test_generated_evaluator.zig) (`zig build test-generated`) |

## Integrating a `zast` generator in `build.zig`

Run your host generator executable during `zig build` and expose its captured
stdout as a target `*std.Build.Module` (the same pattern used in this repo's
`build.zig` for `flatbuf_json` and `computational_evaluator`):

```zig
const zast_dep = b.dependency("zast", .{ .target = b.graph.host });
const gen_exe = b.addExecutable(.{
    .name = "my-codegen",
    .root_module = b.createModule(.{
        .root_source_file = b.path("tools/codegen.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "zast", .module = zast_dep.module("zast") }},
    }),
});
const gen_run = b.addRunArtifact(gen_exe);
const generated_mod = b.createModule(.{
    .root_source_file = gen_run.captureStdOut(.{ .basename = "generated.zig" }),
    .target = target,
    .optimize = optimize,
});
```

## Stress testing and benchmarks

Run the verification suites (including compile-time rejection checks and
extracted doc tests), install all 30 examples, or run the opt-in stress,
determinism, seeded property, and compiled 1,000-statement qualification suite
and local performance baselines:

```sh
zig build check
zig build test
zig build test-compile-fail
zig build test-docs
zig build test-generated
zig build test-stress
zig build test-stress -Doptimize=ReleaseSafe
zig build bench -Doptimize=ReleaseFast
zig build install-examples
```

See [docs/benchmarks.md](docs/benchmarks.md) for measured `Debug`, `ReleaseSafe`,
and `ReleaseFast` baselines, scaling notes, and configured `Validation.Options`
limits (`zig build check` compiles all test suites on hosted targets and the
`zast` library, compile-fail checks, and host generators on freestanding
targets such as `-Dtarget=wasm32-freestanding`; `zig build docs` emits API
documentation).
