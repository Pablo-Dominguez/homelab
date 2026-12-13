#!/bin/bash
# set-adguard-password.sh — reset AdGuard Home's own admin password.
#
# AdGuard's UI sits behind *two* credentials and only one of them is this
# script's business:
#   * the Traefik `auth` middleware (HTTP basic auth, from
#     TRAEFIK_BASIC_AUTH_USERS in .env) — rotate that with
#     ./scripts/set-traefik-password.sh;
#   * AdGuard's own login form, whose bcrypt hash lives in the `users:` block of
#     adguard/conf/AdGuardHome.yaml.
#
# Why this is not a one-line edit:
#   * that YAML is a git-crypt file (`.gitattributes`) and the container runs as
#     uid 1000, so it has to stay owned by you and plaintext in the worktree;
#     this runs as your normal user and escalates only for Docker.
#   * AdGuard reads the config at startup and keeps it in memory, and it
#     rewrites the file itself with renameio — so the edit only takes effect
#     after the container restarts.
#   * `auth_attempts: 5` + `block_auth_min: 15` mean a client that failed five
#     times is refused for 15 minutes, i.e. the *correct* password keeps saying
#     "wrong username or password" until that window ends. A restart clears the
#     in-memory limiter, which is the point of doing both here.
#   * bcrypt (`$2a$`, cost 10 — what Go's x/crypto/bcrypt, i.e. AdGuard itself,
#     writes) is capped at 72 password bytes.
#
# Usage:
#   ./scripts/set-adguard-password.sh                  # prompt twice, keep the account
#   ./scripts/set-adguard-password.sh -u admin         # change the account name too
#   printf '%s' "$PW" | ./scripts/set-adguard-password.sh --password-stdin
#   ./scripts/set-adguard-password.sh --dry-run        # show the plan, write nothing
#
# Options:
#   -u, --user NAME        account to set (default: the one already in the YAML;
#                          a name that does not exist yet is added as a new entry)
#   -p, --password-stdin   read the new password from stdin (one line)
#       --file PATH        config to rewrite (default: adguard/conf/AdGuardHome.yaml)
#       --dry-run          print the plan; do not touch the file or Docker
#       --no-restart       rewrite the file but leave the running adguardhome alone
#   -h, --help             show this help
#
# Needs: python3 with the `bcrypt` module, or `htpasswd` (apache2-utils);
# python3 for the verification probe. Docker access for the restart: this host
# is not in the `docker` group, so the script primes sudo and uses `sudo docker`.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib/compose.sh
source "$REPO_ROOT/scripts/lib/compose.sh"

CONFIG="$REPO_ROOT/adguard/conf/AdGuardHome.yaml"
SERVICE="adguardhome"
BCRYPT_COST=10
ACCOUNT=""
READ_STDIN=0
DRY_RUN=0
RESTART=1

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    -u|--user)
      ACCOUNT="${2:-}"
      if [ -z "$ACCOUNT" ]; then
        echo "ERROR: --user needs a value." >&2
        exit 2
      fi
      shift
      ;;
    -p|--password-stdin) READ_STDIN=1 ;;
    --file)
      CONFIG="${2:-}"
      if [ -z "$CONFIG" ]; then
        echo "ERROR: --file needs a path." >&2
        exit 2
      fi
      shift
      ;;
    --dry-run) DRY_RUN=1 ;;
    --no-restart) RESTART=0 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: unknown option: $1 (try --help)" >&2
      exit 2
      ;;
  esac
  shift
done
# --- 1. Preflight: config must be plaintext, ours, and writable ---------------
if [ "$(id -u)" -eq 0 ]; then
  echo "ERROR: run this as your normal user, not with sudo." >&2
  echo "       $CONFIG has to stay owned by you: AdGuard rewrites it as uid 1000" >&2
  echo "       and git-crypt re-encrypts it on commit. Docker is escalated separately." >&2
  exit 1
fi
if [ ! -f "$CONFIG" ] || [ ! -s "$CONFIG" ]; then
  echo "ERROR: $CONFIG not found or empty." >&2
  exit 1
