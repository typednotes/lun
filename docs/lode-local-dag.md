# Run a DAG over checked Lean source

Lode can author and publish a checked Lean source commit. Lun can build that
commit and run its declared DAG: the compiler checks the function signatures
and wiring, signs the native cell packages, and pins every computation
placement. This is the [source-build path](native-cells.md#compilation-and-pinning).
For an already compiled Linen graph, use the separate
[precompiled route](native-cells.md#externally-compiled-observable-graphs).

![Checked Git source becomes signed cells; the caller carries JSON state from one step to the next.](figures/lode-local-dag.svg)

1. Create or edit a Lean project. For Lode authoring and Git publication, see
   the [Lode user guide](https://github.com/typednotes/lode/blob/main/docs/user-guide.md).
2. Submit the published repository, branch and exact commit to `/v0/builds`,
   along with the function and graph declarations. For an unpublished local
   example, use the [example launcher](../Examples/run.sh) or the
   [CLI and HTTP cookbook](user-guide.md#5-build-and-call-through-the-cli).
3. Call the ready graph with its input values. Persist the returned `state`.
   Later calls send that state with changed inputs or at the requested
   `nextCallAt`. A refused call leaves the caller's last successful state
   available to retry.

The diagram uses a simple invoice with `price` and `quantity` feeding `subtotal`,
`tax` feeding `total`, and all amounts in integer cents. With price `100` and
quantity `2`, the total is `220`; changing only the quantity to `3` gives `330`.
Sending `3` again produces no changes. A saved valid snapshot can resume after
the runner restarts, as long as the build remains available.

See [native cells](native-cells.md#operator-configuration) for signing settings
and [runtime guarantees](runtime-guarantees.md) for the trust boundaries.
