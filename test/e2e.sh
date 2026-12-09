#!/usr/bin/env bash
# Build and execute the local Git fixtures through Lun's HTTP API.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$root/scripts/common.sh"
shell_cli_init e2e
shell_checkout_options linen "$@"
shell_checkout_setting linen LUN_LINEN_DIR ''
if [[ "$shell_help" == 1 ]]; then
  shell_checkout_help 'test/e2e.sh' linen 'Lun Git and HTTP integration tests' 'test/e2e.sh --linen ../linen'
  printf '\nRequires the coordinated Linen checkout, Lean/Lake, Git, jq, curl and GnuPG.\n'
  printf 'LUN_E2E_PORT: %s. LUN_E2E_TMPDIR or TMPDIR: %s.\n' \
    "${LUN_E2E_PORT:-automatic (free port)}" "$(shell_temp_root)"
  printf 'LUN_E2E_WORKSPACE can select an alternate build workspace.\n'
  printf 'LUN_LIAISON_SDK_PATH defaults to .lake/packages/liaison. A disposable signing key is used unless configured.\n'
  exit 0
fi
shell_resolve_checkout linen
linen="$checkout"
if [ -z "${LUN_CELL_SIGNING_KEY:-}" ]; then
  exec bash "$here/cell-compiler.sh" -- bash "$0" --linen "$linen"
fi
shell_heading "Lun Git and HTTP integration tests · $linen"
work="$(mktemp -d "${LUN_E2E_TMPDIR:-${TMPDIR:-/tmp}}/lun-e2e.XXXXXX")"
work="$(cd "$work" && pwd -P)"
(cd "$root" && lake build --wfail lun-test-peer >/dev/null)
peer="$root/.lake/build/bin/lun-test-peer"
port="${LUN_E2E_PORT:-$("$peer" port)}"
base="http://127.0.0.1:$port"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

# ── The fixture, as a git repository ────────────────────────────────────────
repo="$work/repo"
mkdir -p "$repo/lean"
(cd "$here/fixture" && tar --exclude .lake -cf - .) | (cd "$repo/lean" && tar -xf -)
observable_fixture="$root/Examples/guide/observables.json"
if [[ -f "$linen/Linen/Control/Observable.lean" ]]; then
  cp "$root/Examples/guide/project/ObservableDemo.lean" "$repo/lean/ObservableDemo.lean"
  printf '\n[[lean_lib]]\nname = "ObservableDemo"\n' >> "$repo/lean/lakefile.toml"
fi
sed -i.bak "s|path = \"../../../linen\"|path = \"$linen\"|" "$repo/lean/lakefile.toml"
rm "$repo/lean/lakefile.toml.bak"
(cd "$repo/lean" && lake update >/dev/null 2>&1)   # a manifest pointing at $linen
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.email=e2e@lun -c user.name=e2e -c commit.gpgsign=false commit -q -m fixture
commit="$(git -C "$repo" rev-parse HEAD)"
# A later commit, so "commit on branch" is tested with a non-head commit too.
echo "-- later" >> "$repo/lean/Fixture.lean"
git -C "$repo" -c user.email=e2e@lun -c user.name=e2e -c commit.gpgsign=false commit -q -am later
git -C "$repo" checkout -q -b unrelated "$commit"
echo "-- unrelated" >> "$repo/lean/Fixture.lean"
git -C "$repo" -c user.email=e2e@lun -c user.name=e2e -c commit.gpgsign=false commit -q -am unrelated
unrelated="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q main

# ── lun ────────────────────────────────────────────────────────────────────
if [ -n "${LUN_E2E_WORKSPACE:-}" ]; then
  (cd "$LUN_E2E_WORKSPACE" && lake build @lun/lun >/dev/null)
else
  (cd "$root" && lake build lun >/dev/null)
