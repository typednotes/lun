import Liaison.Warrant.Tag
import Liaison.Wire

open Liaison

/-- Mint a test-only warrant against the disposable broker key in the environment. -/
def main : List String → IO Unit
  | [warrant, org, run, provider, connection, action, expiry] => do
    let some untilTime := expiry.toNat? | throw (IO.userError "expected an expiry in seconds")
    let restrictions : List Caveat :=
      [.expiresAt untilTime.toUInt64, .capability ⟨provider⟩ ⟨action⟩,
       .resource ⟨connection⟩, .budget 0, .runId ⟨run⟩]
    let tag ← mintTag (← RootKey.fromEnv) ⟨warrant⟩ ⟨org⟩ restrictions
    let token : Warrant := {id := ⟨warrant⟩, orgId := ⟨org⟩, caveats := restrictions.reverse, tag}
    IO.println (Data.Json.Encode.encode (Wire.encodeWarrant token))
  | _ => throw (IO.userError "usage: lun-test-warrant ID ORG RUN PROVIDER CONNECTION ACTION EXPIRY")
