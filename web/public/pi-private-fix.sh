#!/usr/bin/env bash
# One-off fix for a media button that was installed before the code repository
# went private. Paste into a shell on the Pi (Raspberry Pi Connect's remote
# shell will do):
#
#   curl -sSL https://mediabutton.azurewebsites.net/pi-private-fix.sh | sudo bash
#
# What it does, and nothing else:
#   1. gives git a login for the private repository (the backend hands this
#      device a read-only token in return for the device key it already has);
#   2. makes the self-update optional, so a failed update can no longer stop
#      the media button from starting.
#
# It does NOT restart the media button, change the code that is running, or
# touch any video. Both changes take effect the next time the service starts.
# Safe to run twice. Contains no secrets.
#
# GENERATED from publish/pi/ (git-credential-backend.sh, sync-system-files.sh,
# media-button.service.d/offline.conf). Regenerate rather than editing the
# embedded copies. A device that updates normally gets all of this from
# sync-system-files.sh and never needs this script.

set -uo pipefail

REPO=/opt/media-button
PI_DIR="$REPO/publish/pi"
UNIT=media-button
DROPIN_DIR="/etc/systemd/system/$UNIT.service.d"
ok()   { echo "  ok    $*"; }
note() { echo "  note  $*"; }
bad()  { echo "  FAIL  $*"; FAILED=1; }
FAILED=0

echo "Media button private-repository fix — $(hostname), $(date '+%Y-%m-%d %H:%M')"

[[ "$EUID" -eq 0 ]] || { echo "Run with sudo."; exit 1; }
if [[ ! -d "$REPO/.git" ]]; then
  echo "No checkout at $REPO: this is not a media button. Nothing changed."
  exit 0
fi

OWNER="$(stat -c %U "$REPO")"
as_owner() { runuser -u "$OWNER" -- "$@"; }
before="$(systemctl show "$UNIT" -p MainPID --value 2>/dev/null)"

# Write $2 from stdin if it differs, owned by $3, mode $1. Quiet when unchanged.
put() {
  local mode="$1" dest="$2" owner="$3" tmp
  tmp="$(mktemp)" || return 1
  cat > "$tmp"
  if cmp -s "$tmp" "$dest"; then rm -f "$tmp"; return 0; fi
  install -m "$mode" -o "$owner" -g "$(id -gn "$owner")" "$tmp" "$dest"; local rc=$?
  rm -f "$tmp"; return $rc
}

# ── 1. git login ─────────────────────────────────────────────────────────────
echo "1. Login for the private repository"
if put 0755 "$PI_DIR/git-credential-backend.sh" "$OWNER" <<'MB_EOF_HELPER'
#!/usr/bin/env bash
# git credential helper: asks the Media Button backend for a read-only token
# to the code repository, using the device key this Pi already has.
#
# Why it exists: the unit updates itself with `git fetch` on every start. That
# worked anonymously while the repository was public. With the repository
# private, GitHub asks for a login, and this is what answers.
#
# git only calls a helper when the server demands a login, so on a public
# repository, or with no network at all, this never runs and nothing changes.
#
# sync-system-files.sh registers it in the checkout's git config, for
# github.com only. install.sh uses it for the very first clone.
#
# It must never hang or fail a start: every path either prints a credential or
# prints nothing, and exits 0. Printing nothing makes git fail the fetch at
# once (there is no terminal to prompt on), and the unit treats a failed fetch
# as "carry on with the code already here".

# git also calls helpers with "store" and "erase". Nothing to do for those.
[[ "${1:-}" == "get" ]] || exit 0

# git describes what it wants on stdin as key=value lines.
protocol="" host=""
while IFS='=' read -r key value; do
  case "$key" in
    protocol) protocol="$value" ;;
    host)     host="$value" ;;
  esac
done

# The token is for GitHub over HTTPS and must not be offered to anything else.
[[ "$protocol" == "https" && "$host" == "github.com" ]] || exit 0

# Under systemd these arrive through EnvironmentFile=. Run by hand (update.sh,
# or someone at a console) they do not, so fall back to the file itself.
ENV_FILE="${MEDIA_BUTTON_ENV_FILE:-/etc/media-button/env}"
from_env_file() {
  [[ -r "$ENV_FILE" ]] || return 0
  grep -E "^[[:space:]]*$1=" "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2- |
    sed -E -e 's/[[:space:]]+$//' -e 's/^"(.*)"$/\1/' -e "s/^'(.*)'\$/\1/"
}
API_BASE="${API_BASE:-$(from_env_file API_BASE)}"
DEVICE_ID="${DEVICE_ID:-$(from_env_file DEVICE_ID)}"
DEVICE_KEY="${DEVICE_KEY:-$(from_env_file DEVICE_KEY)}"
[[ -n "$API_BASE" && -n "$DEVICE_ID" && -n "$DEVICE_KEY" ]] || exit 0

# The backend replies in git's own format (username=... / password=...). -f
# turns an HTTP error into no output at all. The key goes in on stdin so it
# never shows up in the process list.
url="${API_BASE%/}/api/device/${DEVICE_ID}/git-credential"
reply="$(curl -fsS --connect-timeout 5 --max-time 15 -H @- "$url" 2>/dev/null <<<"X-DEVICE-KEY: ${DEVICE_KEY}")" || exit 0

