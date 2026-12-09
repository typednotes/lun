import Lake
open System Lake DSL

-- `lun` links linen's native code (TLS for its HTTP client, OpenSSL's
-- SHA-256) but none of its pkg-config libraries (no Postgres), so unlike
-- `liaison` it needs no extra link arguments: Lean's toolchain links OpenSSL
-- statically into every executable already.

-- Native cell admission and execution use Linen's shared signed package format.
require linen from git "https://github.com/typednotes/linen" @ "4ec06e009eb2fcebcf4073f4235f392e11516764"

-- For `Liaison.Wire` only: liaison's wire format (`POST /v0/egress`), the
-- module liaison's own server parses with. It is pure and imports none of
-- liaison's HMAC, Postgres or egress code, so it adds no link arguments.
require liaison from git "https://github.com/typednotes/liaison" @ "v0.6.0"

package lun where
  version := v!"0.6.0"
  testDriver := "LunTest"

-- The driver runtime, embedded in `Lun.Driver` with `include_str`. Lake does
-- not see through `include_str`, so without this `needs` an edited runtime
-- would leave the embedded copy stale.
input_file driverRuntime where
  path := "template/LunDriver/Runtime.lean"
  text := true

input_file driverObservable where
  path := "template/LunDriver/Observable.lean"
  text := true

input_file driverTemporary where
  path := "template/LunDriver/temporary.c"
  text := true

input_file driverCell where
  path := "Lun/Cell.lean"
  text := true

@[default_target]
lean_lib Lun where
  needs := #[driverRuntime, driverObservable, driverTemporary, driverCell]

-- Named `LunTest` (module tree `LunTest.*`), the `{Package}Test` convention
-- of mathlib, batteries and aesop, and the package's `testDriver` (`lake test`).
lean_lib LunTest where
  precompileModules := true

@[default_target]
lean_exe lun where
  root := `Main

-- `Examples/Client.lean`: lun from a client's side (build a project, register
-- a graph with caller-owned state, update its inputs). `Examples/run.sh` runs it against
-- a local lun.
lean_exe «lun-example» where
  root := `Examples.Client

-- Local-only HTTP peer and ephemeral port allocation for integration tests.
lean_exe «lun-test-peer» where
  srcDir := "test"
  root := `Peer

-- Test-only HMAC signer; the Lun executable uses only Liaison's pure wire SDK.
lean_exe «lun-test-warrant» where
  srcDir := "test"
  root := `MintWarrant