fi
if head -c 16 "$CONFIG" 2>/dev/null | grep -q 'GITCRYPT'; then
  echo "ERROR: $CONFIG is still git-crypt encrypted (ciphertext in the working tree)." >&2
  echo "       Run 'git-crypt unlock' first, then re-run this script." >&2
  exit 1
fi
if [ "$(stat -c '%u' "$CONFIG")" != "$(id -u)" ]; then
  echo "ERROR: $CONFIG is not owned by uid $(id -u)." >&2
  echo "       AdGuard runs as uid 1000 and rewrites this file in place, so a" >&2
  echo "       foreign owner breaks both its saves and git-crypt." >&2
  exit 1
fi

CURRENT_ACCOUNT="$(sed -nE 's/^[[:space:]]*-[[:space:]]*name:[[:space:]]*(\S+)[[:space:]]*$/\1/p' "$CONFIG" | head -n 1)"
if [ -z "$ACCOUNT" ]; then
  ACCOUNT="$CURRENT_ACCOUNT"
fi
if [ -z "$ACCOUNT" ]; then
  echo "ERROR: no account name found in $CONFIG (the 'users:' block is empty)." >&2
  echo "       Pass one explicitly: ./scripts/set-adguard-password.sh -u NAME" >&2
  exit 1
fi
case "$ACCOUNT" in
  *[:[:space:]\"\']*)
    echo "ERROR: the account name must not contain ':', whitespace or quotes." >&2
    exit 1
    ;;
esac

# --- 2. Read the new password ------------------------------------------------
NEW_PASSWORD=""
if [ "$READ_STDIN" -eq 1 ]; then
  # `read` fails when stdin ends without a newline but still fills the variable;
  # only the empty case is an error (`printf '%s' "$PW" | ...` is the documented form).
  if ! IFS= read -r NEW_PASSWORD && [ -z "$NEW_PASSWORD" ]; then
    echo "ERROR: --password-stdin expected the password on stdin." >&2
    exit 1
  fi
  NEW_PASSWORD="${NEW_PASSWORD%$'\r'}"
else
  if [ ! -t 0 ]; then
    echo "ERROR: stdin is not a terminal, so the password cannot be prompted for." >&2
    echo "       Pipe it instead: printf '%s' \"\$PW\" | $0 --password-stdin" >&2
    exit 1
  fi
  read -rsp "New password for '$ACCOUNT': " NEW_PASSWORD
  echo
  read -rsp "Repeat to confirm: " PASSWORD_CHECK
  echo
  if [ "$NEW_PASSWORD" != "$PASSWORD_CHECK" ]; then
    echo "ERROR: the two passwords differ; nothing was changed." >&2
    exit 1
  fi
  PASSWORD_CHECK=""
fi
if [ -z "$NEW_PASSWORD" ]; then
  echo "ERROR: an empty password would leave the UI open; nothing was changed." >&2
  exit 1
fi
PASSWORD_BYTES="$(printf '%s' "$NEW_PASSWORD" | wc -c)"
if [ "$PASSWORD_BYTES" -gt 72 ]; then
  echo "ERROR: bcrypt only hashes the first 72 bytes ($PASSWORD_BYTES given) and" >&2
  echo "       current bindings refuse the input outright. Choose a shorter one." >&2
  exit 1
fi
if [ "$PASSWORD_BYTES" -lt 8 ]; then
  echo "WARNING: that password is only $PASSWORD_BYTES bytes long." >&2
fi
# --- 3. Generate the bcrypt hash --------------------------------------------
# `prefix=b"2a"` on purpose: that is the version string AdGuard itself stores
# (Go writes `$2a$`), so the entry keeps the same shape as before the reset.
generate_hash() {
  local password="$1" out=""
  if command -v python3 >/dev/null 2>&1 && python3 -c 'import bcrypt' >/dev/null 2>&1; then
    out="$(HCOST="$BCRYPT_COST" HPW="$password" python3 - <<'PY'
import os
import sys

import bcrypt

password = os.environ["HPW"].encode("utf-8")
cost = int(os.environ["HCOST"])
try:
    hashed = bcrypt.hashpw(password, bcrypt.gensalt(rounds=cost, prefix=b"2a")).decode("ascii")
except ValueError as exc:  # bcrypt >= 5: "password cannot be longer than 72 bytes"
    sys.stderr.write("bcrypt: %s\n" % exc)
    raise SystemExit(3)
sys.stdout.write(hashed)
PY
)" || return 1
  elif command -v htpasswd >/dev/null 2>&1; then
    # -B selects bcrypt; its own default cost is 5, so pin the cost the
    # deployment already used instead of silently weakening the verifier.
    # htpasswd writes `$2y$`, which Go's bcrypt accepts.
    out="$(htpasswd -nbB -C "$BCRYPT_COST" "u" "$password")"
    out="${out#u:}"
  else
    echo "ERROR: no bcrypt generator available." >&2
    echo "       Install the python3 'bcrypt' module, or apache2-utils (htpasswd)." >&2
    return 1
  fi
  printf '%s' "$out"
}

