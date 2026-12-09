/-
  Examples.Client — lun, end to end, from a client's side:
  `lake exe lun-example --repo URL --commit SHA [options]`.

  By default it builds the pricing project (`Examples/pricing`) and executes its
  `invoice` graph with caller-owned state. It updates one input at a time and
  prints what changed and which functions ran.

  ```
  lines ──► subtotal ──► discounted ──┬──► shipping ──┐
                                code ─┘ ├──► vat ─────┤
                             country ───┴─────────────┴──► total ──► euros
  ```

  Options:

  - `--lun URL` — lun's base URL (default `http://127.0.0.1:8080`);
  - `--token T` — lun's bearer token (default `$LUN_TOKEN`);
  - `--repo URL`, `--commit SHA` — the repository holding the project, and
    the commit (full hash) to build;
  - `--branch B` (default `main`), `--path P` (default `Examples/pricing` for
    the invoice, `Examples/guide/project` for the cookbook);
  - `--dot FILE` — also write the invoice graph after the country update as Graphviz
    (inputs as ellipses, functions as boxes, what the update changed filled).
  - `--cookbook DIR` — build and run the cookbook requests and scenarios in DIR;
    pass `--path` to select the cookbook's project within the repository.
  - `--phase cells|dag` — emit .cell packages, or build wiring against the
    matching existing packages and run the walkthrough (local builds).

  `Examples/run.sh` starts a local lun and runs both projects against local copies;
  against a deployed lun, point `--repo` at the pushed
  repository (`https://github.com/typednotes/lun`, path `Examples/pricing`).
-/
import Lean.Data.Json
import Linen.Network.HTTP.Simple

namespace Examples.Client

open Lean (FromJson Json toJson)
open Network.HTTP.Client (Request)
open Network.HTTP.Types

-- ── The request ─────────────────────────────────────────────────────────────

/-- The functions of the pricing project, under the names the graph uses. -/
def functions : Json := Json.arr <| #[
    ("subtotal", "List Pricing.Line → Eff [Trace.Trace] Nat"),
    ("discounted", "Nat → String → Eff [Trace.Trace, Error.Error String] Nat"),
    ("shipping", "Nat → String → Eff [Trace.Trace, Error.Error String] Nat"),
    ("vat", "Nat → String → Eff [Trace.Trace, Error.Error String] Nat"),
    ("total", "Nat → Nat → Nat → Eff [Trace.Trace] Nat"),
    ("euros", "Nat → Eff [] String")].map fun (name, signature) =>
  Json.mkObj [ ("name", toJson name), ("module", "Pricing.Invoice")
             , ("function", toJson s!"Pricing.{name}"), ("signature", toJson signature) ]

/-- The invoice graph: a program in linen's `Reactive` monad over the
    functions, each applying to observables. -/
def invoice : String := "do
  let lines ← input \"lines\" (List Pricing.Line)
  let code ← input \"code\" String
  let country ← input \"country\" String
  let sub ← subtotal lines
  let net ← discounted sub code
  let ship ← shipping net country
  let tax ← vat net country
  let due ← total net ship tax
  euros due"

