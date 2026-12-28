# Pathological

A Crystal library for navigating complex nested data structures using JSONPath/JQ-like expressions. Pathological provides an abstract navigator framework that allows implementors to define custom handlers for different data sources while the library handles path parsing and traversal logic.

## Key Features

- **JQ-like syntax**: Support for complex path expressions like `users[0].profile.name`
- **Abstract navigation**: Pluggable handlers for different data storage backends
- **Comprehensive path operations**: Key access, array indexing, wildcards, slicing, recursive descent, filtering
- **Path creation**: `mkdir -p` style path creation with `ensure_path`
- **Type safety**: Built-in type checking with descriptive error messages
- **Segment-by-segment processing**: Simplifies handler implementation by resolving one segment at a time

## Path Expression Syntax

- `key` - Simple key access (`[A-Za-z0-9_-]+`, including UUIDs, numeric IDs, and hyphenated slugs)
- `[123]` - Array index access (supports negative indices)
- `[*]` - Wildcard (all elements)
- `[1:3]` - Array slicing (start:end)
- `..key` - Recursive descent (find key at any depth)
- `[?(@.field > value)]` - Filtering (comparisons, `&&`/`||`/`!`, functions, nested paths)
- `{a,alias:b.c}` - Multi-field selection

## High-Throughput Parsing & Caching

For hot-path workloads (caches, routers, wire servers), Pathological is built around value-type segments and zero-allocation fast paths:

- **Value-type `PathSegment` structs** — all 7 segment types are compact inline structs (`16` bytes/element in `Array(PathSegment)`), eliminating per-segment heap allocations and pointer chasing during traversal.
- **`Pathological::DottedPath`** — single-cache-line (`56`-byte) stack-allocated, zero-allocation single-pass parser over `String` or raw `Bytes` for simple dot-separated key paths (`sessions.550e8400-e29b-41d4-a716-446655440000.user.name`, up to 16 segments). `Navigator` also exposes `handle_key_access_bytes(Bytes)` for zero-allocation traversal on byte-keyed stores.
- **`Pathological::PathCache`** — thread-safe, lock-free-read 4-tier parser cache:
  1. 2-hit promoted, 2-generation whole-path cache with an exact 64-bit recent-hash admission filter (~6–8 ns, 0 B/op on repeated paths, no thrashing on streaming UUIDs).
  2. Segment-level Prefix Trie with speculative multi-segment `ChainShortcut`s — shares parsed leading prefixes across both deep dotted paths (`tenants.acme.orgs.eng.projects.<id>`) and complex prefixes (`orders[?(@.status == "open")].items[*].<leaf>`) via single-`memcmp` jumps.
  3. Sharded Suffix AST cache — resolves trailing remainders (dotted *or* complex) after a dynamic segment in one lookup.
  4. Sharded `KeySegment` string intern pool + `parse_into(path, scratch)` for reusing a caller-owned `Array(PathSegment)` buffer.

```crystal
# Optional depth limit on both PathParser and PathCache
segments = Pathological.parse("a.b.c", max_segments: 128)

# Zero-allocation stack parse for simple dotted paths (from String or Bytes)
if dp = Pathological.parse_dotted("sessions.u42.user.name")
  dp.size             # => 4
  dp.segment_bytes(1) # => Bytes for "u42" (zero allocation)
end

# Cached parsing (safe across fibers and threads)
cache = Pathological::PathCache.new(max_segments: 128)
navigator = Pathological::JsonNavigator.new(data, path_cache: cache)
navigator.navigate("config.theme.colors.primary")

# Reuse a scratch Array(PathSegment) on dynamic paths to eliminate array allocations
scratch = Array(Pathological::PathSegment).new(16)
cache.parse_into("orders[?(@.status == \"open\")].items[*].sku", scratch)
```

## Serializable Binary Path IR (`Plan` & `Builder`)

Pathological includes a canonical, language-agnostic binary Intermediate Representation ([IR_SPEC.md](IR_SPEC.md)) so clients can parse or programmatically build path plans ahead of time, transmit them over the wire, and reuse them across many requests with positional parameters (`$0`, `$1`, ...):