fi
broker_port="$("$peer" port)"
"$peer" broker "$broker_port" >"$work/broker.log" 2>&1 &
broker_pid=$!
trap 'kill "$broker_pid" ${lun_pid:+"$lun_pid"} 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -sf "http://127.0.0.1:$broker_port/_health" >/dev/null && break; sleep 0.2; done
curl -sf "http://127.0.0.1:$broker_port/_health" >/dev/null || fail "broker fixture did not start: $(cat "$work/broker.log")"
# A clean CI checkout has the locked SDK fetched by Lake, not a sibling clone.
# An explicit override remains available for unpublished local integration.
sdk="${LUN_LIAISON_SDK_PATH:-$root/.lake/packages/liaison}"
[ -f "$sdk/Liaison/Wire.lean" ] || fail "Liaison SDK missing at $sdk; build lun or set LUN_LIAISON_SDK_PATH"
LUN_WORKDIR="$work/lun" LUN_PORT="$port" LUN_ALLOW_LOCAL=1 LUN_TOKEN=secret LUN_LIAISON_SDK_PATH="$sdk" LUN_TEMP_ROOT="$work/temporary" LUN_LIAISON_URL="http://127.0.0.1:$broker_port" \
  LUN_ID_SALT=e2e "$root/.lake/build/bin/lun" >"$work/lun.log" 2>&1 &
lun_pid=$!
for _ in $(seq 50); do curl -sf "$base/_health" >/dev/null && break; sleep 0.2; done
curl -sf "$base/_health" >/dev/null || fail "lun did not start: $(cat "$work/lun.log")"
pass "health"

api() { # METHOD PATH [BODY] -> prints "STATUS BODY"
  local out body="${3:-}"
  if [ -n "$body" ] && [[ "$2" != /v0/builds ]]; then
    body="$(jq 'if has("policy") or has("binding") then . else . + {policy:{effects:["Trace","Error"],domains:[]},binding:{org_id:"org-1",user_id:"user-1"}} end' <<<"$body")"
  fi
  out="$(curl -sS --max-time 95 -o /dev/stdout -w '\n%{http_code}' -X "$1" -H 'Authorization: Bearer secret' \
    -H 'Content-Type: application/json' ${body:+--data-binary "$body"} "$base$2")"
  echo "$(tail -n1 <<<"$out") $(sed '$d' <<<"$out")"
}
expect() { # DESCRIPTION EXPECTED-STATUS JQ-FILTER "STATUS BODY"
  local status="${4%% *}" body="${4#* }"
  [ "$status" = "$2" ] || fail "$1: status $status, expected $2: $body"
  jq -e "$3" >/dev/null <<<"$body" || fail "$1: $3 does not hold for $body"
  pass "$1"
}
wait_build() { # ID -> final status body
  local r
  for _ in $(seq 900); do
    r="$(api GET "/v0/builds/$1")"
    case "$(jq -r .state <<<"${r#* }")" in ready|failed) echo "$r"; return;; esac
    sleep 1
  done
  fail "build $1 did not finish"
}
request() { # COMMIT BRANCH FUNCTIONS GRAPHS
  jq -n --arg url "file://$repo" --arg commit "$1" --arg branch "$2" \
    --argjson functions "$3" --argjson graphs "$4" \
    '{source: {url: $url, branch: $branch, commit: $commit, path: "lean"},
      functions: $functions, graphs: $graphs}'
}

