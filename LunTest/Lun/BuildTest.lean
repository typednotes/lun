/-
  Tests for `Lun.Build`'s pure parts: ids, states, statuses round-tripping
  through JSON, and how diagnostics are reported.
-/
import Lun.Build

open Lean (Json toJson)
open Lun

namespace LunTests.Build

#guard validId ("".pushn 'a' 64)
#guard !validId ("".pushn 'a' 63)
#guard !validId ("../" ++ "".pushn 'a' 61)

#guard [State.queued, .fetching, .building, .ready, .failed].all fun s => State.ofString? s.toString == some s
#guard State.running .building && !State.running .ready && !State.running .failed

def status : Status :=
  { id := "".pushn 'a' 64, state := .ready, source := Json.mkObj [("commit", "x")]
    diagnostics := #[Json.mkObj [("scope", "function")]]
    description := some (Json.mkObj [("functions", Json.arr #[Json.mkObj [("name", "c")]]), ("graphs", Json.arr #[])]) }

#guard match Status.ofJson (toJson status) with
  | .ok s => s.id == status.id && s.state == .ready && s.diagnostics.size == 1 &&
      s.description.isSome && s.error.isNone
  | .error _ => false
#guard match Status.ofJson (toJson { status with state := .failed, error := some "boom", description := none }) with
  | .ok s => s.state == .failed && s.error == some "boom" && s.description.isNone
  | .error _ => false

-- Errors are always reported; warnings only about functions and graphs.
def diag (sev : String) (file : String) : Diagnostics.Diagnostic :=
  { severity := sev, file := some file, line := some 1, column := some 0, message := "m" }
#guard reportable (diag "error" "Fixture/X.lean")
#guard !reportable (diag "warning" "Fixture/X.lean")
#guard reportable (diag "warning" "LunDriver/Functions/F0.lean")

-- S2/S4: persisted ready builds retain the independent native package pins.
def pinnedStatus : Status := { status with description := some (Json.mkObj [
  ("functions", Json.arr #[]), ("graphs", Json.arr #[]),
  ("runtimeContract", Driver.runtimeContract), ("cells", toJson ["pinned-native-cell"])]) }
#guard ((Status.ofJson (toJson pinnedStatus)).toOption.bind (·.description) |>.bind
  (fun description => (description.getObjValAs? (List String) "cells").toOption)) == some ["pinned-native-cell"]
#guard (BoundedRuntime.check? pinnedStatus).isSome
#guard ["stateless-producers-v4", "stateless-cells-v5"].all fun old =>
  (BoundedRuntime.check? { status with description := some (Json.mkObj [
    ("runtimeContract", toJson old)]) }).isNone

end LunTests.Build