```crystal
# Compile a parameterized template once (or construct programmatically with Builder)
plan = Pathological::Plan.compile("sessions.$0.cart[?(@.qty > $1 && @.active == true)][*].sku")
wire_bytes = plan.to_bytes

# Decode safely on the server (bounded against untrusted input) and reuse across calls
decoded = Pathological::Plan.decode(wire_bytes) # or cache with Pathological::PlanCache
navigator.navigate(decoded, ["550e8400-e29b-41d4-a716-446655440000", 2_i64] of Pathological::ParamValue)

# Programmatic builder supports arbitrary UTF-8 keys (including '.', '[', spaces) without escaping
safe_plan = Pathological.builder.key("a.b[0]").key("hello world").build
encoded = Pathological::EncodedPath.try_parse(safe_plan.to_bytes).not_nil! # zero-copy KEY_ONLY reader
```

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     pathological:
       github: stephenbelanger/pathological
   ```

2. Run `shards install`

## Quick Start

```crystal
require "pathological"
require "json"

data = JSON.parse(%({"users": [{"name": "Alice", "age": 30}, {"name": "Bob", "age": 25}]}))
navigator = Pathological::JsonNavigator.new(data)

# Navigate to specific values
navigator.navigate("users[0].name")
navigator.current_value.as_s # => "Alice"

navigator.reset
navigator.navigate("users[*].name")
navigator.current_value.as_a.map(&.as_s) # => ["Alice", "Bob"]

# Check if paths exist (automatically restores navigator state)
navigator.reset
navigator.path_exists?("users")           # => true
navigator.path_exists?("users[0].profile") # => false

# Get type information
navigator.path_type("users[0]")     # => "object"
navigator.path_type("users[0].age") # => "integer"

# Create missing paths (mkdir -p style)
empty = JSON.parse("{}")
builder_nav = Pathological::JsonNavigator.new(empty)
builder_nav.ensure_path("config.database.host")
```

## Usage Examples

### Basic Navigation

```crystal
require "pathological"
require "json"

data = JSON.parse(%(
{
  "name": "John Doe",
  "address": {
    "street": "123 Main St",
    "city": "Anytown"
  },
  "hobbies": ["reading", "cycling", "cooking"],
  "friends": [
    {"name": "Alice", "age": 28},
    {"name": "Bob", "age": 32}
  ]
}
))

navigator = Pathological::JsonNavigator.new(data)

# Simple key access
navigator.navigate("name")
name = navigator.current_value.as_s # => "John Doe"

# Nested key access
navigator.reset
navigator.navigate("address.city")
city = navigator.current_value.as_s # => "Anytown"

# Array index access
navigator.reset
navigator.navigate("hobbies[0]")
first_hobby = navigator.current_value.as_s # => "reading"

navigator.reset
navigator.navigate("hobbies[-1]")
last_hobby = navigator.current_value.as_s # => "cooking"

# Complex nested access
navigator.reset
navigator.navigate("friends[1].name")
friend_name = navigator.current_value.as_s # => "Bob"
```

### Advanced Features

```crystal
# Array slicing
navigator.reset
navigator.navigate("hobbies[1:3]")
middle_hobbies = navigator.current_value.as_a.map(&.as_s) # => ["cycling", "cooking"]

# Wildcard access
navigator.reset
navigator.navigate("friends[*].name")
friend_names = navigator.current_value.as_a.map(&.as_s) # => ["Alice", "Bob"]

# Filter expressions
navigator.reset
navigator.navigate("friends[?(@.age >= 30)].name")
older_friends = navigator.current_value.as_a.map(&.as_s) # => ["Bob"]

# Multi-field projection
navigator.reset
navigator.navigate("friends[0].{who:name,years:age}")
projected = navigator.current_value.as_h # => {"who" => "Alice", "years" => 28}

# Recursive descent (find all 'name' keys at any depth)
navigator.reset
navigator.navigate("..name")
all_names = navigator.current_value.as_a.map(&.as_s) # => ["John Doe", "Alice", "Bob"]

# Path existence checking & type inspection
navigator.reset
navigator.path_exists?("email")      # => false
navigator.path_exists?("friends[0]") # => true
navigator.path_type("name")          # => "string"
navigator.path_type("friends")       # => "array"

# Path creation (like mkdir -p)
empty_data = JSON.parse("{}")
Pathological::JsonNavigator.new(empty_data).ensure_path("config.database.settings")
# Creates: {"config": {"database": {"settings": {}}}}
```

### Error Handling

```crystal
begin
  navigator.reset
  navigator.navigate("nonexistent.path")
rescue ex : Pathological::PathNotFoundError
  puts "Path not found: #{ex.message}"
end

begin
  navigator.reset
  navigator.navigate("name[0]") # Trying to index a string
rescue ex : Pathological::WrongTypeError
  puts "Type error: #{ex.message}"
end

begin
  navigator.reset
  navigator.navigate("hobbies[10]") # Index out of bounds
