# Opt-in Debian/Ubuntu services VM

This is separate from `install/bootstrap.sh`. Use it as the intended unprivileged
service account on a Debian/Ubuntu **systemd VM** (x86-64 or arm64), not as root
or as a general WSL setup. It does not link or edit Zsh or other login-shell
files, change the login shell, or provision Agent Toolkit. The VM needs the
standard system tools (`curl`, `tar`, `sha256sum`, systemd), CA certificates,
and HTTPS access to the vendors' download endpoints. The service account must
use the default XDG and mise directories. Paths written to the unit must be
absolute and contain only letters, digits, `_`, `.`, `/`, `+`, and `-`.

## 1. Install tools and enroll Tailscale

From the dotfiles checkout, as the service account:

```sh
bash install/platforms/debian/services-vm.sh --dry-run
bash install/platforms/debian/services-vm.sh
```

The first command only prints a plan; no downloads, configuration writes, or
service operations occur. The second asks for confirmation; for a reviewed
unattended run, pass `--yes`. Declining does nothing. The installer:

- Reuses existing `tailscale` and `tailscaled` after a read-only package status
  check, without `sudo`, APT, or service operations. If both are missing on a
  clean supported host, it previews and installs the [official signed Tailscale
  package][ts] after confirmation (see below). It never enrolls nodes, resets or
  edits an existing deployment, or changes routes, Serve, or Funnel.
- Reuses the Debian bootstrap's existing mise/Pi setup and single Pi shim. It
  uses the same `conf.d/dotfiles-debian.toml` link, not a second Pi install;
  `~/.config/mise/config.toml` stays user-owned. If needed, the standard mise
  installer from `https://mise.run` installs to `~/.local/bin/mise`.
- Reuses an existing `orca-ide` (never GNOME's `orca`) or downloads the pinned
  [Orca headless release][orca-release] from GitHub, checks its pinned SHA-256,
  and extracts it to `~/.local/opt/orca-server`. There is no desktop package
  requirement for the headless bundle. No Orca process is started.
- Reuses an existing `codex` or uses the [OpenAI standalone installer][codex]
  from `https://chatgpt.com/codex/install.sh`, without Node/npm. It runs
  noninteractively with `~/.local/bin` already on its private PATH so the vendor
  installer does not update a startup file; the visible CLI is
  `~/.local/bin/codex`. The vendor installer fetches its own native release.

Downloads use `curl` and `apt-get`, as in the default Debian bootstrap. The
vendor endpoints are used for their official native packages and signing key.
Reruns reuse existing binaries rather than upgrading or replacing them.
Organize upgrades separately, and inspect the unit again if an executable path
changes. Use only one Orca host mode/profile owner at a time; stop and migrate
an existing service manually if needed.

### Missing Tailscale: package scope and recovery

Automatic Tailscale installation supports fresh Debian 12/13 and Ubuntu
22.04/24.04/26.04 with the standard `/etc/apt` layout. Only this branch uses
`sudo`, for adding a repository and installing OS packages; the user tools are
never installed as root. The program downloads the vendor's binary APT keyring
as the current user, verifies its pinned SHA-256, and publishes a `signed-by`
source plus keyring without clobbering existing files:

- `/etc/apt/keyrings/dotfiles-tailscale.gpg`
- `/etc/apt/sources.list.d/dotfiles-tailscale.list`

If `iptables` or `iproute2` is missing, the installer first refreshes the
system's existing APT sources and installs the missing dependencies. It then
refreshes the Tailscale source without cleaning unrelated index lists and uses
only that signed source to choose and install `tailscale`. No vendor shell
installer runs as root. `sudo` can still prompt for authorization, and the
package `postinst` **may enable/start `tailscaled` and create local daemon state**.
The script itself never calls `tailscale up`, `tailscale set`, Serve, Funnel,
reset, or the service manager during installation.

Do not run concurrently with other provisioning or package operations. If only
one executable is detected, or if the usual dpkg, APT, service, or state paths
show remnants of a previous installation, the script stops without taking it
over. If provisioning fails after elevation, some APT files, dependencies,
package configuration, or daemon state may remain. Do not blindly retry, purge,
or remove state: have an administrator inspect the printed paths and dpkg
status, then finish or recover the existing setup explicitly. There is no
automatic rollback or repair. Custom APT layouts/install locations and signing
key rotation require administrator review rather than bypassing the guard.

On an unenrolled VM, the operator enrolls it separately (`sudo tailscale up`)
and checks the applicable tailnet grants. A recent Tailscale with
`wait --timeout` and `ip --assert` is required. The direct-listener setup
requires normal kernel networking and a local IPv4 in `100.64.0.0/10`; there is
no userspace-networking or IPv6 fallback.

## 2. Stage the private user service, then explicitly enable it

After enrollment, as the same account:

```sh
bash install/platforms/debian/services-vm.sh --configure-orca --dry-run
bash install/platforms/debian/services-vm.sh --configure-orca
```

This second mode installs nothing. It checks `tailscale ip -4` and writes
`~/.config/systemd/user/orca-serve.service` only for a single local Tailscale IPv4.
An identical unit is reused; a different unit or per-unit drop-in found on
systemd's user search paths is not replaced. No manager reload, enable, start,
restart, pairing, login, or lingering changes are made. This also deliberately
avoids Orca's upstream `serve service install`, which enables and restarts the
unit immediately. The unit uses the documented [Orca service flags][orca] and
[Tailscale readiness checks][ts-cli]: every start waits up to 45 seconds, then
asserts the configured Tailscale IP before using a literal bind on port `6768`
with `--refuse-public`; pairing output is suppressed. A missing or changed IP
fails closed rather than falling back to a wildcard listener. Do not expose
that port through a proxy, Serve/Funnel, forwarding, or public ingress.

The unit sets its own PATH with the mise Pi shims and the selected Codex and
mise directories; the server does not rely on a Zsh/login-shell PATH. The
established user manager must see the same default XDG paths. Review the
**effective** unit (including any generic systemd drop-ins and environment) before
enabling. Do not proceed if anything overrides the private bind or PATH.

```sh
systemctl --user daemon-reload
systemctl --user cat orca-serve.service
# Only after reviewing the effective unit and tailnet access:
systemctl --user enable --now orca-serve.service
systemctl --user status orca-serve.service
ss -ltn 'sport = :6768'  # only the local Tailscale address should be listening
```

A systemd user manager must be available. Arrange lingering separately with
an administrator if the service must outlive logout. If the Tailscale IP
changes or readiness exhausts systemd's start limit, inspect the service;
resolve the cause, then review and update/re-stage the unit before a manual
restart. There is no auto-rebind or auto-migration. Use
`systemctl --user disable --now orca-serve.service` to stop and unenable it.

Use `orca-ide pair` only as a separate operator action after verifying the
listener. For the headless-only installation, the CLI is
`~/.local/opt/orca-server/bin/orca-ide`. Pair only intended clients and keep all
pairing material private. Pi/Codex provider login is also separate, using the
vendor's flow as the service user; don't copy or log credentials. Dotfiles
never imports them. Use the selected vendor CLI path if it is not on your
interactive shell's PATH.

[ts]: https://tailscale.com/kb/1031/install-linux
[ts-cli]: https://tailscale.com/docs/reference/tailscale-cli
[orca]: https://orca.dev/docs/remote-servers
[orca-release]: https://github.com/stablyai/orca/releases/tag/v1.4.272
[codex]: https://developers.openai.com/codex/cli/
