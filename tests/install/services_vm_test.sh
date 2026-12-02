#!/usr/bin/env bash
set -euo pipefail

# Exercises Debian bootstrap and the util-linux implementation of script(1).
if [[ ! -r /etc/debian_version ]]; then
  printf 'skip - services VM test requires Debian/Ubuntu\n'
  exit 0
fi

repo_dir="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
bootstrap="$repo_dir/install/bootstrap.sh"
installer="$repo_dir/install/platforms/debian/services-vm.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
home="$work/home"
bin="$home/.local/bin"
shim_dir="$home/.local/share/mise/shims"
unit="$home/.config/systemd/user/orca-serve.service"
log="$work/calls"
systemd_analyze=$(type -P systemd-analyze)
export MOCK_LOG="$log" MOCK_IP_FILE="$work/ip"
mkdir -p "$bin" "$work/stubs" "$work/runtime"

cat >"$work/stubs/forbidden" <<'EOF'
#!/bin/sh
printf 'forbidden: %s\n' "$0" >>"$MOCK_LOG"
exit 99
EOF
chmod +x "$work/stubs/forbidden"
for tool in apt-get sudo curl systemctl loginctl chsh git; do
  ln -s forbidden "$work/stubs/$tool"
done
cat >"$work/stubs/dpkg-query" <<'EOF'
#!/bin/sh
if [ "$#" = 3 ] && [ "$3" = tailscale ]; then
  printf 'installed|ok'
else
  printf 'unexpected dpkg query\n' >>"$MOCK_LOG"
  exit 99
fi
EOF
chmod +x "$work/stubs/dpkg-query"

cat >"$bin/mise" <<'EOF'
#!/bin/sh
if [ "$#" = 5 ] && [ "$*" = '--cd / install --yes pi' ] && [ "$MISE_PARANOID" = 1 ]; then
  printf 'mise install pi\n' >>"$MOCK_LOG"
  mkdir -p "$HOME/.local/share/mise/shims"
  ln -snf "$HOME/.local/bin/mise" "$HOME/.local/share/mise/shims/pi"
elif [ "${0##*/}" = pi ]; then
  printf 'pi via mise shim\n'
else
  exit 99
fi
EOF
cat >"$bin/codex" <<'EOF'
#!/bin/sh
printf 'codex binary\n'
EOF
cat >"$bin/tailscale" <<'EOF'
#!/bin/sh
printf 'tailscale %s\n' "$*" >>"$MOCK_LOG"
case "$*" in
  'ip -4') cat "$MOCK_IP_FILE" ;;
  'wait --timeout=45s') test -s "$MOCK_IP_FILE" ;;
  'ip --assert='*) test "${2#--assert=}" = "$(cat "$MOCK_IP_FILE")" ;;
  *) exit 99 ;;
