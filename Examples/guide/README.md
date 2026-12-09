# User-guide cookbook

Read the [illustrated user guide](../../docs/user-guide.md) for the explanation.
This folder holds the Lean project and JSON requests for the guide's shell recipes.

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

The recipes use `jq`, `curl`, Lean/Lake, and [compiler signing
configuration](../../docs/native-cells.md#operator-configuration) for graphs.
