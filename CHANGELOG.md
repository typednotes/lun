# Changelog

All notable changes to this project are documented in this file. The format is
based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Releases before 0.4.4 are described in their git tags and in `docs/release-*.md`.

## [Unreleased]

### Added

- Root `run.sh` menu and `run.toml` defaults for local builds, tests and examples.

## [0.7.1] — 2026-12-14

### Changed

- Pin Lun, its image cache, and the packaged examples to
  [Linen 6.1.0](https://github.com/typednotes/linen/tree/v6.1.0).

## [0.7.0] — 2026-12-10

### Changed

- Run the invoice and all cookbook graphs, producers, and observables with
  `Examples/run.sh` using one local server and the same client.
- Add terminal help, argument prompts and configurable checkout defaults to the
  shell launchers. `Examples/run.sh` offers an interactive example picker.
- Split local example builds into a signed `.cell` archive phase and a separate
  DAG phase that reuses the same packages without signing or rebuilding them.
- Use Linen 6.0.0 and signed TOML Cell releases. Rebuild earlier native DAG
  artifacts and start with fresh caller state for `stateless-cells-v8`.

## [0.6.0] — 2026-12-09

### Added

- Compose typed Observable cells with ordered flatMap; deliver simultaneous
  clock ticks to stateful observers as fresh input occurrences.

### Changed

- Pin the runner, guide and pricing examples, image cache, and integration
  tests to Linen 5.5.0.
- Require Lean or shell for repository scripts. Consolidate integration coverage
  around Git builds, local transports, producer steps and portable cells. Keep the
  pricing example and the Lean/JSON user-guide cookbook.
- Remove the standalone Lode launcher and its `cell-demo` image target; the
  guide links to Lode's authoring instructions.
- Link the temporary-file adapter into generated drivers and remove the interpreter
  dependency. Rebuild ready artifacts and start fresh graph state for
  `stateless-cells-v7`.

## [0.5.1] — 2026-12-08

### Changed

- Pin Linen to its [5.4.0 release commit](https://github.com/typednotes/linen/tree/v5.4.0).

## [0.5.0] — 2026-12-08

### Added

- Run Lean-checked observable wiring over locked precompiled Cells with dependent results.
- Resolve locked Cell packages by manifest digest from an operator-owned archive directory.

- Run operator-registered, precompiled Linen graphs with a hot-loadable
  plan and observable results, without a Lun build. Plans can reference signed
  ZIP `.cell` files directly.

- DAG computations execute compiler-signed native cell packages through Linen's
  owned workers, with manifest pins, independent source/ABI/codec checks, typed
  native result decoding and fresh authority. Caller-owned state binds cell pins;
  all packages are admitted before effects and workers are reaped per graph step.
- Operator compiler signing configuration and disposable local signing fixtures.
- Illustrated Lode-to-local-cells guide and colorful `/tmp` DAG shell demo,
  with client browser/hidden-key prompts, explicit scripted rehearsal, signed
  package export and caller-state restart checks. Opt-in `cell-demo` image target.

### Changed

- Pin the runner, image cache and examples to [Linen 5.4.0](https://github.com/typednotes/linen/releases/tag/v5.4.0).

- Strip non-runtime ELF symbols when linking Linux drivers to keep native cell
  payloads within Linen's 128 MiB bound; retain loader/dynamic symbols.
- Native DAG artifacts use `stateless-cells-v5`; rebuild legacy artifacts and
  start fresh graph state. Result types require `FromJson` as well as `ToJson`.
  A graph supports at most 16 distinct native cells.

## [0.4.8] — 2026-11-27

### Changed

- Build with [Linen 5.0.0](https://github.com/typednotes/linen/releases/tag/v5.0.0).

## [0.4.7] — 2026-11-27

### Changed

- Update the Linen dependency to [4.1.0](https://github.com/typednotes/linen/releases/tag/v4.1.0).

## [0.4.6] — 2026-11-27

### Changed

- Upgrade the runner, image cache, and runnable examples to Linen 4.0.0 at its [release commit](https://github.com/typednotes/linen/commit/037925bc5068c54efd86690b78b258b9c6787959).
- Restored Lean’s default implicit binders. CI continues to reject compiler warnings.

### Fixed

- Retain Lean’s assertion symbol in generated macOS drivers so compiled
  project modules can load.

## [0.4.4] — 2026-11-17

### Changed

- Builds are stricter: implicit auto-bound variables are disabled and CI treats
  every compiler warning as an error. No runtime or API change.
