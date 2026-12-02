#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(CDPATH='' cd -- "$SCRIPT_DIR/../../.." && pwd)"
# shellcheck source=install/lib/common.sh
source "$REPO_DIR/install/lib/common.sh"
# shellcheck source=install/platforms/debian/mise.sh
source "$SCRIPT_DIR/mise.sh"
# shellcheck source=install/platforms/debian/tailscale.sh
source "$SCRIPT_DIR/tailscale.sh"

DRY_RUN=0
VERBOSE=0
YES=0
CONFIGURE=0
ORCA_VERSION=1.4.272
ORCA_INSTALL="$HOME/.local/opt/orca-server"
CODEX_INSTALLER_URL=https://chatgpt.com/codex/install.sh
USER_BIN="$HOME/.local/bin"
SHIMS="$HOME/.local/share/mise/shims"
UNIT_NAME=orca-serve.service
UNIT_DIR="$HOME/.config/systemd/user"

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  printf '%s\n' 'Usage: services-vm.sh [--configure-orca] [--dry-run | --yes]' \
    'Install/reuse Tailscale, mise Pi, headless Orca and Codex (no shell changes).' \
    'A missing Tailscale package needs sudo and may start tailscaled; enrollment is separate.' \
    '--configure-orca: only stage the private systemd user unit; never enable/start it.'
}

confirm() {
  local answer
  if ((DRY_RUN)); then
    printf 'Dry run: no changes made.\n'
    exit 0
  fi
  if ((YES)); then
    return
  fi
  [[ -t 0 ]] || fail 'Pass --yes to run non-interactively or --dry-run to preview.'
  if ! read -r -p 'Proceed with these changes? [y/N]: ' answer; then
    answer=''
  fi
  case "$answer" in
    y | Y | yes | YES) ;;
    *)
      printf 'Cancelled.\n'
      exit 0
      ;;
  esac
}

# These absolute paths go into a systemd unit. Reject expansion, quoting, and
# PATH separators rather than letting shell or systemd reinterpret them.
unit_path_safe() {
  local LC_ALL=C
  [[ "$1" =~ ^/[a-zA-Z0-9_./+-]+$ ]]
}

find_tool() {
  local name="$1" fallback found
  shift
  found=$(type -P "$name" || true)
  if [[ -z "$found" ]]; then
    for fallback in "$@"; do
      if [[ -f "$fallback" && -x "$fallback" ]]; then
        found="$fallback"
        break
      fi
    done
  fi
  if [[ -n "$found" ]]; then
    unit_path_safe "$found" || fail "Use an absolute, systemd-safe path for $name: $found"
    [[ -f "$found" && -x "$found" ]] || fail "Not an executable file: $found"
  fi
  printf '%s' "$found"
}

download() {
  curl -q --fail --silent --show-error --location --retry 3 --proto '=https' \
    --proto-redir '=https' --output "$2" "$1"
}

install_orca() (
  local arch digest stage
  case "$(uname -m)" in
    x86_64)
      arch=x64
      digest=7d6186b5ece0bf7cd3466e967f7f0b59ac54ccde5060d157b66218a468daf7df
      ;;
    aarch64)
      arch=arm64
      digest=fb0cec993d7427dbcf111ba37a8d552015b42b67c62825d759542d76794e8483
      ;;
    *) fail 'Orca server bundle supports only x86_64 and aarch64.' ;;
  esac
  mkdir -p -- "${ORCA_INSTALL%/*}"
  stage=$(mktemp -d "${ORCA_INSTALL%/*}/.orca-server.XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  download "https://github.com/stablyai/orca/releases/download/v$ORCA_VERSION/orca-server-linux-$arch.tar.gz" "$stage/server.tar.gz"
  printf '%s  %s\n' "$digest" "$stage/server.tar.gz" | sha256sum --check --status - || fail 'Orca server bundle checksum mismatch.'
  mkdir -- "$stage/server"
  tar -xzf "$stage/server.tar.gz" -C "$stage/server" --strip-components=1
  [[ -x "$stage/server/bin/orca-ide" ]] || fail 'Orca bundle has no bin/orca-ide.'
  # Never replace an installed/server-owned directory, even if it appeared
  # after preflight. GNU mv -n can return success for a skipped move.
  mv -nT -- "$stage/server" "$ORCA_INSTALL"
  [[ ! -e "$stage/server" ]] || fail "Orca destination appeared during setup: $ORCA_INSTALL"
)

