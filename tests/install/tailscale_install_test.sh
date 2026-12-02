#!/usr/bin/env bash
set -euo pipefail

if [[ ! -r /etc/debian_version ]]; then
  printf 'skip - Tailscale install test requires Debian/Ubuntu\n'
  exit 0
fi

repo_dir="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
installer="$repo_dir/install/platforms/debian/services-vm.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export FIXTURE="$work/system" MOCK_LOG="$work/log" HOME="$work/home"
export TERM=dumb SHELL=/bin/sh
unset BASH_ENV XDG_CONFIG_HOME XDG_DATA_HOME MISE_CONFIG_DIR MISE_DATA_DIR MISE_GLOBAL_CONFIG_FILE
bash_path=$(type -P bash)
bin="$work/bin"
key="$FIXTURE/etc/apt/keyrings/dotfiles-tailscale.gpg"
source_file="$FIXTURE/etc/apt/sources.list.d/dotfiles-tailscale.list"
source_line="deb [signed-by=$key] https://pkgs.tailscale.com/stable/debian trixie main"
key_text='fixture vendor key'
mkdir -p "$bin" "$HOME/.local/bin"

# No real sudo, Tailnet, APT commands, or downloads may be reachable.
for tool in bash dirname env grep mktemp mkdir ln readlink rm script uname; do
  ln -s "$(type -P "$tool")" "$bin/$tool"
done
for tool in mise orca-ide codex; do
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/$tool"
  chmod +x "$HOME/.local/bin/$tool"
done
ln -s "$HOME/.local/bin/orca-ide" "$bin/orca-ide"
cat >"$bin/curl" <<'EOF'
#!/bin/sh
printf 'curl %s\n' "$*" >>"$MOCK_LOG"
while [ "$#" -gt 2 ]; do shift; done
[ "$2" = https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg ] || exit 99
case "${SCENARIO:-}" in
  download-failure) exit 22 ;;
  wrong-key) printf 'corrupt' >"$1" ;;
  *) printf 'fixture vendor key' >"$1" ;;
esac
EOF
cat >"$bin/dpkg-query" <<'EOF'
#!/bin/sh
printf 'query %s\n' "$*" >>"$MOCK_LOG"
case "$3" in
  tailscale)
    case "${SCENARIO:-}" in
      partial) printf 'half-configured|ok'; exit 0 ;;
      dpkg-error) exit 2 ;;
    esac
    exit 1 ;;
  tailscale-archive-keyring) exit 1 ;;
  iptables|iproute2)
    [ "${SCENARIO:-}" != missing-deps ] || exit 1
    printf 'installed|ok' ;;
  *) exit 99 ;;