# Pass on only what is recognisably a credential. A backend that predates this
# endpoint answers an unknown path with the portal's HTML page and a 200, and
# that must not be handed to git as if it were a login.
grep -q '^password=.' <<<"$reply" || exit 0
grep -E '^(username|password)=' <<<"$reply" | tr -d '\r'

exit 0
MB_EOF_HELPER
then ok "helper in place"; else bad "could not write the helper"; fi

want="!bash '$PI_DIR/git-credential-backend.sh'"
if [[ "$(as_owner git -C "$REPO" config --local --get-all 'credential.https://github.com.helper' 2>/dev/null)" == "$want" ]] ||
   as_owner git -C "$REPO" config --local --replace-all 'credential.https://github.com.helper' "$want"; then
  ok "git will ask the backend for its GitHub login"
else
  bad "could not register the login with git"
fi

if out="$(GIT_TERMINAL_PROMPT=0 as_owner git -C "$REPO" ls-remote origin main 2>&1)"; then
  ok "the repository answers: main is ${out:0:7}"
else
  bad "the repository refused this device: ${out##*$'\n'}"
  note "check /etc/media-button/env has API_BASE, DEVICE_ID and DEVICE_KEY, and that the device is registered in the portal"
  note "the media button will still START — step 2 sees to that — but it will not update"
fi

# ── 2. a failed update must not stop the media button ───────────────────────
echo "2. Self-update made optional"
if ! systemctl cat "$UNIT" >/dev/null 2>&1; then
  bad "no $UNIT service on this device"
else
  # The override runs sync-system-files.sh on every start. A very old checkout
  # does not have it yet, and without it the start would fail — so put the
  # current one there. The next successful update replaces it anyway.
  if [[ ! -f "$PI_DIR/sync-system-files.sh" ]]; then
    if put 0755 "$PI_DIR/sync-system-files.sh" "$OWNER" <<'MB_EOF_SYNC'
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
MB_EOF_SYNC
    then note "this checkout predates sync-system-files.sh; added it"; else bad "could not add sync-system-files.sh"; fi
  fi
  chmod +x "$PI_DIR/sync-system-files.sh" 2>/dev/null

  install -d -m 0755 "$DROPIN_DIR"
  if put 0644 "$DROPIN_DIR/offline.conf" root <<'MB_EOF_DROPIN'
# Offline-start override for media-button.service.
#
# Why this is a drop-in and not an edit to the unit itself: install.sh rewrites the
# hardcoded UID in media-button.service per device, so the repo's unit is deliberately
# never copied over an installed one (see sync-system-files.sh). A drop-in retrofits
# every existing device without touching that UID fix — sync-system-files.sh installs
# this file to /etc/systemd/system/media-button.service.d/ on each start.
#
# What it changes:
#  - drops the network-online wait, so a unit with no connection (e.g. moved to another
#    site on a different SSID) still comes straight up on its downloaded videos;
#  - makes the git/pip auto-update steps optional ("-"), so a failed update offline no
#    longer aborts the whole service before the app launches.
# The "+sync-system-files.sh" step is kept (it runs as root to sync /etc and reclaim
# the .data dir) and the step ORDER is preserved. New calls are unaffected.
[Unit]
Wants=
After=

[Service]
ExecStartPre=
ExecStartPre=-/usr/bin/git -C /opt/media-button fetch --all
ExecStartPre=-/usr/bin/git -C /opt/media-button reset --hard origin/main
ExecStartPre=+/opt/media-button/publish/pi/sync-system-files.sh
ExecStartPre=-/opt/media-button/.venv/bin/pip install -q -r /opt/media-button/publish/pi/requirements.txt
MB_EOF_DROPIN
  then
    systemctl daemon-reload
    if systemctl show "$UNIT" -p ExecStartPre --value | grep 'git.*fetch' | grep -q 'ignore_errors=yes'; then
      ok "a failed update can no longer stop the media button starting"
    else
      bad "the override is installed but systemd is not using it"
    fi
  else
    bad "could not install the override"
  fi
fi

# ── Summary ──────────────────────────────────────────────────────────────────
after="$(systemctl show "$UNIT" -p MainPID --value 2>/dev/null)"
echo "Summary"
echo "  device    $(tr -d '\0' < /sys/firmware/devicetree/base/serial-number 2>/dev/null)"
echo "  resident  $(grep -a -o 'pushed for [^:]*' /var/log/media-button.log 2>/dev/null | tail -1 | cut -d' ' -f3-)"
echo "  code      $(as_owner git -C "$REPO" rev-parse --short HEAD 2>/dev/null) (unchanged; updates on the next start)"
if [[ -n "$before" && "$before" == "$after" ]]; then
  echo "  service   $(systemctl is-active "$UNIT"), not restarted (pid $after)"
else
  echo "  service   $(systemctl is-active "$UNIT") (pid was '$before', now '$after')"
fi
if [[ "$FAILED" -eq 0 ]]; then
  echo "DONE — this media button is ready for the private repository."
else
  echo "FINISHED WITH PROBLEMS — read the FAIL lines above."
fi
exit "$FAILED"
