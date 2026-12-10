/-
  Lun.Build — builds: their ids, their lifecycle, and calling into them

  A build turns a `BuildSpec` into a checked, compiled driver:

  1. **fetch** the project at the commit (`Lun.Fetch`);
  2. **check** it may be built: a `lakefile`, a `lean-toolchain` and a
     committed `lake-manifest.json` that depends on linen only
     (`Lun.Manifest`);
  3. **generate** the driver around it (`Lun.Driver`), seeding linen's
     build from the package cache when the locked revision is there;
  4. **build** it with `lake build`: this type-checks every function against its
     declared signature, every graph against the functions, and compiles the
     `lun-driver` executable; every message is attributed to the function, graph
     or project it concerns (`Lun.Diagnostics`);
  5. **describe** it (`lun-driver describe`): the functions and each graph's
     structure, recorded in the status.

  Staged local builds separate these responsibilities: the Cell build signs
  archives, and DAG builds compile wiring against that build's checked Lean
  artifacts and package pins.

  Everything about a build lives under `{workdir}/builds/{id}/`: `status.json`
  (the single source of truth, rewritten atomically at every step),
  `spec.json` (the request without credentials), `build.log`, `src/` and
  `driver/`. Statuses survive a restart; a build a restart interrupted is
  marked failed on startup and is rebuilt when requested again.

  **Ids.** A build's id is the SHA-256 of a salt, the org the credentials
  belong to (or `public`) and the canonical request. The same request from the
  same org is the same build, so asking again returns it instead of
  rebuilding; the salt (`LUN_ID_SALT`, random per process if unset) makes ids
  unguessable from the request alone.

  **One build at a time.** Builds run on their own thread; fetching and
  checking start at once (a warrant expires within minutes), generating and
  compiling are serialised by a mutex: `lake` already uses every core, and
  linen's first build is heavy.
-/
import Lean.Data.Json
import Linen.Crypto.SHA256
import Linen.Crypto.SecureRandom
import Linen.Data.Hex
import Std.Sync.Mutex
import Lun.Spec
import Lun.Driver
import Lun.Manifest
import Lun.Diagnostics
import Linen.System.Process
import Lun.Fetch
import Lun.Local
import Lun.WorkerCache
import Lun.PortableGraph

namespace Lun

open Lean (Json ToJson toJson)
open System (FilePath)

-- ── Configuration ───────────────────────────────────────────────────────────

/-- lun's configuration (see `Main.lean` for the environment variables). -/
structure Config where
  workdir : FilePath
  liaisonUrl : Option String := none
  /-- A bearer token every request must carry, if set. -/
  token : Option String := none
  buildTimeoutMs : Nat := 3600 * 1000
  fetchTimeoutMs : Nat := 600 * 1000
  callTimeoutMs : Nat := 60 * 1000
  workerCapacity : WorkerCache.Capacity := WorkerCache.defaultCapacity
  /-- Pre-built packages: `{cache}/linen/{rev}` is a linen checkout, built,
      at commit `rev`. -/
  packageCache : Option FilePath := none
  /-- Local development: folders, `file://` repositories and path dependencies. -/
  allowLocal : Bool := false
  /-- Local contract tests can consume an unpublished broker SDK checkout. -/
  liaisonSdkPath : Option FilePath := none
  /-- Signing keys for builds that produce Cells. Selected by the operator. -/
  cellCompiler : Option Cell.Compiler := none
  /-- Public keyring for a server that only consumes existing Cells. -/
  cellKeyring : Option FilePath := none
  /-- Read-only operator registry of precompiled Linen graph plans. -/
  portableGraphs : Option PortableGraph.Config := none
  salt : String

/-- Build and driver processes do not inherit service credentials. Runtime
    receives only its server-owned private stdin context after compilation. -/
def credentialFreeEnv : Array (String × Option String) :=
  #["SECRETS_USERNAME", "SECRETS_PASSWORD", "SECRETS_TOKEN", "LUN_TOKEN", "LUN_WARRANT_KEY",
    "COMPUTE_DB_URL", "DATABASE_URL", "GNUPGHOME", "GPG_AGENT_INFO",
    "LUN_CELL_SIGNING_HOME", "LUN_CELL_SIGNING_KEY", "LUN_CELL_KEYRING"].map fun name => (name, none)

