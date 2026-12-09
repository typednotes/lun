import Lean.Data.Json

open Lean

private def check (condition : Bool) (message : String) : IO Unit :=
  unless condition do throw (IO.userError message)

private def field (value : Json) (key : String) : Json :=
  (value.getObjVal? key).toOption.getD .null

private def items (value : Json) : Array Json := value.getArr?.toOption.getD #[]
private def nodes (reply : Json) := items (field reply "nodes")
private def changed (reply : Json) := items (field reply "changed")
private def state (reply : Json) := field reply "state"
private def wake (reply : Json) := field reply "nextCallAt"
private def output (reply : Json) := field ((nodes reply).back?.getD .null) "output"

private def emitted (reply : Json) (name : String) : Array Json :=
  (changed reply).filterMap fun node =>
    if field node "function" == toJson name then (node.getObjVal? "output").toOption else none

private def mentions (value : Json) (text : String) : Bool :=
  ((value.getStr?.toOption.getD "").splitOn text).length > 1

private def binding : Json := json% {"org_id": "org-1", "user_id": "user-1"}
private def policy : Json := json% {"effects": ["Trace", "Error"], "domains": []}

private def call (url graph : String) (inputs : Json := json% {})
    (saved : Json := .null) (time : Json := toJson (1000 : Nat))
    (status : Nat := 200) (permissions : Json := policy) : IO Json := do
  let body := Json.mkObj [("policy", permissions), ("binding", binding), ("state", saved),
    ("inputs", inputs), ("now", time)]
  let response ← IO.Process.output { cmd := "curl", args := #[
    "-sS", "--max-time", "95", "-w", "\n%{http_code}", "-H", "Authorization: Bearer secret",
    "-H", "Content-Type: application/json", "--data-binary", body.compress, s!"{url}/{graph}"] }
  check (response.exitCode == 0) response.stderr
  let suffix := "\n" ++ toString status
  check (response.stdout.endsWith suffix) s!"{graph}: expected HTTP {status}, got {response.stdout}"
  IO.ofExcept (Json.parse (response.stdout.dropEnd suffix.length).toString |>.mapError IO.userError)

