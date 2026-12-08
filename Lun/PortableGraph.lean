/- Lun's operator-owned entry point for Linen's precompiled graph plans. -/
import Linen.System.Cell.Reactive

namespace Lun.PortableGraph

open Lean (Json fromJson?)
open System (FilePath)

/-- The operator supplies a plan directory and a keyring independently of clients. -/
structure Config where
  directory : FilePath
  keyring : FilePath
  packages : Option FilePath := none

/-- Read one named regular plan file. The next invocation can load a replacement
    plan atomically renamed into this directory. -/
def Config.load (config : Config) (name : String) : IO (Option System.Cell.ReactivePlan) := do
  unless System.Git.Repository.isSegment name do throw (IO.userError "invalid graph name")
  let path := config.directory / (name ++ ".json")
  match ← path.symlinkMetadata.toBaseIO with
  | .error (.noFileOrDirectory ..) => return none
  | .error error => throw error
  | .ok info =>
    unless info.type == .file do throw (IO.userError "expected a regular graph plan file")
    let bytes ← System.Process.readBounded (← IO.FS.Handle.mk path .read) (4 * 1024 * 1024)
    let some text := String.fromUTF8? bytes | throw (IO.userError "graph plan is not UTF-8")
    return some (← IO.ofExcept ((Json.parse text >>= fromJson?).mapError IO.userError))

/-- Resolve an exact manifest to the operator-owned archive lookup. -/
def Config.locate (config : Config) (pin : System.Cell.Ref .manifest) : IO System.Cell.Location := do
  let some directory := config.packages
    | throw (IO.userError "missing location for pinned graph cell")
  return .local (directory / (pin.digest.hex ++ ".cell"))

/-- Admit the closure for typed Lean graph wiring. -/
def Config.admit (config : Config) (closure : System.Cell.ReactiveLock) : IO System.Cell.AdmittedLock :=
  closure.admit config.keyring config.locate

/-- Run verified packages from explicit locations or the operator-owned digest store. -/
def Config.run (config : Config) (plan : System.Cell.ReactivePlan)
    (events : List System.Cell.Event) : IO Json :=
  plan.runWith events config.keyring config.locate

end Lun.PortableGraph
