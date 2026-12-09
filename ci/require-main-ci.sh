#!/usr/bin/env bash
# Shared Typednotes release gate; keep publishing-repository copies identical.
# Trust boundary: GitHub's Actions API and the fetched Git refs. A PR result,
# manual CI, or another commit's success cannot authorize publication.
set -euo pipefail

fail() { printf '::error::%s\n' "$*" >&2; exit 1; }
wait_seconds=${CI_WAIT_SECONDS:-7200}
poll_seconds=${CI_POLL_SECONDS:-15}
wait_source=${CI_WAIT_SECONDS:+CI_WAIT_SECONDS}
poll_source=${CI_POLL_SECONDS:+CI_POLL_SECONDS}
usage() {
  if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR+x}" ]]; then
    printf '\033[1;36mVerify main CI for an exact release tag\033[0m\n'
  else
    printf 'Verify main CI for an exact release tag\n'
  fi
  cat <<EOF
Usage: bash ci/require-main-ci.sh WORKFLOW TAG
       bash ci/require-main-ci.sh --workflow WORKFLOW --tag TAG

  -h, --help    Show this help and exit.
  WORKFLOW      CI workflow filename, such as lean_action_ci.yml.
  TAG           Release tag, such as v1.2.3.

Missing workflow or tag prompts on a terminal. Automation must supply both.
Requires git, gh, jq, origin/main, GITHUB_REPOSITORY (owner/repo), and
GH_TOKEN with actions:read. If supplied, GITHUB_OUTPUT receives sha and tag.
CI_WAIT_SECONDS: $wait_seconds seconds (range 0–7200; ${wait_source:-built-in default}).
CI_POLL_SECONDS: $poll_seconds seconds (range 1–60; ${poll_source:-built-in default}).

Example: bash ci/require-main-ci.sh lean_action_ci.yml v1.2.3
EOF
}
prompt() {
  [[ -t 0 ]] || fail "Missing $1; pass $2 (see --help)."
  if [[ -t 2 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR+x}" ]]; then
    printf '\033[1;33m%s:\033[0m ' "$1" >&2
  else
    printf '%s: ' "$1" >&2
  fi
  IFS= read -r answer && [[ -n "$answer" ]] || fail "No $1 entered; pass $2."
}
workflow='' tag=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --workflow)
      [[ -z "$workflow" && -n "${2:-}" && "$2" != -* ]] || fail 'Pass --workflow WORKFLOW once.'
      workflow=$2; shift ;;
    --tag)
      [[ -z "$tag" && -n "${2:-}" && "$2" != -* ]] || fail 'Pass --tag TAG once.'
      tag=$2; shift ;;
    -*) fail "Unknown option: $1 (see --help)." ;;
    *)
      if [[ -z "$workflow" ]]; then workflow=$1
      elif [[ -z "$tag" ]]; then tag=$1
      else fail 'Expected one workflow filename and one tag (see --help).'
      fi ;;
  esac
  shift
done
if [[ -z "$workflow" ]]; then prompt 'CI workflow filename' --workflow; workflow=$answer; fi
if [[ -z "$tag" ]]; then prompt 'Version tag' --tag; tag=$answer; fi
[[ "$wait_seconds" =~ ^(0|[1-9][0-9]{0,4})$ && "$wait_seconds" -le 7200 ]] || fail 'CI_WAIT_SECONDS must be 0..7200'
[[ "$poll_seconds" =~ ^[1-9][0-9]?$ && "$poll_seconds" -le 60 ]] || fail 'CI_POLL_SECONDS must be 1..60'
[[ "$workflow" =~ ^[A-Za-z0-9_-]+\.ya?ml$ ]] || fail 'Invalid CI workflow filename'
[[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?(\+[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]] \
  || fail "Expected a version tag (vX.Y.Z, optionally prerelease/build): $tag"
[[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
  || fail 'GITHUB_REPOSITORY must identify the publishing repository'
[[ -n "${GH_TOKEN:-}" ]] || fail 'GH_TOKEN with actions:read is required'
for tool in git gh jq; do
  command -v "$tool" >/dev/null 2>&1 || fail "Required tool is missing: $tool"
done

# Use the actual checkout, including workflow_dispatch's selected tag, never
# GITHUB_SHA (which can name the default branch for a manual dispatch).
sha=$(git rev-parse --verify 'HEAD^{commit}')
tag_sha=$(git rev-parse --verify "refs/tags/$tag^{commit}") \
  || fail "Version tag does not exist: $tag"
[[ "$sha" == "$tag_sha" ]] || fail "Checkout HEAD does not match $tag"
git show-ref --verify --quiet refs/remotes/origin/main \
  || fail 'origin/main is missing; checkout must use fetch-depth: 0'
git merge-base --is-ancestor "$sha" refs/remotes/origin/main \
  || fail "Tag $tag is not reachable from origin/main"

# Do not filter by success: a newer pending/failed attempt must block an older
# green attempt. The workflow endpoint also binds the evidence to its filename.
endpoint="repos/$GITHUB_REPOSITORY/actions/workflows/$workflow/runs?event=push&branch=main&head_sha=$sha&per_page=1"
deadline=$((SECONDS + wait_seconds))
while true; do
  runs=$(gh api --method GET "$endpoint") || fail 'Unable to read main CI runs'
  jq -e '.workflow_runs | type == "array" and length <= 1' <<< "$runs" >/dev/null \
    || fail 'Malformed main CI evidence'
  state=$(jq -r --arg sha "$sha" '
    if (.workflow_runs | length) == 0 then "missing"
    else .workflow_runs[0] |
      if .event != "push" or .head_branch != "main" or .head_sha != $sha then "invalid"
      elif .status == "completed" then (if .conclusion == "success" then "success" else "failed" end)
      elif (.status == "queued" or .status == "in_progress" or .status == "waiting" or .status == "pending" or .status == "requested") and .conclusion == null then "pending"
      else "invalid" end
    end' <<< "$runs") || fail 'Malformed main CI evidence'
  case "$state" in
    success) break ;;
    failed) fail "Latest push-to-main run of $workflow for $sha did not succeed; rerun CI and then this publisher." ;;
    invalid) fail 'Main CI evidence has the wrong identity or status' ;;
  esac
  remaining=$((deadline - SECONDS))
  (( remaining > 0 )) || fail "Timed out waiting for push-to-main $workflow for $sha. Push main or rerun CI, then retry this publisher."
  printf 'Waiting for exact-commit main CI (%s; %ss remaining)\n' "$state" "$remaining"
  delay=$poll_seconds
  (( delay <= remaining )) || delay=$remaining
  sleep "$delay"
done
printf 'Verified %s at %s against successful main CI (%s)\n' "$tag" "$sha" "$workflow"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'sha=%s\ntag=%s\n' "$sha" "$tag" >> "$GITHUB_OUTPUT"
fi