if ! HASH="$(generate_hash "$NEW_PASSWORD")"; then
  echo "ERROR: could not generate a bcrypt hash; nothing was changed." >&2
  exit 1
fi
case "$HASH" in
  '$2'[aby]'$'[0-9][0-9]'$'*) ;;
  *)
    echo "ERROR: the generated value is not a bcrypt hash (got '${HASH:0:7}…')." >&2
    exit 1
    ;;
esac
case "$HASH" in
  *'
'*)
    echo "ERROR: the generated hash contains a newline; nothing was changed." >&2
    exit 1
    ;;
esac

# --- 4. Plan ----------------------------------------------------------------
CONFIG_MODE="$(stat -c '%a' "$CONFIG" 2>/dev/null || echo '?')"
echo "Repository:  $REPO_ROOT"
echo "Config:      $CONFIG (mode $CONFIG_MODE, uid $(id -u))"
if [ -n "$CURRENT_ACCOUNT" ]; then
  if [ "$ACCOUNT" = "$CURRENT_ACCOUNT" ]; then
    echo "Account:     $ACCOUNT (unchanged)"
  else
    echo "Account:     $ACCOUNT (new entry; '$CURRENT_ACCOUNT' stays as it is)"
  fi
else
  echo "Account:     $ACCOUNT (first entry; the 'users:' block is empty)"
fi
echo "New hash:    ${HASH:0:14}… (bcrypt, cost $BCRYPT_COST, $PASSWORD_BYTES bytes)"

# --- 5. Dry run -------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
  echo
  echo "Dry run: $CONFIG was not modified and $SERVICE was not restarted."
  exit 0
fi

# --- 6. Rewrite the users: entry (atomically, mode preserved) ---------------
echo
echo "Rewriting $CONFIG ..."
CONFIG_PATH="$CONFIG" ACCOUNT_NAME="$ACCOUNT" NEW_HASH="$HASH" python3 - <<'PY'
import os
import re
import stat
import sys
import tempfile

path = os.environ["CONFIG_PATH"]
name = os.environ["ACCOUNT_NAME"]
new_hash = os.environ["NEW_HASH"]

with open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as handle:
    lines = handle.readlines()


def fail(message):
    sys.stderr.write("ERROR: %s\n" % message)
    raise SystemExit(1)


top = None
end = len(lines)
for index, line in enumerate(lines):
    if re.match(r"^users:\s*(\[\])?\s*$", line):
        top = index
        break
if top is None:
    fail("no top-level 'users:' line in %s" % path)

# The block ends at the next line that is not indented (a new top-level key).
for index in range(top + 1, len(lines)):
    if lines[index].strip() and not lines[index][0].isspace():
        end = index
        break

inline_empty = re.match(r"^users:\s*\[\]\s*$", lines[top]) is not None
entry_re = re.compile(r"^([ \t]*)-[ \t]*name:[ \t]*(\S+)[ \t]*$")
entry_indent = None
entry_start = None
for index in range(top + 1, end):
    match = entry_re.match(lines[index])
    if match:
        if entry_indent is None:
            # The list-item indent itself; the password line sits two spaces deeper.
            entry_indent = match.group(1)
        if match.group(2) == name:
            entry_start = index
            break

