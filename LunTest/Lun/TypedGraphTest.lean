/- S7: a dependent result flows through a checked edge without changing the Cell contract. -/
import Lun.TypedGraph

open Control.Reactive Lean

private abbrev indexed : System.Cell.Signature := ⟨Nat, fun n => Fin (n + 1), []⟩

private def indexedCall : Lun.TypedGraph.Call indexed :=
  fun n => pure (.ok ⟨n, Nat.lt_succ_self n⟩)

private def graph : Reactive IO Json (Subject Nat × Observable Nat) := do
  let input ← Reactive.subject Nat
  let output ← Lun.TypedGraph.call (sig := indexed) input.toObservable indexedCall fun n result =>
    .ok (n + result.val)
  return (input, output)

#eval do
  let result ← Lun.TypedGraph.run graph fun (input, _) => [⟨1, input.id, .next (toJson (21 : Nat))⟩]
  unless result.toList.any (fun (_, events) => events.any fun (_, event) =>
    match event with | .next value => value == toJson (42 : Nat) | _ => false) do
    throw (IO.userError "typed edge did not consume the indexed result")
