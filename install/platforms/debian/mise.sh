# shellcheck shell=bash
# Debian's shared mise/Pi setup. Callers supply SCRIPT_DIR and DRY_RUN and
# source install/lib/common.sh before calling these helpers.
MISE_INSTALLER_URL="https://mise.run"
MISE_DEFAULT_BIN="$HOME/.local/bin/mise"
MISE_CONFIG_TARGET="$SCRIPT_DIR/mise.toml"
MISE_CONFIG_DIR_PATH="${MISE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/mise}"
MISE_CONFIG_LINK_PATH="$MISE_CONFIG_DIR_PATH/conf.d/dotfiles-debian.toml"

find_debian_mise() {
  local layout_hint="$1" collision_hint="$2"
  if [[ ! -f "$MISE_CONFIG_TARGET" ]]; then
    printf 'ERROR: Missing mise config: %s\n' "$MISE_CONFIG_TARGET" >&2
    exit 1
  fi
  if [[ -n "${MISE_GLOBAL_CONFIG_FILE:-}" || "$MISE_CONFIG_DIR_PATH" != /* ]]; then
    printf 'ERROR: Pi setup requires an absolute mise config directory with no MISE_GLOBAL_CONFIG_FILE override. %s\n' "$layout_hint" >&2
    exit 1
  fi
  mise_bin="$(type -P mise || true)"
  # Bash may not have the standalone install on PATH yet.
  if [[ -z "$mise_bin" && -f "$MISE_DEFAULT_BIN" && -x "$MISE_DEFAULT_BIN" ]]; then
    mise_bin="$MISE_DEFAULT_BIN"
  elif [[ -z "$mise_bin" && (-e "$MISE_DEFAULT_BIN" || -L "$MISE_DEFAULT_BIN") ]]; then
    printf 'ERROR: Cannot install mise over %s. %s\n' "$MISE_DEFAULT_BIN" "$collision_hint" >&2
    exit 1
  fi
}

print_debian_mise_plan() {
  if [[ -n "$mise_bin" ]]; then
    printf '  mise: reuse %s\n' "$mise_bin"
  else
    printf '  mise: install from %s to %s\n' "$MISE_INSTALLER_URL" "$MISE_DEFAULT_BIN"
  fi
  printf '  Pi: link %s and install the configured version\n' "$MISE_CONFIG_LINK_PATH"
}

install_mise() (
  local destination="$1" curl_hint="$2" installer
  require_cmd curl "$curl_hint"
  installer="$(mktemp)"
  trap 'rm -f -- "$installer"' EXIT
  curl --fail --silent --show-error --location --retry 3 --proto '=https' \
    --output "$installer" "$MISE_INSTALLER_URL"
  MISE_INSTALL_PATH="$destination" sh "$installer"
  [[ -x "$destination" ]]
)

setup_debian_mise() {
  local curl_hint="$1"
  if [[ -z "$mise_bin" ]]; then
    mise_bin="$MISE_DEFAULT_BIN"
    if ((! DRY_RUN)); then
      install_mise "$mise_bin" "$curl_hint"
    fi
  fi
  run_cmd mkdir -p -- "$MISE_CONFIG_DIR_PATH/conf.d"
  link_with_backup "$MISE_CONFIG_TARGET" "$MISE_CONFIG_LINK_PATH"
  # Only install Pi, and ignore the configuration of the calling project.
  run_cmd env MISE_PARANOID=1 "$mise_bin" --cd / install --yes pi
}