/-- The pricing project's function and graph declarations. -/
def invoiceRequest : List (String × Json) :=
  [("functions", functions),
    ("graphs", Json.arr #[Json.mkObj [("name", "invoice"), ("program", toJson invoice)]])]

/-- A line of the invoice, as JSON. -/
def line (sku : String) (quantity unitPrice : Nat) : Json :=
  Json.mkObj [("sku", toJson sku), ("quantity", toJson quantity), ("unitPrice", toJson unitPrice)]

/-- The graph's initial inputs, then the updates, each with what it
    shows. -/
def start : Json := Json.mkObj
  [ ("lines", Json.arr #[line "notebook" 3 1200, line "pen" 10 250])
  , ("code", ""), ("country", "FR") ]

def updates : List (String × Json) :=
  [ ("ship to Germany instead", Json.mkObj [("country", "DE")])
  , ("a code that does not exist", Json.mkObj [("code", "SUMMER")])
  , ("a real one", Json.mkObj [("code", "VIP")])
  , ("the same country again: nothing to do", Json.mkObj [("country", "DE")])
  , ("a bigger order: free shipping", Json.mkObj
      [("lines", Json.arr #[line "notebook" 3 1200, line "pen" 10 250, line "lamp" 1 8900])]) ]

-- ── HTTP ────────────────────────────────────────────────────────────────────

/-- Where lun is, and how to talk to it. -/
structure Lun where
  base : String
  token : Option String

/-- Call lun: the status and the JSON body. -/
def Lun.call (l : Lun) (method : StdMethod) (path : String) (body : Option Json := none) :
    IO (Nat × Json) := do
  let req ← Network.HTTP.Simple.parseUrl! (l.base ++ path)
  let auth := (l.token.map fun t => [(Data.CI.mk' "Authorization", s!"Bearer {t}")]).getD []
  let req : Request := { req with
    method := .standard method
    headers := (Data.CI.mk' "Content-Type", "application/json") :: auth
    body := body.map (·.compress.toUTF8)
    timeoutMillis := 600000 }
  let resp ← Network.HTTP.Simple.httpBS req
  let text := (String.fromUTF8? resp.body).getD ""
  match Json.parse text with
  | .ok j => pure (resp.statusCode.statusCode, j)
  | .error _ => throw (IO.userError s!"lun answered {resp.statusCode.statusCode}: {text}")

/-- A call that must answer one of `ok`. -/
def Lun.expect (l : Lun) (ok : List Nat) (method : StdMethod) (path : String)
    (body : Option Json := none) : IO Json := do
  let (status, j) ← l.call method path body
  unless ok.contains status do
    throw (IO.userError s!"{path}: {status} {(j.getObjValAs? String "error").toOption.getD j.compress}")
  pure j

/-- Submit a build and wait until it is ready, reporting compilation diagnostics on failure. -/
def Lun.build (l : Lun) (source : Json) (declarations : List (String × Json)) : IO String := do
  IO.println s!"building {source.compress}…"
  let mut status ← l.expect [200, 202] .POST "/v0/builds"
    (Json.mkObj (("source", source) :: declarations))
  let id ← IO.ofExcept (status.getObjValAs? String "id")
  repeat
    match (← IO.ofExcept (status.getObjValAs? String "state")) with
    | "ready" =>
      IO.println s!"ready: build {id.take 12}…\n"
      if declarations.lookup "phase" == some (Json.str "cells") then
        let files ← IO.ofExcept (status.getObjValAs? (List Json) "cells")
        if let some first := files.head? then
          let path ← IO.ofExcept (first.getObjValAs? String "directory")
          if let some dir := System.FilePath.parent ⟨path⟩ then IO.println s!"Cell files: {dir}"
        for cell in files do
          IO.println (← IO.ofExcept (cell.getObjValAs? String "directory"))
      if let .ok cellBuild := status.getObjValAs? String "cellBuild" then
        IO.println s!"using Cell build {cellBuild}"
      return id
    | "failed" => throw (IO.userError s!"the build failed: {status.pretty}")
    | _ =>
      IO.sleep 1000
      status ← l.expect [200] .GET s!"/v0/builds/{id}"

/-- Grant the effects needed for this graph call and bind it to the example identity. -/
def execution (effects : List String) (graph : String) : List (String × Json) :=
  [("policy", Json.mkObj [("effects", toJson effects), ("domains", Json.arr #[])]),
   ("binding", Json.mkObj [("org_id", "example-org"), ("user_id", "example-user"),
     ("graph_id", toJson graph)])]

/-- Call a graph with fresh authority and, for follow-ups, the caller's saved state. -/
def Lun.graph (l : Lun) (id name : String) (effects : List String)
    (fields : List (String × Json)) : IO Json :=
  l.expect [200] .POST s!"/v0/builds/{id}/graphs/{name}"
    (Json.mkObj (fields ++ execution effects name))

/-- In the Cell phase, submit only function declarations and stop at publication. -/
private def buildExample (lun : Lun) (source : Json) (declarations : List (String × Json))
    (phase : Option String) : IO (Option String) := do
  let declarations := if phase == some "cells" then declarations.filter (·.1 != "graphs") else declarations
  let fields := (phase.toList.map fun phase => ("phase", toJson phase)) ++ declarations
  let id ← lun.build source fields
  return if phase == some "cells" then none else some id

-- ── Printing ────────────────────────────────────────────────────────────────

/-- A node's name: its input's, or its function's. -/
def nodeName (n : Json) : String :=
  match n.getObjValAs? String "input", n.getObjValAs? String "function" with
  | .ok i, _ => i
  | _, .ok f => f
  | _, _ => "?"

/-- A node's outcome, briefly. -/
def outcome (nodes : Array Json) (n : Json) : String :=
  match n.getObjVal? "output", n.getObjValAs? String "error", n.getObjValAs? Nat "skipped" with
  | .ok v, _, _ => match v with
    | .arr xs => s!"{xs.size} lines"
    | v => v.compress
  | _, .ok e, _ => s!"error: {e}"
  | _, _, .ok j => s!"skipped ({(nodes[j]?.map nodeName).getD "?"} has no value)"
  | _, _, _ => "—"

/-- Print nodes, one per line. -/
def printNodes (nodes : Array Json) (shown : Array Json) : IO Unit := do
  if shown.isEmpty then IO.println "    (nothing changed)"
  for n in shown do
    IO.println s!"    {(nodeName n).pushn ' ' (12 - (nodeName n).length)}{outcome nodes n}"

/-- The functions that ran, from their traces (`name: …`). -/
def ran (answer : Json) : List String :=
  let log := (answer.getObjValAs? String "log").toOption.getD ""
  ((log.splitOn "\n").filterMap fun l => (l.splitOn ":").head?.map (·.trimAscii.toString)
    |>.filter (!·.isEmpty)).eraseDups

-- ── Graphviz ────────────────────────────────────────────────────────────────

/-- Lines as a DOT double-quoted string (`\n` between them). -/
def dotString (lines : List String) : String :=
  let esc (s : String) := (s.replace "\\" "\\\\").replace "\"" "\\\""
  "\"" ++ "\\n".intercalate (lines.map esc) ++ "\""

/-- The graph as Graphviz, titled `title`: every node with its outcome, the
    ids in `changed` filled. -/
def dot (title : String) (nodes : Array Json) (changed : List Nat) : String :=
  let decl (n : Json) : String :=
    let id := (n.getObjValAs? Nat "id").toOption.getD 0
    let isInput := (n.getObjVal? "input").toOption.isSome
    let fill := if changed.contains id then "#f5c451" else if isInput then "#e8e4f7" else "#ffffff"
    s!"  n{id} [label={dotString [nodeName n, outcome nodes n]}, shape={if isInput then "ellipse" else "box"}, fillcolor=\"{fill}\"];"
  let edges (n : Json) : List String :=
    let id := (n.getObjValAs? Nat "id").toOption.getD 0
    ((n.getObjValAs? (List Nat) "args").toOption.getD []).map fun a => s!"  n{a} -> n{id};"
  "\n".intercalate <|
    [ "digraph invoice {", "  rankdir=LR;", s!"  label={dotString [title]}; labelloc=b;"
    , "  fontname=\"Helvetica\"; fontsize=12; fontcolor=\"#3b2f7a\"; bgcolor=\"white\"; pad=0.3;"
    , "  node [style=\"rounded,filled\", fontname=\"Helvetica\", color=\"#3b2f7a\", fontcolor=\"#1e1840\"];"
    , "  edge [color=\"#3b2f7a\"];" ] ++
    nodes.toList.map decl ++ nodes.toList.flatMap edges ++ ["}", ""]

-- ── Invoice walkthrough ─────────────────────────────────────────────────────

/-- Run the invoice walkthrough and optionally write its country-update graph as DOT. -/
def runInvoice (lun : Lun) (source : Json) (dotFile phase : Option String) : IO Unit := do
  let some id ← buildExample lun source invoiceRequest phase | return
  let effects := ["Trace", "Error"]
  -- Initialize the graph and retain its returned state in the caller.
  let s ← lun.graph id "invoice" effects [("inputs", start)]
  let mut state := (s.getObjVal? "state").toOption.getD Json.null
  let mut nodes := (s.getObjValAs? (Array Json) "nodes").toOption.getD #[]
  IO.println s!"▸ start {start.compress}"
  printNodes nodes (nodes.filter fun n => (n.getObjVal? "function").toOption.isSome)
  IO.println s!"    ran: {", ".intercalate (ran s)}\n"

  -- Update inputs, one change at a time: only what changed comes back.
  for (what, inputs) in updates do
    let u ← lun.graph id "invoice" effects [("state", state), ("inputs", inputs)]
    state := (u.getObjVal? "state").toOption.getD state
    nodes := (u.getObjValAs? (Array Json) "nodes").toOption.getD nodes
    let changed := (u.getObjValAs? (Array Json) "changed").toOption.getD #[]
    IO.println s!"▸ {what}: {inputs.compress}"
    printNodes nodes changed
    let r := ran u
    IO.println s!"    ran: {if r.isEmpty then "nothing" else ", ".intercalate r}\n"
    if let some file := dotFile then
      if what.startsWith "ship to Germany" then
        let changedIds := changed.toList.filterMap fun n => (n.getObjValAs? Nat "id").toOption
        IO.FS.writeFile file (dot s!"after {inputs.compress}: what changed is filled" nodes changedIds)

  IO.println "graph execution complete"

-- ── Cookbook walkthroughs ───────────────────────────────────────────────────

/-- Read a cookbook JSON file and attribute decoding errors to the file. -/
private def readJson (file : System.FilePath) : IO Json := do
  let text ← IO.FS.readFile file
  IO.ofExcept ((Json.parse text).mapError fun error => s!"{file}: {error}")

/-- The first graph inputs, explicit input edits, and a bound on virtual wake-ups. -/
private structure GraphScenario where
  inputs : Option Json
  updates : Option (List Json)
  wakeups : Option Nat
  effects : Option (List String)
  deriving FromJson

/-- Print events and the requested wake-up without dumping the saved state. -/
private def showStep (now : Nat) (reply : Json) : IO Unit := do
  let changed ← IO.ofExcept (reply.getObjValAs? (Array Json) "changed")
  let next ← IO.ofExcept (reply.getObjVal? "nextCallAt")
  IO.println s!"    now={now}, nextCallAt={next.compress}"
  for node in changed do
    let result := (node.getObjVal? "output").toOption.orElse fun _ =>
      (node.getObjVal? "error").toOption.map fun error => Json.mkObj [("error", error)]
    IO.println s!"    {nodeName node}: {(result.getD (Json.str "skipped")).compress}"
  for line in (reply.getObjValAs? String "log").toOption.getD "" |>.splitOn "\n" do
    unless line.isEmpty do IO.println s!"    trace: {line}"

/-- Execute one cookbook graph, feeding its state back on each edit or due wake-up. -/
private def runGraphScenario (lun : Lun) (id name : String) (scenario : GraphScenario) : IO Unit := do
  let mut now := 1000
  let initialInputs := scenario.inputs.getD (Json.mkObj [])
  let effects := scenario.effects.getD []
  IO.println s!"▸ {name}: {initialInputs.compress}"
  let mut reply ← lun.graph id name effects [("inputs", initialInputs), ("now", toJson now)]
  showStep now reply
  for inputs in scenario.updates.getD [] do
    now := now + 1
    let state ← IO.ofExcept (reply.getObjVal? "state")
    reply ← lun.graph id name effects [("state", state), ("inputs", inputs), ("now", toJson now)]
    showStep now reply
  for _ in [:scenario.wakeups.getD 0] do
    let some due ← IO.ofExcept (reply.getObjValAs? (Option Nat) "nextCallAt") | break
    let state ← IO.ofExcept (reply.getObjVal? "state")
    reply ← lun.graph id name effects [("state", state), ("now", toJson due)]
    showStep due reply

/-- Build the guide project once and run its function calls and every declared graph. -/
def runCookbook (lun : Lun) (source : Json) (dir : System.FilePath) (phase : Option String) : IO Unit := do
  let requests ← ["build.json", "producers.json", "observables.json"].mapM fun file =>
    readJson (dir / (⟨file⟩ : System.FilePath))
  let functions ← IO.ofExcept (requests.mapM (·.getObjValAs? (List Json) "functions"))
  let graphs ← IO.ofExcept (requests.mapM (·.getObjValAs? (List Json) "graphs"))
  let some id ← buildExample lun source
    [("functions", toJson functions.flatten), ("graphs", toJson graphs.flatten)] phase | return
  let scenarios ← readJson (dir / "scenarios.json")
  let calls ← IO.ofExcept (scenarios.getObjValAs? (List Json) "functions")
  for call in calls do
    let name ← IO.ofExcept (call.getObjValAs? String "name")
    let body ← IO.ofExcept (call.getObjVal? "body")
    let reply ← lun.expect [200] .POST s!"/v0/builds/{id}/functions/{name}" body
    IO.println s!"▸ {name}: {reply.compress}"
  let graphScenarios ← IO.ofExcept (scenarios.getObjVal? "graphs")
  for graph in graphs.flatten do
    let name ← IO.ofExcept (graph.getObjValAs? String "name")
    let scenario ← IO.ofExcept (graphScenarios.getObjValAs? GraphScenario name)
    runGraphScenario lun id name scenario

-- ── Main ────────────────────────────────────────────────────────────────────

/-- The value of `--flag`, if given. -/
def flag (args : List String) (name : String) : Option String :=
  match args.dropWhile (· != name) with
  | _ :: v :: _ => some v
  | _ => none

/-- Select the invoice or cookbook walkthrough against a running Lun server. -/
def main (args : List String) : IO UInt32 := do
  let some repo := flag args "--repo" | IO.eprintln "--repo URL is required"; return 2
  let some commit := flag args "--commit" | IO.eprintln "--commit SHA is required"; return 2
  let token ← match flag args "--token" with
    | some t => pure (some t)
    | none => IO.getEnv "LUN_TOKEN"
  let lun : Lun := { base := (flag args "--lun").getD "http://127.0.0.1:8080", token }
  let branch := (flag args "--branch").getD "main"
  let cookbook := flag args "--cookbook"
  let phase := flag args "--phase"
  unless phase.isNone || phase == some "cells" || phase == some "dag" do
    IO.eprintln "--phase must be cells or dag"
    return 2
  let defaultPath := if cookbook.isSome then "Examples/guide/project" else "Examples/pricing"
  let source := Json.mkObj [("url", toJson repo), ("commit", toJson commit),
    ("branch", toJson branch), ("path", toJson ((flag args "--path").getD defaultPath))]
  match cookbook with
  | some dir => runCookbook lun source ⟨dir⟩ phase
  | none => runInvoice lun source (flag args "--dot") phase
  return 0

end Examples.Client

def main (args : List String) : IO UInt32 := Examples.Client.main args
