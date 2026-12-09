/- Appended to the trusted runtime for builds that import Linen's Observable.
   Adapt finite observables and fresh occurrences to the producer envelope. -/

namespace LunDriver

open Lean (Json FromJson ToJson fromJson?)
open Control.Monad.Effect

/-- Lower the constructing effects and the observable's serializable suffix
    through the same audited dictionary used by an explicit producer. -/
instance instProducerTypeObservableEff {β : Type} {effs : List (Type → Type)}
    [FromJson β] [ToJson β] [Handlers effs Execution] : ProducerType (Eff effs (Control.Observable β)) :=
  ProducerType.contramap Control.Observable.step

/-- A pure Observable uses the same interpreter with an empty effect row. -/
instance instProducerTypeObservable {β : Type} [FromJson β] [ToJson β] :
    ProducerType (Control.Observable β) :=
  ProducerType.contramap fun value => (pure value : Eff [] (Control.Observable β))

private def decodeOccurrence (α : Type) [FromJson α] (input : Json) :
    Except String (Control.Observable.Occurrence α) := do
  match (← input.getArr?).toList with
  | [] => return ⟨none⟩
  | [value] => return ⟨some (← fromJson? value)⟩
  | _ => throw "an occurrence must carry zero or one value"

/-- The graph connects a value of type α; the observer receives an occurrence
    envelope each turn. In particular, a present JSON null is still present. -/
instance (priority := high) instProducerTypeOccurrence {α : Type} {σ : Type 1}
    [FromJson α] [ProducerType σ] : ProducerType (Control.Observable.Occurrence α → σ) where
  Args := α :: ProducerType.Args σ
  Out := ProducerType.Out σ
  arity := ProducerType.arity σ + 1
  call f
    | input :: rest, now, state => do
      let occurrence ← IO.ofExcept ((decodeOccurrence α input).mapError IO.userError)
      ProducerType.call (f occurrence) rest now state
    | [], _, _ => throw (IO.userError "missing occurrence argument")
  validateArgs
    | input :: rest => decodeOccurrence α input *> ProducerType.validateArgs (σ := σ) rest
    | [] => throw "missing occurrence argument"
  validateState := ProducerType.validateState (σ := σ)
  validateValue := ProducerType.validateValue (σ := σ)

end LunDriver