functions='[
  {"name": "math.double", "module": "Fixture.Math", "function": "Fixture.double", "signature": "Nat → Eff [] Nat"},
  {"name": "add", "module": "Fixture.Math", "function": "Fixture.add", "signature": "Nat → Nat → Eff [Trace.Trace] Nat"},
  {"name": "seed", "module": "Fixture.Math", "function": "Fixture.seed", "signature": "Unit → Eff [] Nat"},
  {"name": "norm1", "module": "Fixture.Math", "function": "Fixture.norm1", "signature": "Fixture.Point → Eff [Error.Error String] Nat"},
  {"name": "succ", "module": "Fixture.Math", "function": "Fixture.succ", "signature": "Nat → Eff [] Nat"},
  {"name": "render", "module": "Fixture.Math", "function": "Fixture.render", "signature": "Nat → Eff [] String"},
  {"name":"delayed","module":"Fixture.Math","function":"Fixture.delayed","signature":"Nat → Nat → Option Unit → Eff [Trace.Trace] (List Nat × Unit × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"burst","module":"Fixture.Math","function":"Fixture.burst","signature":"Nat → Nat → Option Unit → Eff [] (List Nat × Unit × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"ticker","module":"Fixture.Math","function":"Fixture.ticker","signature":"Nat → Option Nat → Eff [] (List Nat × Nat × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"later","module":"Fixture.Math","function":"Fixture.later","signature":"Nat → Nat → Option Unit → Eff [] (List Nat × Unit × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"invalidWake","module":"Fixture.Math","function":"Fixture.invalidWake","signature":"Nat → Nat → Option Unit → Eff [] (List Nat × Unit × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"paced","module":"Fixture.Producers","function":"Fixture.paced","signature":"List Nat → Nat → Option Producer.Cursor → Eff [] (List Nat × Producer.Cursor × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"every5s","module":"Fixture.Producers","function":"Fixture.every5s","signature":"Nat → Option Producer.CycleCursor → Eff [] (List Nat × Producer.CycleCursor × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"eachNow","module":"Fixture.Producers","function":"Fixture.eachNow","signature":"List Nat → Nat → Option Producer.Cursor → Eff [] (List Nat × Producer.Cursor × Option Nat)","producer":true,"outputType":"Nat"},
  {"name":"wholeList","module":"Fixture.Producers","function":"Fixture.wholeList","signature":"List Nat → Nat → Option Producer.Cursor → Eff [] (List (List Nat) × Producer.Cursor × Option Nat)","producer":true,"outputType":"List Nat"}
]'
graphs='[
  {"name": "main", "program": "do\n  let x ← input \"x\" Nat\n  let s ← seed\n  let d ← math.double x\n  let d2 ← math.double d\n  let a ← add d2 s\n  let n ← succ a\n  render n"},
  {"name": "points", "program": "do\n  let p ← input \"p\" Fixture.Point\n  let y ← input \"y\" Nat\n  let n ← norm1 p\n  let a ← add n y\n  let m ← math.double y\n  render a"},
  {"name": "diamond", "program": "do\n  let x ← input \"x\" Nat\n  let root ← math.double x\n  let left ← succ root\n  let right ← math.double root\n  let joined ← add left right\n  render joined"},
  {"name":"timed","program":"do\n let x ← input \"x\" Nat\n let v ← delayed x\n render v","inputTypes":{"x":"Nat"},"dependencies":{"delayed":["x"],"render":["delayed"]}},
  {"name":"bursty","program":"do\n let x ← input \"x\" Nat\n let v ← burst x\n render v","inputTypes":{"x":"Nat"}},
  {"name":"tick","program":"do\n let v ← ticker\n render v"},
  {"name":"silent","program":"do\n let x ← input \"x\" Nat\n let v ← later x\n render v","inputTypes":{"x":"Nat"}},
  {"name":"badSchedule","program":"do\n let x ← input \"x\" Nat\n let v ← invalidWake x\n render v"},
  {"name":"producerDiamond","program":"do\n let x ← input \"x\" Nat\n let root ← delayed x\n let left ← succ root\n let right ← math.double root\n let joined ← add left right\n render joined","inputTypes":{"x":"Nat"}},
  {"name":"twoProducers","program":"do\n let x ← input \"x\" Nat\n let a ← delayed x\n let b ← ticker\n add a b","inputTypes":{"x":"Nat"}},
  {"name":"paced","program":"do\n let xs ← input \"xs\" (List Nat)\n let v ← paced xs\n render v","inputTypes":{"xs":"List Nat"}},
  {"name":"every5s","program":"do\n let v ← every5s\n render v"},
  {"name":"eachNow","program":"do\n let s ← seed\n let xs ← input \"xs\" (List Nat)\n let v ← eachNow xs\n add v s","inputTypes":{"xs":"List Nat"}},
  {"name":"wholeList","program":"do\n let xs ← input \"xs\" (List Nat)\n wholeList xs","inputTypes":{"xs":"List Nat"}}
]'
has_observables=false
if [[ -f "$repo/lean/ObservableDemo.lean" ]]; then
  has_observables=true
  functions="$(jq -c --argjson base "$functions" '$base + .functions' "$observable_fixture")"
  graphs="$(jq -c --argjson base "$graphs" '$base + .graphs' "$observable_fixture")"
fi
function_count="$(jq 'length' <<<"$functions")"

# ── Refusals before any build ───────────────────────────────────────────────
r="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/v0/builds" -d '{}')"
[ "$r" = 401 ] || fail "no token: $r"; pass "a request without the token is refused"
expect "a malformed request is refused" 400 '.error | test("source")' "$(api POST /v0/builds '{"functions": []}')"
expect "an abbreviated commit is refused" 400 '.error | test("commit")' \
  "$(api POST /v0/builds "$(request "${commit:0:12}" main "$functions" "$graphs")")"

# ── A good build ────────────────────────────────────────────────────────────
r="$(api POST /v0/builds "$(request "$commit" main "$functions" "$graphs")")"
expect "submitting a build" 202 '.state == "queued"' "$r"
id="$(jq -r .id <<<"${r#* }")"
r="$(wait_build "$id")"
expect "the build is ready" 200 ".state == \"ready\" and (.functions | length) == $function_count and (.graphs[0].sinks == [6])" "$r"
expect "resubmitting returns the ready build" 200 ".id == \"$id\" and .state == \"ready\"" \
  "$(api POST /v0/builds "$(request "$commit" main "$functions" "$graphs")")"
(cd "$work/lun/builds/$id/driver" && lake env lean "$here/RuntimeChecks.lean")
pass "embedded runtime's typed boundary and address checks"
expect "a missing policy cannot enable a legacy effect" 200 '.error | test("permission denied: Trace")' \
  "$(api POST "/v0/builds/$id/functions/add" '{"input":[1,2],"binding":{"org_id":"org-1","user_id":"user-1"}}')"

expect "a function, one input" 200 '.output == 42' "$(api POST "/v0/builds/$id/functions/math.double" '{"input": 21}')"
expect "a function, several inputs, one bad" 200 '.outputs[0].output == 2 and (.outputs[1].error | test("decode")) and .outputs[2].output == 6' \
  "$(api POST "/v0/builds/$id/functions/math.double" '{"inputs": [1, "x", 3]}')"
expect "a function of two arguments, with its trace" 200 '.output == 5 and (.log | test("adding 2 and 3"))' \
  "$(api POST "/v0/builds/$id/functions/add" '{"input": [2, 3]}')"
expect "a Unit function needs no input" 200 '.output == 10' "$(api POST "/v0/builds/$id/functions/seed" '{}')"
expect "a structured argument, and an effect error" 200 '.outputs[0].output == 7 and .outputs[1].error == "x is zero"' \
  "$(api POST "/v0/builds/$id/functions/norm1" '{"inputs": [{"x": 3, "y": -4}, {"x": 0, "y": 1}]}')"
expect "an unknown function" 404 '.error | test("no function")' "$(api POST "/v0/builds/$id/functions/nope" '{}')"
expect "the graph, every node" 200 '[.nodes[] | .output] == [5, 10, 10, 20, 30, 31, "#31"]' \
  "$(api POST "/v0/builds/$id/graphs/main" '{"inputs": {"x": 5}}')"
expect "the graph, a missing input waits while its independent source runs" 200 \
  '(.nodes[0] | has("output") | not) and .nodes[1].output == 10 and (.nodes[2] | has("output") | not)' \
  "$(api POST "/v0/builds/$id/graphs/main" '{"inputs": {}}')"

# ── Stateless state round-trips, bursts, scheduling and authority ─────────────
. "$here/native-cells.sh"
(cd "$root" && lake env lean --run "$here/GraphSteps.lean" "$base" "$id" "$work/state.json" "$has_observables")

# The caller's organization bounds reach the actual effect interpreter.
expect "a denied effect is refused by the function interpreter" 200 '.error | test("permission denied: Trace")' \
  "$(api POST "/v0/builds/$id/functions/add" '{"input":[1,2],"policy":{"effects":[],"domains":[]},"binding":{"org_id":"org-1","user_id":"user-1"}}')"

# Native runtime: real Lean witnesses and interpreter, a credential-free broker
# wire double, and actual filesystem syscalls (not a dry-run interpreter).
scoped_functions='[
  {"name":"report","module":"Fixture.Scoped","function":"Fixture.Scoped.report","signature":"List String → Eff [Control.Monad.Effect.Connector.Connector Fixture.Scoped.storage] Lean.Json"},
  {"name":"files","module":"Fixture.Scoped","function":"Fixture.Scoped.writeRead","signature":"String → Eff [Control.Monad.Effect.FileSystem.FileSystem Fixture.Scoped.files] String"},
  {"name":"read","module":"Fixture.Scoped","function":"Fixture.Scoped.readPath","signature":"List String → Eff [Control.Monad.Effect.FileSystem.FileSystem Fixture.Scoped.files] String"},
  {"name":"remove","module":"Fixture.Scoped","function":"Fixture.Scoped.deleteNote","signature":"Eff [Control.Monad.Effect.FileSystem.FileSystem Fixture.Scoped.files] Unit"},
  {"name":"fetch","module":"Fixture.Scoped","function":"Fixture.Scoped.fetch","signature":"Eff [Control.Monad.Effect.HTTP.HTTP Fixture.Scoped.http] Nat"},
  {"name":"foreign","module":"Fixture.Scoped","function":"Fixture.Scoped.foreignSchema","signature":"Eff [Control.Monad.Effect.PostgreSQL.PostgreSQL Fixture.Scoped.compute] Nat"}
]'
r="$(api POST /v0/builds "$(request "$commit" main "$scoped_functions" '[]')")"
scoped="$(jq -r .id <<<"${r#* }")"
expect "native scoped functions compile with canonical runners" 200 '.state == "ready"' "$(wait_build "$scoped")"
grant='{"provider":"s3","connection":"conn-1","scopes":[{"operation":"objects.read","root":["reports"],"descendants":true}],"maxRequestBytes":1048576,"maxResponseBytes":16777216}'
connector_request="$(jq -n --argjson cap "$grant" '{input:["reports","invoice.json"],policy:{effects:["Connector"],domains:[]},binding:{org_id:"org-1",user_id:"user-1"},connectors:{report:[{provider:"s3",connection:"conn-1",account:"user-1/conn-1",organization:$cap,connectionPermissions:$cap,cell:$cap,warrants:[{operation:"objects.read",cost:0,warrant:{id:"fixture",orgId:"org-1",tag:"ab01",caveats:[{kind:"expiresAt",value:"253402300799"},{kind:"capability",provider:"s3",action:"objects.read"},{kind:"resource",value:"conn-1"},{kind:"budget",value:"0"},{kind:"runId",value:"fixture"}]}}]}]}}')"
connector_request="$(jq '.connectors.report[0].warrantPermissions = .connectors.report[0].cell' <<<"$connector_request")"
expect "an authorized connector makes an exact URL-free broker roundtrip" 200 '.output.status == 200 and .output.body.resource == ["reports","invoice.json"]' \
  "$(api POST "/v0/builds/$scoped/functions/report" "$connector_request")"
for ceiling in organization connectionPermissions cell warrantPermissions; do
  denied="$(jq --arg ceiling "$ceiling" '.connectors.report[0][$ceiling].scopes=[]' <<<"$connector_request")"
  expect "the $ceiling ceiling independently denies the connector" 200 '.error | test("authority denied")' \
    "$(api POST "/v0/builds/$scoped/functions/report" "$denied")"
done
denied="$(jq '.connectors.report[0].warrants=[]' <<<"$connector_request")"
expect "a fresh operation warrant is required" 200 '.error | test("no warrant")' \
  "$(api POST "/v0/builds/$scoped/functions/report" "$denied")"
denied="$(jq '.connectors.report[0].account="other-user/another-connection"' <<<"$connector_request")"
expect "connector account cannot leave its named connection binding" 200 '.error | test("bound organization/user")' \
  "$(api POST "/v0/builds/$scoped/functions/report" "$denied")"
file_request='{"input":"café","policy":{"effects":["FileSystem"],"domains":[]},"binding":{"org_id":"org-1","user_id":"user-1"}}'
rm_note="$(jq 'del(.input)' <<<"$file_request")"
read_note="$(jq '.input = ["note.txt"]' <<<"$file_request")"
expect "a read of a missing file does not create directories" 200 '.error | test("scoped temporary-file operation refused")' \
  "$(api POST "/v0/builds/$scoped/functions/read" "$read_note")"
[ ! -e "$work/temporary" ] || fail "read created the temporary root"
mkdir "$work/outside"
ln -s "$work/outside" "$work/temporary"
expect "the temporary root cannot be a symlink" 200 '.error | test("scoped temporary-file operation refused")' \
  "$(api POST "/v0/builds/$scoped/functions/files" "$file_request")"
[ -z "$(ls -A "$work/outside")" ] || fail "write followed the root symlink"
rm "$work/temporary"
expect "temporary-file effects write and read beneath the bound user" 200 '.output=="café"' \
  "$(api POST "/v0/builds/$scoped/functions/files" "$file_request")"
expect "temporary-file traversal is refused in the real interpreter" 200 '.error | test("relative path")' \
  "$(api POST "/v0/builds/$scoped/functions/read" '{"input":["..","outside"],"policy":{"effects":["FileSystem"],"domains":[]},"binding":{"org_id":"org-1","user_id":"user-1"}}')"
expect "another user cannot read the first user temporary file" 200 '.error | test("temporary-file operation refused")' \
  "$(api POST "/v0/builds/$scoped/functions/read" '{"input":["note.txt"],"policy":{"effects":["FileSystem"],"domains":[]},"binding":{"org_id":"org-1","user_id":"user-2"}}')"
[ ! -e "$work/temporary/org-1/user-2" ] || fail "read created another user's directory"
bound="$work/temporary/org-1/user-1"
printf 'outside' >"$work/outside/note.txt"
ln -s "$work/outside" "$bound/link"
expect "temporary reads refuse a symlinked ancestor" 200 '.error | test("scoped temporary-file operation refused")' \
  "$(api POST "/v0/builds/$scoped/functions/read" "$(jq '.input = ["link","note.txt"]' <<<"$file_request")")"
for link in symbolic hard; do
  rm "$bound/note.txt"
  if [[ "$link" == symbolic ]]; then
    ln -s "$work/outside/note.txt" "$bound/note.txt"
  else
    ln "$work/outside/note.txt" "$bound/note.txt"
  fi
  expect "temporary reads refuse a final $link link" 200 '.error | test("scoped temporary-file operation refused")' \
    "$(api POST "/v0/builds/$scoped/functions/read" "$read_note")"
  expect "temporary writes replace a final $link link" 200 '.output == "café"' \
    "$(api POST "/v0/builds/$scoped/functions/files" "$file_request")"
  [ "$(cat "$work/outside/note.txt")" = outside ] || fail "write changed the link target"
done
expect "temporary deletion unlinks the file" 200 'has("output")' \
  "$(api POST "/v0/builds/$scoped/functions/remove" "$rm_note")"
[ ! -e "$bound/note.txt" ] || fail "deletion left the temporary file in place"
expect "HTTP domain ceiling denies before opening a socket" 200 '.error | test("HTTP domain or port")' \
  "$(api POST "/v0/builds/$scoped/functions/fetch" '{"policy":{"effects":["HTTP"],"domains":["other.org"]},"binding":{"org_id":"org-1","user_id":"user-1"}}')"
expect "PostgreSQL cannot select another user schema" 200 '.error | test("bound user.*schema")' \
  "$(api POST "/v0/builds/$scoped/functions/foreign" '{"policy":{"effects":["PostgreSQL"],"domains":[]},"binding":{"org_id":"org-1","user_id":"user-1","schema":"org_1_user_1"}}')"

r="$(curl -s -H 'Authorization: Bearer secret' "$base/v0/builds/$id/log")"
grep -q "fetched file://" <<<"$r" || fail "the log: $r"; pass "the build log"

# ── Builds that must fail, and say why ──────────────────────────────────────
expect_failed() { # DESCRIPTION REQUEST JQ-FILTER
  local r id
  r="$(api POST /v0/builds "$2")"
  id="$(jq -r .id <<<"${r#* }")"
  [ "$id" != null ] || fail "$1: not accepted: $r"
  expect "$1" 200 "$3" "$(wait_build "$id")"
}
expect_failed "a commit that is not on the branch" "$(request "$unrelated" main "$functions" '[]')" \
  '.state == "failed" and (.error | test("not on branch"))'
expect_failed "a signature mismatch is attributed to its function" \
  "$(request "$commit" main '[{"name": "bad", "module": "Fixture.Math", "function": "Fixture.double", "signature": "Int → Eff [] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics[0] | .scope == "function" and .name == "bad" and (.message | test("mismatch")))'

contract_functions='[
  {"name":"double","module":"Fixture.Math","function":"Fixture.double","signature":"Nat → Eff [] Nat","outputType":"Nat"},
  {"name":"render","module":"Fixture.Math","function":"Fixture.render","signature":"Nat → Eff [] String","outputType":"String"}
]'
contract_graphs='[{"name":"contract","program":"do\n  let x ← input \"x\" Nat\n  let d ← double x\n  render d","inputTypes":{"x":"Nat"},"dependencies":{"double":["x"],"render":["double"]}}]'
r="$(api POST /v0/builds "$(request "$commit" main "$contract_functions" "$contract_graphs")")"
contract="$(jq -r .id <<<"${r#* }")"
expect "user output types and named dependencies type-check" 200 '.state == "ready"' "$(wait_build "$contract")"
expect "the checked graph runs with its declared arguments" 200 '.nodes[2].output == "#10"' \
  "$(api POST "/v0/builds/$contract/graphs/contract" '{"inputs":{"x":5}}')"
expect "source JSON is decoded by its configured Lean type before execution" 400 '.error | test("configured type")' \
  "$(api POST "/v0/builds/$contract/graphs/contract" '{"inputs":{"x":"wrong"}}')"
recovery="$(api POST "/v0/builds/$contract/graphs/contract" '{"inputs":{"x":"wrong"},"recoverInputs":true}')"
expect "historic input may be recorded as a recoverable error" 200 \
  '(.nodes[0].error | test("configured type")) and (.nodes[-1] | has("skipped"))' "$recovery"
expect "a valid replacement recomputes the recovered branch" 200 '.nodes[-1].output == "#10"' \
  "$(api POST "/v0/builds/$contract/graphs/contract" "$(jq -c '{state,inputs:{x:5}}' <<<"${recovery#* }")")"
bad_output="$(jq '.[0].outputType = "String"' <<<"$contract_functions")"
expect_failed "a generated signature cannot override the user output type" \
  "$(request "$commit" main "$bad_output" "$contract_graphs")" \
  '.state == "failed" and (.diagnostics | any(.message | test("user-owned output constraint")))'
bad_dependencies="$(jq '.[0].dependencies.render = ["x"]' <<<"$contract_graphs")"
expect_failed "a generated graph cannot override named dependencies" \
  "$(request "$commit" main "$contract_functions" "$bad_dependencies")" \
   '.state == "failed" and (.diagnostics | any(.message | test("declared inputs")))'
bad_inputs="$(jq '.[0].inputTypes.x = "String"' <<<"$contract_graphs")"
expect_failed "a generated graph cannot override a user input source type" \
  "$(request "$commit" main "$contract_functions" "$bad_inputs")" \
  '.state == "failed" and (.diagnostics | any(.message | test("String|type equality|default value")))'
bypass_inputs="$(jq '.[0].program |= sub("input "; "LunDriver.Dsl.input ")' <<<"$contract_graphs")"
expect_failed "a graph cannot bypass its typed source constructor" \
  "$(request "$commit" main "$contract_functions" "$bypass_inputs")" \
  '.state == "failed" and (.diagnostics | any(.message | test("checked input constructor")))'
raw_subject='[{"name":"contract","program":"do\n  let x ← Subject.toObservable <$> Reactive.label (LunDriver.inputLabel \"x\") (subject Nat)\n  double x","inputTypes":{"x":"Nat"}}]'
expect_failed "a labelled raw subject cannot masquerade as a checked source" \
  "$(request "$commit" main "$contract_functions" "$raw_subject")" \
  '.state == "failed" and (.diagnostics | any(.message | test("Reactive.subject")))'
forged_observable='[{"name":"contract","program":"do\n  let x ← input \"x\" Nat\n  let forged : Observable Nat := ⟨x.id⟩\n  double forged","inputTypes":{"x":"Nat"}}]'
expect_failed "a graph cannot forge a typed observable around a node index" \
  "$(request "$commit" main "$contract_functions" "$forged_observable")" \
  '.state == "failed" and (.diagnostics | any(.message | test("constructor|private|Observable")))'
missing_input="$(jq '.[0].inputTypes.undeclared = "Nat"' <<<"$contract_graphs")"
expect_failed "a graph cannot silently omit a configured typed source" \
  "$(request "$commit" main "$contract_functions" "$missing_input")" \
  '.state == "failed" and (.diagnostics | any(.message | test("configured input.*exactly once")))'
expect_failed "ambient IO is not a function" \
  "$(request "$commit" main '[{"name": "io", "module": "Fixture.Rejected", "function": "Fixture.Rejected.ambient", "signature": "Nat → IO Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics[0].message | test("must return `Eff"))'
expect_failed "a project's own effect is not allowed" \
  "$(request "$commit" main '[{"name": "s", "module": "Fixture.Rejected", "function": "Fixture.Rejected.sneaky", "signature": "Nat → Eff [Fixture.Rejected.Anything] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics[0].message | test("not allowed"))'
