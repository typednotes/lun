#!/usr/bin/env bash
# End-to-end local folder snapshots, JSON-lines CLI, restart and HTTP reuse.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$root/scripts/common.sh"
shell_cli_init local
shell_checkout_options linen "$@"
shell_checkout_setting linen LUN_LINEN_DIR ''
if [[ "$shell_help" == 1 ]]; then
  shell_checkout_help 'bash test/local.sh' linen 'Lun folder, CLI and HTTP integration tests' 'bash test/local.sh'
  printf '\nRequires Lean/Lake, jq, curl and GnuPG. Lake fetches the default Linen checkout if missing.\n'
  printf 'LUN_E2E_TMPDIR or TMPDIR: %s.\n' "$(shell_temp_root)"
  printf 'LUN_LIAISON_SDK_PATH defaults to .lake/packages/liaison. A disposable signing key is used unless configured.\n'
  exit 0
fi
# Building the local server also fetches the configured default package on a
# fresh checkout, so allow that one directory to be resolved after Lake runs.
if [[ "$setting" != "$root/.lake/packages/linen" ]]; then shell_resolve_checkout linen; fi
if [[ -z "${LUN_CELL_SIGNING_KEY:-}" ]]; then
  exec bash "$here/cell-compiler.sh" -- bash "$0" --linen "${checkout:-$setting}"
fi
(cd "$root" && lake build --wfail lun lun-test-peer >/dev/null)
shell_resolve_checkout linen
linen="$checkout"
shell_heading "Lun folder, CLI and HTTP integration tests · $linen"
work="$(mktemp -d "${LUN_E2E_TMPDIR:-${TMPDIR:-/tmp}}/lun-local.XXXXXX")"
work="$(cd "$work" && pwd -P)"
source="$work/local café"
project="$source/lean"
mkdir -p "$project"
ln -s "$linen" "$work/linen"
cp "$root/lean-toolchain" "$project/"
cat >"$project/lakefile.toml" <<'EOF'
name = "local_fixture"
[[require]]
name = "linen"
path = "../../linen"
[[lean_lib]]
name = "LocalFixture"
EOF
cat >"$project/LocalFixture.lean" <<'EOF'
import Linen.Control.Monad.Effect
open Control.Monad.Effect
def doubled (n : Nat) : Eff [] Nat := pure (2 * n)
EOF
(cd "$project" && lake update)
cp "$project/lake-manifest.json" "$work/manifest.original"
cp "$project/LocalFixture.lean" "$work/source.original"

export LUN_WORKDIR="$work/lun" LUN_LIAISON_SDK_PATH="${LUN_LIAISON_SDK_PATH:-$root/.lake/packages/liaison}"
unset LUN_ID_SALT GNUPGHOME
lun="$root/.lake/build/bin/lun"
cleanup() {
  kill ${cli:+"$cli"} ${server:+"$server"} 2>/dev/null || true
  echo "Local fixture artifacts: $work"
}
trap cleanup EXIT
mkfifo "$work/in" "$work/out"
start_cli() {
  "$lun" cli <"$work/in" >"$work/out" 2>>"$work/cli.log" &
  cli=$!
  exec 3>"$work/in" 4<"$work/out"
}
finish_cli() {
  local status=0
  exec 3>&- 4<&-
  wait "$cli" || status=$?
  cli=''
  [[ "$status" == "$1" ]] || { cat "$work/cli.log" >&2; return 1; }
}
reply() {
  IFS= read -r -t 300 -u 4 result || { cat "$work/cli.log" >&2; return 1; }
}
expect() {
  jq -e --argjson status "$1" ".status == \$status and (.body | $2)" >/dev/null <<<"$result" ||
    { echo "Expected $1 / $2: $result" >&2; return 1; }
}
call() {
  jq -nc --arg method "$1" --arg path "$2" --argjson body "$3" \
    '{method:$method,path:$path,body:$body}' >&3
  reply
  expect "$4" "$5"
}
spec="$(jq -nc --arg dir "$source" '{
  source:{directory:$dir,path:"lean"},
  functions:[{name:"double",module:"LocalFixture",function:"doubled",signature:"Nat → Eff [] Nat"}],
  graphs:[{name:"main",program:"do\n  let n ← input \"n\" Nat\n  double n"}]
}')"