install_codex() (
  local installer
  installer=$(mktemp)
  trap 'rm -f -- "$installer"' EXIT
  download "$CODEX_INSTALLER_URL" "$installer"
  # The vendor installer skips startup-file edits if BIN_DIR is already on
  # PATH and does not offer to launch Codex without a terminal on stdin.
  env -i HOME="$HOME" PATH="$USER_BIN:/usr/bin:/bin" CODEX_INSTALL_DIR="$USER_BIN" \
    sh "$installer" </dev/null
  [[ -x "$USER_BIN/codex" ]] || fail 'Codex installer did not create the expected binary.'
)

valid_tailnet_ipv4() {
  local octet='(0|[1-9][0-9]{0,2})' LC_ALL=C
  [[ "$1" =~ ^100\.$octet\.$octet\.$octet$ ]] || return 1
  ((BASH_REMATCH[1] >= 64 && BASH_REMATCH[1] <= 127 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255))
}

render_unit() {
  local ip="$1" service_path="$2" tailscale_bin="$3"
  cat <<EOF
[Unit]
Description=Orca server (dotfiles services VM)
StartLimitIntervalSec=900
StartLimitBurst=5

[Service]
Type=simple
WorkingDirectory=/
Environment=HOME=$HOME
Environment=PATH=$service_path
Environment=XDG_CONFIG_HOME=$HOME/.config
Environment=XDG_DATA_HOME=$HOME/.local/share
Environment=MISE_CONFIG_DIR=$HOME/.config/mise
Environment=MISE_DATA_DIR=$HOME/.local/share/mise
Environment=ORCA_USER_DATA_PATH=$HOME/.config/orca
Environment=ORCA_SERVE_RUNTIME=orcad
UnsetEnvironment=MISE_GLOBAL_CONFIG_FILE
ExecStartPre=$tailscale_bin wait --timeout=45s
ExecStartPre=$tailscale_bin ip --assert=$ip
ExecStart=$orca_bin serve --supervise --no-pairing --port 6768 --bind $ip --pairing-address $ip --refuse-public
TimeoutStartSec=60
Restart=on-failure
RestartSec=10
TimeoutStopSec=90
KillMode=process

[Install]
WantedBy=default.target
EOF
}