expect_failed "sorry is refused" \
  "$(request "$commit" main '[{"name": "u", "module": "Fixture.Rejected", "function": "Fixture.Rejected.unfinished", "signature": "Nat → Eff [] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics[0].message | test("sorry"))'
expect_failed "transitive implemented_by cannot hide an unsafe runtime" \
  "$(request "$commit" main '[{"name":"bad","module":"Fixture.Rejected","function":"Fixture.Rejected.indirectReplacement","signature":"Nat → Eff [] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics | any(.message | test("implemented_by")))'
expect_failed "a project cannot forge capability evidence with an axiom" \
  "$(request "$commit" main '[{"name":"bad","module":"Fixture.Rejected","function":"Fixture.Rejected.forged","signature":"Nat → Eff [] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics | any(.message | test("axiom")))'
expect_failed "a project cannot replace the canonical FunctionType runner" \
  "$(request "$commit" main '[{"name":"bad","module":"Fixture.EvilRunner","function":"Fixture.EvilRunner.value","signature":"Eff [] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics | any(.message | test("handler|runner|own handlers")))'
expect_failed "the JSON serialization dictionary is audited transitively" \
  "$(request "$commit" main '[{"name":"bad","module":"Fixture.EvilCodec","function":"Fixture.EvilCodec.output","signature":"Eff [] Fixture.EvilCodec.Token"}]' '[]')" \
  '.state == "failed" and (.diagnostics | any(.message | test("implemented_by|extern|unsafe")))'