/-- Private service configuration travels in each request, never in a warm
    worker's inherited environment or in caller-persisted graph state. -/
def runtimeEnvironmentNames : Array String :=
  #["SECRETS_HOST", "SECRETS_PORT", "SECRETS_INSECURE", "SECRETS_USERNAME",
    "SECRETS_PASSWORD", "SECRETS_TOKEN", "LUN_TEMP_ROOT"]

def driverEnv : Array (String × Option String) :=
  credentialFreeEnv ++ runtimeEnvironmentNames.map fun name => (name, none)

-- ── Statuses ────────────────────────────────────────────────────────────────

/-- Where a build is in its lifecycle. -/
inductive State where
  | queued | fetching | building | ready | failed
  deriving DecidableEq, Repr

def State.toString : State → String
  | .queued => "queued" | .fetching => "fetching" | .building => "building"
  | .ready => "ready" | .failed => "failed"

def State.ofString? : String → Option State
  | "queued" => some .queued | "fetching" => some .fetching | "building" => some .building
  | "ready" => some .ready | "failed" => some .failed | _ => none

/-- Still in progress. -/
def State.running (s : State) : Bool := s == .queued || s == .fetching || s == .building

/-- A build's status, as `GET /v0/builds/{id}` returns it. -/
structure Status where
  id : String
  state : State
  source : Json
  error : Option String := none
  diagnostics : Array Json := #[]
  /-- `lun-driver describe`'s answer, once ready: `{"functions": …, "graphs": …}`. -/
  description : Option Json := none

