/- Lean-checked observable wiring over admitted, precompiled Cell workers. -/
import Linen.System.Cell.Reactive
import Linen.Control.Reactive

namespace Lun.TypedGraph

open Lean (Json)
open Control.Reactive
open System.Cell

/-- A scoped worker invocation preserves the result index. -/
abbrev Call (sig : Signature) := (input : sig.Input) → IO (Except String (sig.Output input))

/-- Bind a locked worker to its exact public interface during the graph run. -/
def withCell (lock : AdmittedLock) (release : ReleaseName) (codecs : Codecs sig)
    (use : Call sig → IO α) : IO α := do
  let worker ← lock.openPackage release
  unless worker.manifest.runtime.target == System.Platform.target do
    throw (IO.userError "graph cell targets a different host")
  worker.withTypedCall codecs use

/-- Invoke a precompiled Cell for each emission. The edge can retain the input
    and indexed result together or prove a conversion to the next port type. -/
def call [Codec Json sig.Input] [Codec Json β] (source : Observable sig.Input) (worker : Call sig)
    (emit : (input : sig.Input) → sig.Output input → Except String β) :
    Reactive IO Json (Observable β) :=
  source.mapM fun input => ExceptT.mk do
    let result ← worker input
    return result >>= emit input

/-- Execute checked Lean wiring over virtual-time occurrences. -/
def run (plan : Reactive IO Json α) (events : α → List (Occurrence Json)) : IO (Trace Json) := do
  let (inputs, graph) ← IO.ofExcept ((Reactive.build plan).mapError IO.userError)
  graph.runM (events inputs)

end Lun.TypedGraph
