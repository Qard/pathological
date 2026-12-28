# Pathological Binary IR Specification (v1)

This document defines the canonical binary Intermediate Representation (**Path IR**, version 1) for parsed `pathological` path expressions. It is designed—similarly to [Substrait](https://substrait.io/) for SQL—as a compact, language-agnostic, self-describing wire format so clients in any language can parse or programmatically build path plans ahead of time, transmit them over the wire, and reuse them across many requests.

"MUST", "MUST NOT", "SHOULD", and "MAY" follow RFC 2119.

## Design Goals

1. **Zero-parse server execution:** Eliminate lexing, operator precedence climbing, string unescaping, and ASCII number parsing on the receiving side.
2. **Zero-copy fast path for key-only plans:** A `KEY_ONLY` header flag allows receivers to step directly from key length to key length without scanning key bytes or allocating an AST.
3. **Parameterized reusable plans:** Positional parameter slots (`$0`, `$1`, ...) in key segments, array indices, and filter literals let clients compile a template once and bind values per request—eliminating path injection and per-request AST allocations.
4. **Arbitrary key safety:** `KEY` segments are length-prefixed UTF-8 byte sequences, so keys containing `.`, `[`, `]`, `{`, `}`, `$`, whitespace, or quotes require no escaping.
5. **Canonical encoding:** A given AST has one canonical byte sequence, enabling content-addressed caching and deduplication across clients.
6. **Safe on untrusted input:** Decoders enforce strict nesting, node-count, parameter-count, length, and trailing-byte limits without pre-allocating from untrusted counts.

---

## 1. Primitive Encodings

### 1.1 Unsigned Varint (`uvarint`)
Standard unsigned LEB128: 7 payload bits per byte (little-endian bit groups); bit 7 (`0x80`) is `1` on all bytes except the final byte.

- **Canonical requirement:** Encoders MUST emit the shortest possible representation. Decoders MUST reject non-canonical (overlong) encodings (e.g., `0x80 0x00` for `0`).
- **Width limits:**
  - `uvarint32`: at most 5 bytes; decoded value MUST fit in `0 .. 2^32 - 1`.
  - `uvarint64`: at most 10 bytes; decoded value MUST fit in `0 .. 2^64 - 1`.

### 1.2 Signed Varint (`svarint32` / `svarint64`)
ZigZag-encoded integer followed by `uvarint`:

- **Encode (32-bit):** `zz32(n) = ((n << 1) ^ (n >> 31))` as `uint32`, then `uvarint32`.
- **Decode (32-bit):** `unzz32(u) = (u >>> 1) ^ -(u & 1)` as `int32`.
- **Encode (64-bit):** `zz64(n) = ((n << 1) ^ (n >> 63))` as `uint64`, then `uvarint64`.
- **Decode (64-bit):** `unzz64(u) = (u >>> 1) ^ -(u & 1)` as `int64`.

Examples: `0 -> 0x00`, `-1 -> 0x01`, `1 -> 0x02`, `-2 -> 0x03`, `2 -> 0x04`, `25 -> 0x32`.

### 1.3 Float64 (`f64_be`)
8-byte IEEE 754 binary64 in **big-endian** (network) byte order. Decoders MAY accept any IEEE 754 bit pattern; encoders SHOULD normalize `-0.0` only if desired (standard IEEE 754 bits are preserved as-is).

### 1.4 UTF-8 String (`str`)
```
<byte_len: uvarint32> <byte_len bytes of valid UTF-8>
```
Decoders MUST verify `byte_len <= remaining_bytes` before allocating and MUST reject invalid UTF-8 sequences.

---

## 2. Plan Envelope

Every encoded Path IR plan has the following layout:

```
+----------+----------+---------------+---------------+-------------------+---------------+
| Magic[0] | Magic[1] | Version|Flags | SegmentCount  | [ParamCount]      | Segments...   |
+----------+----------+---------------+---------------+-------------------+---------------+
   0x50       0x49      1 byte          uvarint32       uvarint32 (if       segment_count
   ('P')      ('I')                                     HAS_PARAMS set)     segment items
```

### 2.1 Magic Bytes
Bytes 0–1 MUST be `0x50 0x49` (ASCII `"PI"` for Path IR). Decoders MUST reject any other prefix.

### 2.2 Version and Flags (Byte 2)
- **High 4 bits (`byte >> 4`):** Format version. MUST be `1` (`0x10`).
- **Low 4 bits (`byte & 0x0F`):** Feature flags:

| Bit | Mask | Name | Meaning |
|---:|---:|---|---|
| 0 | `0x01` | `FLAG_KEY_ONLY` | Every segment is `0x01 KEY` (no indices, no complex segments, no parameters). Enables zero-copy key traversal. |
| 1 | `0x02` | `FLAG_HAS_PARAMS` | The plan contains at least one parameter slot (`0x08`, `0x09`, or `0x17`). `ParamCount` follows `SegmentCount`. |
| 2 | `0x04` | `FLAG_HAS_COMPLEX` | The plan contains at least one non-concrete segment (`WILDCARD`, `SLICE`, `RECURSIVE`, `FILTER`, or `MULTI_SELECT`). |
| 3 | `0x08` | *(reserved)* | MUST be `0` in v1. Decoders MUST reject non-zero reserved bits. |

Flag invariants enforced by decoders:
- `FLAG_KEY_ONLY` MUST NOT be combined with `FLAG_HAS_PARAMS` or `FLAG_HAS_COMPLEX`.
- If `FLAG_KEY_ONLY` is set, every segment tag MUST be `0x01`.
- If `FLAG_HAS_PARAMS` is set, `ParamCount` MUST be `>= 1` and `<= max_params`.
- If `FLAG_HAS_PARAMS` is NOT set, `ParamCount` is omitted from the stream and no parameter tags (`0x08`, `0x09`, `0x17`) may appear.

### 2.3 Root Path
An empty path (`.`) encodes with `SegmentCount = 0`, `flags = FLAG_KEY_ONLY` (`0x01`), and no segment bytes:
```
50 49 11 00
```

### 2.4 Trailing Bytes
After reading `SegmentCount` segments, the reader MUST be at the exact end of the buffer. Any trailing bytes MUST be rejected.

---

## 3. Segment Encodings

Each segment begins with a 1-byte tag:

| Tag | Name | Payload | Notes |
|---:|---|---|---|
| `0x01` | `SEG_KEY` | `<key: str>` | Key access (`key`). Arbitrary UTF-8 bytes allowed. |
| `0x02` | `SEG_INDEX` | `<index: svarint32>` | Array index (`[index]`). Negative values index from end. |
| `0x03` | `SEG_WILDCARD` | *(none)* | All array elements (`[*]`). |
| `0x04` | `SEG_SLICE` | `<bound_flags: u8> [start: svarint32] [end: svarint32]` | Slice `[start:end]`. `bound_flags`: bit 0 (`0x01`) = `start` present, bit 1 (`0x02`) = `end` present; bits 2..7 MUST be `0`. |
| `0x05` | `SEG_RECURSIVE` | `<has_key: u8> [key: str]` | Recursive descent (`..` if `has_key == 0`, `..key` if `has_key == 1`). Any other `has_key` value MUST be rejected. |
| `0x06` | `SEG_FILTER` | `<expr: FilterExpr>` | Filtered array access (`[?(expr)]`). |
| `0x07` | `SEG_MULTI_SELECT` | `<field_count: uvarint32>` repeated `field_count` times: `<output_key: str> <has_source: u8> [src_seg_count: uvarint32, src_segments...]` | Multi-field object projection (`{a, b:c.d}`). `has_source` MUST be `0` or `1`. When `has_source == 1`, `src_seg_count` MUST be `>= 1`. |
| `0x08` | `SEG_PARAM_KEY` | `<slot: uvarint32>` | Parameterized key segment (`$slot`). Requires `FLAG_HAS_PARAMS`; `slot` MUST be `< ParamCount`. |
| `0x09` | `SEG_PARAM_INDEX` | `<slot: uvarint32>` | Parameterized array index (`[$slot]`). Requires `FLAG_HAS_PARAMS`; `slot` MUST be `< ParamCount`. |

Any unrecognized segment tag MUST be rejected.

---

## 4. Filter Expression Encodings

Filter expressions are encoded as a prefix-order tree. Each node begins with a 1-byte tag:

| Tag | Name | Payload | Meaning |
|---:|---|---|---|
| `0x10` | `EXPR_PATH` | `<seg_count: uvarint32> <segments...>` | Relative path from `@` (`@.a.b[0]`). `seg_count == 0` represents `@` itself. |
| `0x11` | `EXPR_NULL` | *(none)* | Literal `null` |
| `0x12` | `EXPR_FALSE` | *(none)* | Literal `false` |
| `0x13` | `EXPR_TRUE` | *(none)* | Literal `true` |
| `0x14` | `EXPR_INT` | `<val: svarint64>` | Signed integer literal |
| `0x15` | `EXPR_FLOAT` | `<val: f64_be>` | IEEE 754 float64 literal |
| `0x16` | `EXPR_STRING` | `<val: str>` | UTF-8 string literal (unescaped) |
| `0x17` | `EXPR_PARAM` | `<slot: uvarint32>` | Parameterized literal (`$slot`). Requires `FLAG_HAS_PARAMS`; `slot` MUST be `< ParamCount`. |
| `0x20` | `EXPR_EQ` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `==` |
| `0x21` | `EXPR_NEQ` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `!=` |
| `0x22` | `EXPR_LT` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `<` |
| `0x23` | `EXPR_LTE` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `<=` |
| `0x24` | `EXPR_GT` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `>` |
| `0x25` | `EXPR_GTE` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `>=` |
| `0x30` | `EXPR_AND` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `&&` |
| `0x31` | `EXPR_OR` | `<lhs: FilterExpr> <rhs: FilterExpr>` | `\|\|` |
| `0x32` | `EXPR_NOT` | `<operand: FilterExpr>` | `!` |
| `0x40` | `EXPR_FUNC_BUILTIN` | `<func_id: u8> <argc: uvarint32> <args: FilterExpr...>` | Built-in function call |
| `0x41` | `EXPR_FUNC_NAMED` | `<name: str> <argc: uvarint32> <args: FilterExpr...>` | Extension / custom function call |

### 4.1 Built-in Function IDs (`0x40`)

| ID | Name | Canonical Form |
|---:|---|---|
| `0x01` | `exists` | MUST use `0x40 0x01`, not `0x41` |
| `0x02` | `length` | MUST use `0x40 0x02`, not `0x41` |
| `0x03` | `type` | MUST use `0x40 0x03`, not `0x41` |
| `0x04` | `empty` | MUST use `0x40 0x04`, not `0x41` |

Decoders MUST reject unknown `func_id` values under `0x40`. Encoders MUST emit `0x40` for these four built-ins and `0x41` only for other function names.

---

## 5. Parameter Syntax & Binding Semantics

In text syntax, positional parameters use `$` followed by a non-negative base-10 integer (`$0`, `$1`, ...):

- **Key segment:** `sessions.$0.user.name` → `SEG_PARAM_KEY(0)`
- **Array index:** `users[$0].email` → `SEG_PARAM_INDEX(0)`
- **Filter literal:** `cart[?(@.qty > $1 && @.sku == $2)]` → `EXPR_PARAM(1)`, `EXPR_PARAM(2)`

### 5.1 Binding Rules
- Callers supply a positional array `params` of length `>= ParamCount` (strict servers SHOULD require `params.size == ParamCount`).
- `SEG_PARAM_KEY(slot)`: `params[slot]` MUST be a `String` (UTF-8 text). The bound value is treated strictly as a single literal key—never re-parsed as path syntax.
- `SEG_PARAM_INDEX(slot)`: `params[slot]` MUST be an integer fitting in `Int32`.
- `EXPR_PARAM(slot)`: `params[slot]` MAY be `String`, `Int32`/`Int64`, `Float64`, `Bool`, or `Nil`.
- Parameter slots MAY be referenced multiple times within a single plan (e.g., `[?(@.min <= $0 && @.max >= $0)]`).

---

## 6. Security & Resource Limits for Untrusted Decoders

Decoders accepting binary plans from untrusted clients MUST enforce resource budgets before allocating memory:

| Limit | Recommended Default | Protects Against |
|---|---:|---|
| `max_bytes` | 65,536 (64 KiB) | Oversized plan payloads |
| `max_segments` | 128 | Stack overflow / deep recursion during traversal |
| `max_filter_depth` | 32 | Deeply nested `(((!...)))` filter trees |
| `max_filter_nodes` | 256 | Exponential/large AST amplification inside a single plan |
| `max_multi_fields` | 64 | Giant multi-select projections |
| `max_params` | 64 | Sparse huge slot indices (e.g., `$999999`) |
| `max_initial_capacity` | 64 | Forged counts causing huge pre-allocations before reading bytes |

Decoders MUST cap initial collection allocation at `min(declared_count, max_initial_capacity, remaining_bytes)` and grow only as valid elements are decoded.

---

## 7. Canonical Test Vectors

All test vectors below are verified by `spec/plan_spec.cr`.

### Vector 1: Root path (`.`)
- **Path:** `.`
- **Flags:** `FLAG_KEY_ONLY` (`0x01`)
- **Hex (4 bytes):**
  ```
  50 49 11 00
  ```

### Vector 2: Simple dotted key path
- **Path:** `user.profile.name`
- **Flags:** `FLAG_KEY_ONLY` (`0x01`)
- **Hex (25 bytes):**
  ```
  50 49 11 03
    01 04 75 73 65 72
    01 07 70 72 6f 66 69 6c 65
    01 04 6e 61 6d 65
  ```

### Vector 3: Mixed key, negative index, wildcard, slice
- **Path:** `users[-1].items[*][1:3]`
- **Flags:** `FLAG_HAS_COMPLEX` (`0x04`)
- **Hex (25 bytes):**
  ```
  50 49 14 05
    01 05 75 73 65 72 73
    02 01
    01 05 69 74 65 6d 73
    03
    04 03 02 06
  ```
  *(Breakdown: `02 01` = `INDEX(-1)` via ZigZag; `03` = `WILDCARD`; `04 03 02 06` = `SLICE(has_start|has_end, zz(1)=2, zz(3)=6)`.)*

### Vector 4: Parameterized filter query
- **Path:** `sessions.$0.cart[?(@.qty > $1 && @.active == true)].sku`
- **Flags:** `FLAG_HAS_PARAMS | FLAG_HAS_COMPLEX` (`0x06`), `ParamCount = 2`
- **Hex (52 bytes):**
  ```
  50 49 16 05 02
    01 08 73 65 73 73 69 6f 6e 73
    08 00
    01 04 63 61 72 74
    06
      30
        24
          10 01 01 03 71 74 79
          17 01
        20
          10 01 01 06 61 63 74 69 76 65
          13
    01 03 73 6b 75
  ```
  *(52 bytes binary vs 55 bytes ASCII, with zero parsing required on decode.)*

### Vector 5: Built-in function & recursive descent
- **Path:** `..orders[?(exists(@.coupon))]`
- **Flags:** `FLAG_HAS_COMPLEX` (`0x04`)
- **Hex (27 bytes):**
  ```
  50 49 14 02
    05 01 06 6f 72 64 65 72 73
    06
      40 01 01
        10 01 01 06 63 6f 75 70 6f 6e
  ```

Machine-readable conformance vectors covering valid canonical encodings and malformed/hostile payloads are maintained in [spec/ir_vectors.json](spec/ir_vectors.json).
