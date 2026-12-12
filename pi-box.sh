#!/usr/bin/env bash
set -euo pipefail
#
# pi-box — run the pi coding agent in a bubblewrap sandbox on NixOS.
# pi is ONLY ever run inside this box, so its state lives directly in ~/.pi.
#
# What the box sees:
#   $PWD                      read-write  the project you launch pi from
#   $PWD/.git                 read-only   the agent can read history, not commit
#   ~/.pi (PI_STATE)          read-write  pi's state, shared by all projects
#   /nix/store                read-only   your store, including your generated
#                                         system config: keep secrets out of it
#   your system profile       read-only   the programs installed on your PC
#   nix daemon socket                     lets the agent install packages
#   CA bundle, resolv.conf    read-only
#   /etc/passwd, /etc/group               one line each, generated here
# Not visible: the rest of /etc, the rest of $HOME, the rest of /run, /sys, and
# your environment variables (except PATH and the ones PI_ENV_KEEP matches).
#

# --- knobs ---------------------------------------------------------------
PI_STATE="${PI_STATE:-$HOME/.pi}"        # throwaway: PI_STATE=/tmp/pi-scratch pi
PI_NIXPKGS="github:NixOS/nixpkgs/nixos-unstable"   # where pi and its node come from

# Environment variables that pass into the box besides PATH; all others are dropped.
PI_ENV_KEEP="${PI_ENV_KEEP:-^(TERM|COLORTERM|[A-Z0-9_]+_API_KEY)$}"
# -------------------------------------------------------------------------

die() { echo "pi-box: $*" >&2; exit 1; }

# $PWD is bound read-write, so it must not contain your home directory.
if [[ "$HOME" == "$PWD" || "$HOME" == "${PWD%/}/"* ]]; then
  die "refusing to run in $PWD: it contains your home directory"
fi

mkdir -p "$PI_STATE/.npm-cache" "$PI_STATE/.cache"

ME="$(id -un)"
NIX_BIN="$(readlink -f "$(command -v nix)")"     # /nix/store/...-nix-x.y/bin/nix
NIX_PKG="$(dirname "$(dirname "$NIX_BIN")")"      # the nix package your host shell uses
ENV_BIN="$(readlink -f "$(command -v env)")"      # for #!/usr/bin/env scripts
SH_BIN="$(readlink -f "$BASH")"                   # for /bin/sh
NIXPKGS_SRC="$(readlink -f "$(nix-instantiate --find-file nixpkgs)")"   # your channel

# git on your PC runs commands named in a repository's .git (hooks, and config
# keys such as core.fsmonitor), so the agent may not write there.
GIT_RO=()
if [[ -e "$PWD/.git" ]]; then
  GIT_RO=(--ro-bind "$PWD/.git" "$PWD/.git")
fi

PASSWD_LINE="$ME:x:$(id -u):$(id -g)::$HOME:/bin/sh"
GROUP_LINE="$(id -gn):x:$(id -g):"

# Outer shell: pi + nodejs (unstable) + host nix. Inner shell: bubblewrap from
# your channel. nodejs from pi's own nixpkgs is the node pi already runs on
CMD=(
  "$NIX_BIN" shell "$PI_NIXPKGS#pi-coding-agent" "$PI_NIXPKGS#nodejs" "$NIX_PKG" -c
  nix shell -f "$NIXPKGS_SRC" bubblewrap -c
  bwrap
    --unshare-all --share-net --die-with-parent --hostname pi-box
    --proc /proc --dev /dev --tmpfs /tmp
    --ro-bind /nix/store /nix/store
    --ro-bind /nix/var/nix/daemon-socket /nix/var/nix/daemon-socket
    --ro-bind-try /run/current-system /run/current-system
    --ro-bind-try "/etc/profiles/per-user/$ME" "/etc/profiles/per-user/$ME"
    --symlink "$ENV_BIN" /usr/bin/env
    --symlink "$SH_BIN"  /bin/sh
    --ro-bind     /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
    --ro-bind-try /etc/resolv.conf                   /etc/resolv.conf
    --ro-bind-data 3 /etc/passwd
    --ro-bind-data 4 /etc/group
    --bind "$PI_STATE" "$HOME/.pi"
    --bind "$PWD" "$PWD"
    "${GIT_RO[@]}"
    --chdir "$PWD"
    --setenv HOME "$HOME"
    --setenv USER "$ME"
    --setenv LOGNAME "$ME"
    --setenv LANG C.UTF-8
    --setenv NIX_REMOTE daemon
    --setenv NIX_PATH "nixpkgs=$NIXPKGS_SRC"
    --setenv NIX_CONFIG "experimental-features = nix-command flakes"
    --setenv NIX_SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt
    --setenv SSL_CERT_FILE     /etc/ssl/certs/ca-certificates.crt
    --setenv XDG_CACHE_HOME  "$HOME/.pi/.cache"
    --setenv XDG_CONFIG_HOME "$HOME/.pi/.config"
    --setenv npm_config_cache "$HOME/.pi/.npm-cache"
    pi "$@"
)

# Drop every exported variable except HOME and PATH (the host-side nix needs
# them) and the ones PI_ENV_KEEP matches. This happens here, not with bwrap
# --setenv, so API keys never appear on a command line, which any user can read
# in /proc.
keep_re="$PI_ENV_KEEP"
for v in $(compgen -e); do
  [[ $v == HOME || $v == PATH || $v =~ $keep_re ]] || unset "$v"
done

exec "${CMD[@]}" 3<<<"$PASSWD_LINE" 4<<<"$GROUP_LINE"
