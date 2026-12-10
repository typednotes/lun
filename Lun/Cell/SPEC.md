# Native DAG cells

- **S1. Compiler identity.** A successful DAG build emits Linen 6 native
  variant manifests after the existing signature, graph and transitive closure
  audits and warning-free native build. Each manifest fixes the resolved Lean
  declaration, immutable Git source, ordered signature, producer shape, host
  target/toolchain, Lun ABI/audit/codec versions and executable digest/length.
  Build keys fingerprint the source, generated wrapper, dependency sources/locks
  and explicit linker inputs/options. Intent includes the canonical request;
  its admitted signatures and Lun audit version record the static policy.
  Native payloads obey Linen's 128 MiB bound. Linux linking removes non-runtime
  ELF symbols while retaining the dynamic symbol table and loader metadata.
- **S2. Independent admission.** Each computation placement has a compiler-owned
  manifest pin. Before any graph effects, verify every used package using the
  configured public keyring and independently derived contract/runtime profile.
  Missing/duplicate placements, changed source, contract, signature, payload,
  pin or runtime fail closed. Request JSON cannot select packages or trust roots.
  Graph inputs are caller-owned values, rather than executable cells.
- **S3. Typed invocation.** Decode arguments before interpreting a cell. Decode
  native results with the consumer's compiled output dictionaries; producer
  state and every emission have their own decoders. Cell and placement identities
  accompany each private message. Native calls receive fresh authority and
  bounded diagnostics, never credentials from a manifest or saved graph state.
  This adapter preserves Lun's nondependent signature restriction.
- **S4. Execution.** All DAG function and producer applications run only retained,
  verified native bytes through Linen's owned local workers. There is no unsigned
  closure fallback or source compilation during a graph call. A graph step has
  at most 16 distinct cell worker scopes, reused within that step and reaped on
  exit. A private heartbeat bounds orphan lifetime after parent failure. Failed
  transport calls are not replayed. Graph state/scheduling remain caller-owned;
  its identity includes exact cell pins. Old runtime artifacts require rebuilding.
- **S5. Trust boundary.** Operators provision the compiler signing home/fingerprint
  and public trust root. Lun neither generates production keys nor publishes
  packages. Signing configuration is removed from build/worker environments;
  runtime authority travels only in private stdin messages. Build isolation must
  prevent untrusted Lakefiles/metaprograms from accessing the signing key or
  modifying trusted compiler outputs. Signatures attest compiler outputs, not
  a general process sandbox. Host libraries, native FFI and compiler isolation
  remain trusted. Local source snapshots may reference local dependency paths.
- **S6. Precompiled graph registry.** An operator can register a Linen
  reactive plan by placing a regular `<name>.json` file in the configured
  directory. `POST /v0/cell-graphs/{name}` accepts a batch of events and returns
  the observable trace using the precompiled workers. HTTP requires a bearer
  token. Events cannot select worker packages or trust roots. Lun reads the
  plan anew on each call, so atomic replacement applies to subsequent calls.
  Missing plans return 404, malformed event inputs return 400, and plan load
  or verification failures return 422.

- **S7. Locked portable and typed graphs.** An operator can resolve omitted
  package locations in a lock to `<manifest-sha256>.cell` files in the configured
  store. Admission verifies the same pins and signatures. The typed Lean runner
  binds codecs to an admitted worker and exposes its result at the actual input.

- **S8. Observable DAGs.** Declared `observable:true` functions return
  `Control.Observable B`, optionally inside `Eff`. Lun routes each emitted `B`
  through the checked ports and retains ordered subscriptions and waits in
  graph state. Observer functions receive only fresh successful occurrences
  for the current turn, including the first emissions of tied timer wake-ups,
  and persist typed state even if they emit nothing. No wait holds a worker
  open between calls.
- **S9. Staged local builds.** A Cell-only request signs its checked
  declarations and publishes Linen 6 `.cell` releases and selections with
  the checked Lean type as the signature and system specification. A DAG-only
  request resolves the ready Cell build by its identical local source,
  declarations and namespace opens. It verifies those packages against the
  operator's public keyring, builds the wiring over the existing Lean build
  artifacts, and stores the same package pins. It does not sign, replace, or
  recompile the Cell worker. Missing or stale Cell build artifacts fail closed.
