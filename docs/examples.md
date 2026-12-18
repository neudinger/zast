# Copyable examples

Copyable code for the [README illustrations](../README.md#reading-the-examples).
Each example includes its expected generated Zig source. Sections 14 and 15
show JSON excerpts and use their linked generators instead of the runner below.
See [ownership and formatting](../README.md#ownership-and-formatting) for
allocation, borrowing, and rendering rules.

## Reading the examples

Each **zast** snippet is independent. Put it inside the `generate` function in
the [complete runner](#complete-runner). The runner supplies:

- `const std = @import("std");`
- `const zast = @import("zast");`
- `allocator: std.mem.Allocator`
- `context: *zast.AstContext`, with its root node already reserved.

Descriptions provide values and types; `emit` adds a named declaration to the
file. The runner calls `finishOwned` and `renderAlloc` once after generation.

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
    try declaration.emit(allocator, context, "answer", .public);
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
try declaration.emit(allocator, context, "answer", .public);
```

**Rendered Zig**

```zig
pub const answer: u32 = 42;
```

The name and visibility belong to the declaration. Its type and value are
expressions. Set `.kind = .variable` to emit `var` instead of `const`.

## 2. Compose types

[View illustration](../README.md#2-compose-types) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/compound_types.zig) · [Related tests](../tests/test_declaration.zig)

**zast**

```zig
const byte_type: zast.Expression = .{ .identifier = "u8" };
const text_type: zast.Expression = .{ .slice_type = .{
    .child_type = &byte_type,
    .is_const = true,
} };
const optional_text: zast.Declaration = .{
    .value = .{ .optional_type = &text_type },
};
try optional_text.emit(allocator, context, "OptionalText", .public);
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
[Runnable example](../examples/enum.zig) · [Related tests](../tests/test_enum_declaration.zig)

### Inferred enum

This is the enum shown in the illustration.

**zast**

```zig
const status: zast.EnumDeclaration = .{
    .backing_type = null,
    .non_exhaustive = false,
    .fields = &.{
        .{ .name = "unknown" },
        .{ .name = "ok" },
    },
};
try status.emit(
    allocator, context, "Status", .public,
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
const declaration: zast.EnumDeclaration = .{
    .backing_type = "u8",
    .non_exhaustive = true,
    .fields = &.{
        .{ .name = "unknown", .value = .{ .integer_literal = "0" } },
        .{ .name = "ok", .value = .{ .integer_literal = "1" } },
        .{ .name = "warning", .value = .{ .integer_literal = "2" } },
    },
};
try declaration.emit(allocator, context, "Status", .public);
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
[Runnable example](../examples/union.zig) · [Related tests](../tests/test_union_declaration.zig)

**zast**

```zig
const declaration: zast.UnionDeclaration = .{
    .tag_type = .inferred,
    .fields = &.{
        .{ .name = "none" },
        .{ .name = "number", .type_expression = .{ .identifier = "u32" } },
        .{ .name = "boolean", .type_expression = .{ .identifier = "bool" } },
    },
};
try declaration.emit(allocator, context, "Payload", .public);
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
        .type_expression = .{ .identifier = "u32" },
    }},
    .return_type = .{ .identifier = "u32" },
    .body = .{ .statements = &.{
        .{ .return_value = .{ .identifier = "value" } },
    } },
};
try declaration.emit(allocator, context, "identity", .public);
```

**Rendered Zig**

```zig
pub fn identity(value: u32) u32 {
    return value;
}
```

Parameters describe the signature. `Block.Statement` describes the function
body: returns, declarations, assignments, calls, and nested blocks.

## 6. Reuse a function inside a struct

[View illustration](../README.md#6-reuse-a-function-inside-a-struct) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/struct.zig) · [Related tests](../tests/test_struct_declaration.zig)

**zast**

```zig
const self_type: zast.Expression = .{ .builtin_call = .{ .name = "@This" } };
const receiver: zast.Expression = .{ .identifier = "self" };
const getter: zast.FunctionDeclaration = .{
    .parameters = &.{.{
        .name = "self",
        .type_expression = .{ .pointer_type = .{
            .child_type = &self_type,
            .is_const = true,
        } },
    }},
    .return_type = .{ .identifier = "u32" },
    .body = .{ .statements = &.{.{ .return_value = .{ .field_access = .{
        .base = &receiver,
        .name = "value",
    } } }} },
};
const declaration: zast.StructDeclaration = .{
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
try declaration.emit(allocator, context, "Reading", .public);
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
const status: zast.EnumDeclaration = .{
    .backing_type = null,
    .non_exhaustive = false,
    .fields = &.{ .{ .name = "unknown" }, .{ .name = "ok" } },
};
const declaration: zast.StructDeclaration = .{
    .members = &.{.{ .field = .{
        .name = "status",
        .type_expression = zast.Expression.fromType(&status),
        .value = .{ .enum_literal = "unknown" },
    } }},
};
try declaration.emit(allocator, context, "Response", .public);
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

`Expression.fromType` borrows the descriptor and delegates to its `emitType`
method. The enclosing field supplies the name and default value. To refer to
an already declared type, use `.identifier = "Status"` instead; embedding the
same description again creates another type expression.

## 8. A builtin call

[View illustration](../README.md#8-a-builtin-call) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/calls.zig) · [Related tests](../tests/test_call_expression.zig)

**zast**

```zig
const declaration: zast.Declaration = .{
    .value = .{ .builtin_call = .{
        .name = "@sizeOf",
        .arguments = &.{.{ .identifier = "u32" }},
    } },
};
try declaration.emit(allocator, context, "scalar_size", .public);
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
[Runnable example](../examples/initializers.zig) · [Related tests](../tests/test_initializer_expression.zig)

**zast**

```zig
const declaration: zast.Declaration = .{
    .value = .{ .struct_init = .{
        .fields = &.{
            .{ .name = "required", .value = .{ .identifier = "true" } },
            .{ .name = "status", .value = .{ .enum_literal = "unknown" } },
        },
        .trailing_comma = true,
    } },
};
try declaration.emit(allocator, context, "options", .public);
```

**Rendered Zig**

```zig
pub const options = .{
    .required = true,
    .status = .unknown,
};
```

`struct_init` describes a value. Set its `type_expression` to generate a typed
initializer such as `Options{ ... }`. See [initializers.zig](../examples/initializers.zig)
for empty, nested, and positional initializers.

## 10. Comments and documentation

[View illustration](../README.md#10-comments-and-documentation) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/comments.zig) · [AST lifecycle tests](../tests/test_ast_context.zig)

**zast**

```zig
try context.source.appendSlice(
    allocator,
    "// Generated by zast.\n",
);
_ = try context.token(
    allocator,
    .container_doc_comment,
    "//! Documented declarations.",
);
try context.source.append(allocator, '\n');
_ = try context.token(
    allocator,
    .doc_comment,
    "/// The default answer.",
);
try context.source.append(allocator, '\n');
const answer: zast.Declaration = .{
    .type_expression = .{ .identifier = "u32" },
    .value = .{ .integer_literal = "42" },
};
try answer.emit(allocator, context, "answer", .public);
```

**Rendered Zig**

```zig
// Generated by zast.
//! Documented declarations.
/// The default answer.
pub const answer: u32 = 42;
```

An ordinary comment uses source bytes; file and declaration documentation also
use tokens. Every comment ends with a newline.

## 11. A function pointer type

[View illustration](../README.md#11-a-function-pointer-type) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/function_types.zig) · [Related tests](../tests/test_function_declaration.zig)

**zast**

```zig
const scalar: zast.Expression = .{ .identifier = "u32" };
const signature: zast.FunctionDeclaration = .{
    .parameters = &.{.{ .type_expression = scalar }},
    .return_type = scalar,
};
const prototype = zast.Expression.fromType(&signature);
const callback: zast.Declaration = .{
    .value = .{ .pointer_type = .{
        .child_type = &prototype,
        .is_const = true,
    } },
};
try callback.emit(allocator, context, "Callback", .public);
```

**Rendered Zig**

```zig
pub const Callback = *const fn (u32) u32;
```

Function type parameters can omit names. `Expression.fromType` emits the
signature without a body; wrapping it in a const pointer creates a callable
callback type.

## 12. Nested blocks

[View illustration](../README.md#12-nested-blocks) · [Complete runner](#complete-runner) ·
[Runnable example](../examples/blocks.zig) · [Related tests](../tests/test_function_declaration.zig)

**zast**

```zig
const inner: zast.Block = .{ .statements = &.{
    .{ .declaration = .{
        .name = "value",
        .declaration = .{
            .value = .{ .integer_literal = "42" },
        },
    } },
    .{ .assignment = .{
        .target = .{ .identifier = "_" },
        .value = .{ .identifier = "value" },
    } },
} };
const function: zast.FunctionDeclaration = .{
    .body = .{ .statements = &.{
        .{ .block = &inner },
        .{ .return_value = null },
    } },
};
try function.emit(allocator, context, "noop", .public);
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

`Block.Statement.block` nests a borrowed block. Assignment to `_` discards a
value, and a null `return_value` emits a bare `return;`. The default function
return type is `void`.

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
            .is_comptime = true,
            .type_expression = .{ .identifier = "type" },
        },
        .{ .name = "value", .type_expression = result_type },
    },
    .return_type = result_type,
    .body = .{ .statements = &.{
        .{ .declaration = .{
            .name = "result",
            .declaration = .{
                .kind = .variable,
                .type_expression = value_type,
                .value = .{ .identifier = "undefined" },
            },
        } },
        .{ .assignment = .{
            .target = .{ .identifier = "result" },
            .value = .{ .@"try" = &value },
        } },
        .{ .return_value = .{ .identifier = "result" } },
    } },
};
try function.emit(allocator, context, "forward", .public);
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
[Runnable example](../examples/json_schema/main.zig) · [Struct tests](../tests/test_struct_declaration.zig) · [Enum tests](../tests/test_enum_declaration.zig)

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

