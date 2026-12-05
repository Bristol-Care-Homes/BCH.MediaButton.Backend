#!/usr/bin/env bash
# Install the parts of this repo that belong outside /opt/media-button.
#
# The unit refreshes itself with `git reset --hard origin/main` on every
# start, so anything under /opt/media-button reaches the whole fleet for
# free. Files that belong in /etc do not: only install.sh puts them there,
# and install.sh does not run on a restart. Without this script a logrotate
# config added to the repo would land in the checkout and never rotate
# anything, which is exactly what happened when it was first added.
#
# Invoked from the unit as root via "ExecStartPre=+...". The "+" prefix runs
# it with full privileges regardless of User=, which is needed to write to
# /etc.
#
# Two rules for anything added here:
#   - it must be idempotent, because it runs on every single start;
#   - it must never fail the start. A media button that will not play
#     because a config file could not be copied is a worse outcome than the
#     stale config. Hence no `set -e`, and an unconditional exit 0.

set -uo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Copy only when the content differs, so a restart is silent in the log
# unless something actually changed.
install_if_changed() {
  local src="$1" dest="$2" mode="$3"
  if [[ ! -f "$src" ]]; then
    echo "[SYNC] Missing source, skipping: $src"
    return 0
  fi
  if cmp -s "$src" "$dest"; then
    return 0
  fi
  if install -m "$mode" "$src" "$dest"; then
    echo "[SYNC] Installed $dest"
  else
    echo "[SYNC] FAILED to install $dest (continuing anyway)"
  fi
}

install_if_changed "$SRC_DIR/media-button.logrotate" /etc/logrotate.d/media-button 0644

# ---------------------------------------------------------------------------
# Offline-start override (systemd drop-in)
#
# Makes media-button.service start with no network and treat its git/pip auto-
# update as optional, so a device with no connection (e.g. moved to another site
# on a different SSID) still comes up on its already-downloaded videos instead of
# the unit aborting in a failed ExecStartPre. A drop-in — not an edit to the unit
# — so install.sh's per-device UID fix in the unit is never disturbed. Needs a
# daemon-reload (unlike the plain file copies above), and takes effect on the next
# start. Idempotent and never fails the start, per this script's rules.
# ---------------------------------------------------------------------------
install_offline_dropin() {
  local src="$SRC_DIR/media-button.service.d/offline.conf"
  local dir=/etc/systemd/system/media-button.service.d
  local dest="$dir/offline.conf"
  [[ -f "$src" ]] || { echo "[SYNC] Missing offline drop-in source, skipping"; return 0; }
  install -d -m 0755 "$dir" 2>/dev/null || true
  cmp -s "$src" "$dest" && return 0
  if install -m 0644 "$src" "$dest"; then
    systemctl daemon-reload 2>/dev/null || true
    echo "[SYNC] Installed $dest; takes effect on next start"
  else
    echo "[SYNC] FAILED to install $dest (continuing anyway)"
  fi
}

install_offline_dropin

# ---------------------------------------------------------------------------
# Private-repository login for the self-update
#
# Points git, for github.com only, at git-credential-backend.sh, which fetches
# a read-only token from the backend using this device's key. git consults it
# only when GitHub demands a login, so nothing changes while the repository is
# public; once it is private this is the only thing keeping `git fetch` alive.
#
# It lives in the checkout's own git config rather than in the unit, so it
# works from the very next start (no daemon-reload, no drop-in ordering) and
# covers update.sh and a fetch typed at a console as well.
#
# A device must run this once while it can still fetch — i.e. start once while
# the repository is public — or it is stranded on the code it has.
#
# Written as the checkout's owner: as root, git would refuse the repository as
# someone else's, and would leave a root-owned config behind if it did not.
# ---------------------------------------------------------------------------
register_git_credential_helper() {
  local repo helper want owner have
  repo="$(cd "$SRC_DIR/../.." 2>/dev/null && pwd)" || return 0
  helper="$SRC_DIR/git-credential-backend.sh"
  [[ -d "$repo/.git" && -f "$helper" ]] || return 0
  command -v git >/dev/null 2>&1 || return 0
  # "!" makes git run it through the shell, so it does not depend on the
  # executable bit surviving however the file reached the device.
  want="!bash '$helper'"

  owner="$(stat -c %U "$repo" 2>/dev/null)" || return 0
  as_owner() {
    if [[ "$(id -un)" == "$owner" ]]; then "$@"
    else runuser -u "$owner" -- "$@"
    fi
  }

  have="$(as_owner git -C "$repo" config --local --get-all 'credential.https://github.com.helper' 2>/dev/null)"
  [[ "$have" == "$want" ]] && return 0
  if as_owner git -C "$repo" config --local --replace-all 'credential.https://github.com.helper' "$want" 2>/dev/null; then
    echo "[SYNC] Registered the backend as git's login for github.com"
  else
    echo "[SYNC] FAILED to register git's login for github.com (continuing anyway)"
  fi
}