if entry_start is not None:
    password_re = re.compile(r"^([ \t]*)password:")
    for index in range(entry_start + 1, end):
        if entry_re.match(lines[index]):
            break  # next user: this entry has no password line
        match = password_re.match(lines[index])
        if match:
            lines[index] = "%spassword: %s\n" % (match.group(1), new_hash)
            break
    else:
        fail("entry '%s' has no password line to replace" % name)
else:
    if inline_empty:
        lines[top] = "users:\n"
        end = top + 1
    indent = entry_indent or "  "
    block = ["%s- name: %s\n" % (indent, name), "%s  password: %s\n" % (indent, new_hash)]
    lines[end:end] = block

mode = stat.S_IMODE(os.stat(path).st_mode)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".AdGuardHome.yaml.")
try:
    with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
        handle.writelines(lines)
    os.chmod(tmp, mode)
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
print("  rewrote the '%s' entry, mode %o preserved" % (name, mode))
PY

# Read it back before restarting anything: a config AdGuard cannot parse means
# no DNS for the whole LAN, so a validation failure stops here, not in docker.
WRITTEN_HASH="$(ACCOUNT_WANT="$ACCOUNT" python3 - "$CONFIG" <<'PY'
import re
import sys

want = __import__("os").environ["ACCOUNT_WANT"]
text = open(sys.argv[1], "r", encoding="utf-8", errors="surrogateescape").read()
match = re.search(
    r"^[ \t]*-[ \t]*name:[ \t]*%s[ \t]*\r?\n(?:[ \t]+.*\r?\n)*?[ \t]*password:[ \t]*(\S+)"
    % re.escape(want),
    text,
    re.M,
)
sys.stdout.write(match.group(1) if match else "")
PY
)"
if [ "$WRITTEN_HASH" != "$HASH" ]; then
  echo "ERROR: the rewritten hash does not read back correctly." >&2
  echo "       Inspect the 'users:' block of $CONFIG by hand before restarting" >&2
  echo "       $SERVICE (a config it cannot parse means no DNS for the LAN)." >&2
  exit 1
fi
if python3 -c 'import yaml' >/dev/null 2>&1; then
  if ! python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8", errors="surrogateescape"))' "$CONFIG" >/dev/null 2>&1; then
    echo "ERROR: $CONFIG no longer parses as YAML; restore it with:" >&2
    echo "       git checkout -- adguard/conf/AdGuardHome.yaml" >&2
    exit 1
  fi
fi
echo "  verified: '$ACCOUNT' has the new hash, the file is still valid YAML"

# --- 7. Restart adguardhome so it re-reads the config ----------------------
# A restart, not a recreate: nothing in the compose file changed and the YAML is
# bind-mounted, so the container only has to parse it again -- which is also what
# drops the in-memory failed-login limiter (auth_attempts / block_auth_min).
if [ "$RESTART" -eq 0 ]; then
  echo
  echo "Skipped the restart (--no-restart), so the running $SERVICE still serves"
  echo "the old password (and keeps its login limiter). Apply it with:"
  echo "  source scripts/lib/compose.sh && sudo docker compose \"\${HOMELAB_COMPOSE_ARGS[@]}\" \\"
  echo "    restart $SERVICE"
  exit 0
fi

DOCKER=(docker)
if ! docker info >/dev/null 2>&1; then
  if ! command -v sudo >/dev/null 2>&1; then
    echo "ERROR: cannot reach the Docker daemon and sudo is not installed." >&2
    echo "       $CONFIG is already updated; restart $SERVICE yourself." >&2
    exit 1
  fi
  echo "Docker needs sudo on this host; priming credentials..."
  if ! sudo -v; then
    echo "ERROR: 'sudo -v' failed. $CONFIG is updated, but $SERVICE was not" >&2
    echo "       restarted, so the old password is still in force." >&2
    exit 1
  fi
  DOCKER=(sudo docker)