esac
EOF
cat >"$bin/sudo" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ $1 == -- ]]
shift
printf 'sudo %s\n' "$*" >>"$MOCK_LOG"
cmd=$1
shift
case "$cmd" in
  /usr/bin/mktemp|/usr/bin/mkdir|/usr/bin/ln|/usr/bin/rm|/usr/bin/rmdir)
    for arg; do
      [[ $arg != /* || $arg == "$FIXTURE"/etc/apt/* ]] || exit 99
    done
    if [[ ${SCENARIO:-} == collision && $cmd == /usr/bin/ln && ${!#} == *.list ]]; then
      printf 'late operator file\n' >"${!#}"
    fi
    "$cmd" "$@" ;;
  /usr/bin/install)
    [[ ${!#} == "$FIXTURE"/etc/apt/.dotfiles-tailscale.*/key.gpg ||
      ${!#} == "$FIXTURE"/etc/apt/.dotfiles-tailscale.*/source.list ]] || exit 99
    "$cmd" "$@"
    if [[ ${SCENARIO:-} == staged-tamper && ${!#} == *.list ]]; then
      printf 'incorrect source\n' >"${!#}"
    fi ;;
  /usr/bin/sha256sum)
    # Replace only the audited signing-key digest in the fixture's sudo stdin.
    # Check both the staged key and the unchanged source digest with real sha256sum.
    contents=$(</dev/stdin)
    real_key=$(/usr/bin/printf 'fixture vendor key' | /usr/bin/sha256sum)
    contents=${contents//3e03dacf222698c60b8e2f990b809ca1b3e104de127767864284e6c228f1fb39/${real_key%% *}}
    [[ $contents == *"$FIXTURE/etc/apt/.dotfiles-tailscale."* ]]
    printf '%s\n' "$contents" | "$cmd" "$@" ;;
  /usr/bin/env)
    [[ $* == *' /usr/bin/apt-get '* ]] || exit 99
    case "${SCENARIO:-}:$*" in
      apt-failure:*' update '*) exit 100 ;;
      install-failure:*' install '*) exit 100 ;;
    esac ;;
  *) exit 99 ;;
esac
EOF
cat >"$bin/sha256sum" <<'EOF'
#!/bin/sh
if [ "$1" = --check ]; then
  IFS=' ' read -r hash file
  [ "$hash" = 3e03dacf222698c60b8e2f990b809ca1b3e104de127767864284e6c228f1fb39 ] || exit 99
  printf 'fixture vendor key' | /usr/bin/cmp --silent - "$file"
else
  /usr/bin/sha256sum "$@"
fi
EOF
chmod +x "$bin"/{curl,dpkg-query,sudo,sha256sum}

reset_fixture() {
  rm -rf -- "$FIXTURE" "$MOCK_LOG"
  mkdir -p "$FIXTURE/etc/apt/sources.list.d" "$FIXTURE/usr/bin" "$FIXTURE/usr/sbin"
  printf 'ID=debian\nVERSION_CODENAME=trixie\n' >"$FIXTURE/etc/os-release"
  : >"$FIXTURE/etc/debian_version"
}

cat >"$work/drive" <<'EOF'
#!/bin/bash
# Source the normal entrypoint and call its main with fake system paths.
source "$1"
shift
services_vm_main "$FIXTURE" "$@"
EOF
run() {
  PATH="$bin" "$bash_path" "$work/drive" "$installer" "$@"
}
assert_no_sudo_or_curl() {
  if [[ -e $MOCK_LOG ]] && grep -Eq '^(sudo|curl) ' "$MOCK_LOG"; then
    printf 'unexpected package mutation or network request\n' >&2
    exit 1
  fi
}
no_writes() {
  assert_no_sudo_or_curl
  [[ ! -e $key && ! -e $source_file && ! -e $HOME/.config ]]
}
expect_fail() {
  if run "$@" </dev/null >"$work/result" 2>&1; then
    printf 'unexpected success: %s\n' "$*" >&2
    exit 1
  fi
}

reset_fixture
run --dry-run >"$work/plan"
grep -Fq 'pkgs.tailscale.com/stable/debian' "$work/plan"
grep -Fq 'sudo' "$work/plan"
grep -Fq 'enable/start tailscaled' "$work/plan"
no_writes
expect_fail
grep -Fq 'Pass --yes' "$work/result"
no_writes
printf 'n\n' | PATH="$bin" script -qe -c "/bin/bash '$work/drive' '$installer'" /dev/null >"$work/declined"
grep -Fq 'Cancelled.' "$work/declined"
no_writes

# Existing deployment, including its config/route state, is never inspected or changed.
for tool in usr/bin/tailscale usr/sbin/tailscaled; do
  cat >"$FIXTURE/$tool" <<'EOF'
#!/bin/sh
printf 'unexpected execution\n' >>"$MOCK_LOG"
exit 99
EOF
  chmod +x "$FIXTURE/$tool"
done
mkdir -p "$FIXTURE/var/lib/tailscale" "$FIXTURE/etc/apt/keyrings"
printf 'existing state' >"$FIXTURE/var/lib/tailscale/tailscaled.state"
printf 'existing operator source' >"$source_file"
rm "$MOCK_LOG"
run --yes >"$work/result"
grep -Fq 'Tailscale: reuse' "$work/result"
[[ $(wc -l <"$MOCK_LOG") == 1 && $(<"$source_file") == 'existing operator source' &&
$(<"$FIXTURE/var/lib/tailscale/tailscaled.state") == 'existing state' ]]
grep -Eq '^query .* tailscale$' "$MOCK_LOG"
rm -rf "$HOME/.config"
SCENARIO=partial expect_fail --yes
grep -Fq 'residual or incomplete package status' "$work/result"
assert_no_sudo_or_curl
rm "$MOCK_LOG" "$FIXTURE/usr/sbin/tailscaled"
expect_fail --yes
grep -Fq 'Only one of' "$work/result"
[[ ! -e $MOCK_LOG ]]

for scenario in partial dpkg-error; do
  reset_fixture
  SCENARIO="$scenario" expect_fail --yes
  grep -Eq 'residual or incomplete|Could not inspect' "$work/result"
  no_writes
done
reset_fixture
mkdir -p "$FIXTURE/var/lib/tailscale"
expect_fail --yes
grep -Fq 'existing Tailscale state' "$work/result"
no_writes
reset_fixture
printf 'URIs: https://pkgs.tailscale.com/stable/debian\n' >"$FIXTURE/etc/apt/sources.list.d/operator.sources"
expect_fail --yes
grep -Fq 'existing Tailscale APT configuration' "$work/result"
no_writes
reset_fixture
mkdir -p "${key%/*}"
printf 'operator key' >"$key"
expect_fail --yes
grep -Fq 'existing Tailscale APT configuration' "$work/result"
[[ $(<"$key") == 'operator key' ]]
assert_no_sudo_or_curl
reset_fixture
printf 'ID=ubuntu\nVERSION_CODENAME=unreviewed\n' >"$FIXTURE/etc/os-release"
expect_fail --yes
grep -Fq 'Unsupported Tailscale' "$work/result"
no_writes

reset_fixture
mv "$bin/sudo" "$work/sudo"
expect_fail --yes
grep -Fq "Missing required command 'sudo'" "$work/result"
no_writes
mv "$work/sudo" "$bin/sudo"

for scenario in download-failure wrong-key staged-tamper collision apt-failure install-failure; do
  reset_fixture
  SCENARIO="$scenario" expect_fail --yes
  if [[ $scenario == download-failure || $scenario == wrong-key ]]; then
    [[ ! -e $key && ! -e $source_file ]]
    if grep -q '^sudo ' "$MOCK_LOG"; then exit 1; fi
  else
    grep -Fq 'partial changes may remain' "$work/result"
    if [[ $scenario == staged-tamper ]]; then
      [[ ! -e $key && ! -e $source_file ]]
      if grep -Fq '/usr/bin/apt-get' "$MOCK_LOG"; then exit 1; fi
    else
      [[ -f $key && -f $source_file ]]
      if [[ $scenario == collision ]]; then
        [[ $(<"$source_file") == 'late operator file' ]]
        if grep -Fq '/usr/bin/apt-get' "$MOCK_LOG"; then exit 1; fi
      fi
      rm "$MOCK_LOG"
      expect_fail --yes
      grep -Fq 'existing Tailscale APT configuration' "$work/result"
      assert_no_sudo_or_curl
    fi
  fi
  if compgen -G "$FIXTURE/etc/apt/.dotfiles-tailscale.*" >/dev/null; then exit 1; fi
done

reset_fixture
SCENARIO=missing-deps run --yes >"$work/result"
[[ $(<"$source_file") == "$source_line" && $(<"$key") == "$key_text" ]]
grep -Fq '/usr/bin/apt-get -o ' "$MOCK_LOG"
grep -Fq 'install -y --no-remove --no-upgrade --no-install-recommends iptables iproute2' "$MOCK_LOG"
grep -Fq "Dir::Etc::sourcelist=$source_file" "$MOCK_LOG"
grep -Fq 'Dir::Etc::sourceparts=-' "$MOCK_LOG"
grep -Fq 'APT::Get::List-Cleanup=false' "$MOCK_LOG"
grep -Fq 'Acquire::AllowInsecureRepositories=false' "$MOCK_LOG"
grep -Fq 'APT::Get::AllowUnauthenticated=false' "$MOCK_LOG"
grep -Fq 'install -y --no-remove --no-upgrade --no-install-recommends tailscale' "$MOCK_LOG"
grep -Fq 'Enrollment remains an operator action' "$work/result"
[[ $(grep -cE '^sudo .*/usr/bin/apt-get ' "$MOCK_LOG") == 4 ]]
[[ $(grep -Fc "Dir::Etc::sourcelist=$source_file" "$MOCK_LOG") == 2 ]]
grep -Fq 'DEBIAN_FRONTEND=noninteractive' "$MOCK_LOG"
if grep -Eq 'sudo .*(sh -c|systemctl|tailscale (up|set|reset|serve|funnel))' "$MOCK_LOG"; then exit 1; fi
reset_fixture
printf 'y\n' | PATH="$bin" script -qe -c "/bin/bash '$work/drive' '$installer'" /dev/null >"$work/confirmed"
grep -Fq 'Enrollment remains an operator action' "$work/confirmed"
[[ $(grep -cE '^sudo .*/usr/bin/apt-get ' "$MOCK_LOG") == 2 ]]
if grep -Fq 'DEBIAN_FRONTEND=noninteractive' "$MOCK_LOG"; then exit 1; fi
printf 'ok - Tailscale reuse, approval, signed APT boundary, conflicts, and partial failures\n'