expect_failed "an unrelated project initializer cannot execute in a served driver" \
  "$(request "$commit" main '[{"name":"bad","module":"Fixture.EvilInit","function":"Fixture.EvilInit.output","signature":"Eff [] Nat"}]' '[]')" \
  '.state == "failed" and (.diagnostics | any(.message | test("initializer")))'
expect_failed "an ill-typed graph is attributed to its line in the program" \
  "$(request "$commit" main "$functions" '[{"name": "bad", "program": "do\n  let p ← input \"p\" Fixture.Point\n  math.double p"}]')" \
  '.state == "failed" and (.diagnostics[0] | .scope == "graph" and .name == "bad" and .line == 3)'
expect_failed "a graph may not forge a node" \
  "$(request "$commit" main "$functions" '[{"name": "forge", "program": "do\n  let x ← input \"x\" Nat\n  Control.Reactive.Reactive.addNode (.combineLatest ⟨0⟩) [x.id] Nat"}]')" \
  '.state == "failed" and (.diagnostics[0].message | test("addNode"))'
expect_failed "a graph may apply only the declared functions" \
  "$(request "$commit" main "$functions" '[{"name": "lambda", "program": "do\n  let x ← input \"x\" Nat\n  combineLatest (fun (a : Nat) => a + 1) x"}]')" \
  '.state == "failed" and (.diagnostics[0] | .scope == "graph" and .name == "lambda" and (.message | test("not a declared function")))'
expect_failed "a graph program is exactly one term" \
  "$(request "$commit" main "$functions" '[{"name": "inject", "program": "pure ())\n#eval IO.println \"hi\"\n(pure ()"}]')" \
  '.state == "failed" and (.diagnostics[0].message | test("cannot parse"))'

echo "all end-to-end checks passed ($work)"