fi
if ! "${DOCKER[@]}" info >/dev/null 2>&1; then
  echo "ERROR: still cannot reach the Docker daemon." >&2
  echo "       $CONFIG is already updated; restart $SERVICE yourself." >&2
  exit 1
fi

echo
echo "Restarting $SERVICE so it re-reads $CONFIG ..."
"${DOCKER[@]}" compose "${HOMELAB_COMPOSE_ARGS[@]}" restart "$SERVICE"

# --- 8. Prove it: the container's own login endpoint must accept it ---------
# The published router carries the Traefik `auth` layer, whose credential this
# script does not know, so the probe goes to the container address on the bridge
# instead (port from `http.address` in the same YAML). The password travels in
# the environment, not in argv, so it does not show up in `ps`.
CONTAINER_IP="$(timeout 20 "${DOCKER[@]}" inspect "$SERVICE" \
  --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>/dev/null \
  | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -n 1 || true)"
ADDRESS="$(sed -nE 's/^[[:space:]]*address:[[:space:]]*"?([^"[:space:]]*)"?[[:space:]]*$/\1/p' "$CONFIG" | head -n 1)"
PORT="${ADDRESS##*:}"
case "$PORT" in
  ''|*[!0-9]*) PORT=80 ;;
esac

if [ -z "$CONTAINER_IP" ] || ! command -v python3 >/dev/null 2>&1; then
  echo
  echo "Skipped the live check (no container address, or no python3)."
  echo "Verify by hand: open the AdGuard UI and log in as '$ACCOUNT'."
  exit 0
fi

echo
echo "Checking http://$CONTAINER_IP:$PORT/control/login ..."
LLOGIN_NAME="$ACCOUNT" LLOGIN_PW="$NEW_PASSWORD" LLOGIN_URL="http://$CONTAINER_IP:$PORT/control/login" \
  python3 - <<'PY'
import json
import os
import sys
import urllib.error
import urllib.request

payload = json.dumps({"name": os.environ["LLOGIN_NAME"], "password": os.environ["LLOGIN_PW"]}).encode()
request = urllib.request.Request(
    os.environ["LLOGIN_URL"],
    data=payload,
    headers={"Content-Type": "application/json"},
    method="POST",
)
try:
    with urllib.request.urlopen(request, timeout=10) as response:
        status = response.status
        cookie = response.headers.get("Set-Cookie") or ""
except urllib.error.HTTPError as exc:
    status = exc.code
    cookie = ""
except OSError as exc:
    sys.stderr.write("ERROR: could not reach the login endpoint: %s\n" % exc)
    raise SystemExit(2)

if status == 200 and cookie:
    print("OK: the new password was accepted (HTTP 200, session cookie issued).")
    raise SystemExit(0)
if status in (401, 403):
    sys.stderr.write("ERROR: the container rejected the new password (HTTP %d).\n" % status)
    sys.stderr.write("       AdGuard reads users: at startup -- was the restart too fast?\n")
    sys.stderr.write("       Check: docker logs --tail 40 adguardhome\n")
    raise SystemExit(1)
if status == 429:
    sys.stderr.write("ERROR: login throttled (HTTP 429) -- another client is blocked for\n")
    sys.stderr.write("       block_auth_min; retry in a few minutes.\n")
    raise SystemExit(1)
sys.stderr.write("ERROR: unexpected answer from /control/login (HTTP %d).\n" % status)
raise SystemExit(1)
PY

echo
echo "Done. Sign in to the AdGuard UI as '$ACCOUNT'."
echo "  * the browser may still hold an old AdGuard *session* (session_ttl is 30d):"
echo "    log out, or clear cookies for adguard.<admin-domain>, if an old tab stays in;"
echo "  * the Traefik basic-auth prompt in front of the UI is a different credential"
echo "    (TRAEFIK_BASIC_AUTH_USERS) -- rotate it with ./scripts/set-traefik-password.sh;"
echo "  * a browser *saved* password that is auto-filled is replayed and looks exactly"
echo "    like a wrong one -- delete the entry for the host before retrying;"
echo "  * five failed attempts block that client for block_auth_min (15) minutes, which"
echo "    is the 'wrong password' that survives a correct retry."