start_cli
printf 'not json\n{"method":"GET","path":"/_health"}\n' >&3
reply; expect 400 'has("error")'
reply; expect 200 '. == "ok"'
call POST /v0/builds "$spec" 200 '.state == "ready"'
first="$(jq -r .body.id <<<"$result")"
[[ ! -e "$project/.git" ]]
cmp "$project/lake-manifest.json" "$work/manifest.original"
cmp "$project/LocalFixture.lean" "$work/source.original"
call POST /v0/builds "$(jq -c '.phase = "cells" | del(.graphs)' <<<"$spec")" 200 '.state == "ready"'
cells="$(jq -r .body.id <<<"$result")"
archive="$LUN_WORKDIR/builds/$cells/cells/double.cell"
unzip -p "$archive" manifest.toml | grep -q '^format = 1$'
[[ "$(unzip -p "$archive" system-spec.lean)" == "Nat → Eff [] Nat" ]]
unzip -p "$archive" contract.json | jq -e '.signature == "Nat → Eff [] Nat"' >/dev/null
call POST /v0/builds "$(jq -c '.phase = "dag"' <<<"$spec")" 200 '.state == "ready"'
staged="$(jq -r .body.id <<<"$result")"
call POST "/v0/builds/$staged/graphs/main" '{"inputs":{"n":6}}' 200 '.nodes[-1].output == 12'
echo "ok - signed TOML Cell release and staged DAG reuse"
for ignored in .git .lake .lun; do
  mkdir -p "$project/$ignored"
  touch "$project/$ignored/ignored"
done
call POST /v0/builds "$spec" 200 ".id == \"$first\""
sed 's/2 \* n/3 * n/' "$work/source.original" >"$project/LocalFixture.lean"
call POST /v0/builds "$spec" 200 ".state == \"ready\" and .id != \"$first\""
second="$(jq -r .body.id <<<"$result")"
call POST "/v0/builds/$first/functions/double" '{"input":21}' 200 '.output == 42'
call POST "/v0/builds/$second/functions/double" '{"input":21}' 200 '.output == 63'
graph="/v0/builds/$first/graphs/main"
call POST "$graph" '{"inputs":{"n":5}}' 200 '.nodes[-1].output == 10'
saved="$(jq -c '{state:.body.state}' <<<"$result")"
ln -s LocalFixture.lean "$project/link.lean"
call POST /v0/builds "$spec" 400 '.error | contains("symbolic links")'
rm "$project/link.lean"
finish_cli 1
echo "ok - immutable folder snapshots, relative Linen, JSON-lines framing and errors"

start_cli
call POST /v0/builds "$spec" 200 ".id == \"$second\""
call POST "$graph" "$saved" 200 '.changed == [] and .nodes[-1].output == 10'
call GET "/v0/builds/$first/log" '{}' 200 'type == "string"'
finish_cli 0
echo "ok - CLI restart resumes persisted caller state and build ids"

port="$("$root/.lake/build/bin/lun-test-peer" port)"
base="http://127.0.0.1:$port"
LUN_PORT="$port" LUN_TOKEN=local-test LUN_ALLOW_LOCAL=0 LUN_ID_SALT="$(cat "$LUN_WORKDIR/id-salt")" \
  "$lun" serve >"$work/http.log" 2>&1 &
server=$!
for _ in $(seq 50); do curl -sf "$base/_health" >/dev/null && break; sleep 0.2; done
http() {
  local out
  out="$(curl -sS --max-time 95 -w '\n%{http_code}' --data-binary "$2" \
    -H 'Authorization: Bearer local-test' -H 'Content-Type: application/json' "$base$1")"
  result="$(jq -nc --argjson body "${out%$'\n'*}" --argjson status "${out##*$'\n'}" '{status:$status,body:$body}')"
}
http /v0/builds "$spec"
expect 400 '.error | contains("local mode")'
http "$graph" "$(jq -c '.inputs = {n:8}' <<<"$saved")"
expect 200 '([.changed[].id] == [0,1]) and .nodes[-1].output == 16'
echo "ok - authenticated HTTP resumes CLI state and refuses folder builds without local mode"

start_cli
printf 'this does not compile\n' >"$project/LocalFixture.lean"
jq -nc --argjson body "$spec" '{method:"POST",path:"/v0/builds",wait:false,body:$body}' >&3
reply; expect 202 'has("id")'
failed="$(jq -r .body.id <<<"$result")"
finish_cli 0
jq -e '.state == "failed" and (.diagnostics | length > 0)' "$LUN_WORKDIR/builds/$failed/status.json" >/dev/null
echo "ok - CLI EOF drains asynchronous compilation"
