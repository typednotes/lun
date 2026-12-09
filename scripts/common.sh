# Shared Bash UI for Lun repository launchers. Source this file; see
# Examples/run.sh --help for an entry point.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  printf 'Shared shell launcher UI. Run Examples/run.sh --help for a command.\n'
  if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then exit 0; fi
  exit 2
fi

shell_cli_init() {
  shell_section="$1"
  shell_config="${LUN_SHELL_CONFIG:-$root/scripts/defaults.toml}"
  checkout=''
  shell_bold='' shell_accent='' shell_error='' shell_reset=''
  if [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR+x}" ]]; then
    shell_bold=$'\033[1m'
    shell_accent=$'\033[36m'
    shell_reset=$'\033[0m'
  fi
  if [[ -t 2 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR+x}" ]]; then
    shell_error=$'\033[1;31m'
    shell_prompt=$'\033[1;33m'
    shell_stderr_reset=$'\033[0m'
  else
    shell_prompt='' shell_stderr_reset=''
  fi
}

shell_heading() {
  printf '%s%s%s%s\n' "$shell_bold" "$shell_accent" "$*" "$shell_reset"
}

shell_die() {
  printf '%serror:%s %s\n' "$shell_error" "$shell_stderr_reset" "$*" >&2
  exit 2
}

shell_prompt_value() {
  local label="$1"
  [[ -t 0 ]] || shell_die "Missing $label (see --help)."
  printf '%s%s:%s ' "$shell_prompt" "$label" "$shell_stderr_reset" >&2
  IFS= read -r setting && [[ -n "$setting" ]] || shell_die "No value entered for $label."
  setting_source='interactive input'
}

# Read the deliberately small TOML subset used by the launchers: tables with
# bare keys and double-quoted strings. Values are data, never shell code.
shell_config_value() {
  local key="$1"
  awk -v table="$shell_section" -v key="$key" '
    /^[[:space:]]*\[[A-Za-z_][A-Za-z0-9_]*\][[:space:]]*(#.*)?$/ {
      section = $0
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*$/, "", section)
    }
    section == table && $0 ~ ("^[[:space:]]*" key "[[:space:]]*=") {
      value = $0
      sub(/^[^=]*=[[:space:]]*/, "", value)
      if (found || value !~ /^"[^"\\]*"[[:space:]]*(#.*)?$/) {
        invalid = 1
        exit
      }
      sub(/^"/, "", value)
      sub(/".*$/, "", value)
      found = 1
    }
    END {
      if (invalid) exit 2
      if (!found) exit 3
      print value
    }
  ' "$shell_config"
}

# Set setting and setting_source, preserving an explicit empty config value.
shell_setting() {
  local key="$1" env_name="$2" fallback="$3" rc
  if [[ -n "${!env_name:-}" ]]; then
    setting="${!env_name}"
    setting_source="\$$env_name"
  else
    [[ -r "$shell_config" ]] || shell_die "Cannot read config: $shell_config"
    if setting="$(shell_config_value "$key")"; then
      setting_source="$shell_config [$shell_section].$key"
    else
      rc=$?
      [[ "$rc" == 3 ]] || shell_die "Invalid [$shell_section].$key in $shell_config (expected one double-quoted string)."
      setting="$fallback"
      setting_source='built-in fallback'
    fi
  fi
}

shell_config_path() {
  [[ -n "${1:-}" && "$1" != -* ]] || shell_die '--config requires FILE.'
  shell_config="$1"
}

# Parse the checkout argument used by the four integration launchers.
shell_checkout_options() {
  local kind="$1"
  shift
  shell_help=0
  shell_checkout_arg=''
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) shell_help=1 ;;
      --config) shell_config_path "${2:-}"; shift ;;
      "--$kind")
        [[ -n "${2:-}" && "$2" != -* ]] || shell_die "--$kind requires DIR."
        [[ -z "$shell_checkout_arg" ]] || shell_die "Specify only one $kind checkout."
        shell_checkout_arg="$2"; shift ;;
      -*) shell_die "Unknown option: $1 (see --help)." ;;
      *)
        [[ -z "$shell_checkout_arg" ]] || shell_die "Specify only one $kind checkout."
        shell_checkout_arg="$1" ;;
    esac
    shift
  done
}

shell_checkout_setting() {
  shell_checkout_env="$2"
  if [[ -n "$shell_checkout_arg" ]]; then
    setting="$shell_checkout_arg"
    setting_source='command line'
  else
    shell_setting "$@"
    if [[ -n "$setting" && "$setting_source" == "$shell_config [$shell_section].$1" && "$setting" != /* ]]; then
      setting="$root/$setting"
    fi
  fi
}

shell_resolve_checkout() {
  local kind="$1"
  if [[ -z "$setting" ]]; then shell_prompt_value "--$kind checkout directory"; fi
  [[ -d "$setting" ]] || shell_die "Checkout directory does not exist: $setting ($setting_source). Set --$kind DIR or edit $shell_config."
  checkout="$(cd "$setting" && pwd -P)"
}

shell_checkout_help() {
  local script="$1" kind="$2" description="$3" example="$4"
  shell_heading "$description"
  printf 'Usage: %s [DIR | --%s DIR] [--config FILE]\n\n' "$script" "$kind"
  printf '  -h, --help    Show this help and exit.\n'
  printf '  %-15s Select the %s checkout.\n' "--$kind DIR" "$kind"
  printf '  --config FILE Read settings from a different file (%s).\n' "$shell_config"
  printf '\nCheckout:  %s (%s)\n' "${setting:-prompt on a terminal}" "$setting_source"
  printf 'Checkout environment override: %s.\n' "$shell_checkout_env"
  printf 'Precedence: command line > environment > TOML. TOML paths are relative to the repo.\n'
  printf 'Config file: --config > LUN_SHELL_CONFIG > scripts/defaults.toml.\n'
  printf 'Example: %s\n' "$example"
}

shell_temp_root() {
  if [[ -n "${LUN_E2E_TMPDIR:-}" ]]; then
    printf '%s ($LUN_E2E_TMPDIR)' "$LUN_E2E_TMPDIR"
  elif [[ -n "${TMPDIR:-}" ]]; then
    printf '%s ($TMPDIR)' "$TMPDIR"
  else
    printf '/tmp (built-in fallback)'
  fi
}
