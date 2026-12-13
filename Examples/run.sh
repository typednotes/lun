#!/usr/bin/env bash
# Run the invoice and cookbook examples against one local Lun server.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$root/scripts/common.sh"
shell_cli_init examples

usage() {
  local temp_source="${TMPDIR:+TMPDIR}"
  shell_heading 'Lun examples'
  cat <<EOF
Usage: Examples/run.sh [--only all|invoice|cookbook] [LINEN_DIR | --linen DIR]
                       [--phase all|cells|dag] [--work-dir DIR]
                       [--config FILE] [-- INVOICE_OPTIONS...]

  -h, --help    Show this help and exit.
  --only SUITE  Select all, invoice, or cookbook (includes producers and observables).
  --linen DIR   Reuse a compatible checkout (pinned: Linen 6.1.0 / Lean 4.36.0).
  --phase MODE  Build Cells, build/run DAGs using existing Cells, or do both.
  --work-dir DIR Save the build workspace here, or reopen it for the DAG phase.
  --config FILE Read settings from a different file.
  --            Pass subsequent options such as --dot FILE to the invoice client.

With terminal input, choose an example from the menu unless --only or LUN_EXAMPLE
is set. Press Enter to accept the configured default. Without a terminal, the
launcher uses that default without prompting.

  Example: $only ($suite_source)
  Linen:   ${linen:-pinned revisions from the example projects} ($linen_source)
  Phase:   $phase ($phase_source)
  Workdir: ${work:-automatic for cells/all; required for dag} ($work_source)
  Config:  $shell_config
  Scratch: ${TMPDIR:-/tmp} (${temp_source:-built-in fallback})

Precedence: command line > environment > TOML. TOML paths are relative to the repo.
Environment: LUN_EXAMPLE, LUN_LINEN_DIR, LUN_EXAMPLE_PHASE, LUN_EXAMPLE_WORKDIR,
             LUN_SHELL_CONFIG, TMPDIR;
             LUN_LIAISON_SDK_PATH overrides the SDK in .lake/packages/liaison.
The Cell phase creates signed .cell archives and saves the public keyring.
Use the same workspace to run the DAG phase; it does not need the signing key.

Examples:
  Examples/run.sh ../linen
  Examples/run.sh --only invoice ../linen -- --dot invoice.dot
  Examples/run.sh --only cookbook
  Examples/run.sh --only invoice --phase cells --work-dir output/examples/invoice
  Examples/run.sh --only invoice --phase dag --work-dir output/examples/invoice
EOF
}

shell_checkout_arg=''
only=''
phase=''
work=''
shell_help=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) shell_help=1 ;;
    --config) shell_config_path "${2:-}"; shift ;;
    --only)
      [[ -n "${2:-}" && "$2" != -* ]] || shell_die '--only requires all, invoice or cookbook.'
      only="$2"; shift ;;
    --linen)
      [[ -n "${2:-}" && "$2" != -* ]] || shell_die '--linen requires DIR.'
      [[ -z "$shell_checkout_arg" ]] || shell_die 'Specify only one Linen checkout.'
      shell_checkout_arg="$2"; shift ;;
    --phase)
      [[ -n "${2:-}" && "$2" != -* ]] || shell_die '--phase requires all, cells or dag.'
      phase="$2"; shift ;;
    --work-dir)
      [[ -n "${2:-}" && "$2" != -* ]] || shell_die '--work-dir requires DIR.'
      work="$2"; shift ;;
    --) shift; break ;;
    -*) shell_die "Unknown option: $1 (see --help)." ;;
    *)
      [[ -z "$shell_checkout_arg" ]] || shell_die 'Specify only one Linen checkout.'
      shell_checkout_arg="$1" ;;
  esac
  shift
done

choose_example=0
if [[ -z "$only" ]]; then
  shell_setting suite LUN_EXAMPLE all
  only="$setting"
  suite_source="$setting_source"
  if [[ -t 0 && -z "${LUN_EXAMPLE:-}" ]]; then choose_example=1; fi
else
  suite_source='command line'
fi
case "$only" in
  all|invoice|cookbook) ;;
  *) shell_die "Invalid example '$only' ($suite_source); choose all, invoice or cookbook." ;;
esac
shell_checkout_setting linen LUN_LINEN_DIR ''
linen="$setting"
linen_source="$setting_source"
if [[ -z "$phase" ]]; then
  shell_setting phase LUN_EXAMPLE_PHASE all
  phase="$setting"
  phase_source="$setting_source"
else
  phase_source='command line'
fi
case "$phase" in
  all|cells|dag) ;;
  *) shell_die "Invalid phase '$phase' ($phase_source); choose all, cells or dag." ;;
esac
if [[ -z "$work" ]]; then
  shell_checkout_arg=''
  shell_checkout_setting work_dir LUN_EXAMPLE_WORKDIR ''
  work="$setting"
  work_source="$setting_source"
else
  work_source='command line'
fi
if [[ "$shell_help" == 1 ]]; then usage; exit 0; fi

if [[ "$choose_example" == 1 ]]; then
  printf '%sLun examples%s\n' "$shell_prompt" "$shell_stderr_reset" >&2
  printf '  %s1%s  All examples\n' "$shell_prompt" "$shell_stderr_reset" >&2
  printf '  %s2%s  Invoice\n' "$shell_prompt" "$shell_stderr_reset" >&2
  printf '  %s3%s  Cookbook (graphs, producers and observables)\n' "$shell_prompt" "$shell_stderr_reset" >&2
  while true; do
    printf '%sChoose an example [%s]:%s ' "$shell_prompt" "$only" "$shell_stderr_reset" >&2
    IFS= read -r choice || shell_die 'No example selected.'
    case "$choice" in
      '') break ;;
      1|all) only=all; break ;;
      2|invoice) only=invoice; break ;;
      3|cookbook) only=cookbook; break ;;
      *) printf '%sChoose 1, 2 or 3.%s\n' "$shell_error" "$shell_stderr_reset" >&2 ;;
    esac
  done
