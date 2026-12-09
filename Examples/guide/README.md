# User-guide cookbook

Read the [illustrated user guide](../../docs/user-guide.md) for the explanation.
From the repository root, run `Examples/run.sh` and choose **Cookbook** or
**All examples** from the terminal menu. To skip the menu and reuse a local
Linen checkout, run `Examples/run.sh --only cookbook --linen ../linen`.
Use `--phase cells --work-dir output/examples/cookbook` to produce the signed
archives first. The launcher prints their folder. Use `--phase dag` with the
same workspace to compile and run the wiring without rebuilding the Cells.

The launcher builds the cookbook project once, combining the declarations in
[`build.json`](build.json), [`producers.json`](producers.json), and
[`observables.json`](observables.json). It exercises the function calls and graphs
in [`scenarios.json`](scenarios.json) through the same HTTP client as the invoice.
Each graph starts with fresh caller-owned state. For timed examples the client
resends that state at `nextCallAt` using a virtual clock, with a fixed number of
wake-ups for recurring sources. The HTTP and connector calls demonstrate local
refusals without contacting external services.

The same Lean project and build requests are available for the manual recipes:

- [Build and call the project through the CLI](../../docs/user-guide.md#5-build-and-call-through-the-cli).
- [Run the same requests over HTTP](../../docs/user-guide.md#6-use-the-same-operations-over-http).
- [Add sequential producers](../../docs/user-guide.md#sequential-producers-yield-inside-branches-and-loops):
  [`project/Producers.lean`](project/Producers.lean) covers whole lists,
  individual elements, branches, nested loops, reusable fragments and waits.
  [`producers.json`](producers.json) supplies their build declarations.
- [Compose observable cells](../../docs/user-guide.md#observable-cells-and-simultaneous-inputs):
  [`project/ObservableDemo.lean`](project/ObservableDemo.lean) and
  [`observables.json`](observables.json) give both a timed sample window and
  a flatMap with delayed inner observables.

The manual recipes use `jq`, `curl`, Lean/Lake, and [compiler signing
configuration](../../docs/native-cells.md#operator-configuration) for graphs.
The launcher creates a disposable signing key if one isn't configured.
