# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Pathological is a Crystal library for navigating complex nested data structures using JSONPath/JQ-like expressions. It provides an abstract navigator framework that allows implementors to define custom handlers for different data sources while the library handles path parsing and traversal logic.

## Core Architecture

### Abstract Navigator Pattern
- `Navigator(T)` is the abstract base class that handles path parsing and traversal
- Implementors must provide concrete handlers for each navigation operation
- The framework separates path parsing from data access logic
- Built-in `JsonNavigator` implementation works with `JSON::Any` objects

### Key Components
- **PathParser**: Parses JQ-like expressions into `PathSegment` objects
- **PathSegment**: Abstract segments including `KeySegment`, `IndexSegment`, `WildcardSegment`, `SliceSegment`, `RecursiveSegment`, `FilterSegment`  
- **Navigator**: Abstract class providing navigation framework
- **JsonNavigator**: Concrete implementation for JSON data structures
- **Custom Error Types**: Specific exceptions for different failure modes

### Path Expression Support
- Key access: `user.name`
- Array indexing: `users[0]`, `users[-1]` 
- Wildcards: `users[*].name`
- Slicing: `users[1:3]`
- Recursive descent: `..name`
- Filtering: `[?(@.age > 25)]`

## Development Commands

### Running Tests
```bash
crystal spec
```

### Running Individual Test Files
```bash
crystal spec spec/pathological_spec.cr
crystal spec spec/path_parser_spec.cr
crystal spec spec/json_navigator_spec.cr
```

### Code Formatting
```bash
crystal tool format
```

### Running Examples
```bash
crystal examples/basic_usage.cr
crystal examples/custom_navigator.cr
```

### Building Library
```bash
crystal build src/pathological.cr
```

## Testing Strategy

- All tests use Crystal's built-in spec framework
- Tests are organized by component in matching directory structure
- Error scenarios are extensively tested for all path operations
- Examples serve as integration tests demonstrating real usage

## Custom Navigator Implementation

To create navigators for custom data types:

1. Inherit from `Navigator(YourType)` 
2. Implement all abstract methods:
   - `handle_key_access`
   - `handle_index_access` 
   - `handle_wildcard_access`
   - `handle_slice_access`
   - `handle_recursive_access`
   - `handle_filter_access`
   - `ensure_key_exists`
   - `ensure_index_exists`
   - `get_type_name`

3. Focus on data access logic - path parsing and traversal is handled by the base class

## Error Handling Design

The library uses specific exception types for different failure modes:
- `PathNotFoundError`: Path segment doesn't exist
- `WrongTypeError`: Type mismatch for operation (e.g., indexing a string)
- `IndexOutOfBoundsError`: Array index out of range
- `InvalidPathError`: Malformed path expression
- `PathConflictError`: Path creation conflicts

Each error includes contextual information like the original path and current traversal position.