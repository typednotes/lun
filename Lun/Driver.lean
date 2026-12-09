/-
  Lun.Driver — the Lake package lun generates around a user project

  ```
  driver/
    lakefile.lean            requires the user project by path
    lean-toolchain           the user project's
    LunDriver/Runtime.lean  template/LunDriver/Runtime.lean, verbatim
    LunDriver/Functions/F<i>.lean  one module per function: `lun_function …`
    LunDriver/Functions.lean       the functions, as a list
    LunDriver/Graphs/G<j>.lean     one module per graph: `lun_graph …`
    LunDriver/Main.lean         the `lun-driver` executable
  ```

  One module per function and per graph is what lets lun attribute every error to
  the function or graph it belongs to (`Lun.Diagnostics`), and lets Lake check the
  functions independently.

  Generation is pure. Nothing from a request is spliced into a generated file
  as code: names are validated identifiers (and written `«quoted»`), and
  signatures and graph programs are embedded as raw string literals, which the
  runtime parses as exactly one term each.
-/
import Lun.Spec
import Lun.Manifest
import Lun.Cell

namespace Lun.Driver

/-- The runtime every driver shares, embedded in lun at compile time. -/
def runtimeSource : String := include_str "../template/LunDriver/Runtime.lean"

/-- The additional trusted runtime declarations for Observable projects. -/
private def observableSource : String := include_str "../template/LunDriver/Observable.lean"

/-- Native filesystem adapter linked into every generated driver. -/
def temporarySource : String := include_str "../template/LunDriver/temporary.c"

/-- Shared cell protocol/compiler code, compiled into Lun and its drivers. -/
def cellSource : String := include_str "Cell.lean"

/-- Cached drivers from before bounded execution must never receive calls. -/
def runtimeContract : String := "stateless-cells-v7"

/-- What a driver is generated from. -/
structure Input where
  spec : BuildSpec
  /-- The user project's directory (absolute). -/
  projectDir : System.FilePath
  /-- The user project's package name, as its manifest declares it. -/
  packageName : String
  /-- The user project's `lean-toolchain`. -/
  toolchain : String
  liaisonSdkPath : Option System.FilePath := none
  linenSource : Option Manifest.Source := none
  /-- Native driver bindings require libpq even when lun itself does not. -/
  nativeLinkArgs : List String := ["-lpq"]

-- ── Lean text ───────────────────────────────────────────────────────────────

/-- The longest run of `#` directly following a `"` in `s`. -/
def longestHashRun (s : String) : Nat :=
  let rec go : List Char → Bool → Nat → Nat → Nat
    | [], _, _, best => best
    | c :: cs, afterQuote, run, best =>
      if c == '"' then go cs true 0 best
      else if c == '#' && afterQuote then go cs true (run + 1) (max best (run + 1))
      else go cs false 0 best
  go s.toList false 0 0

/-- `s` as a Lean raw string literal, `r#…#"s"#…#`, with more `#`s than any
    `"#…#` run inside it, so nothing in `s` can close it. -/
def rawString (s : String) : String :=
  let hashes := "".pushn '#' (longestHashRun s + 1)
  s!"r{hashes}\"{s}\"{hashes}"

/-- The characters `rawString` puts before the content. -/
def rawStringPrefixLength (s : String) : Nat := longestHashRun s + 3

/-- A dotted name as a Lean identifier with every component `«quoted»`, so no
    component can collide with a keyword. -/
def ident (dotted : String) : String :=
  ".".intercalate ((dotted.splitOn ".").map fun c => s!"«{c}»")

/-- `s` as a Lean string literal (for names, which are validated identifiers). -/
def strLit (s : String) : String := s.quote

-- ── Modules ─────────────────────────────────────────────────────────────────

/-- The module checking function `i`. -/
def functionModule (i : Nat) : String := s!"LunDriver.Functions.F{i}"

/-- The module checking graph `j`. -/
def graphModule (j : Nat) : String := s!"LunDriver.Graphs.G{j}"

/-- A module's file, relative to the driver. -/
def moduleFile (m : String) : String := "/".intercalate (m.splitOn ".") ++ ".lean"

