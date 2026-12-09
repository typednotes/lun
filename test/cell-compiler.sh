#!/usr/bin/env bash
# Run a local command with an isolated, disposable compiler key and keyring.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
. "$root/scripts/common.sh"
shell_cli_init cell_compiler
scratch="${TMPDIR:-/tmp}"
scratch_source="${TMPDIR:+TMPDIR}"
# Keep the GnuPG agent socket path short on macOS.
if [[ ${#scratch} -gt 60 ]]; then
  scratch=/tmp
  scratch_source='short path for the GnuPG agent socket'
fi

if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
  shell_heading 'Disposable Lun Cell compiler'
  cat <<EOF
Usage: bash test/cell-compiler.sh -- COMMAND [ARGS...]

  -h, --help    Show this help and exit.

Runs a command with an isolated OpenPGP signing key and public keyring, then
removes the key and agent. Requires GnuPG (gpg and gpgconf).
Missing COMMAND prompts for an executable on a terminal. Pass its arguments
on the command line after --. Non-interactive calls must supply COMMAND.

Temporary directory: $scratch (${scratch_source:-built-in fallback})
Falls back to /tmp when TMPDIR is too long for the GnuPG agent socket.
Example: bash test/cell-compiler.sh -- test/e2e.sh --linen ../linen
EOF
  exit 0
fi
if [[ "${1:-}" == -- ]]; then shift; fi
if [[ $# == 0 ]]; then
  shell_prompt_value 'COMMAND after --'
  set -- "$setting"
fi
command -v -- "$1" >/dev/null || shell_die "Executable not found: $1."
for tool in gpg gpgconf; do
  command -v "$tool" >/dev/null || shell_die "Missing $tool; install GnuPG."
done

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
