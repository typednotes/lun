#!/usr/bin/env bash
# Generate two signed Linen releases and check Lun's precompiled graph registry.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$root/scripts/common.sh"
shell_cli_init portable_cells
shell_checkout_options linen "$@"
shell_checkout_setting linen LUN_LINEN_DIR ''
if [[ "$shell_help" == 1 ]]; then
  shell_checkout_help 'bash test/portable-cells.sh' linen 'Lun precompiled Cell integration tests' \
    'bash test/portable-cells.sh --linen ../linen'
  printf '\nBuilds and signs two local fixture releases. Requires Lean/Lake, jq, curl and GnuPG.\n'
  printf 'LUN_E2E_TMPDIR or TMPDIR: %s. A disposable signing key is used unless configured.\n' "$(shell_temp_root)"
  exit 0
fi
shell_resolve_checkout linen
linen="$checkout"
if [[ -z "${LUN_CELL_SIGNING_KEY:-}" ]]; then
  exec bash "$here/cell-compiler.sh" -- bash "$0" --linen "$linen"
fi
shell_heading "Lun precompiled Cell integration tests · $linen"
(cd "$linen" && lake build --wfail linen cell-integration cell-unary-fixture)
(cd "$root" && lake build --wfail lun lun-test-peer)
fixtures="$linen/.lake/build/bin"
lun="$root/.lake/build/bin/lun"
work="$(mktemp -d "${LUN_E2E_TMPDIR:-${TMPDIR:-/tmp}}/lun-portable.XXXXXX")"
work="$(cd "$work" && pwd -P)"
cleanup() {
  kill ${cli:+"$cli"} ${server:+"$server"} 2>/dev/null || true
  echo "Portable cell artifacts: $work"
}
trap cleanup EXIT

export GNUPGHOME="$LUN_CELL_SIGNING_HOME"
for version in 1.0.0 1.1.0; do
  dir="$work/$version"
  pin="$("$fixtures/cell-integration" publish-unary "$dir" "$fixtures/cell-unary-fixture" "$LUN_CELL_SIGNING_KEY" "$version")"
  jq -c --arg location "$dir" --arg pin "$pin" '{location:$location,pin:$pin,runtime}' \
    "$dir/manifest.json" >"$work/$version.json"
done
keyring="$LUN_CELL_KEYRING"
archive="$work/increment.cell"
"$fixtures/linen" cell pack "$keyring" "$LUN_CELL_SIGNING_KEY" "$archive" "$work/1.0.0.json" >/dev/null
jq -c --arg archive "$archive" '.location = $archive' "$work/1.0.0.json" >"$work/archive.json"
jq -cn --slurpfile package "$work/1.0.0.json" '{
  graph:{format:"linen.reactive.graph/1", functions:["inc"], nodes:[
    {label:"input", op:"subject"}, {label:"first",op:"map",function:"inc",args:["input"]},
    {label:"second",op:"map",function:"inc",args:["first"]}]},
  placements:[{label:"inc",package:$package[0]}]
}' >"$work/plan.json"
# Keep the large integer literal out of jq arithmetic, including on builds
# whose number parser uses only doubles.
body='{"events":[{"subject":"input","time":0,"value":40},{"subject":"input","time":1,"value":1152921504606846976}]}'

export LUN_WORKDIR="$work/lun" LUN_TOKEN=test-portable-cells LUN_CELL_GRAPH_KEYRING="$keyring"
export LUN_CELL_GRAPH_DIR="$work/plans" LUN_CELL_PACKAGE_DIR="$work/packages"
unset LUN_CELL_SIGNING_KEY LUN_CELL_SIGNING_HOME LUN_CELL_KEYRING
mkdir "$LUN_CELL_GRAPH_DIR" "$LUN_CELL_PACKAGE_DIR"
publish() {
  cat >"$LUN_CELL_GRAPH_DIR/next.json"
  mv "$LUN_CELL_GRAPH_DIR/next.json" "$LUN_CELL_GRAPH_DIR/increment.json"
}
select_package() {
  jq -c --slurpfile package "$1" '.placements[0].package = $package[0]' "$work/plan.json" | publish
}
verify_trace() {
  jq -e '.nodes[-1].events | length == 2 and .[0].next == 42' >/dev/null <<<"$1"
  grep -q '"next":1152921504606846978[,}]' <<<"$1" ||
    { echo "Large Nat lost precision: $1" >&2; return 1; }
}
path=/v0/cell-graphs/increment
mkfifo "$work/in" "$work/out"
"$lun" cli <"$work/in" >"$work/out" 2>"$work/cli.log" &
cli=$!
exec 3>"$work/in" 4<"$work/out"
request() {
  printf '{"method":"POST","path":"%s","body":%s}\n' "$path" "$body" >&3
  IFS= read -r -t 90 -u 4 reply || { cat "$work/cli.log" >&2; return 1; }
  jq -e --argjson status "$1" '.status == $status' >/dev/null <<<"$reply" ||
    { echo "Expected CLI status $1: $reply" >&2; return 1; }
  if [[ "$1" == 200 ]]; then
    # Verify the envelope's body, preserving the original precision.
    jq -e '.body.nodes[-1].events | length == 2 and .[0].next == 42' >/dev/null <<<"$reply"
    grep -q '"next":1152921504606846978[,}]' <<<"$reply"
  fi
}
select_package "$work/1.0.0.json"
request 200
jq '.placements[0].package.pin = ("0" * 64)' "$work/plan.json" | publish
request 422
select_package "$work/1.1.0.json"
request 200
select_package "$work/archive.json"
request 200

original_pin="$(jq -r .pin "$work/1.0.0.json")"
lock="$(jq -S -c --arg pin "$original_pin" '{version:1,packages:[{pin:$pin,release}]}' "$work/1.0.0/manifest.json")"
lock_pin="$(printf '%s' "$lock" | shasum -a 256 | awk '{print $1}')"
jq --argjson lock "$lock" --arg pin "$lock_pin" --slurpfile manifest "$work/1.0.0/manifest.json" '
  .closure = {lock:$lock,pin:$pin,packages:[],roots:[$manifest[0] |
    {name:"math.increment",version:"1.0.0",runtime,contract:.revision.contractSha256,
     policy:.revision.constraintsSha256}]} |
  .placements = [{label:"inc",release:"math.increment"}]
' "$work/plan.json" | publish
request 422
cp "$archive" "$LUN_CELL_PACKAGE_DIR/$original_pin.cell"
request 200
exec 3>&- 4<&-
exit_code=0; wait "$cli" || exit_code=$?
cli=''
[[ "$exit_code" == 1 ]]

port="$("$root/.lake/build/bin/lun-test-peer" port)"
base="http://127.0.0.1:$port"
LUN_PORT="$port" "$lun" serve >"$work/http.log" 2>&1 &
server=$!
for _ in $(seq 50); do curl -sf "$base/_health" >/dev/null && break; sleep 0.2; done
[[ "$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
  --data-binary "$body" "$base$path")" == 401 ]]
verify_trace "$(curl -fsS --max-time 90 -H "Authorization: Bearer $LUN_TOKEN" \
  -H 'Content-Type: application/json' --data-binary "$body" "$base$path")"
echo "ok - portable graph hot-load, pin refusal, archive store and HTTP authentication"