private def opensLine (opens : List String) : String :=
  if opens.isEmpty then "" else s!"open {" ".intercalate (opens.map ident)}\n"

/-- The module for function `c`. -/
def functionSource (opens : List String) (c : FunctionSpec) : String :=
  let streaming := c.producer || c.observable || c.observer
  let command := if c.observable then "lun_producer observable"
    else if c.observer then "lun_producer observer" else if c.producer then "lun_producer" else "lun_function"
  s!"import LunDriver.Runtime\nimport {ident c.module}\n" ++
  "open Control.Monad.Effect\n" ++ opensLine opens ++
   s!"{command} {strLit c.name} := {ident c.function} : {rawString c.signature}\n" ++
   (c.outputType.map fun t => s!"{if streaming then "lun_producer_output" else "lun_output"} {strLit c.name} : {rawString t}\n").getD ""

/-- The line of a graph module on which its program starts (1-based), and the
    column its first line starts at. -/
def graphProgramStart (opens : List String) (d : GraphSpec) : Nat × Nat :=
  ((if opens.isEmpty then 3 else 4) + (if d.inputTypes.isEmpty then 0 else 2),
   (s!"lun_graph {strLit d.name}" ++ (if d.inputTypes.isEmpty then "" else s!" using_input LunDriver.Inputs.{ident d.name}.input") ++ " := ").length + rawStringPrefixLength d.program)

/-- The module for graph `d`. -/
def graphSource (opens : List String) (d : GraphSpec) : String :=
  "import LunDriver.Functions\n" ++
  (if d.inputTypes.isEmpty then "open Control.Reactive LunDriver.Dsl LunDriver.Functions\n"
   else "open Control.Reactive LunDriver.Functions\n") ++ opensLine opens ++
   (if d.inputTypes.isEmpty then "" else
     s!"lun_inputs {strLit d.name} := {rawString (Lean.toJson d.inputTypes).compress}\nopen LunDriver.Inputs.{ident d.name}\n") ++
   s!"lun_graph {strLit d.name}" ++
   (if d.inputTypes.isEmpty then "" else s!" using_input LunDriver.Inputs.{ident d.name}.input") ++
   s!" := {rawString d.program}\n" ++
  (if d.dependencies.isEmpty then "" else
    s!"lun_dependencies {strLit d.name} := {rawString (Lean.toJson d.dependencies).compress}\n")

/-- The list of all functions, which the graph checks and the executable use. -/
def functionsSource (spec : BuildSpec) : String :=
  let imports := (List.range spec.functions.length).map fun i => s!"import {functionModule i}\n"
  let impls := spec.functions.map fun c =>
    let source := Lean.Json.mkObj [
      ("repository", spec.source.repo.cloneUrl), ("commit", spec.source.commit),
      ("project", if spec.source.path.isEmpty then "." else spec.source.path),
      ("module", c.module), ("declaration", c.function)]
    s!"(LunDriver.Impl.{ident c.name}.withSource {rawString source.compress})"
  String.join imports ++
  s!"\ndef LunDriver.functionImpls : List LunDriver.FunctionImpl :=\n  [{", ".intercalate impls}]\n"

/-- The executable. -/
def mainSource (spec : BuildSpec) (moduleForGraph : Nat → String := graphModule) : String :=
  let imports := (List.range spec.graphs.length).map fun j => s!"import {moduleForGraph j}\n"
  let graphs := spec.graphs.map fun d =>
    let graphNamespace := if !d.dependencies.isEmpty then "ConstrainedGraphs" else if !d.inputTypes.isEmpty then "SourceConstrainedGraphs" else "Graphs"
    s!"({strLit d.name}, LunDriver.{graphNamespace}.{ident d.name})"
  "import LunDriver.Functions\n" ++ String.join imports ++
  s!"\ndef main (args : List String) : IO UInt32 :=\n" ++
  s!"  LunDriver.driverMain LunDriver.functionImpls [{", ".intercalate graphs}] args\n"