esac
EOF
ln -s "$work/stubs/forbidden" "$bin/tailscaled"
cat >"$bin/orca-ide" <<'EOF'
#!/bin/sh
printf 'orca %s\n' "$*" >>"$MOCK_LOG"
command -v pi
command -v codex
pi --version
codex --version
EOF
cat >"$work/stubs/systemd-analyze" <<'EOF'
#!/bin/sh
[ "$*" = '--user unit-paths' ] || exit 99
printf '%s\n' "$HOME/.config/systemd/user" "$HOME/vendor-units"
EOF
chmod +x "$bin"/* "$work/stubs/systemd-analyze"
PATH="$work/stubs:$bin:/usr/bin:/bin"
export HOME="$home" PATH TERM=dumb SHELL=/bin/sh
unset BASH_ENV ZDOTDIR XDG_CONFIG_HOME XDG_DATA_HOME MISE_CONFIG_DIR MISE_DATA_DIR MISE_GLOBAL_CONFIG_FILE

plan=$(sh "$bootstrap" --dry-run --skip-packages --skip-plugins)
[[ $plan != *Orca* && $plan != *Tailscale* && ! -e $log && ! -e $home/.config ]]
mkdir -p "$work/default-home"
HOME="$work/default-home" sh "$bootstrap" --yes --skip-packages --skip-plugins </dev/null
[[ -L $work/default-home/.zshrc && ! -e $work/default-home/.config && ! -e $log ]]
plan=$(bash "$installer" --dry-run)
[[ $plan == *'reuse'* && $plan == *'Pi'* && $plan == *'Codex'* && ! -e $log && ! -e $home/.config ]]
plan=$(bash "$installer" --configure-orca --dry-run)
[[ $plan == *'no enable/start'* && ! -e $log && ! -e $home/.config ]]
if bash "$installer" </dev/null >"$work/refused" 2>&1; then
  printf 'non-interactive installation did not require --yes\n' >&2
  exit 1
fi
grep -Fq 'Pass --yes' "$work/refused"
printf 'n\n' | script -qe -c "bash '$installer'" /dev/null >"$work/declined"
grep -Fq 'Cancelled.' "$work/declined"
printf 'n\n' | script -qe -c "bash '$installer' --configure-orca" /dev/null >"$work/declined-service"
grep -Fq 'Cancelled.' "$work/declined-service"
[[ ! -e $log && ! -e $home/.config ]]

bash "$installer" --yes </dev/null
bash "$installer" --yes </dev/null
[[ $(grep -Fxc 'mise install pi' "$log") == 2 && $(wc -l <"$log") == 2 ]]
[[ -L $home/.config/mise/conf.d/dotfiles-debian.toml && -x $shim_dir/pi && ! -e $unit ]]
[[ ! -e $home/.zprofile && ! -e $home/.zshrc && ! -e $home/.profile && ! -e $home/.bash_profile ]]

for bad in '' '0.0.0.0' '192.0.2.10' '100.64.0.256' $'100.64.0.1\n100.64.0.2'; do
  printf '%s\n' "$bad" >"$MOCK_IP_FILE"
  if bash "$installer" --configure-orca --yes; then
    printf 'unsafe bind accepted: %q\n' "$bad" >&2
    exit 1
  fi
  [[ ! -e $unit ]]
done
printf '%s\n' 100.64.1.20 >"$MOCK_IP_FILE"
mkdir -p "$home/vendor-units"
printf 'operator unit\n' >"$home/vendor-units/orca-serve.service"
if bash "$installer" --configure-orca --yes; then
  printf 'shadowed operator unit\n' >&2
  exit 1
fi
[[ ! -e $unit && $(<"$home/vendor-units/orca-serve.service") == 'operator unit' ]]
rm "$home/vendor-units/orca-serve.service"
mkdir -p "$home/vendor-units/default.target.wants"
ln -s "$unit" "$home/vendor-units/default.target.wants/orca-serve.service"
if bash "$installer" --configure-orca --yes; then
  printf 'staged a service with stale enablement\n' >&2
  exit 1
fi
[[ ! -e $unit ]]
rm "$home/vendor-units/default.target.wants/orca-serve.service"
bash "$installer" --configure-orca --yes
snapshot=$(<"$unit")
bash "$installer" --configure-orca --yes
[[ $(<"$unit") == "$snapshot" ]]
if grep -Eq '^(forbidden:|orca )' "$log"; then
  printf 'installer invoked a forbidden command or started Orca\n' >&2
  exit 1
fi
[[ ! -e $home/.config/systemd/user/default.target.wants ]]
env -i HOME="$home" PATH=/usr/bin:/bin XDG_RUNTIME_DIR="$work/runtime" \
  "$systemd_analyze" --user --man=no verify "$unit"

# Execute the generated unit's pre-start and ExecStart lines without a login
# shell, manager, network, or live service. No PATH is inherited from this test.
readarray -t guard < <(grep '^ExecStartPre=' "$unit" | cut -d= -f2-)
read -ra launch <<<"$(grep '^ExecStart=' "$unit" | cut -d= -f2-)"
service_path=$(grep '^Environment=PATH=' "$unit" | cut -d= -f3-)
service_run() {
  local line
  local -a argv
  for line in "${guard[@]}"; do
    read -ra argv <<<"$line"
    env -i HOME="$home" PATH="$service_path" MOCK_LOG="$log" MOCK_IP_FILE="$MOCK_IP_FILE" "${argv[@]}" || return
  done
  env -i HOME="$home" PATH="$service_path" MOCK_LOG="$log" MOCK_IP_FILE="$MOCK_IP_FILE" "${launch[@]}"
}
for bad in '' 100.64.1.21; do
  printf '%s' "$bad" >"$MOCK_IP_FILE"
  if service_run || grep -Fq 'orca ' "$log"; then
    printf 'service launched without its configured Tailscale IP\n' >&2
    exit 1
  fi
done
printf '%s\n' 100.64.1.20 >"$MOCK_IP_FILE"
runtime=$(service_run)
grep -Fxq "$shim_dir/pi" <<<"$runtime"
grep -Fxq "$bin/codex" <<<"$runtime"
grep -Fxq 'pi via mise shim' <<<"$runtime"
grep -Fxq 'codex binary' <<<"$runtime"
grep -Fxq 'orca serve --supervise --no-pairing --port 6768 --bind 100.64.1.20 --pairing-address 100.64.1.20 --refuse-public' "$log"
# In an isolated PATH with no preinstalled Orca/Codex, a corrupt bundle must
# be rejected by real sha256sum before extraction or Codex installer execution.
fresh_home="$work/fresh-home"
fresh_path="$work/fresh-path"
mkdir -p "$fresh_home/.local/bin" "$fresh_path"
cp "$bin/mise" "$fresh_home/.local/bin/mise"
ln -s "$bin/tailscale" "$fresh_path/tailscale"
ln -s "$bin/tailscaled" "$fresh_path/tailscaled"
ln -s "$work/stubs/dpkg-query" "$fresh_path/dpkg-query"
for tool in dirname env mkdir mktemp ln readlink rm sha256sum uname; do
  ln -s "$(type -P "$tool")" "$fresh_path/$tool"
done
cat >"$fresh_path/curl" <<'EOF'
#!/bin/sh
case "${MOCK_ARCH}" in
  x86_64) arch=x64 ;;
  aarch64) arch=arm64 ;;
  *) exit 99 ;;
esac
while [ "$#" -gt 2 ]; do
  shift
done
case "$2" in
  "https://github.com/stablyai/orca/releases/download/v1.4.272/orca-server-linux-$arch.tar.gz")
    printf 'corrupt archive\n' >"$1" ;;
  *) printf 'unexpected URL: %s\n' "$2" >>"$MOCK_LOG"; exit 99 ;;
esac
EOF
chmod +x "$fresh_path/curl"
if HOME="$fresh_home" PATH="$fresh_path" MOCK_ARCH="$(uname -m)" /usr/bin/bash "$installer" --yes >"$work/corrupt" 2>&1; then
  printf 'accepted a corrupt Orca archive\n' >&2
  exit 1
fi
grep -Fq 'Orca server bundle checksum mismatch' "$work/corrupt"
[[ ! -e $fresh_home/.local/opt/orca-server && ! -e $fresh_home/.local/bin/codex ]]

# Exercise the fresh Codex branch with the vendor installer replaced by a
# contract stub; assert destination/PATH/stdin and that caller config is absent.
cp "$bin/orca-ide" "$fresh_path/orca-ide"
ln -s "$(type -P cat)" "$fresh_path/cat"
cat >"$fresh_path/curl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 2 ]; do
  shift
done
[ "$2" = 'https://chatgpt.com/codex/install.sh' ] || exit 99
cat >"$1" <<'INSTALLER'
#!/bin/sh
[ "$CODEX_INSTALL_DIR" = "$HOME/.local/bin" ] && [ -z "${CODEX_HOME+x}" ] && [ ! -t 0 ] || exit 99
case ":$PATH:" in
  *":$CODEX_INSTALL_DIR:"*) ;;
  *) exit 99 ;;
esac
printf '#!/bin/sh\nprintf "fresh Codex\\n"\n' >"$CODEX_INSTALL_DIR/codex"
chmod +x "$CODEX_INSTALL_DIR/codex"
INSTALLER
EOF
HOME="$fresh_home" PATH="$fresh_path" CODEX_HOME="$work/unused" /usr/bin/bash "$installer" --yes
[[ -x $fresh_home/.local/bin/codex && ! -e $work/unused && ! -e $fresh_home/.profile && ! -e $fresh_home/.zprofile ]]
printf 'ok - services VM opt-in, reuse, fail-closed bind, checksum rejection, and Codex contract\n'
