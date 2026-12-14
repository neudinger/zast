//! Public error domains for `zast`.
//!
//! Define all library error sets here and reference them at each failure site.
//! The `zast` root module re-exports `IndexError`, `ContextError`, `EnumError`,
//! `UnionError`, `FunctionError`, `StructError`, `DescriptorError`, and `Error`,
//! while `AstContext.Error` aliases `ContextError`.
//!
//! Descriptor validation errors (`EnumError`, `UnionError`, `FunctionError`,
//! `StructError`) are checked before a component writes its own syntax.
//! `AstContext` checked paths validate preconditions before mutating and poison
//! `state` to `.failed` on mid-operation failure. Allocating operations can
//! additionally return `std.mem.Allocator.Error`.

/// Capacity and index-bound checks for `u32`-indexed AST buffers.
pub const IndexError = error{
    /// Node, token, source byte (with separator and NUL), or extra-data count exceeds bounds.
    IndexOverflow,
};

/// `AstContext` lifecycle, root-node, token-spelling, and buffer-capacity failures.
pub const ContextError = IndexError || error{
    /// `emitChecked`, `finishOwned`, or `finish` ran with `nodes.len == 0` (no `.root`).
    MissingRootNode,
    /// Node zero is not `.root`, `.root` was added twice, or `.root` was added as a decl.
    InvalidRootNode,
    /// Operation was called when `state != .building` or after appending a `.eof` token.
    InvalidLifecycle,
    /// `null` spelling was passed to `token` for a tag whose `lexeme()` is `null`.
    MissingTokenSpelling,
};

/// Enum descriptor validation failures reported before enum syntax is emitted.
pub const EnumError = error{
    /// Explicit enum values or a non-exhaustive `_` require an explicit backing type.
    MissingBackingType,
};

/// Union descriptor validation failures reported before union syntax is emitted.
pub const UnionError = error{
    /// An untagged union field has `type_expression == null`.
    MissingFieldType,
};

/// Function descriptor validation failures reported before named function syntax is emitted.
pub const FunctionError = error{
    /// A named function or method definition contains a parameter with `name == null`.
    MissingParameterName,
};

/// Struct descriptor validation failures reported before struct syntax is emitted.
pub const StructError = FunctionError || error{
    /// A struct field has `type_expression == null`.
    MissingFieldType,
    /// A struct field appeared after a non-field member (declaration or function).
    NonContiguousFields,
};

/// Combined descriptor validation errors across enum, union, function, and struct builders.
pub const DescriptorError = EnumError || UnionError || FunctionError || StructError;

/// Combined non-allocation errors reported across `zast` context and descriptor operations.
///
/// Allocating emitters can additionally return `std.mem.Allocator.Error`.
pub const Error = ContextError || DescriptorError;