fi
if [[ $# -gt 0 && ( "$only" == cookbook || "$phase" == cells ) ]]; then
  shell_die 'Options after -- apply to the invoice DAG walkthrough.'
fi
if [[ "$phase" != dag && -n "$linen" ]]; then
  setting="$linen"
  setting_source="$linen_source"
  shell_resolve_checkout linen
  linen="$checkout"
fi

if [[ "$phase" != dag && -z "${LUN_CELL_SIGNING_KEY:-}" ]]; then
  command=(bash "$0" --config "$shell_config" --only "$only" --phase "$phase")
  if [[ -n "$linen" ]]; then command+=(--linen "$linen"); fi
  if [[ -n "$work" ]]; then command+=(--work-dir "$work"); fi
  exec bash "$root/test/cell-compiler.sh" -- "${command[@]}" -- "$@"
fi
if [[ "$phase" == dag ]]; then
  if [[ -z "$work" ]]; then
    shell_prompt_value '--work-dir from the Cell build'
    work="$setting"
  fi
  [[ -f "$work/cell-keyring.gpg" && -d "$work/repo/.git" ]] ||
    shell_die "No completed Cell workspace at $work; run --phase cells first."
elif [[ -z "$work" ]]; then
  work="$(mktemp -d "${TMPDIR:-/tmp}/lun-example.XXXXXX")"
else
  mkdir -p "$work"
  [[ -z "$(ls -A "$work")" ]] || shell_die "Choose an empty workspace for the Cell phase: $work"
fi
work="$(cd "$work" && pwd -P)"
echo "Lun log and builds: $work"
workspace_lock="$work/.running"
mkdir "$workspace_lock" || shell_die "Workspace is in use: $work"
cleanup() {
  if [[ -n "${lun_pid:-}" ]]; then
    kill "$lun_pid" 2>/dev/null || true
    wait "$lun_pid" 2>/dev/null || true
  fi
  rmdir "$workspace_lock"
}
trap cleanup EXIT

# Stage each selected project in the same disposable local Git repository.
repo="$work/repo"
stage_project() {
  local project="$1" path
  mkdir -p "$repo/$project"
  (cd "$here/$project" && tar --exclude .lake -cf - .) | (cd "$repo/$project" && tar -xf -)
  if [[ -n "$linen" ]]; then
    path="${linen//\\/\\\\}"
    path="${path//\"/\\\"}"
    # Replace the Git pin in the copied Lakefile, preserving its library declarations.
    LUN_EXAMPLE_LINEN="$path" awk '
      /^git = / { print "path = \"" ENVIRON["LUN_EXAMPLE_LINEN"] "\""; next }
      /^rev = / { next }
      { print }
    ' "$here/$project/lakefile.toml" > "$repo/$project/lakefile.toml"
    (cd "$repo/$project" && lake update >&2)
  fi
}
if [[ "$phase" != dag ]]; then
  if [[ "$only" != cookbook ]]; then stage_project pricing; fi
  if [[ "$only" != invoice ]]; then stage_project guide/project; fi
  git -C "$repo" init -q -b main
  git -C "$repo" add -A
  git -C "$repo" -c user.email=example@lun -c user.name=example -c commit.gpgsign=false commit -q -m examples
else
  unset LUN_CELL_SIGNING_KEY LUN_CELL_SIGNING_HOME
  export LUN_CELL_KEYRING="$work/cell-keyring.gpg"
fi
commit="$(git -C "$repo" rev-parse HEAD)"

# Build the launcher tools and surface Lake's diagnostics if they fail.
if ! (cd "$root" && lake build --wfail lun lun-example lun-test-peer) >"$work/tools.log" 2>&1; then
  cat "$work/tools.log" >&2
  exit 1
fi
port="$("$root/.lake/build/bin/lun-test-peer" port)"
LUN_WORKDIR="$work/lun" LUN_PORT="$port" LUN_ALLOW_LOCAL=1 LUN_TOKEN=example \
  LUN_TEMP_ROOT="$work/temporary" LUN_ID_SALT="example:$work" \
  LUN_LIAISON_SDK_PATH="${LUN_LIAISON_SDK_PATH:-$root/.lake/packages/liaison}" \
  "$root/.lake/build/bin/lun" >>"$work/lun.log" 2>&1 &
lun_pid=$!
for _ in $(seq 50); do curl -sf "http://127.0.0.1:$port/_health" >/dev/null && break; sleep 0.2; done
curl -sf "http://127.0.0.1:$port/_health" >/dev/null || { cat "$work/lun.log" >&2; exit 1; }

run_example() {
  "$root/.lake/build/bin/lun-example" --lun "http://127.0.0.1:$port" --token example \
    --repo "file://$repo" --commit "$commit" "$@"
}
run_phase() {
  local stage="$1"
  shift
  if [[ "$only" != cookbook ]]; then
    shell_heading "== Invoice: $stage =="
    run_example --phase "$stage" --path pricing "$@"
  fi
  if [[ "$only" != invoice ]]; then
    shell_heading "== Cookbook: $stage =="
    run_example --phase "$stage" --path guide/project --cookbook "$here/guide"
  fi
}
if [[ "$phase" != dag ]]; then
  run_phase cells
  cp "$LUN_CELL_KEYRING" "$work/cell-keyring.gpg"
fi
if [[ "$phase" != cells ]]; then run_phase dag "$@"; fi
