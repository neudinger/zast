# Examples guide

Examples accompanying the [README overview](../README.md#reading-the-examples).
Sections 1–13 provide copyable **zast** snippets for the [complete runner](#complete-runner),
sections 14–15 show JSON excerpts using their linked generators, and sections
16–30 document standalone runnable examples (`examples/*.zig`) with their
complete expected output. See [ownership and formatting](../README.md#ownership-and-formatting)
for allocation, borrowing, and rendering rules.

## Reading the examples

Each **zast** snippet is independent. Put it inside the `generate` function in
the [complete runner](#complete-runner). The runner supplies:

- `const std = @import("std");`
- `const zast = @import("zast");`
- `allocator: std.mem.Allocator`
- `context: *zast.AstContext`, with its root node already reserved.

Descriptions provide values and types; `AstContext.emitChecked` (or
`AstContext.emitRoot` for `.decl`, `.@"test"`, and `.doc`, and
`AstContext.emitChild` for `.node`, `.type_expr`, and `.member`) adds
declarations, tests, and doc comments to the file. The runner calls
`finishOwned` and `renderAlloc` once after generation.

## Complete runner

[Runnable example](../examples/declarations.zig) · [AST lifecycle tests](../tests/test_ast_context.zig)

This complete program generates the constant from example 1. Replace only the
body of `generate` with another **zast** snippet to try it.

```zig
const std = @import("std");
const zast = @import("zast");

fn generate(allocator: std.mem.Allocator, context: *zast.AstContext) !void {
    const declaration: zast.Declaration = .{
        .type_expression = .{ .identifier = "u32" },
        .value = .{ .integer_literal = "42" },
    };
    try context.emitChecked(allocator, declaration, "answer", .public);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    try generate(allocator, &context);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
```

Save it as `/tmp/zast-playground.zig`, then run from the `zast` directory:

```sh
zig run --dep zast -Mroot=/tmp/zast-playground.zig -Mzast=src/root.zig
```

`AstContext.init` reserves the root node and `finishOwned` bundles the finished
AST and its source buffer under one owner (`OwnedAst`), releasing both via
`owned.deinit(allocator)`. For single-call checked emission that marks the
context failed on error, call `context.emitChecked(allocator, decl, name, vis)`
as shown in [support.zig](../examples/support.zig).

## 1. A constant

[View illustration](../README.md#1-a-constant) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/declarations.zig) · [Related tests](../tests/test_declaration.zig)

**zast**

```zig
const declaration: zast.Declaration = .{
    .type_expression = .{ .identifier = "u32" },
    .value = .{ .integer_literal = "42" },
};
try context.emitChecked(allocator, declaration, "answer", .public);
```

**Rendered Zig**

```zig
pub const answer: u32 = 42;
```

The name and visibility belong to the declaration. Its type and value are
expressions. Set `.kind = .variable` to emit `var` instead of `const`.

## 2. Compose types

[View illustration](../README.md#2-compose-types) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/compound_types.zig) · [Related tests](../tests/test_expression.zig)

**zast**

```zig
const byte_type: zast.Expression = .{ .identifier = "u8" };
const text_type: zast.Expression = .{ .pointer_type = &.{
    .kind = .{ .slice = null },
    .child_type = &byte_type,
    .is_const = true,
} };
const optional_text: zast.Declaration = .{
    .value = .{ .optional_type = &text_type },
};
try context.emitChecked(allocator, optional_text, "OptionalText", .public);
```

**Rendered Zig**

```zig
pub const OptionalText = ?[]const u8;
```

The child expressions remain alive until emission finishes. Arrays, pointers,
sentinels, qualifiers, and error unions compose in the same way; see
[compound_types.zig](../examples/compound_types.zig).

## 3. An enum

[View illustration](../README.md#3-an-enum) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/enum.zig) · [Related tests](../tests/test_container.zig)

### Inferred enum

This is the enum shown in the illustration.

**zast**

```zig
const status: zast.Container = .{
    .kind = .{ .@"enum" = .{} },
    .members = &.{
        .{ .field = .{ .name = "unknown" } },
        .{ .field = .{ .name = "ok" } },
    },
};
try context.emitChecked(
    allocator, status, "Status", .public,
);
```

**Rendered Zig**

```zig
pub const Status = enum {
    unknown,
    ok,
};
```

### Explicit backing type and catch-all field

This variant adds numeric values and a non-exhaustive field.

**zast**

```zig
const declaration: zast.Container = .{
    .kind = .{ .@"enum" = .{
        .backing_type = .{ .identifier = "u8" },
        .non_exhaustive = true,
    } },
    .members = &.{
        .{ .field = .{ .name = "unknown", .value = .{ .integer_literal = "0" } } },
        .{ .field = .{ .name = "ok", .value = .{ .integer_literal = "1" } } },
        .{ .field = .{ .name = "warning", .value = .{ .integer_literal = "2" } } },
    },
};
try context.emitChecked(allocator, declaration, "Status", .public);
```

**Rendered Zig**

```zig
pub const Status = enum(u8) {
    unknown = 0,
    ok = 1,
    warning = 2,
    _,
};
```

`non_exhaustive` adds `_`. For an inferred `enum { ... }`, use a null backing
type, set `non_exhaustive` to false, and omit explicit field values.

## 4. A tagged union

[View illustration](../README.md#4-a-tagged-union) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/union.zig) · [Related tests](../tests/test_container.zig)

**zast**

```zig
const declaration: zast.Container = .{
    .kind = .{ .@"union" = .inferred },
    .members = &.{
        .{ .field = .{ .name = "none" } },
        .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
        .{ .field = .{ .name = "boolean", .type_expression = .{ .identifier = "bool" } } },
    },
};
try context.emitChecked(allocator, declaration, "Payload", .public);
```

**Rendered Zig**

```zig
pub const Payload = union(enum) {
    none,
    number: u32,
    boolean: bool,
};
```

Enum and union descriptions share `Field`. For this tagged union, a field
without a type has a `void` payload.

## 5. A function

[View illustration](../README.md#5-a-function) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/function.zig) · [Related tests](../tests/test_function_declaration.zig)

**zast**

```zig
const declaration: zast.FunctionDeclaration = .{
    .parameters = &.{.{
        .name = "value",
        .type_spec = .{ .explicit = .{ .identifier = "u32" } },
    }},
    .return_type = .{ .identifier = "u32" },
    .body = .{ .statements = &.{
        .{ .expression = .{ .@"return" = &.{ .identifier = "value" } } },
    } },
};
try context.emitChecked(allocator, declaration, "identity", .public);
```

**Rendered Zig**

```zig
pub fn identity(value: u32) u32 {
    return value;
}
```

Parameters describe the signature. `Block.Statement` models 10 block statement
forms (including inline `//` `.comment` lines); `return`, `break`, `continue`,
nested blocks, and `switch` are `Expression` variants embedded via
`Block.Statement.expression`.

## 6. Reuse a function inside a struct

[View illustration](../README.md#6-reuse-a-function-inside-a-struct) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/struct.zig) · [Related tests](../tests/test_container.zig)

**zast**

```zig
const self_type: zast.Expression = .{ .builtin_call = .{ .name = "@This" } };
const receiver: zast.Expression = .{ .identifier = "self" };
const getter: zast.FunctionDeclaration = .{
    .parameters = &.{.{
        .name = "self",
        .type_spec = .{ .explicit = .{ .pointer_type = &.{
            .child_type = &self_type,
            .is_const = true,
        } } },
    }},
    .return_type = .{ .identifier = "u32" },
    .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &.{ .postfix = .{
        .base = &receiver,
        .operation = .{ .field = "value" },
    } } } }} },
};
const declaration: zast.Container = .{
    .kind = .{ .@"struct" = .{} },
    .members = &.{
        .{ .field = .{
            .name = "value",
            .type_expression = .{ .identifier = "u32" },
            .value = .{ .integer_literal = "42" },
        } },
        .{ .function = .{
            .name = "get",
            .declaration = &getter,
            .visibility = .public,
        } },
    },
};
try context.emitChecked(allocator, declaration, "Reading", .public);
```

**Rendered Zig**

```zig
pub const Reading = struct {
    value: u32 = 42,
    pub fn get(self: *const @This()) u32 {
        return self.value;
    }
};
```

The same `FunctionDeclaration` describes a top-level function or a struct
member. The explicit `self` parameter makes this function usable as a method.
The struct emits the member; do not also emit `getter` at the file root.

## 7. Embed an anonymous type

[View illustration](../README.md#7-embed-an-anonymous-type) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/type_composition.zig) · [Related tests](../tests/test_type_composition.zig)

**zast**

```zig
const status: zast.Container = .{
    .kind = .{ .@"enum" = .{} },
    .members = &.{
        .{ .field = .{ .name = "unknown" } },
        .{ .field = .{ .name = "ok" } },
    },
};
const declaration: zast.Container = .{
    .kind = .{ .@"struct" = .{} },
    .members = &.{.{ .field = .{
        .name = "status",
        .type_expression = .{ .container = &status },
        .value = .{ .enum_literal = "unknown" },
    } }},
};
try context.emitChecked(allocator, declaration, "Response", .public);
```

**Rendered Zig**

```zig
pub const Response = struct {
    status: enum {
        unknown,
        ok,
    } = .unknown,
};
```

`.container` borrows a `Container` directly as a first-class type expression
(validated alongside the rest of the graph); `Expression.fromType` also accepts
custom type emitters that define `emitType`. The enclosing field supplies the
name and default value. To refer to an already declared type, use
`.identifier = "Status"` instead; embedding the same description again creates
another type expression.

## 8. A builtin call

[View illustration](../README.md#8-a-builtin-call) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/calls.zig) · [Related tests](../tests/test_expression.zig)

**zast**

```zig
const declaration: zast.Declaration = .{
    .value = .{ .builtin_call = .{
        .name = "@sizeOf",
        .arguments = &.{.{ .identifier = "u32" }},
    } },
};
try context.emitChecked(allocator, declaration, "scalar_size", .public);
```

**Rendered Zig**

```zig
pub const scalar_size = @sizeOf(u32);
```

This emits a call for the generated program. Zig evaluates it when that program
is compiled; `scalar_size` is 4. Ordinary calls use `.call` with a callee
expression; [calls.zig](../examples/calls.zig) also composes imports and member access.

## 9. A value initializer

[View illustration](../README.md#9-a-value-initializer) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/initializers.zig) · [Related tests](../tests/test_expression.zig)

**zast**

```zig
const declaration: zast.Declaration = .{
    .value = .{ .initializer = &.{
        .entries = .{ .fields = &.{
            .{ .name = "required", .value = .{ .identifier = "true" } },
            .{ .name = "status", .value = .{ .enum_literal = "unknown" } },
        } },
        .trailing_comma = true,
    } },
};
try context.emitChecked(allocator, declaration, "options", .public);
```

**Rendered Zig**

```zig
pub const options = .{
    .required = true,
    .status = .unknown,
};
```

`.initializer` describes struct and array values (via `.entries = .{ .fields = ... }`
or `.{ .elements = ... }`). Set its `type_expression` to generate a typed
initializer such as `Options{ ... }`. See [initializers.zig](../examples/initializers.zig)
for empty, nested, and positional initializers.

## 10. Comments and documentation

[View illustration](../README.md#10-comments-and-documentation) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/comments.zig) · [AST lifecycle tests](../tests/test_ast_context.zig)

**zast**

```zig
try context.emitComment(allocator, "Generated by zast.");
try context.emitRoot(allocator, .doc, "Documented declarations.", .{});
const answer: zast.Declaration = .{
    .doc_comment = "The default answer.",
    .type_expression = .{ .identifier = "u32" },
    .value = .{ .integer_literal = "42" },
};
try context.emitChecked(allocator, answer, "answer", .public);
```

**Rendered Zig**

```zig
// Generated by zast.
//! Documented declarations.
/// The default answer.
pub const answer: u32 = 42;
```

`AstContext.emitComment` emits validated `//` lines without mutating
`context.source` directly; `AstContext.emitRoot(.doc, ...)` emits `//!` file
docs, and `Declaration.doc_comment` (along with `Container`, `Field`, and
`FunctionDeclaration`) emits `///` declaration docs. See
[section 28](#28-doc-comments-tests-and-literal-expressions) for full
doc-comment and `test` coverage.

## 11. A function pointer type

[View illustration](../README.md#11-a-function-pointer-type) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/function_types.zig) · [Related tests](../tests/test_function_declaration.zig)

**zast**

```zig
const scalar: zast.Expression = .{ .identifier = "u32" };
const signature: zast.FunctionDeclaration = .{
    .parameters = &.{.{ .type_spec = .{ .explicit = scalar } }},
    .return_type = scalar,
};
const prototype: zast.Expression = .{ .function_type = &signature };
const callback: zast.Declaration = .{
    .value = .{ .pointer_type = &.{
        .child_type = &prototype,
        .is_const = true,
    } },
};
try context.emitChecked(allocator, callback, "Callback", .public);
```

**Rendered Zig**

```zig
pub const Callback = *const fn (u32) u32;
```

Function type parameters can omit names. `.function_type` embeds a
`FunctionDeclaration` signature without a body as a first-class validated
expression (`Expression.fromType` also supports custom `emitType` emitters);
wrapping it in a const pointer creates a callable callback type.

## 12. Nested blocks

[View illustration](../README.md#12-nested-blocks) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/blocks.zig) · [Related tests](../tests/test_function_declaration.zig)

**zast**

```zig
const inner: zast.Block = .{ .statements = &.{
    .{ .declaration = .{
        .name = "value",
        .value = &.{ .integer_literal = "42" },
    } },
    .{ .assignment = .{
        .target = .{ .identifier = "_" },
        .value = .{ .identifier = "value" },
    } },
} };
const function: zast.FunctionDeclaration = .{
    .body = .{ .statements = &.{
        .{ .expression = .{ .block = &inner } },
        .{ .expression = .{ .@"return" = null } },
    } },
};
try context.emitChecked(allocator, function, "noop", .public);
```

**Rendered Zig**

```zig
pub fn noop() void {
    {
        const value = 42;
        _ = value;
    }
    return;
}
```

`Block.Statement.expression` embeds `.block` (a borrowed `Block`) and
`.@"return" = null` (a bare `return;`). Assignment to `_` discards a value. The
default function return type is `void`.

## 13. Comptime parameters and error propagation

[View illustration](../README.md#13-comptime-parameters-and-error-propagation) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/rich_functions.zig) · [Related tests](../tests/test_function_declaration.zig)

**zast**

```zig
const value_type: zast.Expression = .{
    .identifier = "Value",
};
const errors: zast.Expression = .{
    .identifier = "anyerror",
};
const result_type: zast.Expression = .{
    .error_union_type = .{
        .error_set = &errors,
        .payload_type = &value_type,
    },
};
const value: zast.Expression = .{ .identifier = "value" };
const function: zast.FunctionDeclaration = .{
    .parameters = &.{
        .{
            .name = "Value",
            .qualifier = .@"comptime",
            .type_spec = .{ .explicit = .{ .identifier = "type" } },
        },
        .{ .name = "value", .type_spec = .{ .explicit = result_type } },
    },
    .return_type = result_type,
    .body = .{ .statements = &.{
        .{ .declaration = .{
            .name = "result",
            .kind = .variable,
            .type_expression = &value_type,
            .value = &.{ .identifier = "undefined" },
        } },
        .{ .assignment = .{
            .target = .{ .identifier = "result" },
            .value = .{ .unary = .{ .operator = .@"try", .operand = &value } },
        } },
        .{ .expression = .{ .@"return" = &.{ .identifier = "result" } } },
    } },
};
try context.emitChecked(allocator, function, "forward", .public);
```

**Rendered Zig**

```zig
pub fn forward(comptime Value: type, value: anyerror!Value) anyerror!Value {
    var result: Value = undefined;
    result = try value;
    return result;
}
```

A `comptime` type parameter determines the error-union parameter and return
types. The body combines a local `var`, assignment, and `try`; errors return
before the uninitialized local is read. The runnable example emits this
standalone function.

## 14. JSON schema playground

[View illustration](../README.md#14-json-schema-playground) ·
[Runnable example](../examples/json_schema/main.zig) · [Container tests](../tests/test_container.zig)

**JSON object excerpt**

```json
{
  "name": "Reading",
  "fields": [{
    "name": "answer",
    "type": {"base_type": "UInt"},
    "default_integer": 65
  }]
}
```

**Rendered Zig excerpt**

```zig
pub const Reading = struct {
    answer: u32 = 65,
    pub fn answerFunc() u32 {
        return 84;
    }
};
```

This object comes from the embedded `objects` array in the [JSON playground](../examples/json_schema/main.zig). It is an input excerpt, not a complete schema document or a **zast** runner snippet. The full embedded JSON also includes an `enums` array.

Run the existing example from the `zast` directory:

```sh
zig build run-json-schema > /tmp/json-schema.generated.zig
```

`UInt` maps to `u32`; `default_integer` supplies `65`. The generator adds `answerFunc`, which returns `84`, independently of the JSON. This lesson demonstrates schema-driven declaration generation.

Only the matching `Reading` declaration is shown. The full playground prints additional demonstrations, including two declarations named `Status`, so its complete output is not one compilable Zig module.

## 15. FlatBuffers JSON

[View illustration](../README.md#15-flatbuffers-json) ·
[Runnable example](../examples/flatbuf_json/main.zig) · [Related tests](../tests/test_flatbuf_json.zig)

**JSON enum excerpt**

```json
{
  "name": "Status",
  "values": [
    {"name": "Unknown", "value": 0},
    {"name": "Ok", "value": 1},
    {"name": "Warning", "value": 2}
  ],
  "underlying_type": {"base_type": "UByte"}
}
```

**Rendered Zig excerpt**

```zig
pub const Status = enum(u8) {
    Unknown = 0,
    Ok = 1,
    Warning = 2,
    _,
};
```

This excerpt selects the `Status` enum from the compiler-generated [reading.json](../examples/flatbuf_json/reading.json); extra metadata is omitted from the illustration. The complete fixture comes from the local [reading.fbs](../examples/flatbuf_json/reading.fbs), containing one enum and one `Reading` table with a `uint` field. The example parses it using the existing [reflection.zig](../examples/json_schema/reflection.zig) types.

Run the [example generator](../examples/flatbuf_json/main.zig) from the `zast` directory:

```sh
zig build run-flatbuf-json > /tmp/reading.generated.zig
zig build test
```

The generator maps `UByte` enums to `enum(u8)` and `UInt` fields to `u32`, preserves the names and defaults, and escapes Zig identifiers. It uses `Container` (`.@"enum"` and `.@"struct"`), then renders their shared AST. The full output is recorded in [expected.zig](../examples/flatbuf_json/expected.zig); [the tests](../tests/test_flatbuf_json.zig) compare rendering and compile the actual generated output.

See the [example guide](../examples/flatbuf_json/README.md) for the complete input, output, and component mapping. This is a small illustration of where `zast` can be used, not a reference FlatBuffers generator. The generated structs have ordinary Zig layouts.

## 16. Checked AST lifecycle and errors

[README summary](../README.md#16-checked-ast-lifecycle-and-errors) ·
[Runnable example](../examples/checked_lifecycle.zig) · [AST lifecycle tests](../tests/test_ast_context.zig)

**Rendered output**

```zig
// bounds: end=15 overflow=IndexOverflow ident_end=15 eof_end=11 limits=ok
// guards: root_decl=InvalidRootNode preflight=EmptyIdentifier state=building
// mid_emit: err=MissingTokenSpelling state=failed retry=InvalidLifecycle
// finished: state=finalized second_finish=InvalidLifecycle
pub const answer: u32 = 42;
pub const direct_value: u32 = 7;
const member_value: u32 = 9;
test {
    _ = direct_value;
}
```

Run with `zig build run-checked-lifecycle`. Demonstrates `AstContext.init`,
pure bounds helpers (`checkedEnd`, `checkedSourceEnd`, `max_*` constants),
`Emitter.addDeclaration` root protection, untouched `.building` state after
preflight rejection, fail-closed `.failed` poisoning on mid-emission error,
direct `emitRoot`/`emitChild` entry points, single-owner `OwnedAst`
finalization via `finishOwned` (`.finalized`), and typed `IndexError` /
`ContextError` / `Error` handling.

## 17. Operators and precedence

[README summary](../README.md#17-operators-and-precedence) ·
[Runnable example](../examples/operators.zig) · [Related tests](../tests/test_expression.zig)

**Rendered Zig**

```zig
pub const Callback = fn () (error{Invalid} || error{Missing});
pub fn combine(flag: bool, left: u32, right: u32, delta: i32) bool {
    const scaled = (left +% right) *% 2;
    const masked = ~left & 15;
    const wrapped = (-%delta) +% 1;
    return !flag and (scaled >= masked or wrapped == 0);
}
```

Run with `zig build run-operators`. `zast` parenthesizes lower-precedence child
operands automatically (`(left +% right) *% 2`, `scaled >= masked or wrapped == 0`),
groups merged error-set annotations inside type positions
(`fn () (error{Invalid} || error{Missing})`), and supports wrapping negation
(`-%`) and explicit `.grouped` parentheses (`(-%delta) +% 1`).

## 18. Indexing, slicing, and dereference

[README summary](../README.md#18-indexing-slicing-and-dereference) ·
[Runnable example](../examples/access.zig) · [Related tests](../tests/test_expression.zig)

**Rendered Zig**

```zig
pub fn inspect(items: [:0]const u8, maybe_out: ?*u8) []const u8 {
    const first = items[0];
    const head = items[0..2 :0];
    const tail = items[1..];
    const rest = items[1.. :0];
    maybe_out.?.* = first;
    _ = head;
    _ = rest;
    return tail[0..1];
}
```

Run with `zig build run-access`. Demonstrates unified `.postfix` operations
(`.index`, all four `.slice` layouts — bounded, open, bounded sentinel, and
open sentinel — `.unwrap_optional`, and `.deref`) chained into a writable
assignment target (bare slices cannot be assigned directly). Calling `inspect`
requires `items.len >= 2`, `items[2] == 0`, and `maybe_out != null`.

## 19. Control flow

[README summary](../README.md#19-control-flow) ·
[Runnable example](../examples/control_flow.zig) · [Related tests](../tests/test_control_flow.zig)

**Rendered Zig**

```zig
fn advance(index: *usize) void {
    index.* += 1;
}
pub fn accumulate(items: []usize, limit: usize, seed: ?usize, step: anyerror!usize) !usize {
    var total: usize = if (step) |extra| extra else |err| return err;
    if (seed) |bonus| {
        total = total + bonus;
    } else if (limit == 0) {
        return 0;
    } else {
        total = total + 1;
    }
    while (step) |extra| {
        total = total + extra;
        break;
    } else |err| {
        return err;
    }
    for (items, 0..) |*slot, index| {
        if (index == 0) continue;
        slot.* = if (slot.* == 0) 1 else slot.*;
    } else {
        total = total + 1;
    }
    inline for (0..2) |offset| {
        total = total + offset;
    }
    comptime var stage: usize = 0;
    inline while (stage < 2) : (stage += 1) {
        total = total + stage;
    }
    var count: usize = 0;
    while (count < limit) : (advance(&count)) {
        if (count == 4) {
            break;
        } else {
            total = total + count;
        }
    } else {
        total = total + 1;
    }
    return total;
}
```

Run with `zig build run-control-flow`. Covers statement `if`/`else if`/`else`
with optional payload capture, value `if` (with and without payload/error
captures), multi-input `for` with pointer captures and `else`, `inline for`,
`while` and `inline while` with payload/error captures, assignment and
expression `continue_expression` clauses, `else`, `break`, and `continue`.

## 20. Generic anytype functions

[README summary](../README.md#20-generic-anytype-functions) ·
[Runnable example](../examples/generics.zig) · [Related tests](../tests/test_function_declaration.zig)

**Rendered Zig**

```zig
pub fn readFirst(comptime Item: type, source: anytype, fallback: Item) Item {
    if (source.len() == 0) return fallback;
    return source.get(0);
}
pub fn forwardAll(writer: anytype, items: anytype) void {
    writer.write(items);
}
pub fn copyTagged(comptime label: anytype, noalias target: anytype, source: anytype) void {
    target.writeTagged(label, source);
}
```

Run with `zig build run-generics`. Demonstrates `.type_spec = .@"anytype"` alone
and combined with `.qualifier = .@"comptime"` and `.qualifier = .@"noalias"`,
alongside `comptime` type parameters and dependent parameter and return types.

## 21. Computational evaluator

[README summary](../README.md#21-computational-evaluator) ·
[Runnable example](../examples/computational_evaluator.zig) · [Related tests](../tests/test_generated_evaluator.zig)

**Rendered Zig**

```zig
pub fn evaluateTransition(comptime Field: type, current: *const [9]Field, next: *const [1]Field, constraints: *[9]Field) void {
    const state = current[0];
    const next_value = next[0];
    constraints[0] = Field.sub(next_value, Field.mul(state, state));
    inline for (0..8) |index| {
        const bit = current[index + 1];
        constraints[index + 1] = Field.mul(bit, Field.sub(bit, Field.one));
    }
}
pub fn evaluateGenericBatch(comptime Field: type, reader: anytype, output: []Field) void {
    for (output, 0..) |*slot, index| {
        const sample = reader.get(index);
        slot.* = if (index == 0) sample else Field.sub(sample, reader.get(index - 1));
    }
}
```

Run the generator and its compiled target test suite from the `zast` directory:

```sh
zig build run-computational-evaluator
zig build test-generated
```

The generator builds both functions strictly from borrowed `zast` descriptors
and finalizes them through the checked lifecycle (`AstContext.init`,
`emitChecked`, and `finishOwned`). It exercises binary operators (`+`, `-`,
`==`), indexing, fixed-array pointers, slices, pointer dereference lvalues,
`inline for`, multi-input `for` with pointer captures, value `if`, `comptime`
type parameters, and `anytype`.

`build.zig` runs `examples/computational_evaluator.zig` on the host, captures
its stdout, and compiles the generated module for the selected target.
[test_generated_evaluator.zig](../tests/test_generated_evaluator.zig) verifies
AST parity, deterministic output, allocation-failure cleanup, and compiled
execution against an independent test-only modulo-17 reference field. This is
an illustrative generic code-generation example, not a proof system or
cryptographic library.

## 22. Standalone identifiers, NameScope, and literals

[README summary](../README.md#22-standalone-identifiers-namescope-and-literals) ·
[Runnable example](../examples/identifiers_and_literals.zig) · [Related tests](../tests/test_builder.zig)

**Rendered output**

```zig
// decoded: lane-id | contains("slot_0"): true | fresh("slot"): slot_1
// validate: keyword_rejected=true builtin_ok=true float_int_rejected=true
pub const TokenDemo = struct {
    @"const": bool = true,
    @"lane-id": ?u8 = null,
    pub const decimal_max: u128 = 340282366920938463463374607431768211455;
    pub const min_wide: i128 = -170141183460469231731687303715884105728;
    pub const hex_tag: u64 = 0xfeed_face_cafe_beef;
    pub const small_hex: u16 = 0x2a;
    pub const count: u8 = 4;
    pub const ratio: f64 = 1.5;
    pub const message: []const u8 = "tab\tline";
    pub const newline_byte: u8 = '\n';
};
pub fn inspectSlots(_: u8, @"error": u8) u8 {
    var scratch: u8 = undefined;
    scratch = @"error";
    const slot_1 = scratch;
    return slot_1;
}
```

Run with `zig build run-identifiers-and-literals`. Calls `Identifier`
(`escape`, `validateRaw`, `decode`, `validate`),
`Identifier.NameScope` (`reserve`, `reserveRaw`, `contains`, `fresh`), and
`Literal` (`boolean`, `null_value`, `undefined_value`, `uint`, `int`,
`float`, `bigUint`, `string`, `char`, and `validate`) directly with a
caller-managed arena and borrowed descriptors, without `Builder`.

## 23. Owning builder

[README summary](../README.md#23-owning-builder) ·
[Runnable example](../examples/builder.zig) · [Related tests](../tests/test_builder.zig)

**Rendered Zig**

```zig
pub const Literals = struct {
    @"const": bool = true,
    @"lane-id": u8 = 0,
    pub const prime: u64 = 0xffffffff00000001;
    pub const decimal_wide: u256 = 123456789012345678901234567890;
    pub const wide: u256 = 0x100000000000000000000000000000001;
    pub const min_signed: i64 = -9223372036854775808;
    pub const scale: f64 = 1.5;
    pub const label: []const u8 = "line1\nline2";
    pub const separator: u8 = '\n';
};
pub fn mixLanes(values: *const [3]u64, seed: ?u64) u64 {
    var scratch: u64 = undefined;
    if (seed) |@"var"| {
        scratch = ~@"var";
    } else {
        scratch = values[0];
    }
    const stage_1 = scratch +% values[1];
    const stage_2 = stage_1 +% values[2];
    const @"lane-mix_0" = stage_2 +% values[0];
    return @"lane-mix_0";
}
```

Run with `zig build run-builder`. `Builder` is an optional arena-backed facade
that constructs ordinary `zast` descriptors emitted through `AstContext` (or
together with `AstContext` via `FileBuilder`). This example combines
`containerBuilder`, `blockBuilder` (with SSA-returning `varDecl`, `letFresh`,
and `ifStmt`), `typeOf`, combinators (`index`, `binary`, `unary`, `stmtAssign`,
`param`, `func`), `reset`, keyword/punctuation/capture escaping (`escape`,
`escapeCapture`), wide decimal/hex, signed `minInt`, float, string, char, and
`undefined` literals (`Literal`), deterministic collision-free temporary names
(`NameScope` via `reserveName`/`freshName`), and shared DAG expression reuse
(`values[0]`) inside a dynamic loop.

## 24. Preflight validation and diagnostics

[README summary](../README.md#24-preflight-validation-and-diagnostics) ·
[Runnable example](../examples/validation.zig) · [Related tests](../tests/test_validation.zig)

**Rendered output**

```zig
// report: unique=3 max_depth=2 estimated_nodes=7 opaque=0
// opaque_trusted: opaque_nodes_seen=1 raw_spelling_nodes=1
// [cycle_detected] declaration("loop") -> value -> unary.operand -> unary.operand: cycle detected in descriptor graph
// [invalid_identifier] declaration("eval") -> body -> statements[0] -> return -> binary.right: invalid Zig identifier or builtin spelling
// [invalid_descriptor] declaration("bad_ext") -> value: invalid declaration modifier, clause, or initializer
// [invalid_descriptor] declaration("BadEnum") -> field("first"): invalid comptime or align field qualifier
// [depth_limit_exceeded] declaration("deep") -> value -> binary.left: descriptor nesting exceeds max_depth
// [node_budget_exceeded] declaration("wide") -> value -> binary.left -> binary.right: estimated emitted AST nodes exceed max_emitted_nodes
// [byte_budget_exceeded] declaration("byte_cap") -> value -> binary.left -> binary.left: estimated emitted source bytes exceed max_emitted_bytes
// [invalid_literal] declaration("untrusted") -> value: invalid Zig literal spelling
// [opaque_descriptor_unchecked] declaration("alias") -> value: opaque Expression.fromType descriptor cannot be validated under reject policy
// ast_invariants: ok
pub fn evaluate(wire: u32) u32 {
    return (wire +% wire) *% (wire +% wire);
}
```

Run with `zig build run-validation`. `Validation.validate` (taking a concrete
`Validation.Target`, optional `Options.declaration_name`, and
`validate_token_spellings = false`) walks borrowed descriptor graphs in
`O(|V| + |E|)` time and reports unique, depth, expanded-node, and opaque-node
metrics (`OpaqueMarker` also demonstrates `AstContext.emitChild(.type_expr, ...)`).
`AstContext.emitRoot` rejects cyclic, malformed, invalid declaration/field
qualifier (`InvalidDeclaration`, `InvalidFieldQualifier`), depth-limited,
node-budget-limited, byte-budget-limited (`max_emitted_bytes`, 64 MiB default,
`ByteBudgetExceeded`), `strict_unicode` (invalid UTF-8 and Trojan-Source Bidi
controls), and `.reject`-policy opaque descriptors (recommended for
untrusted-input pipelines) with owned `Validation.Diagnostics.Diagnostic`
(`formatAlloc`, `codeFromError`, `errorDetail`) while leaving `AstContext` in
`.building` state with zero bytes written, so the same context can emit a valid
function, check `Validation.validateAstInvariants`, and finalize through
`finishOwned`.

## 25. Extended control flow and statements

[README summary](../README.md#25-extended-control-flow-and-statements) ·
[Runnable example](../examples/extended_control_flow.zig) · [Related tests](../tests/test_control_flow.zig)

**Rendered Zig**

```zig
pub fn evalOpcode(seed: ?u32, step: anyerror!u32, out: *[4]u32) anyerror!u32 {
    comptime {
        if (@sizeOf(u32) != 4) @compileError("expected 32-bit word");
    }
    const word_bytes: u32 = comptime @sizeOf(u32);
    const base = seed orelse word_bytes;
    const backup = step catch 1;
    defer out.*[3] = base;
    errdefer {
        out.*[0] = 0;
        out.*[1] = 0;
    }
    const delta = step_blk: {
        const raw = step catch |err| return err;
        break :step_blk raw +% 1;
    };
    comptime var slot: usize = 0;
    inline for (0..4) |lane| {
        out.*[slot] +%= delta +% @as(u32, lane);
        slot += 1;
    }
    var lane_index: usize = 0;
    while (lane_index < 4) : (lane_index += 1) {
        out.*[lane_index] |= backup;
    }
    return base +% delta +% out.*[2];
}
```

Run with `zig build run-extended-control-flow`. Combines native compound
assignments (`+%=`, `+=`, `|=`, including inside a `while` continue clause),
`comptime` blocks, `comptime` expressions, and local `comptime var`, labeled
block expressions (`step_blk: { break :step_blk ...; }`), `orelse`, captureless
`catch` and `catch |err| return err`, single-statement `defer`, and block-bodied
`errdefer` built with `Builder` and emitted through `AstContext.emitChecked`.

## 26. Switch and labeled control flow

[README summary](../README.md#26-switch-and-labeled-control-flow) ·
[Runnable example](../examples/switch_and_labels.zig) · [Related tests](../tests/test_control_flow.zig)

**Rendered Zig**

```zig
pub const Command = union(enum) {
    add: u32,
    sub: u32,
    clear,
    reset,
};
pub fn runStateMachine(start_state: u8, counter: *u32) u32 {
    return state_switch: switch (start_state) {
        0, 1 => |code| continue :state_switch code +% 2,
        2...4 => |code| state_blk: {
            counter.* +%= code;
            break :state_blk code;
        },
        else => counter.*,
    };
}
pub fn applyCommand(command: *Command, total: *u32) void {
    switch (command.*) {
        inline .add, .sub => |*amount| {
            total.* +%= amount.*;
            amount.* = 0;
        },
        inline else => total.* = 0,
    }
}
pub fn scanRows(rows: []const []const ?u32, threshold: u32) ?u32 {
    var found: ?u32 = null;
    row_loop: for (rows) |row| {
        guard_blk: {
            if (row.len == 0) break :guard_blk;
            var column: usize = 0;
            col_loop: while (column < row.len) : (column += 1) {
                const entry = row[column] orelse break :col_loop;
                if (entry == 0) continue :row_loop;
                if (entry >= threshold) {
                    found = entry;
                    break :row_loop;
                }
            }
        }
    }
    return found;
}
```

Run with `zig build run-switch-and-labels`. Covers labeled `switch` expressions
with multi-item prongs, inclusive ranges, value captures, and
`continue :state_switch` (`Builder.switchBuilder` and `Builder.continueExpr`),
`switch` statements with `inline` multi-item prongs, pointer captures
(`|*amount|`), and `inline else =>`, labeled `for` and `while` loops
(`BlockBuilder.forStmt`/`whileStmt`), labeled block statements (`guard_blk`),
labeled `continue`/`break` statements (`stmtBreak`/`breakStmt`), and
`orelse break :col_loop` (`Builder.orelseExpr` + `Builder.breakExpr`).

## 27. Function modifiers and packed struct backing

[README summary](../README.md#27-function-modifiers-and-packed-struct-backing) ·
[Runnable example](../examples/function_modifiers.zig) · [Function tests](../tests/test_function_declaration.zig) · [Container tests](../tests/test_container.zig)

**Rendered Zig**

```zig
pub const PacketHeader = packed struct(u32) {
    version: u8,
    flags: u8,
    length: u16,
};
pub const CCallback = *const fn (u32) callconv(.c) u32;
pub extern "c" fn crc32Step(state: u32, byte: u8) callconv(.c) u32;
extern fn platformFence() void;
pub inline fn addLanes(comptime T: type, noalias src: *const [4]T, noalias dst: *[4]T) !T {
    var total: T = 0;
    inline for (0..4) |lane| {
        dst.*[lane] +%= src.*[lane];
        total +%= dst.*[lane];
    }
    return total;
}
pub noinline fn computeChecksum(header: PacketHeader) align(16) u32 {
    return crc32Step(header.length, header.flags);
}
pub export fn headerLength(header: PacketHeader) callconv(.c) u16 {
    return header.length;
}
```

Run with `zig build run-function-modifiers`. Demonstrates
`Builder.containerBuilder` for explicit `packed struct(u32)` backing integers
alongside `Builder.blockBuilder` (`forStmt`), `Builder.typeOf`, `Builder.ptr`,
`Builder.externLib`, and `Builder.func` for `inline fn`, `noinline fn`,
`export fn`, bare and library-qualified `extern fn`, `noalias` parameters,
inferred error sets (`!T`), `align(16)`, and `callconv(.c)` on both function
declarations and function pointer types.

## 28. Doc comments, tests, and literal expressions

[README summary](../README.md#28-doc-comments-tests-and-literal-expressions) ·
[Runnable example](../examples/doc_comments_and_tests.zig) · [Declaration tests](../tests/test_declaration.zig) · [Container tests](../tests/test_container.zig)

**Rendered Zig**

```zig
//! Documented API generated by zast.
//! Covers doc comments, tests, and literal expressions.
/// Banner emitted as a multiline string literal.
pub const banner: []const u8 =
    \\zast syntax coverage
    \\line two
;
/// Status codes with namespace constants, a method, and a nested test.
pub const Status = enum(u8) {
    //! Status namespace documentation.
    /// Operation succeeded.
    ready = 0,
    /// Input failed validation.
    invalid = 1,
    /// Default status returned on reset.
    pub const default: Status = .ready;
    /// Convert a status code into an error union.
    pub fn check(self: Status) anyerror!u8 {
        return switch (self) {
            .ready => 0,
            .invalid => error.InvalidInput,
        };
    }
    test {
        const code = try Status.default.check();
        if (code != 0) unreachable;
    }
};
test "banner is non-empty" {
    if (banner.len == 0) unreachable;
}
test Status {
    if (Status.default != .ready) unreachable;
}
```

Run with `zig build run-doc-comments-and-tests`. Demonstrates validated
first-class `//!` and `///` doc comments (`AstContext.emitRoot(.doc, ...)`,
`Container.doc_comment`, `Declaration.doc_comment`, `Field.doc_comment`,
`FunctionDeclaration.doc_comment`), `test` declarations (`Declaration.Test`
`.none`/`.string`/`.identifier`, `Container.Member.@"test"`, and checked or
unchecked `AstContext.emitRoot(.@"test", ...)`), unified `Container` namespace
constants and methods inside an `enum`, and `multiline_string_literal`,
`error_value`, and `unreachable_literal` expressions.

## 29. Qualifiers, address spaces, and ABI declarations

[README summary](../README.md#29-qualifiers-address-spaces-and-abi-declarations) ·
[Runnable example](../examples/qualifiers_and_abi.zig) · [Declaration tests](../tests/test_declaration.zig) · [Function tests](../tests/test_function_declaration.zig)

**Rendered Zig**

```zig
pub const Frame = struct {
    /// Compile-time protocol version tag.
    comptime version: u8 = 1,
    /// Aligned payload word.
    payload: u32 align(8) = 0,
};
pub const GenericPtr = *addrspace(.generic) u32;
pub const GenericFn = *addrspace(.generic) const fn (u32) callconv(.c) u32;
pub export var exported_count: u32 align(16) = 0;
pub threadlocal var lane_state: u32 align(8) = 0;
pub extern "c" var foreign_flag: u32;
pub const placed_word: u32 addrspace(.generic) linksection(".rodata") = 7;
/// External C variadic logger prototype.
pub extern "c" fn logFormatted(fmt: [*:0]const u8, ...) callconv(.c) c_int;
/// Section-placed function with an explicit address space.
pub fn placedStep(ptr: GenericPtr) align(16) addrspace(.generic) linksection(".text") u32 {
    var scratch align(8) = ptr.*;
    scratch +%= 1;
    return scratch;
}
```

Run with `zig build run-qualifiers-and-abi`. Demonstrates `Field` `comptime`
and `align(expr)` qualifiers, pointer `addrspace(...)`, `Declaration` `export`,
`extern "c"` (with `value = null`), `threadlocal`, `align(expr)`,
`addrspace(...)`, and `linksection(...)` across global and local aligned
layouts, and `FunctionDeclaration` variadic (`...`), `addrspace(...)`,
`linksection(...)`, and `doc_comment` clauses constructed via `Builder`
(`containerBuilder`, `blockBuilder` `localDecl`, `typeOf`, `ptr`, `externLib`,
`decl`, and `func`). ELF section names (`.rodata`, `.text`) are illustrative.

## 30. FileBuilder one-stop file generation

[README summary](../README.md#30-filebuilder-one-stop-file-generation) ·
[Runnable example](../examples/file_builder.zig) · [Related tests](../tests/test_builder.zig)

**Rendered Zig**

```zig
// Generated by zast FileBuilder.
//! Packet helpers module.
const std = @import("std");
/// Packet payload container.
pub const Packet = struct {
    tag: u8,
    len: u32 = 0,
};
pub const MakeError = error{Empty};
pub fn makePacket(tag: u8, maybe_len: ?u32) MakeError!Packet {
    // Require a non-zero length when present.
    const size = maybe_len orelse return error.Empty;
    std.debug.assert(size > 0);
    return Packet{
        .tag = tag,
        .len = maybe_len.?,
    };
}
test "packet defaults" {
    const pkt = try makePacket(1, 4);
    try std.testing.expectEqual(@as(u32, 4), pkt.len);
}
test Packet {
    const empty: Packet = .{ .tag = 0 };
    try std.testing.expectEqual(@as(u32, 0), empty.len);
}
```

Run with `zig build run-file-builder`. Demonstrates the single-file `FileBuilder`
facade unifying `Builder` and `AstContext` with file-level `comment`/`doc`,
deduplicated `importDecl`, documented `container`, `errSet`, `errUnion`,
`fieldPath`, `unwrap`, anonymous-struct `structInit`, inline `//` block comments
(`BlockBuilder.comment`), `testDecl`, `testDeclIdent`, and `finishRenderAlloc`.
