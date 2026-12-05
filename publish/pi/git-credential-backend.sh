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
