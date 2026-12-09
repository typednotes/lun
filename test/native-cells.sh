# Sourced by e2e.sh after the main build is ready. All mutations are to owned
# fixture artifacts; the subshell's trap restores them even on an assertion.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cat <<'EOF'
Native Cell checks for the Git and HTTP integration suite
Usage: test/e2e.sh [LINEN_DIR]

This helper is sourced by test/e2e.sh after it builds the signed fixtures.
Run test/e2e.sh --help to see the available settings and defaults.
EOF
  if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then exit 0; fi
  exit 2
fi
(
  status="$work/lun/builds/$id/status.json"
  driver="$work/lun/builds/$id/driver/.lake/build/bin/lun-driver"
  cell="$(jq -ce '.cells[] | select(.name == "math.double")' "$status")"
  package="$(jq -r .directory <<<"$cell")"
  pin="$(jq -r .pin <<<"$cell")"
  manifest="$package/manifest.json"
  signature="$package/manifest.asc"
  payload="$package/worker"
  sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
  jq -e '.cells | length > 0 and all(.pin | length == 64)' "$status" >/dev/null
  size="$(wc -c <"$payload")"
  [[ "$size" -gt 0 && "$size" -le 134217728 && ! "$payload" -ef "$driver" ]] ||
    fail "native payload is too large or aliases the graph executor"
  [[ "$(sha256 "$manifest")" == "$pin" ]] || fail "manifest digest differs from pin"
  jq -e '.version == 2' "$manifest" >/dev/null
  cp "$status" "$work/status.original"
  cp "$manifest" "$work/manifest.original"
  cp "$signature" "$work/signature.original"
  dd if="$payload" of="$work/payload.first" bs=1 count=1 2>/dev/null
  restore() {
    cp "$work/status.original" "$status"
    cp "$work/manifest.original" "$manifest"
    cp "$work/signature.original" "$signature"
    dd if="$work/payload.first" of="$payload" bs=1 count=1 conv=notrunc 2>/dev/null
  }
  trap restore EXIT
  step() {
    local body
    body="$(jq -nc --argjson extra "$1" '{inputs:{x:5},now:1000} + $extra')"
    api POST "/v0/builds/$id/graphs/main" "$body"
  }
  good="$(step '{}')"
  pins="$(jq -c '[.cells[] | {key:.name,value:.pin}] | from_entries' "$status")"
  expect "graph nodes and caller state bind signed cells" 200 \
    ".nodes[-1].output == \"#31\" and (.state.identity.cells | length > 0) and all(.nodes[] | select(has(\"function\")); .cell == ($pins)[.function])" "$good"
  expect "request metadata cannot replace native runtime configuration" 200 '.nodes[-1].output == "#31"' \
    "$(step '{"_cells":[],"_runtime":{"LUN_CELL_KEYRING":"/absent"}}')"

  printf 'invalid signature' >"$signature"
  expect "bad signature is refused before any effect" 400 '(.error | test("signature")) and (has("log") | not)' "$(step '{}')"
  cp "$work/signature.original" "$signature"
  printf '\n' >>"$manifest"
  expect "changed manifest fails the selected pin" 400 '.error | test("selected pin")' "$(step '{}')"
  cp "$work/manifest.original" "$manifest"
  if [[ "$(od -An -tu1 "$work/payload.first" | tr -d ' ')" == 0 ]]; then
    printf '\001'
  else
    printf '\000'
  fi | dd of="$payload" bs=1 count=1 conv=notrunc 2>/dev/null
  expect "changed worker fails the payload digest" 400 '.error | test("does not match")' "$(step '{}')"
  restore

  for field in runtimeAbi codecSha256 declaration; do
    case "$field" in
      runtimeAbi) update='.runtime.runtimeAbi = "other-abi"'; error='incompatible cell runtime';;
      codecSha256) update='.runtime.codecSha256 = ("0" * 64)'; error='incompatible cell runtime';;
      declaration) update='.revision.source.declaration = "Fixture.other"'; error='different source';;
    esac
    jq -c "$update" "$work/manifest.original" >"$manifest"
    gpg --no-options --homedir "$LUN_CELL_SIGNING_HOME" --batch --yes --no-tty \
      --pinentry-mode cancel --armor --detach-sign --local-user "$LUN_CELL_SIGNING_KEY!" \
      --output "$signature" "$manifest"
    jq --arg pin "$(sha256 "$manifest")" \
      '(.cells[] | select(.name == "math.double").pin) = $pin' "$work/status.original" >"$status"
    expect "a signed $field still needs independent host evidence" 400 \
      "(.error | test(\"$error\")) and (has(\"log\") | not)" "$(step '{}')"
  done
  restore

  for update in 'del(.cells[] | select(.name == "math.double"))' '.cells += [$cell]'; do
    jq --argjson cell "$cell" "$update" "$work/status.original" >"$status"
    expect "every computation selects exactly one pinned package" 400 \
      '.error | test("exactly one pinned package")' "$(step '{}')"
  done
  restore
  state="$(jq -c '{state}' <<<"${good#* }")"
  expect "saved outcomes are decoded against the expected type" 400 'has("error")' \
    "$(step "$(jq -c '.state.outcomes[3].output = "not a Nat"' <<<"$state")")"
  expect "saved pins cannot select another cell" 400 '.error | test("not one of this compiled graph")' \
    "$(step "$(jq -c '.state.identity.cells[0][1] = ("0" * 64)' <<<"$state")")"
  expect "restored native cells execute again" 200 '.nodes[-1].output == "#31"' "$(step '{}')"
)
