# Changelog

All notable changes to `pathological` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2026-12-28

### Added
- **Serializable Binary Path IR v1** ([IR_SPEC.md](IR_SPEC.md)): Language-agnostic, canonical binary format (`"PI"` v1) with `Pathological::Plan`, `Pathological::Builder`, `Pathological::PlanCache`, and `Pathological::EncodedPath` (zero-copy `KEY_ONLY` stack reader).
- **Parameterized path templates:** Positional `$0`, `$1`, ... slots in key segments, array indices, and filter literals (`ParamKeySegment`, `ParamIndexSegment`, `ParamExpression`) with safe, non-reparsed binding and direct `Navigator#navigate(plan, params)` execution.
- **High-throughput parsing & caching:**
  - `Pathological::DottedPath` single-cache-line (56-byte) stack-allocated zero-allocation parser over `String` or raw `Bytes`.
  - `Pathological::PathCache` 4-tier lock-free-read parser cache (2-hit 2-generation whole-path cache, segment-level Prefix Trie with speculative `ChainShortcut`s, sharded suffix AST cache, and `KeySegment` string intern pool) with `parse_into` scratch reuse.
  - `Navigator#handle_key_access_bytes(Bytes)` hook for zero-allocation byte-keyed stores.
- **Cross-language conformance vectors:** Added `spec/ir_vectors.json` covering valid canonical encodings and malformed/hostile payloads.
- **GitHub Actions CI:** Added `.github/workflows/ci.yml` checking formatting, docs generation, specs (Crystal 1.17.1 and latest, including `-Dexecution_context`), and runnable examples.

### Changed
- Converted all `PathSegment` types and filter AST nodes to compact value structs (`16` bytes/segment) for cache locality and zero-allocation filter evaluation in `JsonNavigator`.
- Seeded `PathCache` hashing per process with `Random::Secure` for collision resistance on untrusted paths.
- Used `Sync::Mutex` automatically on Crystal `>= 1.19.0` (falling back to `Mutex` on older versions).

### Fixed
- Fixed UTF-8 key handling in default `Navigator#handle_key_access_bytes`.
- Fixed `examples/basic_usage.cr` wildcard navigation and `examples/custom_navigator.cr` compilation, and updated `README.md` Quick Start examples to match the current `JsonNavigator` API.

## [0.1.0] - 2025-09-11

- Initial release with JQ/JSONPath-like path parser, abstract `Navigator`, and `JsonNavigator`.