The generator maps `UByte` enums to `enum(u8)` and `UInt` fields to `u32`, preserves the names and defaults, and escapes Zig identifiers. It uses `EnumDeclaration` and `StructDeclaration`, then renders their shared AST. The full output is recorded in [expected.zig](../examples/flatbuf_json/expected.zig); [the tests](../tests/test_flatbuf_json.zig) compare rendering and compile the actual generated output.

See the [example guide](../examples/flatbuf_json/README.md) for the complete input, output, and component mapping. This is a small illustration of where `zast` can be used, not a reference FlatBuffers generator. The generated structs have ordinary Zig layouts.

## 16. Operators and precedence

[README summary](../README.md#16-operators-and-precedence) ·
[Runnable example](../examples/operators.zig) · [Related tests](../tests/test_operator_expression.zig)

**Rendered Zig**

```zig
pub const Callback = fn () (error{Invalid} || error{Missing});
pub fn combine(flag: bool, left: u32, right: u32) bool {
    const scaled = (left +% right) *% 2;
    const masked = ~left & 15;
    return !flag and scaled >= masked;
}
```

Run with `zig build run-operators`. `zast` parenthesizes lower-precedence child
operands automatically (`(left +% right) *% 2`) and groups merged error-set
annotations inside type positions (`fn () (error{Invalid} || error{Missing})`).

## 17. Indexing, slicing, and dereference

[README summary](../README.md#17-indexing-slicing-and-dereference) ·
[Runnable example](../examples/access.zig) · [Related tests](../tests/test_access_expression.zig)

**Rendered Zig**

```zig
pub fn inspect(items: [:0]const u8, maybe_out: ?*u8) []const u8 {
    const first = items[0];
    const head = items[0..2 :0];
    const tail = items[1..];
    maybe_out.?.* = first;
    _ = head;
    return tail[0..1];
}
```

Run with `zig build run-access`. Demonstrates `.array_access`, all three
`.slice` layouts (bounded, open, sentinel-terminated), `.unwrap_optional`, and
`.deref` chained into a writable assignment target (bare slices cannot be
assigned directly). Calling `inspect` requires `items.len >= 2`,
`items[2] == 0`, and `maybe_out != null`.

## 18. Control flow

[README summary](../README.md#18-control-flow) ·
[Runnable example](../examples/control_flow.zig) · [Related tests](../tests/test_control_flow.zig)

**Rendered Zig**

```zig
pub fn accumulate(values: []usize, limit: usize) usize {
    var total: usize = 0;
    for (values, 0..) |*slot, index| {
        if (index == 0) continue;
        slot.* = if (slot.* == 0) 1 else slot.*;
    }
    inline for (0..2) |offset| {
        total = total + offset;
    }
    var count: usize = 0;
    while (count < limit) : (count = count + 1) {
        if (count == 4) {
            break;
        } else {
            total = total + count;
        }
    }
    return total;
}
```

Run with `zig build run-control-flow`. Covers statement `if`/`else`, value `if`,
multi-input `for` with pointer captures, `inline for`, `while` with a
`continue_expression`, `break`, and `continue`.

## 19. Generic anytype functions

[README summary](../README.md#19-generic-anytype-functions) ·
[Runnable example](../examples/generics.zig) · [Related tests](../tests/test_generic_function.zig)

**Rendered Zig**

```zig
pub fn readFirst(comptime Item: type, source: anytype, fallback: Item) Item {
    if (source.len() == 0) return fallback;
    return source.get(0);
}
pub fn forwardAll(writer: anytype, items: anytype) void {
    writer.write(items);
}
```

Run with `zig build run-generics`. Demonstrates `.is_anytype = true` alongside
`comptime` type parameters and dependent parameter and return types.

## 20. Computational evaluator

[README summary](../README.md#20-computational-evaluator) ·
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

## 21. Owning builder, safe identifiers, and wide literals

[README summary](../README.md#21-owning-builder-safe-identifiers-and-wide-literals) ·
[Runnable example](../examples/builder.zig) · [Related tests](../tests/test_builder.zig)

**Rendered Zig**

```zig
pub const Literals = struct {
    @"const": bool = true,
    @"lane-id": u8 = 0,
    pub const prime: u64 = 0xffffffff00000001;
    pub const wide: u256 = 0x100000000000000000000000000000001;
    pub const min_signed: i64 = -9223372036854775808;
    pub const label: []const u8 = "line1\nline2";
    pub const separator: u8 = '\n';
};
pub fn mixLanes(values: *const [3]u64) u64 {
    const stage_1 = values[0] +% values[1];
    const stage_2 = stage_1 +% values[2];
    const @"lane-mix_0" = stage_2 +% values[0];
    return @"lane-mix_0";
}
```

Run with `zig build run-builder`. `Builder` is an optional arena-backed facade
that constructs ordinary `zast` descriptors emitted through `AstContext`. This
example combines keyword/punctuation escaping (`Identifier`), wide hex, signed
`minInt`, string, and character literals (`Literal`), deterministic
collision-free temporary names (`NameScope` via `reserveName`/`freshName`),
validated raw bindings (`stmtDeclRaw`/`identRaw` avoiding double-escaping), and
shared DAG expression reuse (`values[0]`) inside a dynamic loop.

## 22. Preflight validation and diagnostics

[README summary](../README.md#22-preflight-validation-and-diagnostics) ·
[Runnable example](../examples/validation.zig) · [Related tests](../tests/test_validation.zig)

**Rendered output**

```zig
// report: unique=3 max_depth=2 estimated_nodes=7
// [cycle_detected] declaration("loop") -> value -> negate -> negate
//   detail: cycle detected in descriptor graph
// [invalid_identifier] declaration("eval") -> body -> statements[0] -> return -> binary.right
//   detail: invalid Zig identifier or builtin spelling
pub fn evaluate(wire: u32) u32 {
    return (wire +% wire) *% (wire +% wire);
}
```

Run with `zig build run-validation`. `Validation.validate` walks borrowed
descriptor graphs in `O(|V| + |E|)` time and returns unique, depth, and
expanded-node metrics. `AstContext.emitCheckedWithOptions` rejects cyclic and
malformed descriptors in preflight with owned `Diagnostics.Diagnostic` paths
while leaving `AstContext` in `.building` state with zero bytes written, so the
same context can recover and emit a valid function finalized through
`finishOwned` (which runs zero-allocation `Validation.validateAstInvariants`).

## 23. Extended control flow and statements

[README summary](../README.md#23-extended-control-flow-and-statements) ·
[Runnable example](../examples/extended_control_flow.zig) · [Related tests](../tests/test_extended_control_flow.zig)

**Rendered Zig**

```zig
pub fn evalOpcode(opcode: u8, seed: ?u32, step: anyerror!u32, out: *[4]u32) anyerror!u32 {
    comptime {
        if (@sizeOf(u32) != 4) @compileError("expected 32-bit word");
    }
    const base = seed orelse 1;
    defer out.*[3] = base;
    errdefer out.*[0] = 0;
    const delta = step_blk: {
        const raw = step catch |err| return err;
        break :step_blk raw +% 1;
    };
    comptime var slot: usize = 0;
    inline for (0..4) |lane| {
        out.*[slot] +%= delta +% @as(u32, lane);
        slot += 1;
    }
    return switch (opcode) {
        0 => base,
        1...3 => base +% delta,
        else => out.*[2],
    };
}
```

Run with `zig build run-extended-control-flow`. Demonstrates all Step 9
extended control-flow and statement features built with `Builder` and emitted
through `AstContext.emitChecked`: native compound assignments (`+%=`, `+=`),
`comptime` blocks and local `comptime var`, labeled block expressions
(`step_blk: { break :step_blk ...; }`), `switch` expressions with inclusive
ranges (`1...3`), `orelse`, `catch |err| return err`, `defer`, and `errdefer`.

## 24. Function modifiers and packed struct backing

[README summary](../README.md#24-function-modifiers-and-packed-struct-backing) ·
[Runnable example](../examples/function_modifiers.zig) · [Function tests](../tests/test_function_declaration.zig) · [Struct tests](../tests/test_struct_declaration.zig)

**Rendered Zig**

```zig
pub const PacketHeader = packed struct(u32) {
    version: u8,
    flags: u8,
    length: u16,
};
pub inline fn addLanes(comptime T: type, noalias src: *const [4]T, noalias dst: *[4]T) !T {
    var total: T = 0;
    inline for (0..4) |lane| {
        dst.*[lane] +%= src.*[lane];
        total +%= dst.*[lane];
    }
    return total;
}
pub export fn headerLength(header: PacketHeader) callconv(.c) u16 {
    return header.length;
}
```

Run with `zig build run-function-modifiers`. Demonstrates `Builder.packedStructDecl`
for explicit `packed struct(u32)` backing integers alongside `Builder.funcWithOptions`
and `Builder.param` for `inline fn`, `noalias` parameters, inferred error sets (`!T`),
`export fn`, and `callconv(.c)`. `FunctionDeclaration` and `Builder.funcWithOptions`
also support `noinline fn`, bodyless `extern` / `extern "lib"` declarations, and
`align(...)` clauses.