stage_unit() {
  local ip service_path content paths unit_path dir candidate tailscale_bin
  [[ -n "$mise_bin" && -x "$SHIMS/pi" ]] || fail 'No mise-managed Pi shim. Run the install phase first.'
  [[ -n "$orca_bin" && -n "$codex_bin" ]] || fail 'No Orca or Codex binary. Run the install phase first.'
  tailscale_bin=$(find_tool tailscale /usr/bin/tailscale)
  [[ -n "$tailscale_bin" ]] || fail 'Install and enroll Tailscale first.'
  if ! ip=$("$tailscale_bin" ip -4) || ! valid_tailnet_ipv4 "$ip"; then
    fail 'Expected one local Tailscale IPv4 address in 100.64.0.0/10; refusing to write the unit.'
  fi
  service_path="$SHIMS:${codex_bin%/*}:${mise_bin%/*}:${orca_bin%/*}:/usr/local/bin:/usr/bin:/bin"
  [[ $(env -i HOME="$HOME" PATH="$service_path" /bin/sh -c 'command -v pi') == "$SHIMS/pi" &&
  $(env -i HOME="$HOME" PATH="$service_path" /bin/sh -c 'command -v codex') == "$codex_bin" ]] ||
    fail 'Pi or Codex is shadowed in the intended service PATH.'
  content=$(render_unit "$ip" "$service_path" "$tailscale_bin")
  unit_path="$UNIT_DIR/$UNIT_NAME"
  # Look for an existing vendor/operator unit or per-unit overrides without
  # talking to the user manager or reloading, enabling, or restarting it.
  paths=$(systemd-analyze --user unit-paths) || fail 'Cannot determine systemd user unit search paths.'
  while IFS= read -r dir; do
    [[ -n "$dir" ]] || continue
    candidate="$dir/$UNIT_NAME"
    if [[ -e "$candidate.d" || -L "$candidate.d" ]]; then
      fail "Review existing Orca service overrides before configuring: $candidate.d"
    fi
    if [[ "$candidate" != "$unit_path" && (-e "$candidate" || -L "$candidate") ]]; then
      fail "Refusing to shadow an existing service: $candidate"
    fi
    if [[ ! -e "$unit_path" && ! -L "$unit_path" ]]; then
      for candidate in "$dir"/*.{wants,requires}/"$UNIT_NAME"; do
        [[ ! -e "$candidate" && ! -L "$candidate" ]] || fail "Remove stale enablement before staging: $candidate"
      done
    fi
  done <<<"$paths"
  if [[ -e "$unit_path" || -L "$unit_path" ]]; then
    [[ -f "$unit_path" && ! -L "$unit_path" && $(<"$unit_path") == "$content" ]] ||
      fail "Refusing to overwrite $unit_path; review or migrate the existing unit manually."
    printf 'Reusing unchanged %s\n' "$unit_path"
  else
    mkdir -p -- "$UNIT_DIR"
    (
      set -o noclobber
      printf '%s\n' "$content" >"$unit_path"
    ) || fail "Could not create $unit_path without overwriting it."
    printf 'Wrote %s (not enabled or started).\n' "$unit_path"
  fi
  printf '%s\n' 'Review the effective unit before explicitly enabling it; see docs/SERVICES-VM.md.'
}

services_vm_main() {
  # Only the sourced test harness supplies another root. The CLI always uses
  # the host's actual system paths and accepts no system-root override.
  local root="$1" arg path
  shift
  for arg in "$@"; do
    case "$arg" in
      --dry-run) DRY_RUN=1 ;;
      --yes) YES=1 ;;
      --configure-orca) CONFIGURE=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) fail "Unknown option: $arg" ;;
    esac
  done

  [[ -r "$root/etc/debian_version" ]] || fail 'This installer is for Debian/Ubuntu.'
  ((EUID != 0 || DRY_RUN)) || fail 'Run as the intended service user, not root.'
  unit_path_safe "$HOME" || fail 'HOME must be absolute and contain only letters, digits, _, ., /, + or -.'
  # Keep the installer and user manager on one predictable configuration layout.
  [[ ${XDG_CONFIG_HOME:-$HOME/.config} == "$HOME/.config" && ${XDG_DATA_HOME:-$HOME/.local/share} == "$HOME/.local/share" &&
    ${MISE_DATA_DIR:-$HOME/.local/share/mise} == "$HOME/.local/share/mise" && ${MISE_CONFIG_DIR_PATH} == "$HOME/.config/mise" ]] ||
    fail 'The services VM path requires default XDG and mise directories.'
  find_debian_mise 'Use the default mise layout for this services VM.' 'Resolve the existing path manually.'
  [[ -z "$mise_bin" ]] || unit_path_safe "$mise_bin" || fail 'Use an absolute, systemd-safe mise executable path.'
  orca_bin=$(find_tool orca-ide "$ORCA_INSTALL/bin/orca-ide")
  codex_bin=$(find_tool codex "$USER_BIN/codex")

  if ((CONFIGURE)); then
    printf 'Plan: check the local Tailscale IPv4 and stage %s/%s (no enable/start).\n' "$UNIT_DIR" "$UNIT_NAME"
    confirm
    stage_unit
    return
  fi

  printf 'Services VM install plan (no shell changes; Orca is not enabled or started):\n'
  tailscale_plan "$root"
  print_debian_mise_plan
  if [[ -n "$orca_bin" ]]; then
    printf '  Orca: reuse %s\n' "$orca_bin"
  else
    [[ ! -e "$ORCA_INSTALL" && ! -L "$ORCA_INSTALL" ]] || fail "Refusing to overwrite $ORCA_INSTALL."
    printf '  Orca: install verified headless bundle v%s under %s\n' "$ORCA_VERSION" "$ORCA_INSTALL"
  fi
  if [[ -n "$codex_bin" ]]; then
    printf '  Codex: reuse %s\n' "$codex_bin"
  else
    for path in "$USER_BIN/codex" "$USER_BIN/codex-code-mode-host"; do
      [[ ! -e "$path" && ! -L "$path" ]] || fail "Refusing to overwrite $path."
    done
    printf '  Codex: install from %s to %s/codex\n' "$CODEX_INSTALLER_URL" "$USER_BIN"
  fi
  confirm
  if [[ -z "$ts_bin" ]]; then
    tailscale_install "$root"
  fi
  setup_debian_mise 'Install curl before running the services VM installer.'
  [[ -n "$orca_bin" ]] || install_orca
  [[ -n "$codex_bin" ]] || install_codex
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  services_vm_main '' "$@"
fi
