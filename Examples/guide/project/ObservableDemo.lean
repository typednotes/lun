import Linen.Control.Observable
import Linen.Control.Monad.Effect.Trace

namespace ObservableDemo

open Control (Observable)
open Control.Monad.Effect

/-- Emit the elapsed count every ten seconds, beginning at one. -/
def counter := Observable.periodic 10000 (fun tick => tick)

private def sample (tick : Nat) : Nat :=
  let value := UInt64.ofNat tick + 0x9e3779b97f4a7c15
  let value := (value ^^^ (value >>> 30)) * 0xbf58476d1ce4e5b9
  let value := (value ^^^ (value >>> 27)) * 0x94d049bb133111eb
  ((value ^^^ (value >>> 31)) % 1000).toNat

/-- Emit a deterministic pseudo-random sample every second. The tick index is
    the seed input, so restarting a worker does not change the sequence. -/
def samples := Observable.periodic 1000 sample

/-- Save fresh samples in reverse order. Include a sample arriving on the
    counter tick in the batch being flushed, then clear the buffer. -/
def collect (tick value : Observable.Occurrence Nat) (_now : Nat) (state : Option (List Nat)) :
    Eff [] (List (List Nat) × List Nat × Option Nat) :=
  let buffer := value.value.toList ++ state.getD []
  match tick.value with
  | none => pure ([], buffer, none)
  | some count => pure ([count :: buffer.reverse], [], none)

/-- Emit the values themselves, including duplicates, rather than one list. -/
def elements (values : List Nat) : Observable Nat := Observable.ofList values

/-- Subscribe once for each input, even if the previous subscription is waiting. -/
def pairAfterDelay (value : Nat) : Eff [Trace.Trace] (Observable Nat) := do
  Trace.trace s!"subscribe {value}"
  return Observable.append (pure value) (Observable.delay 50 (pure (value + 100)))

end ObservableDemo