private def inputsAndErrors (url : String) : IO Unit := do
  let first ← call url "main" (json% {"x": 5})
  let second ← call url "main" (json% {"x": 6}) (state first) (toJson (2000 : Nat))
  check ((changed second).map (field · "id") == items (json% [0, 2, 3, 4, 5, 6]) &&
    output second == toJson "#35" && wake second == .null &&
    (changed second).all (fun node => field node "timestamp" == toJson (2000 : Nat)))
    "only the affected nodes change, in order and at the supplied timestamp"
  check ((changed (← call url "main" (json% {"x": 6}) (state second) 2000)).isEmpty)
    "equal inputs should not re-run a graph"
  check (output (← call url "main" (json% {"x": 9})) == toJson "#47" &&
    output (← call url "main" (saved := state first)) == toJson "#31")
    "two callers can independently resume different states"
  discard <| call url "main" (json% {"z": 1}) (state first) (status := 400)
  discard <| call url "main" (saved := state second) (time := 1999) (status := 400)
  discard <| call url "main" (saved := state first) (time := toJson "bad") (status := 400)
  discard <| call url "diamond" (saved := state first) (status := 400)
  discard <| call url "main" (saved := json% {}) (status := 400)

  let partialReply ← call url "points" (json% {"y": 2})
  let failed ← call url "points" (json% {"p": {"x": 0, "y": 1}}) (state partialReply)
  check (field (nodes failed)[2]! "error" == toJson "x is zero" &&
    field (nodes failed)[3]! "skipped" == 2) "an effect error blocks its downstream nodes"
  let fixed ← call url "points" (json% {"p": {"x": 1, "y": 0}}) (state failed)
  check (output fixed == toJson "#3") "a later input recovers the blocked branch"
  let multi ← call url "points" (json% {"p": {"x": 2, "y": 2}, "y": 10}) (state fixed)
  check (emitted multi "render" == #[toJson "#6", toJson "#14"])
    "two input events preserve intermediate changes"

private def schedules (url : String) (file : System.FilePath) : IO Unit := do
  let first ← call url "timed" (json% {"x": 10})
  check (emitted first "delayed" == items (json% [10, 11]) &&
    emitted first "render" == items (json% ["#10", "#11"]) && wake first == 121000)
    "initial emissions and next wake-up"
  IO.FS.writeFile file (state first).compress
  let saved ← IO.ofExcept (Json.parse (← IO.FS.readFile file) |>.mapError IO.userError)
  let early ← call url "timed" (saved := saved) (time := 120999)
  check ((changed early).isEmpty && !mentions (field early "log") "producer step")
    "an early call does not evaluate the producer"
  let due ← call url "timed" (saved := state early) (time := 121000)
  check (emitted due "delayed" == #[12] && output due == toJson "#12" && wake due == .null)
    s!"the caller can resume persisted JSON at the requested time: {due.compress}"
  check (emitted (← call url "timed" (saved := saved) (time := 500000)) "delayed" == #[12])
    "a late invocation still emits the due value"

  let restarted ← call url "timed" (json% {"x": 20}) saved 2000
  check (emitted restarted "delayed" == #[20, 21] && wake restarted == 122000)
    "an input change restarts a producer"
  check ((changed (← call url "timed" (saved := state restarted) (time := 121000))).isEmpty)
    "an input restart cancels the old wake-up"
  let silent ← call url "silent" (json% {"x": 7})
  check (output silent == .null && wake silent == 121000 &&
    output (← call url "silent" (saved := state silent) (time := 121000)) == toJson "#7")
    "a scheduled producer can start without an emission"
  let both ← call url "twoProducers" (json% {"x": 5})
  let next ← call url "twoProducers" (saved := state both) (time := wake both)
  check (wake both == 61000 && emitted next "ticker" == #[1] &&
    (emitted next "delayed").isEmpty && wake next == 121000)
    "the earliest wake-up runs only the due producer"
  let tick ← call url "tick"
  let tickState := state tick
  let continuations := items (field tickState "continuations")
  let malformed := continuations[1]!.setObjVal! "value" (toJson "not a Nat")
  let invalidTick := tickState.setObjVal! "continuations" (.arr (continuations.set! 1 malformed))
  discard <| call url "tick" (saved := invalidTick) (time := wake tick) (status := 400)
  let diamond ← call url "producerDiamond" (json% {"x": 10})
  check (emitted diamond "add" == #[31, 34] &&
    output (← call url "producerDiamond" (saved := state diamond) (time := wake diamond)) == toJson "#37")
    "each producer emission propagates through the whole diamond"
  let invalid ← call url "badSchedule" (json% {"x": 1})
  check (mentions (field (nodes invalid)[1]! "error") "after now" &&
    field (nodes invalid)[2]! "skipped" == 1 && wake invalid == .null)
    "an invalid schedule becomes a local error"

  discard <| call url "timed" (saved := saved.setObjVal! "contract" (toJson "old-runtime")) (status := 400)
  let injected := (saved.setObjVal! "policy" policy).setObjVal! "_runtime" (json% {"SECRETS_PASSWORD": "fake"})
  let denied ← call url "timed" (saved := injected) (time := 121000)
    (permissions := json% {"effects": [], "domains": []})
  check (mentions (field (nodes denied)[1]! "error") "permission denied: Trace" && wake denied == .null)
    "a resumed producer needs fresh authority"

private def burstsAndScripts (url : String) : IO Unit := do
  let pending ← call url "bursty" (json% {"x": 600})
  check (wake pending == 1000 && !(items (field (state pending) "pending")).isEmpty)
    "a burst that exceeds the call budget requests immediate continuation"
  let mut reply := pending
  let mut values := emitted reply "burst"
  let mut rendered := emitted reply "render"
  for _ in [:10] do
    if wake reply == .null then break
    reply ← call url "bursty" (saved := state reply)
    values := values ++ emitted reply "burst"
    rendered := rendered ++ emitted reply "render"
  check (wake reply == .null && values == (List.range 600).toArray.map toJson &&
    rendered == (List.range 600).toArray.map (fun n => toJson s!"#{n}"))
    "continuation preserves every queued change in order"
  let cancelled ← call url "bursty" (json% {"x": 2}) (state pending)
  check (emitted cancelled "burst" == #[0, 1] && wake cancelled == .null)
    "new input cancels queued emissions"
  let pendingState := state pending
  let queue := items (field pendingState "pending")
  let bad := (items queue[0]!).set! 1 (toJson "not a Nat")
  discard <| call url "bursty" (saved := pendingState.setObjVal! "pending" (.arr (queue.set! 0 (.arr bad)))) (status := 400)

  let script ← call url "paced" (json% {"xs": [1, 2, 3, 4, 5, 6]})
  check (emitted script "paced" == #[1, 2] && wake script == 3000)
    "sequential scripts keep typed continuations at a wait"
  let mut script := script
  for (time, result) in [(3000, 7), (4000, 18), (5000, 118)] do
    script ← call url "paced" (saved := state script) (time := toJson (time : Nat))
    check (emitted script "paced" == #[toJson (result : Nat)]) s!"script resumes at {time}"
  check (wake script == .null) "the finite script terminates"
  let tick ← call url "every5s"
  let late ← call url "every5s" (saved := state tick) (time := 90000)
  check (emitted tick "every5s" == #[0] && wake tick == 6000 &&
    emitted late "every5s" == #[1] && wake late == 95000)
    "the repeating script schedules from the actual call time"
  check (emitted (← call url "wholeList" (json% {"xs": [1, 2, 3]})) "wholeList" == #[json% [1, 2, 3]])
    "yielding a list emits one value"
  let repeats ← call url "eachNow" (json% {"xs": [2, 2, 1, 2]})
  check (emitted repeats "eachNow" == #[2, 1, 2] &&
    (((field repeats "log").getStr?.toOption.getD "").splitOn "adding 2 and 10").length == 4)
    "each element propagates, while equal outputs are reported once"

private def observableCells (url : String) : IO Unit := do
  let empty ← call url "observableBind" (json% {"values": []})
  check (wake empty == .null && output empty == .null) "an empty Observable emits nothing"
  let first ← call url "observableBind" (json% {"values": [4, 4, 9]})
  check (emitted first "pairAfterDelay" == #[4] && wake first == 1050)
    "bind starts only the first subscription while it waits"
  let second ← call url "observableBind" (saved := state first) (time := wake first)
  let third ← call url "observableBind" (saved := state second) (time := wake second)
  let last ← call url "observableBind" (saved := state third) (time := wake third)
  check (emitted second "pairAfterDelay" == #[104, 4] &&
    emitted third "pairAfterDelay" == #[104, 9] &&
    emitted last "pairAfterDelay" == #[109] && wake last == .null)
    "every subscription, including a duplicate, finishes in FIFO order"
  check (mentions (field second "log") "subscribe 4" &&
    (((field second "log").getStr?.toOption.getD "").splitOn "subscribe 4").length == 2)
    "resumption does not rerun the effects of constructing the observable"
  let denied ← call url "observableBind" (json% {"values": [5]})
    (permissions := json% {"effects": [], "domains": []})
  check (mentions (field ((nodes denied).back?.getD .null) "error") "permission denied: Trace")
    "observable construction runs under the same effect ceiling"
  let initial ← call url "sampleWindows"
  check (wake initial == 2000 && output initial == .null) "periodic cells start with no emissions"
  let mut reply := initial
  let mut samples := #[]
  for tick in [1:21] do
    reply ← call url "sampleWindows" (saved := state reply) (time := wake reply)
    let sample := field ((nodes reply).find? (fun n => field n "function" == "samples") |>.getD .null) "output"
    samples := samples.push sample
    let batches := emitted reply "collect"
    if tick % 10 == 0 then
      check (samples.size == 10 && batches == #[.arr (#[toJson (tick / 10)] ++ samples)])
        "a tied counter includes the simultaneous sample and flushes the buffer"
      samples := #[]
    else
      check batches.isEmpty "a sample-only turn accumulates without emitting"
  IO.println "ok - compiled observable bind, tied clock turns and persisted sample windows"

/-- Check graph execution against a running Lun fixture with explicit call times. -/
def main : List String → IO Unit
  | [base, build, stateFile, observableFixture] => do
    let url := s!"{base}/v0/builds/{build}/graphs"
    inputsAndErrors url
    schedules url ⟨stateFile⟩
    burstsAndScripts url
    if observableFixture == "true" then observableCells url
    IO.println "ok - compiled graph steps, persisted JSON, scheduling, bursts and fresh authority"
  | _ => throw (IO.userError "usage: GraphSteps.lean BASE BUILD STATE_FILE OBSERVABLE_FIXTURE")
