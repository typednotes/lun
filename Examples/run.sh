#!/usr/bin/env bash
# Run lun's example locally: start a lun, have it build the pricing project
# (`Examples/pricing`), execute its `invoice` graph with caller-owned state and update
# its inputs (`Examples/Client.lean`).
#
#   Examples/run.sh [LINEN_DIR] [-- CLIENT OPTIONS…]
#
# The project pins the Linen 5.5.0 commit from GitHub, so the first build clones and
# compiles linen (minutes). With LINEN_DIR (a linen checkout, >= 4.1.0) the
# project takes linen from there instead and reuses its build. Either way lun
# runs in local mode (LUN_ALLOW_LOCAL=1), which admits the file:// repository
# the project is copied into (and a path dependency). Client options, e.g.
# `--dot invoice.dot`, go after `--`.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
if [[ -z "${LUN_CELL_SIGNING_KEY:-}" ]]; then
  exec bash "$root/test/cell-compiler.sh" -- bash "$0" "$@"
fi
linen=""
if [ $# -gt 0 ] && [ "$1" != "--" ]; then linen="$(cd "$1" && pwd)"; shift; fi
[ "${1:-}" = "--" ] && shift
work="$(mktemp -d "${TMPDIR:-/tmp}/lun-example.XXXXXX")"
work="$(cd "$work" && pwd -P)"

# The project, as a git repository.
repo="$work/repo"
mkdir -p "$repo/pricing"
(cd "$here/pricing" && tar --exclude .lake -cf - .) | (cd "$repo/pricing" && tar -xf -)
if [ -n "$linen" ]; then
  printf '%s\n' 'name = "pricing"' 'defaultTargets = ["Pricing"]' \
    '[[require]]' 'name = "linen"' "path = \"$linen\"" \
    '[[lean_lib]]' 'name = "Pricing"' > "$repo/pricing/lakefile.toml"
  (cd "$repo/pricing" && lake update >/dev/null 2>&1)   # a manifest pointing at $linen
fi
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.email=example@lun -c user.name=example -c commit.gpgsign=false commit -q -m pricing
commit="$(git -C "$repo" rev-parse HEAD)"

# lun, and the client.
(cd "$root" && lake build --wfail lun lun-example lun-test-peer >/dev/null)
port="$("$root/.lake/build/bin/lun-test-peer" port)"
LUN_WORKDIR="$work/lun" LUN_PORT="$port" LUN_ALLOW_LOCAL=1 LUN_TOKEN=example \
  LUN_LIAISON_SDK_PATH="${LUN_LIAISON_SDK_PATH:-$root/.lake/packages/liaison}" \
  "$root/.lake/build/bin/lun" >"$work/lun.log" 2>&1 &
lun_pid=$!
trap 'kill $lun_pid 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -sf "http://127.0.0.1:$port/_health" >/dev/null && break; sleep 0.2; done
curl -sf "http://127.0.0.1:$port/_health" >/dev/null || { cat "$work/lun.log" >&2; exit 1; }

"$root/.lake/build/bin/lun-example" --lun "http://127.0.0.1:$port" --token example \
  --repo "file://$repo" --commit "$commit" --path pricing "$@"
echo "(lun's log and builds: $work)"