/-- The driver's Lake configuration, including the native filesystem adapter. -/
def lakefileSource (d : Input) : String :=
  "import Lake\nopen Lake DSL System\n\npackage lun_driver\n\n" ++
  (match d.linenSource with
    | some (.path path) =>
      let path : System.FilePath := path
      let path := if path.isAbsolute then path else d.projectDir / path
      s!"require linen from {path.toString.quote}\n"
    | some (.git url rev _) => s!"require linen from git {url.quote} @ {rev.quote}\n"
    | none => "") ++
  s!"require {d.packageName.quote} from {d.projectDir.toString.quote}\n" ++
  (match d.liaisonSdkPath with
    | some path => s!"require liaison from {path.toString.quote}\n\n"
    | none => "require liaison from git \"https://github.com/typednotes/liaison\" @ \"v0.6.0\"\n\n") ++
  "target temporary.o pkg : FilePath := do\n" ++
  "  let src ← inputTextFile (pkg.dir / \"LunDriver/temporary.c\")\n" ++
  "  let args := #[\"-I\", (← getLeanIncludeDir).toString]\n" ++
  "  buildO (pkg.buildDir / \"temporary.o\") src args\n" ++
  "    (traceArgs := #[\"-O2\", \"-fPIC\", \"-Wall\", \"-Wextra\", \"-Werror\"]) (extraDepTrace := getLeanTrace)\n\n" ++
  "lean_lib LunDriver\n\nlean_lib LunCell where\n  roots := #[`Lun.Cell]\n\n" ++
  "@[default_target]\nlean_exe «lun-driver» where\n  root := `LunDriver.Main\n" ++
  "  moreLinkObjs := #[temporary.o]\n" ++
  s!"  moreLinkArgs := #[{", ".intercalate (d.nativeLinkArgs.map String.quote)}]\n"

/-- Every file of the driver: `(path relative to the driver, contents)`. -/
def files (d : Input) : List (String × String) :=
  let spec := d.spec
  let runtime := if spec.functions.any (fun c => c.observable || c.observer) then
    "import Linen.Control.Observable\n" ++ runtimeSource ++ "\n" ++ observableSource
    else runtimeSource
  [ ("lakefile.lean", lakefileSource d)
  , ("lean-toolchain", d.toolchain)
  , ("LunDriver/Runtime.lean", runtime)
  , ("LunDriver/temporary.c", temporarySource)
  , ("Lun/Cell.lean", cellSource)
  , ("LunDriver/Functions.lean", functionsSource spec)
  , ("LunDriver/Main.lean", mainSource spec) ] ++
  spec.functions.zipIdx.map (fun (c, i) => (moduleFile (functionModule i), functionSource spec.opens c)) ++
  spec.graphs.zipIdx.map (fun (dg, j) => (moduleFile (graphModule j), graphSource spec.opens dg))

/-- A staged DAG owns only its wiring and entry point. The previous cell build
    supplies the checked function modules and runtime; its worker is never a
    target of this Lake package. -/
def dagFiles (spec : BuildSpec) (cells : System.FilePath) (toolchain : String)
    (dependencies : List (String × System.FilePath)) (nativeLinkArgs : List String) : List (String × String) :=
  let moduleForGraph := fun i : Nat => s!"LunDag.Graphs.G{i}"
  let objects := (cells / ".lake" / "build" / "temporary.o").toString :: nativeLinkArgs
  [("lakefile.lean",
      "import Lake\nopen Lake DSL\n\npackage lun_dag\n\n" ++
      String.join (dependencies.map fun (name, path) => s!"require {name.quote} from {path.toString.quote}\n") ++
      s!"require lun_driver from {cells.toString.quote}\n\n" ++
      "lean_lib LunDag\n\n" ++
      "@[default_target]\nlean_exe «lun-driver» where\n  root := `LunDag.Main\n" ++
      s!"  moreLinkArgs := #[{", ".intercalate (objects.map String.quote)}]\n"),
   ("lean-toolchain", toolchain),
   ("LunDag/Main.lean", mainSource spec moduleForGraph)] ++
  spec.graphs.zipIdx.map (fun (graph, i) => (moduleFile (moduleForGraph i), graphSource spec.opens graph))

/-- The build targets that check the functions (and build the project). -/
def functionTargets (spec : BuildSpec) : List String :=
  (List.range spec.functions.length).map functionModule

end Lun.Driver
