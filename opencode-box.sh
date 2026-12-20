#!/usr/bin/env bash
set -euo pipefail
#
# opencode-box — run the opencode coding agent in a bubblewrap sandbox on NixOS.
# opencode is ONLY ever run inside this box, so all its state lives in one
# directory, ~/.opencode-box, instead of the four XDG directories it uses on a
# normal install (~/.config, ~/.local/share, ~/.cache, ~/.local/state).
#
# What the box sees:
#   $PWD                      read-write  the project you launch opencode from
#   $PWD/.git                 read-only   the agent can read history, not commit
#   ~/.opencode-box (OC_STATE) read-write opencode's state, shared by all projects,
#                                         and the Claude Code login in its claude/
#   /nix/store               read-only   your store, including your generated
#                                         system config: keep secrets out of it
#   your system profile       read-only   the programs installed on your PC
#   nix daemon socket                     lets the agent install packages
#   CA bundle, resolv.conf    read-only
#   /etc/passwd, /etc/group               one line each, generated here
# Not visible: the rest of /etc, the rest of $HOME, the rest of /run, /sys, and
# your environment variables (except PATH and the ones OC_ENV_KEEP matches).
#

# --- knobs ---------------------------------------------------------------
OC_STATE="${OC_STATE:-$HOME/.opencode-box}"   # throwaway: OC_STATE=/tmp/oc-scratch opencode
OC_NIXPKGS="github:NixOS/nixpkgs/nixos-unstable"   # where opencode comes from

# Environment variables that pass into the box besides PATH; all others are dropped.
OC_ENV_KEEP="${OC_ENV_KEEP:-^(TERM|COLORTERM|[A-Z0-9_]+_API_KEY)$}"
# -------------------------------------------------------------------------

die() { echo "opencode-box: $*" >&2; exit 1; }

# $PWD is bound read-write, so it must not contain your home directory.
if [[ "$HOME" == "$PWD" || "$HOME" == "${PWD%/}/"* ]]; then
  die "refusing to run in $PWD: it contains your home directory"
fi

# Inside the box: config/opencode holds opencode.json, plugins and the
# node_modules opencode installs for them; data/opencode holds auth.json,
# sessions, logs, downloaded LSP servers and the undo snapshots; claude is
# Claude Code's config directory, used by opencode's Claude Agent provider.
# Log in to it once, on the host:
#   NIXPKGS_ALLOW_UNFREE=1 CLAUDE_CONFIG_DIR=~/.opencode-box/claude \
#     nix shell -f '<nixpkgs>' claude-code -c claude auth login
mkdir -p "$OC_STATE/config" "$OC_STATE/data" "$OC_STATE/cache" "$OC_STATE/state" \
         "$OC_STATE/claude"

BOX_STATE="$HOME/.opencode-box"                   # where OC_STATE appears inside
ME="$(id -un)"
NIX_BIN="$(readlink -f "$(command -v nix)")"     # /nix/store/...-nix-x.y/bin/nix
NIX_PKG="$(dirname "$(dirname "$NIX_BIN")")"      # the nix package your host shell uses
ENV_BIN="$(readlink -f "$(command -v env)")"      # for #!/usr/bin/env scripts
SH_BIN="$(readlink -f "$BASH")"                   # for /bin/sh and opencode's shell tool
NIXPKGS_SRC="$(readlink -f "$(nix-instantiate --find-file nixpkgs)")"   # your channel

# git on your PC runs commands named in a repository's .git (hooks, and config
# keys such as core.fsmonitor), so the agent may not write there.
GIT_RO=()
if [[ -e "$PWD/.git" ]]; then
  GIT_RO=(--ro-bind "$PWD/.git" "$PWD/.git")
fi

PASSWD_LINE="$ME:x:$(id -u):$(id -g)::$HOME:/bin/sh"
GROUP_LINE="$(id -gn):x:$(id -g):"

# Outer shell: opencode (unstable) + host nix. Inner shell: bubblewrap, git and
# claude-code from your channel, so they share store paths with your system.
# git is listed because opencode's undo snapshots need it, whether or not your
# system has it. claude-code is unfree, hence NIXPKGS_ALLOW_UNFREE for the inner
# nix only; bwrap removes it again so it does not reach the box.
CMD=(
  "$NIX_BIN" shell "$OC_NIXPKGS#opencode" "$NIX_PKG" -c
  env NIXPKGS_ALLOW_UNFREE=1 nix shell -f "$NIXPKGS_SRC" bubblewrap git claude-code -c
  bwrap
    --unsetenv NIXPKGS_ALLOW_UNFREE
    --unshare-all --share-net --die-with-parent --hostname opencode-box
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
    --bind "$OC_STATE" "$BOX_STATE"
    --bind "$PWD" "$PWD"
    "${GIT_RO[@]}"
    --chdir "$PWD"
    --setenv HOME "$HOME"
    --setenv USER "$ME"
    --setenv LOGNAME "$ME"
    --setenv SHELL "$SH_BIN"
    --setenv LANG C.UTF-8
    --setenv NIX_REMOTE daemon
    --setenv NIX_PATH "nixpkgs=$NIXPKGS_SRC"
    --setenv NIX_CONFIG "experimental-features = nix-command flakes"
    --setenv NIX_SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt
    --setenv SSL_CERT_FILE     /etc/ssl/certs/ca-certificates.crt
    --setenv XDG_CONFIG_HOME "$BOX_STATE/config"
    --setenv XDG_DATA_HOME   "$BOX_STATE/data"
    --setenv XDG_CACHE_HOME  "$BOX_STATE/cache"
    --setenv XDG_STATE_HOME  "$BOX_STATE/state"
    --setenv CLAUDE_CONFIG_DIR "$BOX_STATE/claude"
    --setenv OPENCODE_DISABLE_AUTOUPDATE 1
    opencode "$@"
)

# Drop every exported variable except HOME and PATH (the host-side nix needs
# them) and the ones OC_ENV_KEEP matches. This happens here, not with bwrap
# --setenv, so API keys never appear on a command line, which any user can read
# in /proc.
keep_re="$OC_ENV_KEEP"
for v in $(compgen -e); do
  [[ $v == HOME || $v == PATH || $v =~ $keep_re ]] || unset "$v"
done

exec "${CMD[@]}" 3<<<"$PASSWD_LINE" 4<<<"$GROUP_LINE"
