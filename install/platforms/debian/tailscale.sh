# shellcheck shell=bash
# Debian/Ubuntu services VM only; no enrollment or service-manager commands.
TAILSCALE_APT=https://pkgs.tailscale.com/stable
# Official binary keyring, identical for the supported releases. Review a
# vendor key rotation before updating this pin; never auto-trust a new key.
TAILSCALE_KEY_SHA256=3e03dacf222698c60b8e2f990b809ca1b3e104de127767864284e6c228f1fb39

# This is a read-only probe. Empty stdout with dpkg-query status 1 means absent;
# don't turn an inspection error or a residual status into a fresh install.
tailscale_package_status() {
  local status result
  if status=$(env -u DPKG_ADMINDIR -u DPKG_ROOT dpkg-query -W -f="\${db:Status-Status}|\${db:Status-Eflag}" "$1" 2>/dev/null); then
    printf '%s' "$status"
  else
    result=$?
    [[ $result == 1 && -z "$status" ]] || fail "Could not inspect dpkg status for $1."
    printf 'absent'
  fi
}

tailscale_check_clean_host() {
  local root="$1" pkg status path result
  for pkg in tailscale tailscale-archive-keyring; do
    status=$(tailscale_package_status "$pkg") || exit 1
    [[ $status == absent || $status == 'not-installed|ok' ]] ||
      fail "Refusing to install over residual or incomplete $pkg package status ($status); have the administrator review dpkg."
  done
  for path in "$root"/{etc/tailscale,etc/default/tailscaled,etc/init.d/tailscaled,var/lib/tailscale,var/cache/tailscale,var/snap/tailscale,run/tailscale} \
    "$root"/{bin,usr/bin,usr/local/bin}/tailscale "$root"/{sbin,usr/sbin,usr/local/sbin}/tailscaled \
    "$root"/{etc,run,lib,usr/lib}/systemd/system/tailscaled.service{,.d} \
    "$root"/{etc,run}/systemd/system/*.wants/tailscaled.service; do
    [[ ! -e "$path" && ! -L "$path" ]] || fail "Refusing to install over existing Tailscale state or service configuration: $path"
  done
  for path in "$ts_key" "$ts_source" "$root"/etc/apt/.dotfiles-tailscale.* \
    "$root"/etc/apt/{keyrings,trusted.gpg.d,sources.list.d,preferences.d}/*tailscale* "$root"/usr/share/keyrings/*tailscale*; do
    [[ ! -e "$path" && ! -L "$path" ]] || fail "Refusing to install over existing Tailscale APT configuration: $path"
  done
  for path in "$root"/etc/apt/{sources.list,preferences,sources.list.d/*.list,sources.list.d/*.sources,preferences.d/*}; do
    [[ -e "$path" || -L "$path" ]] || continue
    [[ -f "$path" && -r "$path" ]] || fail "Could not inspect APT configuration: $path"
    if grep -Ei 'tailscale' "$path" >/dev/null; then
      fail "Refusing to install over existing Tailscale APT configuration: $path"
    else
      result=$?
      [[ $result == 1 ]] || fail "Could not inspect APT configuration: $path"
    fi
  done
  [[ -d "${ts_source%/*}" && ! -L "${ts_source%/*}" ]] || fail "Expected a regular APT source directory: ${ts_source%/*}"
  path="${ts_key%/*}"
  [[ ! -L "$path" && (! -e "$path" || -d "$path") ]] || fail "Expected a regular APT keyring directory: $path"
}

tailscale_plan() {
  local root="$1" daemon pkg status ID='' VERSION_CODENAME=''
  ts_bin=$(find_tool tailscale "$root/usr/bin/tailscale" "$root/usr/local/bin/tailscale" "$root/bin/tailscale")
  daemon=$(find_tool tailscaled "$root/usr/sbin/tailscaled" "$root/usr/local/sbin/tailscaled" "$root/sbin/tailscaled")
  if [[ -n "$ts_bin" || -n "$daemon" ]]; then
    [[ -n "$ts_bin" && -n "$daemon" ]] || fail 'Only one of tailscale and tailscaled is installed; have the administrator inspect the existing deployment.'
    require_cmd dpkg-query 'Cannot distinguish installed Tailscale binaries from an interrupted package install.'
    status=$(tailscale_package_status tailscale) || exit 1
    case "$status" in
      'installed|ok' | absent | 'not-installed|ok') ;;
      *) fail "Found Tailscale binaries with residual or incomplete package status ($status); have the administrator review dpkg." ;;
    esac
    printf '  Tailscale: reuse %s and %s (no privileged or service operations)\n' "$ts_bin" "$daemon"
    return
  fi
  # shellcheck source=/dev/null
  source "$root/etc/os-release"
  case "$ID/$VERSION_CODENAME" in
    debian/bookworm | debian/trixie | ubuntu/jammy | ubuntu/noble | ubuntu/resolute) ;;
    *) fail "Unsupported Tailscale APT release: $ID/$VERSION_CODENAME. Use the vendor instructions or an existing install." ;;
  esac
  ts_distribution="$ID"
  ts_codename="$VERSION_CODENAME"
  ts_key="$root/etc/apt/keyrings/dotfiles-tailscale.gpg"
  ts_source="$root/etc/apt/sources.list.d/dotfiles-tailscale.list"
  ts_dependencies=()
  require_cmd dpkg-query 'Tailscale APT provisioning needs Debian package metadata.'
  tailscale_check_clean_host "$root"
  for pkg in iptables iproute2; do
    status=$(tailscale_package_status "$pkg") || exit 1
    case "$status" in
      'installed|ok') ;;
      absent | 'not-installed|ok') ts_dependencies+=("$pkg") ;;
      *) fail "Dependency $pkg has unexpected dpkg status ($status); have the administrator review dpkg." ;;
    esac
  done
  printf '  Tailscale: verify the vendor signing key and add the signed %s/%s %s APT source\n' \
    "$TAILSCALE_APT" "$ts_distribution" "$ts_codename"
  printf '             write %s and %s (no replacement)\n' "$ts_key" "$ts_source"
  if ((${#ts_dependencies[@]})); then
    printf '             refresh standard APT sources and install missing OS dependencies: %s\n' "${ts_dependencies[*]}"
  fi
  printf '             refresh the vendor source and install tailscale using sudo (administrator privileges)\n'
  printf '             the package postinst may enable/start tailscaled and create local daemon state\n'
  printf '             no enrollment, configuration of the daemon, or Serve/Funnel changes\n'
}

cleanup_tailscale_install() {
  local result="$1" scratch="$2" stage="$3" sudo_used="$4"
  rm -rf -- "$scratch"
  if [[ -n "$stage" ]]; then
    # Only remove our own temporary root staging files, not published files.
    if ! sudo -- /usr/bin/rm -f -- "$stage/key.gpg" "$stage/source.list" || ! sudo -- /usr/bin/rmdir -- "$stage"; then
      printf 'WARNING: Could not remove Tailscale staging directory %s; have the administrator inspect it.\n' "$stage" >&2
      result=1
    fi
  fi
  if ((result != 0 && sudo_used)); then
    printf '%s\n' 'ERROR: Tailscale package provisioning failed; partial changes may remain.' \
      'Have the administrator inspect APT source/key files, dpkg status, and tailscaled before retrying; nothing is automatically rolled back.' >&2
  fi
  exit "$result"
}

# Only called after confirmation. Can't use `sudo sh ...` or an upstream
# installer at root: fixed utilities publish only the verified source and key.
tailscale_install() (
  local root="$1" scratch stage='' source_digest sudo_used=0
  local -a apt_env=(-u APT_CONFIG) apt_security apt_vendor apt_install
  if ((YES)); then
    apt_env+=(DEBIAN_FRONTEND=noninteractive)
  fi
  apt_security=(
    -o Acquire::AllowInsecureRepositories=false
    -o Acquire::AllowDowngradeToInsecureRepositories=false
    -o APT::Get::AllowUnauthenticated=false
  )
  # Use only this authenticated source for the Tailscale package; don't let a
  # same-named package from the distro or a third party win candidate selection.
  apt_vendor=(-o "Dir::Etc::sourcelist=$ts_source" -o Dir::Etc::sourceparts=-)
  apt_install=(install -y --no-remove --no-upgrade --no-install-recommends)
  require_cmd sudo 'Adding the signed Tailscale APT source and package needs administrator approval.'
  require_cmd curl 'Install curl to fetch the Tailscale signing key.'
  scratch=$(mktemp -d)
  trap 'cleanup_tailscale_install "$?" "$scratch" "$stage" "$sudo_used"' EXIT
  download "$TAILSCALE_APT/$ts_distribution/$ts_codename.noarmor.gpg" "$scratch/key.gpg" || fail 'Could not download the Tailscale signing key.'
  printf '%s  %s\n' "$TAILSCALE_KEY_SHA256" "$scratch/key.gpg" | sha256sum --check --strict --status - ||
    fail 'Tailscale signing key checksum mismatch; stop and review upstream key changes.'
  printf 'deb [signed-by=%s] %s/%s %s main\n' "$ts_key" "$TAILSCALE_APT" "$ts_distribution" "$ts_codename" >"$scratch/source.list"
  source_digest=$(sha256sum "$scratch/source.list")
  tailscale_check_clean_host "$root"
  sudo_used=1
  if ((${#ts_dependencies[@]})); then
    sudo -- /usr/bin/env "${apt_env[@]}" /usr/bin/apt-get "${apt_security[@]}" update --error-on=any
    sudo -- /usr/bin/env "${apt_env[@]}" /usr/bin/apt-get "${apt_security[@]}" "${apt_install[@]}" "${ts_dependencies[@]}"
  fi
  tailscale_check_clean_host "$root"
  # Reject a replacement of the exact destination even if another process
  # created it after the checks. Stage privately as root, verify after copying,
  # then publish with hard links that never clobber an existing file.
  if [[ ! -d "${ts_key%/*}" ]]; then
    sudo -- /usr/bin/mkdir --mode=0755 -- "${ts_key%/*}"
  fi
  stage=$(sudo -- /usr/bin/mktemp -d -- "$root/etc/apt/.dotfiles-tailscale.XXXXXXXX")
  if [[ "$stage" != "$root"/etc/apt/.dotfiles-tailscale.???????? ]]; then
    stage=''
    fail 'Could not identify the private APT staging directory.'
  fi
  sudo -- /usr/bin/install -m 0644 -- "$scratch/key.gpg" "$stage/key.gpg"
  sudo -- /usr/bin/install -m 0644 -- "$scratch/source.list" "$stage/source.list"
  printf '%s  %s\n' "$TAILSCALE_KEY_SHA256" "$stage/key.gpg" "${source_digest%% *}" "$stage/source.list" |
    sudo -- /usr/bin/sha256sum --check --strict --status -
  sudo -- /usr/bin/ln -T -- "$stage/key.gpg" "$ts_key"
  sudo -- /usr/bin/ln -T -- "$stage/source.list" "$ts_source"
  sudo -- /usr/bin/env "${apt_env[@]}" /usr/bin/apt-get "${apt_security[@]}" "${apt_vendor[@]}" \
    -o APT::Get::List-Cleanup=false update --error-on=any
  sudo -- /usr/bin/env "${apt_env[@]}" /usr/bin/apt-get "${apt_security[@]}" "${apt_vendor[@]}" "${apt_install[@]}" tailscale
  printf '%s\n' 'Tailscale package installed. Enrollment remains an operator action.'
)