register_git_credential_helper

# ---------------------------------------------------------------------------
# Reverse SSH tunnel
#
# The unit cannot be a plain copy: every device forwards a different port, so
# it is rendered from reverse-tunnel.service.template. The port comes from
# TUNNEL_PORT in /etc/media-button/env; failing that it is adopted from the
# unit already installed, so devices set up by hand pick this up without any
# per-device change.
#
# Deliberately does NOT restart the tunnel. Whoever is watching this run is
# most likely connected *through* it, and bouncing it would cut them off
# mid-deploy. A changed unit takes effect on the next boot, or on a manual
# `systemctl restart reverse-tunnel` from the console.
# ---------------------------------------------------------------------------
TUNNEL_UNIT=/etc/systemd/system/reverse-tunnel.service
TUNNEL_TEMPLATE="$SRC_DIR/reverse-tunnel.service.template"

sync_reverse_tunnel() {
  [[ -f "$TUNNEL_TEMPLATE" ]] || { echo "[SYNC] No tunnel template, skipping"; return 0; }

  local port="${TUNNEL_PORT:-}"
  [[ -z "$port" && -r /etc/media-button/env ]] &&
    port="$(grep -E '^[[:space:]]*TUNNEL_PORT=' /etc/media-button/env 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '\"[:space:]')"
  # Adopt the port from an existing hand-made unit.
  [[ -z "$port" && -f "$TUNNEL_UNIT" ]] &&
    port="$(grep -oE ' -R [0-9]+:localhost:22' "$TUNNEL_UNIT" 2>/dev/null | grep -oE '[0-9]+' | head -1)"

  if [[ -z "$port" ]]; then
    # No port anywhere: a device that has never had a tunnel. Leave it be —
    # setup-reverse-tunnel.sh is how a new device gets one.
    return 0
  fi
  if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
    echo "[SYNC] Ignoring implausible TUNNEL_PORT '$port' — leaving the tunnel alone"
    return 0
  fi

  local app_user label rendered
  app_user="${TUNNEL_APP_USER:-dazzletag}"
  id "$app_user" >/dev/null 2>&1 || { echo "[SYNC] No user $app_user, skipping tunnel"; return 0; }
  label="${TUNNEL_LABEL:-}"
  [[ -z "$label" && -r /etc/media-button/env ]] &&
    label="$(grep -E '^[[:space:]]*TUNNEL_LABEL=' /etc/media-button/env 2>/dev/null | tail -1 | cut -d= -f2- | sed -E 's/^"(.*)"$//' | sed -E "s/^'(.*)'\$//")"
  label="${label:-$(hostname)}"

  rendered="$(mktemp)" || return 0
  sed -e "s|@@PORT@@|${port}|g" -e "s|@@APP_USER@@|${app_user}|g"       -e "s|@@LABEL@@|${label}|g" "$TUNNEL_TEMPLATE" > "$rendered"

  if cmp -s "$rendered" "$TUNNEL_UNIT"; then
    rm -f "$rendered"
    return 0
  fi
  if install -m 0644 "$rendered" "$TUNNEL_UNIT"; then
    systemctl daemon-reload 2>/dev/null || true
    echo "[SYNC] Installed $TUNNEL_UNIT (port ${port}); takes effect on next boot"
  else
    echo "[SYNC] FAILED to install $TUNNEL_UNIT (continuing anyway)"
  fi
  rm -f "$rendered"
}

sync_reverse_tunnel

# The app writes its own working files — the cache database, cached videos,
# learned channel definitions. Anything run as root while investigating a
# device leaves a root-owned file behind, and the app, which runs as the
# ordinary user, then silently cannot update it. That cost a resident a
# recording once; this makes sure it cannot cost another.
reclaim_data_dir() {
  data_dir="/opt/media-button/publish/pi/.data"
  [ -d "$data_dir" ] || return 0
  app_user="$(stat -c %U /opt/media-button 2>/dev/null)" || return 0
  [ -n "$app_user" ] && [ "$app_user" != "root" ] || return 0
  strays="$(find "$data_dir" ! -user "$app_user" 2>/dev/null | wc -l)"
  [ "$strays" -gt 0 ] || return 0
  if chown -R "$app_user": "$data_dir" 2>/dev/null; then
    echo "[SYNC] Gave $strays file(s) under .data back to $app_user"
  else
    echo "[SYNC] FAILED to reclaim .data for $app_user (continuing anyway)"
  fi
}

reclaim_data_dir

# Deliberately NOT synced here: media-button.service itself. install.sh
# rewrites the hardcoded UID 1000 in it to match the real account, so
# copying the repo copy over the installed one would undo that on any
# device whose app user is not UID 1000.

exit 0