rescue ex : Pathological::IndexOutOfBoundsError
  puts "Index error: #{ex.message}"
end
```

## Custom Navigators

Subclass `Pathological::Navigator` to traverse any custom data structure (maps, trees, databases, RPC objects):

```crystal
class MyNavigator < Pathological::Navigator
  def initialize(@root : MyData)
    @current = @root
  end

  def reset
    @current = @root
  end

  def handle_key_access(key : String) : Bool
    # Advance @current to child `key` and return true, or return false if missing.
    # Raise Pathological::WrongTypeError if @current is not a keyed container.
  end

  # Optional: override for zero-allocation traversal of DottedPath / EncodedPath
  def handle_key_access_bytes(key : Bytes) : Bool
    handle_key_access(String.new(key))
  end

  def handle_index_access(index : Int32) : Bool
    # Advance @current to element `index` (handling negative indices)
  end

  # Implement remaining abstract handlers:
  # handle_wildcard_access, handle_slice_access, handle_recursive_access,
  # handle_filter_access, handle_multi_select, ensure_key_exists,
  # ensure_index_exists, current_position_exists?, get_type_name,
  # save_state, restore_state
end
```

See [examples/custom_navigator.cr](examples/custom_navigator.cr) for a complete runnable implementation.

## Abstract Design Benefits

The abstract navigator design allows Pathological to work with any data source:

- **In-memory data structures** (like `JSON::Any`, `Hash`, `Array`, off-heap trees)
- **Database records** (lazy loading data as paths are traversed)
- **File systems** (treating directories as hashes, files as values)
- **Remote APIs** (fetching data on-demand as paths are accessed)
- **Configuration systems** (with type validation and defaults)

The navigator handles all path parsing and traversal logic, while implementors only need to focus on their specific data access patterns.

## API Documentation

### Top-Level Helpers

- `Pathological.parse(path, max_segments: nil)` - Parse a path expression into `Array(PathSegment)`
- `Pathological.parse_dotted(path)` - Zero-allocation stack parse (`DottedPath?`) for simple dotted paths (`String` or `Bytes`)
- `Pathological.join(segments)` - Join concrete `KeySegment`/`IndexSegment` arrays into canonical dotted syntax
- `Pathological.compile(path, max_segments: nil)` - Compile a path expression (including `$0`/`$1` parameters) into a serializable `Plan`
- `Pathological.decode_plan(bytes, limits: DecodeLimits::DEFAULT)` - Safely decode a binary Path IR payload
- `Pathological.builder` - Programmatically construct a `Plan` (supports arbitrary UTF-8 keys without escaping)

### Navigator Methods

- `navigate(path : String | DottedPath | EncodedPath | Array(PathSegment))` - Traverse to a target position
- `navigate(plan : Plan, params = EMPTY_PARAMS)` - Execute a compiled (and optionally parameterized) `Plan`
- `path_exists?(path)` - Check if a path exists without mutating navigator position
- `path_type(path)` - Get the type name at a path without mutating navigator position
- `ensure_path(path, create_arrays: false)` - Create missing path segments (`mkdir -p` style)

### Error Types

- `Pathological::Error` - Base error class
- `Pathological::PathNotFoundError` - Path segment not found
- `Pathological::WrongTypeError` - Type mismatch for operation
- `Pathological::InvalidPathError` - Malformed path expression or binary Path IR
- `Pathological::IndexOutOfBoundsError` - Array index out of bounds
- `Pathological::PathConflictError` - Path creation conflict

### Path Segments

- `KeySegment` - Simple key access (`key`)
- `IndexSegment` - Array index (`[123]`, `[-1]`)
- `WildcardSegment` - Wildcard access (`[*]`)
- `SliceSegment` - Array slicing (`[1:3]`, `[:2]`, `[1:]`)
- `RecursiveSegment` - Recursive descent (`..`, `..key`)
- `FilterSegment` - Filtered access (`[?(@.field > value)]`)
- `MultiSelectSegment` - Multi-field object projection (`{a, alias: b.c}`)
- `ParamKeySegment` - Parameterized key slot (`$0`)
- `ParamIndexSegment` - Parameterized index slot (`[$0]`)

## Running Examples

```bash
# Basic usage example
crystal examples/basic_usage.cr

# Custom navigator example
crystal examples/custom_navigator.cr
```

## Running Tests

```bash
crystal spec
```

## Contributing

1. Fork it (<https://github.com/stephenbelanger/pathological/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## License

MIT License. See LICENSE file for details.

## Contributors

- [Stephen Belanger](https://github.com/stephenbelanger) - creator and maintainer
