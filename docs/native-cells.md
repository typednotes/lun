# Native cells in executed DAGs

Every executable DAG node is a compiler-attested native cell. Named inputs
remain caller-owned source values. Lun uses Linen 6's `System.Cell` manifests,
verification handles and owned local workers.

For the authoring-to-execution workflow, see
[Lode → local cells → DAG](lode-local-dag.md).

![Checked declarations become signed native packages. Each graph step verifies its pins before sending fresh authority to scoped workers.](figures/native-cells.svg)

Lun accepts a Linen 6 `.cell` release archive as a local package location in a
precompiled plan. Keep the independently selected variant pin and runtime
profile when using the archive made from that variant directory. For Linen 5
archives, repackage from compiler outputs and refresh selections and locks.
[Linen Cell archives](https://github.com/typednotes/linen/blob/v6.0.0/docs/cell-packages.md#exchange-a-signed-package-as-a-cell-file).

## Externally compiled observable graphs

Set `LUN_CELL_GRAPH_DIR` to an operator-owned directory containing Linen
`ReactivePlan` JSON files and `LUN_CELL_GRAPH_KEYRING` to a trusted compiler
keyring. HTTP additionally requires `LUN_TOKEN`. Send JSON to
`POST /v0/cell-graphs/{name}` with an `events` array of `{subject,time,value}`
records. This route uses already compiled, signed positional JSON-RPC cells
and returns their observable trace. It does not create a Lun build or need a
compiler signing key. Clients cannot choose the package locations, keyring,
pins, or profile. Replace a named plan atomically to make the new selection
available on the next request. Runs already in progress keep their admitted
worker bytes and pins. To exercise the endpoint and hot-loading with offline
fixtures, run these commands from the Lun checkout with Linen next to it:

```sh
bash test/portable-cells.sh ../linen
```

## Digest-addressed packages and typed wiring

Set `LUN_CELL_PACKAGE_DIR` to an operator-owned directory containing
`<manifest-sha256>.cell` variants. A locked plan can omit explicit package
locations for these pins. The resolver selects the exact file and Linen still
checks the lock, signature, runtime requirements and worker bytes. A missing
or incompatible variant fails admission.

Trusted Lean hosts can use `Lun.PortableGraph.Config.admit` and
`Lun.TypedGraph.withCell` to bind a dependent `Codecs sig` to the admitted
worker. `Lun.TypedGraph.call` takes an observable of the exact input type and
receives each result at its original input. Use a typed conversion or a
separate adapter Cell where the downstream interface differs. The checker can
elaborate graph wiring separately from its workers. The portable JSON endpoint
checks graph structure and package admission and carries JSON events.

## Compilation and pinning

### Build Cells first, then build the DAG

The examples support both phases in one run (`--phase all`) or in two
independent invocations:

```sh
Examples/run.sh --only invoice --phase cells --work-dir output/examples/invoice
Examples/run.sh --only invoice --phase dag --work-dir output/examples/invoice
```

The Cell phase prints the `Cell files:` directory. It contains signed TOML
`.cell` releases and matching `*.selection.json` files for Linen's operator
commands. Lun generates a release name from the immutable authoring revision
and uses version `0.0.0` for these local compiler outputs. The checked Lean
function type supplies both the invocation signature and system specification.
The workspace also retains `cell-keyring.gpg` and the checked Lean build
artifacts. Keep the workspace at the same path. The second phase checks and
compiles the DAG wiring using those artifacts, then runs the graph with the
original signed packages. The Cell compiler's private key is unnecessary.

For example, from a Linen checkout with its `linen` executable built, use
the workspace path for `WORK` and the printed directory for `CELL_DIR`:

```sh
lake env .lake/build/bin/linen cell signature "$WORK/cell-keyring.gpg" "$CELL_DIR/euros.selection.json"
```

The corresponding local `POST /v0/builds` requests add `"phase":"cells"` with
no graphs, then `"phase":"dag"` with the graph declarations and the same pinned
source, `open` and `functions`. The DAG status lists `cellBuild` and the original
Cell pins. Changing wiring does not change the Cell build; changing source
or function declarations requires a new Cell build.

### Combined source builds

The build request still declares `functions` and `graphs`. After checking the
project uses the compiler's exact Lean toolchain (currently 4.36.0), the
Lean signatures, graph layout and executable closure, Lun builds the driver
with warnings treated as errors and emits a manifest for each declared function
or producer under `builds/{id}/cells/{name}/`. Each directory has `manifest.json`,
its detached `manifest.asc`, and `worker`. Variants hard-link the build's native
payload copy to avoid copying it for every cell. That copy has a separate inode
from the graph driver, so damaged packages cannot modify the executor. It multiplexes only
the exact checked contracts; the private call also names the cell placement.
Linux drivers are linked with non-runtime ELF symbols stripped to fit Linen's
128 MiB artifact bound; the dynamic symbol table and loader metadata are retained.
The linker option is included in the compiler's build fingerprint.

A manifest fixes the resolved declaration, source commit, ordered signature,
producer shape, target/toolchain, runtime ABI, audit version, codec identity and
payload hash/length. Its build key fingerprints the actual project sources,
generated wrapper, transitive dependency sources/locks, explicit object/library
inputs and linker response/options. The toolchain identity and provisioned host
libraries remain part of the trusted runtime profile.

The intent record describes the checked entry point and includes the canonical
build request. Its admitted function
signatures, output constraints and Lun audit version form the static policy
record. Runtime permission ceilings are supplied independently on every call.
Ready status includes `cells`; computation nodes in the graph description and
graph responses carry their exact `cell` manifest hash. These are local build
artifacts. No remote registry publication is performed.

## Execution and state

Before any graph effects, Lun verifies **all** used manifests and payloads
against the compiler-owned pins, configured public keyring and independently
derived host contract/runtime requirements. A request cannot replace `_cells`
or `_runtime`. The worker retains verified bytes, so later file changes cannot
change that step's executable. A later graph call verifies the files again.

Each used cell owns one native worker for the graph step; repeated occurrences
reuse that worker. A readiness handshake starts parent supervision without
executing user code. At most 16 distinct cells are permitted per graph. Workers
run with an empty environment, decode each invocation before effects, and receive
fresh policy, bindings and grants through private stdin. Parent-side dictionaries
check every result and producer continuation/emission before it enters state.
The graph-wide Trace limit remains 1 MiB. Native workers stop on scope exit; a
private heartbeat uses atomic timestamp replacement and bounds their lifetime
after abrupt parent failure.

The incremental algorithm, input ordering, burst budget and `nextCallAt` contract
are unchanged. Caller-owned state additionally binds exact manifest pins. Rebuild
legacy artifacts and begin with fresh state when adopting the
`stateless-cells-v8` runtime. Standalone function endpoints continue to use their
audited, canonical in-process interpreter; the native-cell requirement applies
to DAG execution.

Result types now need both `Lean.ToJson` and `Lean.FromJson`: the consumer checks
the native reply with its own decoder. Producer arguments, cursors and individual
outputs retain their existing type checks. Lun still rejects dependent function
signatures; Linen's general input-indexed cell results need a separate adapter.

## Operator configuration

Set these three variables together before starting Lun:

| Variable | Meaning |
| --- | --- |
| `LUN_CELL_SIGNING_KEY` | Complete OpenPGP fingerprint of the compiler signing key |
| `LUN_CELL_SIGNING_HOME` | Existing private compiler GnuPG directory |
| `LUN_CELL_KEYRING` | Public keyring of trusted compiler signers |

Lun creates no production keys. A build that produces Cells fails with an
actionable error if signing is unconfigured. GnuPG and `gpgv` must be installed;
the example archives also use `zip` and `unzip`.
The Docker image includes them; operators mount/provision their keys separately.
Only the public keyring is passed to the execution side. Signing-home variables
and agent configuration are removed from project build/worker environments.

**Keep the signing key and trusted compiler outputs inaccessible to untrusted
build code.** Lakefiles and metaprograms execute during compilation. Environment
filtering alone is insufficient filesystem isolation. The build/container,
compiler, native FFI and host library boundaries described in
[runtime guarantees](runtime-guarantees.md) remain trusted; signatures do not
prove arbitrary code safe.

For disposable local examples and regression suites only:

```sh
Examples/run.sh --only all --linen ../linen
test/e2e.sh ../linen
```

The test helper creates keys in a private temporary directory and removes them
and their agent afterward. The integration scripts and example launcher use
disposable keys when no compiler is configured. For persistent ready builds,
provision a persistent compiler key and public keyring.

See the numbered [cell contract](../Lun/Cell/SPEC.md) and
[runtime authority](runtime-guarantees.md) for the guarantees and boundaries.
