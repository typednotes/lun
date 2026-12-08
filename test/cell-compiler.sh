#!/usr/bin/env bash
# Run a local command with an isolated, disposable compiler key and keyring.
set -euo pipefail

if [[ "${1:-}" == --help || $# == 0 ]]; then
  echo "Usage: bash test/cell-compiler.sh -- COMMAND [ARGS...]"
  echo "Example: bash test/cell-compiler.sh -- test/e2e.sh ../linen"
  if [[ $# == 0 ]]; then exit 2; fi
  exit 0
fi
if [[ "$1" == -- ]]; then shift; fi
[[ $# -gt 0 ]] || { echo "Expected a command after --" >&2; exit 2; }

# Keep the GnuPG agent socket path short on macOS.
scratch="${TMPDIR:-/tmp}"
if [[ ${#scratch} -gt 60 ]]; then scratch=/tmp; fi
work="$(mktemp -d "${scratch%/}/lun-keys.XXXXXX")"
export LUN_CELL_SIGNING_HOME="$work/keys"
export LUN_CELL_KEYRING="$work/compiler.gpg"
mkdir -m 700 "$LUN_CELL_SIGNING_HOME"
cleanup() {
  gpgconf --homedir "$LUN_CELL_SIGNING_HOME" --kill gpg-agent 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
gpg_fixture() { gpg --no-options --homedir "$LUN_CELL_SIGNING_HOME" --batch "$@"; }
gpg_fixture --passphrase '' --quick-generate-key 'Lun fixture compiler <compiler@lun.example>' ed25519 sign 1d
LUN_CELL_SIGNING_KEY="$(gpg_fixture --with-colons --list-secret-keys | awk -F: '$1 == "fpr" && !seen++ {print $10}')"
[[ -n "$LUN_CELL_SIGNING_KEY" ]]
export LUN_CELL_SIGNING_KEY
gpg_fixture --export "$LUN_CELL_SIGNING_KEY" >"$LUN_CELL_KEYRING"
"$@"