instance : ToJson Status where
  toJson s := Json.mkObj <|
    [ ("id", toJson s.id), ("state", toJson s.state.toString), ("source", s.source)
    , ("diagnostics", Json.arr s.diagnostics) ] ++
    (s.error.map fun e => [("error", toJson e)]).getD [] ++
    (match s.description with
     | some d => [("functions", (d.getObjVal? "functions").toOption.getD (Json.arr #[])),
                  ("graphs", (d.getObjVal? "graphs").toOption.getD (Json.arr #[])),
                  ("runtimeContract", (d.getObjVal? "runtimeContract").toOption.getD Json.null),
                  ("cells", (d.getObjVal? "cells").toOption.getD (Json.arr #[]))] ++
                  ((d.getObjVal? "cellBuild").toOption.map (fun v => [("cellBuild", v)])).getD []
     | none => [])

/-- Read a status back from its JSON. -/
def Status.ofJson (j : Json) : Except String Status := do
  let id ← j.getObjValAs? String "id"
  let some state := State.ofString? (← j.getObjValAs? String "state") | throw "unknown state"
  let source ← j.getObjVal? "source"
  let error := (j.getObjValAs? String "error").toOption
  let diagnostics := (j.getObjValAs? (Array Json) "diagnostics").toOption.getD #[]
  let description := match j.getObjVal? "functions", j.getObjVal? "graphs" with
    | .ok c, .ok d => some (Json.mkObj ([("functions", c), ("graphs", d),
        ("cells", (j.getObjVal? "cells").toOption.getD (Json.arr #[]))] ++
         (((j.getObjValAs? String "runtimeContract").toOption.map fun version => [("runtimeContract", Json.str version)]).getD []) ++
         ((j.getObjVal? "cellBuild").toOption.map (fun v => [("cellBuild", v)])).getD []))
    | _, _ => none
  return { id, state, source, error, diagnostics, description }

-- ── Paths ───────────────────────────────────────────────────────────────────

def buildDir (cfg : Config) (id : String) : FilePath := cfg.workdir / "builds" / id
def statusFile (cfg : Config) (id : String) : FilePath := buildDir cfg id / "status.json"
def logFile (cfg : Config) (id : String) : FilePath := buildDir cfg id / "build.log"
def srcDir (cfg : Config) (id : String) : FilePath := buildDir cfg id / "src"
def driverDir (cfg : Config) (id : String) : FilePath := buildDir cfg id / "driver"
def driverExe (cfg : Config) (id : String) : FilePath :=
  driverDir cfg id / ".lake" / "build" / "bin" / "lun-driver"

/-- A build id: 64 lowercase hex digits. -/
def validId (id : String) : Bool := id.length == 64 && id.all fun c => c.isDigit || ('a' ≤ c && c ≤ 'f')

/-- The id of a request (see the module documentation). -/
def buildId (cfg : Config) (spec : BuildSpec) : IO String := do
  let scope := (spec.source.credentials.map (·.warrant.orgId.value)).getD "public"
  let input := s!"{cfg.salt}\n{scope}\n{spec.canonical.compress}"
  return Data.Hex.encode (← Crypto.SHA256.digest input.toUTF8)

/-- Write a status atomically (write, then rename). -/
def writeStatus (cfg : Config) (s : Status) : IO Unit := do
  let file := statusFile cfg s.id
  let tmp := file.withExtension "json.tmp"
  IO.FS.writeFile tmp (toJson s).pretty
  IO.FS.rename tmp file

/-- A build's status, if it exists. -/
def readStatus (cfg : Config) (id : String) : IO (Option Status) := do
  let file := statusFile cfg id
  unless ← file.pathExists do return none
  match Json.parse (← IO.FS.readFile file) >>= Status.ofJson with
  | .ok s => return some s
  | .error _ => return none

private def appendLog (cfg : Config) (id : String) (text : String) : IO Unit := do
  let h ← IO.FS.Handle.mk (logFile cfg id) .append
  h.putStr text
  h.putStr "\n"

-- ── Diagnostics ─────────────────────────────────────────────────────────────

/-- A diagnostic as a status reports it, with what it is about. -/
def diagnosticJson (spec : BuildSpec) (d : Diagnostics.Diagnostic) : Json :=
  let (scope, name, d) : String × Option String × Diagnostics.Diagnostic := match Diagnostics.scope d with
    | .function i => ("function", (spec.functions[i]?.map (·.name)), d)
    | .graph j => ("graph", (spec.graphs[j]?.map (·.name)),
        match spec.graphs[j]? with
        | some dg => Diagnostics.inProgram d (Driver.graphProgramStart spec.opens dg)
        | none => d)
    | .project => ("project", none, d)
    | .driver => ("driver", none, d)
    | .build => ("build", none, d)
  let base := match toJson d with
    | .obj kvs => kvs.toList
    | _ => []
  Json.mkObj <| [("scope", toJson scope)] ++ (name.map fun n => [("name", toJson n)]).getD [] ++
    base ++ ((Diagnostics.linenTooOldHint d).map fun h => [("hint", toJson h)]).getD []

/-- The diagnostics worth reporting: every error, and warnings about functions
    and graphs (not the project's or linen's own warnings). -/
def reportable (d : Diagnostics.Diagnostic) : Bool :=
  d.severity == "error" || match Diagnostics.scope d with
    | .function _ | .graph _ => true
    | _ => false

-- ── The builder ─────────────────────────────────────────────────────────────

/-- Running builds, and the lock that serialises them. -/
structure Builder where
  cfg : Config
  running : IO.Ref (List String)
  lock : Std.Mutex Unit
  workers : WorkerCache.Cache
  localLock : Std.Mutex Unit

def Builder.new (cfg : Config) : IO Builder := do
  IO.FS.createDirAll (cfg.workdir / "builds")
  return { cfg, running := ← IO.mkRef [], lock := ← Std.Mutex.new ()
           localLock := ← Std.Mutex.new ()
           workers := ← WorkerCache.Cache.new cfg.workdir cfg.workerCapacity }

/-- Mark builds a restart interrupted as failed. -/
def Builder.recover (b : Builder) : IO Unit := do
  for entry in ← (b.cfg.workdir / "builds").readDir do
    if let some s ← readStatus b.cfg entry.fileName then
      if s.state.running then
        writeStatus b.cfg { s with state := .failed, error := some "interrupted by a restart" }

/-- Seed the driver's copy of linen from the package cache, when the project
    is locked to a revision the cache has built. -/
private def seedCache (b : Builder) (id : String) (m : Manifest.Manifest) : IO Unit := do
  let some cache := b.cfg.packageCache | return
  let some rev := Manifest.linenRev? m | return
  let cached := cache / "linen" / rev
  unless ← cached.pathExists do return
  let dest := driverDir b.cfg id / ".lake" / "packages"
  IO.FS.createDirAll dest
  let r ← System.Process.run "cp" #["-R", cached.toString, (dest / "linen").toString] b.cfg.fetchTimeoutMs
  appendLog b.cfg id s!"seeded linen {rev} from the package cache: {if r.ok then "ok" else r.describe "cp"}"

/-- What fetching and checking produce: the project, ready to build. -/
private structure Prepared where
  project : FilePath
  manifest : Manifest.Manifest
  toolchain : String

/-- Steps 1–2, fetch and check. Not under the build lock: a warrant is
    short-lived (the app mints them for 300 s), so a queued build fetches with
    it right away rather than after the builds ahead of it. -/
private def Builder.prepare (b : Builder) (spec : BuildSpec) (status : Status) : IO Prepared := do
  let cfg := b.cfg
  let id := status.id
  if spec.signsCells then
    let some compiler := cfg.cellCompiler
      | throw (IO.userError "DAG builds require LUN_CELL_SIGNING_KEY, LUN_CELL_SIGNING_HOME and LUN_CELL_KEYRING")
    compiler.check
  writeStatus cfg { status with state := .fetching }
  let src := srcDir cfg id
  if ← src.pathExists then IO.FS.removeDirAll src
  Fetch.fetch { liaisonUrl := cfg.liaisonUrl, timeoutMs := cfg.fetchTimeoutMs } spec.source src
  appendLog cfg id s!"fetched {spec.source.repo.cloneUrl} at {spec.source.commit}"
  let project := if spec.source.path.isEmpty then src else src / spec.source.path
  unless (← (project / "lakefile.lean").pathExists) || (← (project / "lakefile.toml").pathExists) do
    throw (IO.userError s!"no lakefile.lean or lakefile.toml in '{spec.source.path}'")
  let toolchainFile := project / "lean-toolchain"
  unless ← toolchainFile.pathExists do throw (IO.userError "the project has no lean-toolchain")
  let manifestFile := project / "lake-manifest.json"
  unless ← manifestFile.pathExists do
    throw (IO.userError "the project has no committed lake-manifest.json")
  let manifest ← IO.ofExcept (Manifest.parse (← IO.FS.readFile manifestFile) |>.mapError IO.userError)
  IO.ofExcept (Manifest.check manifest cfg.allowLocal |>.mapError IO.userError)
  let toolchain ← IO.FS.readFile toolchainFile
  if spec.signsCells then
    let expected := "leanprover/lean4:v" ++ Lean.versionString
    unless toolchain.trimAscii.toString == expected do
      throw (IO.userError s!"native DAG cells require compiler toolchain {expected}; update the project's lean-toolchain")
  writeStatus cfg { status with state := .queued }
  return { project, manifest, toolchain }

/-- Native link flags shared by Cell workers and DAG drivers. -/
private def linkArgs : IO (List String) := do
  let pq ← System.Process.run "pkg-config" #["--libs", "libpq"] 30000 (env := credentialFreeEnv)
  unless pq.ok do throw (IO.userError "driver requires libpq development files (pkg-config --libs libpq)")
  let flags := (pq.stdout.trimAscii.toString.splitOn " ").filter (!·.isEmpty)
  -- A Linux -L<multiarch> shadows Lean's bundled glibc startup libraries.
  -- Name libpq outright, as Linen's executable-safe native recipe does.
  if System.Platform.isOSX then
    -- Driver modules loaded by dlopen can call this Lean runtime symbol.
    pure (flags ++ ["-Wl,-u,_lean_notify_assert"])
  else do
    let directory ← System.Process.run "pkg-config" #["--variable=libdir", "libpq"] 30000 (env := credentialFreeEnv)
    unless directory.ok && !directory.stdout.trimAscii.isEmpty do throw (IO.userError "cannot locate libpq for the driver link")
    let library : FilePath := (FilePath.mk directory.stdout.trimAscii.toString) / "libpq.so"
    unless ← library.pathExists do throw (IO.userError "libpq shared library is unavailable for the driver link")
    -- Lean's static ELF symbol table can exceed the native-cell byte budget.
    -- Strip non-runtime symbols during linking; the dynamic symbol table and
    -- loader metadata are retained. The linker flag is part of the build key.
    pure ("-Wl,--strip-all" :: (flags.filter (!·.startsWith "-L")).map
      (fun flag => if flag == "-lpq" then library.toString else flag))
private def writeDriver (driver : FilePath) (files : List (String × String)) : IO Unit := do
  if ← driver.pathExists then IO.FS.removeDirAll driver
  for (path, contents) in files do
    let file := driver / path
    if let some dir := file.parent then IO.FS.createDirAll dir
    IO.FS.writeFile file contents
private def buildDriver (cfg : Config) (spec : BuildSpec) (status : Status) :
    IO (Option (Json × Array Json)) := do
  let id := status.id
  let r ← System.Process.run "lake" #["build", "--wfail"] cfg.buildTimeoutMs
    (cwd := driverDir cfg id) (env := System.Process.hermeticGit ++ credentialFreeEnv)
  appendLog cfg id r.stdout
  appendLog cfg id r.stderr
  unless r.ok do
    let diags := (Diagnostics.parse (r.stdout ++ "\n" ++ r.stderr)).filter reportable
    let error := match r.exitCode with
      | none => "the build timed out"
      | some _ => if diags.isEmpty then r.describe "lake build" else "the build failed"
    writeStatus cfg { status with
          state := .failed
          diagnostics := (diags.map (diagnosticJson spec)).toArray
          error := some error }
    return none
  let d ← System.Process.run (driverExe cfg id).toString #["describe"] cfg.callTimeoutMs (env := driverEnv)
  unless d.ok do throw (IO.userError (d.describe "lun-driver describe"))
  let description ← IO.ofExcept (Json.parse d.stdout |>.mapError IO.userError)
  let warnings := (Diagnostics.parse r.stdout).filter reportable
  return some (description, (warnings.map (diagnosticJson spec)).toArray)

private def Builder.ready (b : Builder) (status : Status) (description : Json)
    (diagnostics : Array Json) (bindings : List Cell.Binding) : IO Unit := do
  let description := description.setObjVal! "cells" (toJson bindings)
  let graphDescriptions ← IO.ofExcept ((description.getObjValAs? (List Json) "graphs").mapError IO.userError)
  let graphDescriptions ← graphDescriptions.mapM fun graph => do
    let nodes ← IO.ofExcept ((graph.getObjValAs? (List Json) "nodes").mapError IO.userError)
    let nodes := nodes.map fun node =>
      match (node.getObjValAs? String "function").toOption >>= fun name => bindings.find? (·.name == name) with
      | some binding => node.setObjVal! "cell" (toJson binding.pin)
      | none => node
    return graph.setObjVal! "nodes" (toJson nodes)
  let description := description.setObjVal! "graphs" (toJson graphDescriptions)
  discard <| b.workers.preload status.id (driverExe b.cfg status.id).toString driverEnv b.cfg.callTimeoutMs
  writeStatus b.cfg { status with state := .ready, description := some description, diagnostics }

private def resolvedDependencies (driver : FilePath) : IO (List (String × FilePath)) := do
  let lock ← IO.ofExcept ((Json.parse (← IO.FS.readFile (driver / "lake-manifest.json"))).mapError IO.userError)
  let packages ← IO.ofExcept ((lock.getObjValAs? (List Json) "packages").mapError IO.userError)
  packages.mapM fun package => do
    let name : String ← IO.ofExcept ((package.getObjValAs? String "name").mapError IO.userError)
    let root ← if (package.getObjValAs? String "type").toOption == some "path" then do
      let path ← IO.ofExcept ((package.getObjValAs? String "dir").mapError IO.userError)
      pure (driver / path)
      else pure (driver / ".lake" / "packages" / name)
    return (name, ← IO.FS.realPath root)

-- Linen signs using the process's GnuPG home. Set it only in the compiler's
-- packaging subprocess, never in the server or a generated driver.
private def packCell (compiler : Cell.Compiler) (binding : Cell.Binding) (archive : FilePath)
    (timeoutMs : Nat) : IO Unit := do
  let executable ← IO.appPath
  let home ← IO.FS.realPath compiler.home
  let result ← System.Process.run executable.toString
    #["--pack-cell-release", compiler.keyring.toString, compiler.fingerprint, archive.toString,
      binding.pin.digest.hex, binding.directory] timeoutMs
    (env := (credentialFreeEnv.filter (·.1 != "GNUPGHOME")).push ("GNUPGHOME", some home.toString))
  unless result.ok do throw (IO.userError (result.describe "packing signed Cell release"))

/-- Generate a source driver and sign its worker where requested. -/
private def Builder.compile (b : Builder) (spec : BuildSpec) (status : Status) (p : Prepared) : IO Unit := do
  let cfg := b.cfg
  let id := status.id
  writeStatus cfg { status with state := .building }
  let driver := driverDir cfg id
  let nativeLinkArgs ← linkArgs
  let files := Driver.files
    { spec, projectDir := ← IO.FS.realPath p.project, packageName := p.manifest.name
      toolchain := p.toolchain, liaisonSdkPath := cfg.liaisonSdkPath, nativeLinkArgs
      linenSource := p.manifest.packages.findSome? (fun package => if package.name == "linen" then some package.source else none) }
  writeDriver driver files
  seedCache b id p.manifest
  let some (description, diagnostics) ← buildDriver cfg spec status | return
  let bindings ← if !spec.signsCells then pure [] else do
    let some compiler := cfg.cellCompiler | throw (IO.userError "native cell compiler is not configured")
    let contracts ← (← IO.ofExcept ((description.getObjValAs? (List Json) "functions").mapError IO.userError)).mapM fun function => do
      let name ← IO.ofExcept ((function.getObjValAs? String "name").mapError IO.userError)
      let contract ← IO.ofExcept ((function.getObjValAs? Cell.Contract "contract").mapError IO.userError)
      pure (name, contract)
    let dependencies ← (← resolvedDependencies driver).mapM fun (name, root) => do
      return (name, (← Cell.hashTree root).hex)
    let inputs : System.Cell.BuildInputs := {
      sourceSha256 := ← Cell.hashTree p.project
      wrapperSha256 := ← Cell.hashTree driver
      dependenciesSha256 := ← System.Cell.Digest.ofBytes (toJson dependencies).compress.toUTF8
      linkSha256 := ← Cell.hashLinkInputs (driver / ".lake" / "build" / "bin" / "lun-driver.rsp") nativeLinkArgs }
    let cellsDir := buildDir cfg id / "cells"
    if ← cellsDir.pathExists then IO.FS.removeDirAll cellsDir
    let bindings ← compiler.package cellsDir (driverExe cfg id) contracts inputs spec.canonical
      (Json.mkObj [("auditVersion", Cell.auditVersion), ("runtimeContract", Driver.runtimeContract),
        ("functions", (spec.canonical.getObjVal? "functions").toOption.getD Json.null)])
    if spec.phase != .cells then pure bindings else
      bindings.mapM fun binding => do
        let archive := cellsDir / (binding.name ++ ".cell")
        packCell compiler binding archive cfg.buildTimeoutMs
        let selection := Json.mkObj [("location", toJson archive.toString),
          ("pin", toJson binding.pin), ("runtime", toJson (← binding.contract.runtime))]
        IO.FS.writeFile (cellsDir / (binding.name ++ ".selection.json")) selection.pretty
        return { binding with directory := archive.toString }
  b.ready status description diagnostics bindings

private def Config.verificationKeyring (cfg : Config) : Option FilePath :=
  (cfg.cellCompiler.map (·.keyring)).or cfg.cellKeyring

/-- Build wiring from a ready Cell build identified by this exact request's source
    and declarations. The staged driver never invokes the Cell compiler. -/
private def Builder.compileDag (b : Builder) (spec : BuildSpec) (status : Status) : IO Unit := do
  let cfg := b.cfg
  let cellId ← buildId cfg spec.cellSpec
  let missing := IO.userError "no matching ready Cell build; submit the same source and function declarations with phase 'cells' first"
  let some cells ← readStatus cfg cellId | throw missing
  let some description := cells.description | throw missing
  unless cells.state == .ready &&
    (description.getObjValAs? String "runtimeContract").toOption == some Driver.runtimeContract do
    throw missing
  let bindings ← IO.ofExcept ((description.getObjValAs? (List Cell.Binding) "cells").mapError IO.userError)
  unless bindings.map (·.name) == spec.functions.map (·.name) do throw missing
  let some keyring := cfg.verificationKeyring
    | throw (IO.userError "LUN_CELL_KEYRING is required for staged DAGs")
  for binding in bindings do
    discard <| binding.admit binding.contract keyring
  let cellDriver := driverDir cfg cellId
  let check ← System.Process.run "lake" #["--no-build", "build", "--wfail"] cfg.buildTimeoutMs
    (cwd := cellDriver) (env := System.Process.hermeticGit ++ credentialFreeEnv)
  unless check.ok do
    appendLog cfg status.id (check.stdout ++ "\n" ++ check.stderr)
    throw (IO.userError "the Cell build's checked Lean artifacts are missing or stale; build Cells in a new workspace")
  let toolchain ← IO.FS.readFile (cellDriver / "lean-toolchain")
  let dependencies ← resolvedDependencies cellDriver
  writeStatus cfg { status with state := .building }
  writeDriver (driverDir cfg status.id)
    (Driver.dagFiles spec (← IO.FS.realPath cellDriver) toolchain dependencies (← linkArgs))
  let some (description, diagnostics) ← buildDriver cfg spec status | return
  b.ready status (description.setObjVal! "cellBuild" (toJson cellId)) diagnostics bindings

/-- Record a failure in the status. -/
private def Builder.fail (b : Builder) (status : Status) (e : IO.Error) : IO Unit := do
  appendLog b.cfg status.id s!"failed: {e}"
  writeStatus b.cfg { status with state := .failed, error := some (toString e) }

/-- Compile, recording a failure in the status. -/
private def Builder.attempt (b : Builder) (spec : BuildSpec) (status : Status) (p : Prepared) :
    IO Unit := do
  try b.compile spec status p catch e => b.fail status e

/-- Run a build to completion: fetch at once, then compile one at a time. -/
private def Builder.run (b : Builder) (spec : BuildSpec) (status : Status) : IO Unit := do
  try
    if spec.phase == .dag then
      b.lock.atomically (m := IO) (monadLift
        (try b.compileDag spec status catch e => b.fail status e) : Std.AtomicT Unit IO Unit)
      return
    match ← (b.prepare spec status).toBaseIO with
    | .error e => b.fail status e
    | .ok p =>
      b.lock.atomically (m := IO) (monadLift (b.attempt spec status p) : Std.AtomicT Unit IO Unit)
  finally
    b.running.modify (·.erase status.id)

/-- Submit a request: the existing build if there is one (ready or in
    progress), otherwise a new one, started in the background. -/
def Builder.submit (b : Builder) (spec : BuildSpec) : IO Status := do
  let spec ← if spec.source.directory.isSome then do
    unless b.cfg.allowLocal do throw (IO.userError "folders are only accepted in local mode")
    let source ← b.localLock.atomically (m := IO)
      (monadLift (Local.snapshot spec.source b.cfg.workdir b.cfg.fetchTimeoutMs) : Std.AtomicT Unit IO Source)
    pure { spec with source }
    else pure spec
  let id ← buildId b.cfg spec
  let existing ← readStatus b.cfg id
  if (← b.running.get).contains id then
    if let some s := existing then return s
  if let some s := existing then
    if s.state == .ready &&
        (s.description.bind (fun d => (d.getObjValAs? String "runtimeContract").toOption)) == some Driver.runtimeContract then
      return s
  IO.FS.createDirAll (buildDir b.cfg id)
  IO.FS.writeFile (buildDir b.cfg id / "spec.json") spec.canonical.pretty
  let status : Status := { id, state := .queued, source := (spec.canonical.getObjVal? "source").toOption.getD Json.null }
  writeStatus b.cfg status
  b.running.modify (id :: ·)
  let _ ← IO.asTask (prio := .dedicated) (b.run spec status)
  return status

/-- Wait for a submitted build's terminal status (used by the CLI). -/
def Builder.wait (b : Builder) (id : String) : IO Status := do
  repeat
    let some status ← readStatus b.cfg id | throw (IO.userError "build status disappeared")
    unless status.state.running do return status
    IO.sleep 50

-- ── Calling a built driver ──────────────────────────────────────────────────

/-- What a call into a driver answered: an HTTP status and a JSON body. -/
structure Answer where
  status : Nat
  body : Json

private def errorAnswer (status : Nat) (msg : String) : Answer :=
  { status, body := Json.mkObj [("error", toJson msg)] }

/-- A ready artifact must attest the bounded runtime protocol before execution.
    Missing/old markers refuse cached legacy executables, not just new builds. -/
structure BoundedRuntime (status : Status) : Type where
  private mk ::
  current : (status.description.bind (fun d => (d.getObjValAs? String "runtimeContract").toOption)) = some Driver.runtimeContract

def BoundedRuntime.check? (status : Status) : Option (BoundedRuntime status) :=
  if h : (status.description.bind (fun d => (d.getObjValAs? String "runtimeContract").toOption)) = some Driver.runtimeContract then
    some ⟨h⟩ else none

/-- Call a function (`kind = "function"`) or a stateless graph step (`kind = "graph")
    of a ready build with a JSON request body. The driver's traces come
    back as `log`. -/
def Builder.call (b : Builder) (id kind name : String) (request : String) : IO Answer := do
  let some s ← readStatus b.cfg id | return errorAnswer 404 "no such build"
  unless s.state == .ready do
    return errorAnswer 409 s!"the build is {s.state.toString}, not ready"
  let some _bounded := BoundedRuntime.check? s
    | return errorAnswer 409 "this build uses an older runtime; rebuild it before executing"
  let listed := s.description.bind fun d =>
    (d.getObjValAs? (Array Json) (if kind == "function" then "functions" else "graphs")).toOption.map fun xs =>
      xs.any fun x => (x.getObjValAs? String "name").toOption == some name
  unless listed == some true do
    return errorAnswer 404 s!"the build has no {if kind == "function" then "function" else "graph"} named '{name}'"
  let req ← match parseRequestJson (if request.trimAscii.isEmpty then "{}" else request) with
    | .ok (.obj fields) => pure (Json.obj fields)
    | _ => return errorAnswer 400 "the request must be a JSON object"
  -- Private context is service-owned, replaces any caller-supplied value, and
  -- travels only over this child's stdin. It never enters a spec or graph state.
  let mut protectedFields : List (String × Json) := []
  for name in runtimeEnvironmentNames do
    if let some value ← IO.getEnv name then protectedFields := (name, Json.str value) :: protectedFields
  if let some keyring := b.cfg.verificationKeyring then
    protectedFields := ("LUN_CELL_KEYRING", toJson keyring.toString) :: protectedFields
  protectedFields := ("LUN_CELL_CALL_TIMEOUT_MS", toJson b.cfg.callTimeoutMs) :: protectedFields
  let cells := (s.description.bind fun d => (d.getObjVal? "cells").toOption).getD (Json.arr #[])
  let req := ((((req.setObjVal! "_runtime" (Json.mkObj protectedFields)).setObjVal! "_cells" cells).setObjVal! "liaisonUrl"
    (b.cfg.liaisonUrl.map Json.str |>.getD Json.null)).setObjVal! "_build" (Json.str id)).setObjVal! "_graph" (Json.str name)
  let framed ← match WorkerCache.Request.check id kind name req with
    | .ok r => pure r
    | .error e => return errorAnswer 400 e
  try
    let response ← b.workers.call framed (driverExe b.cfg id).toString
      driverEnv b.cfg.callTimeoutMs
    return {status := (response.getObjValAs? Nat "status").toOption.getD 502
            body := (response.getObjVal? "body").toOption.getD Json.null}
  catch e =>
    if (toString e).endsWith "worker request timed out" then
      return errorAnswer 504 s!"the {kind} did not answer within the time limit"
    return errorAnswer 502 s!"driver worker failed: {e}"

end Lun
