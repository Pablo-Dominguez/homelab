#!/bin/bash
# set-traefik-password.sh — set the Traefik HTTP basic-auth password.
#
# Rotation is not just editing a line: the `auth` middleware is a *label* on the
# traefik container itself (docker-compose.proxy.yml) and its user list comes
# from TRAEFIK_BASIC_AUTH_USERS in .env, so the value has to be a bcrypt hash
# with every `$` doubled, and the container has to be *recreated*. This script
# does both, then proves it with a request.
#
# Why each part matters:
#   * bcrypt (`$2b$…`), cost 10: Traefik verifies the hash on every request, so
#     the cost is latency on each authenticated one (cost 12 adds ~200 ms);
#     cost 10 is what this deployment already used.
#   * every `$` doubled → `$$`: compose-go's dotenv collapses each `$$` back to
#     a literal `$` (dotenv/parser.go, expandEscapes) while a single-`$` hash
#     would be re-interpolated as a (missing) variable. `env.example` documents
#     that form, and it is why the value here cannot be pasted from htpasswd.
#   * `up -d --force-recreate traefik`, not `restart`: labels are fixed when a
#     container is created, so a restart keeps serving the old hash — the old
#     password keeps working until the recreate.
#   * `.env` stays owned by you (git-crypt has to re-encrypt it on commit),
#     which is why this runs as your normal user and escalates only for Docker.
#
# Usage:
#   ./scripts/set-traefik-password.sh                  # prompt twice, keep the account
#   ./scripts/set-traefik-password.sh -u admin         # change the account name too
#   printf '%s' "$PW" | ./scripts/set-traefik-password.sh --password-stdin
#   ./scripts/set-traefik-password.sh --dry-run        # show the plan, write nothing
#
# Options:
#   -u, --user NAME        account name (default: the one already in .env)
#   -p, --password-stdin   read the new password from stdin (one line)
#       --dry-run          print the plan; do not touch .env or Docker
#       --no-recreate      rewrite .env but leave the running traefik alone
#   -h, --help             show this help
#
# Environment:
#   ENV_FILE   file to rewrite (default: ./.env)
#
# Needs: python3 with the `bcrypt` module, or `htpasswd` (apache2-utils).
# Docker access for the recreate: this host is not in the `docker` group, so the
# script primes sudo and uses `sudo docker`. Browsers cache basic-auth
# credentials per origin — use a new private window (or restart the browser) to
# see the change.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib/compose.sh
source "$REPO_ROOT/scripts/lib/compose.sh"

ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
KEY="TRAEFIK_BASIC_AUTH_USERS"
BCRYPT_COST=10
ACCOUNT=""
READ_STDIN=0
DRY_RUN=0
RECREATE=1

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
    --dry-run) DRY_RUN=1 ;;
    --no-recreate) RECREATE=0 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: unknown option: $1 (try --help)" >&2
      exit 2
      ;;
  esac
  shift
done

# --- 1. Preflight: .env must be readable, plaintext and owned by this user ----
if [ "$(id -u)" -eq 0 ]; then
  echo "ERROR: run this as your normal user, not with sudo." >&2
  echo "       It rewrites $ENV_FILE, which has to stay owned by you so git-crypt" >&2
  echo "       can re-encrypt it on commit. Docker is escalated separately." >&2
  exit 1
fi
if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found." >&2
  exit 1
fi
if head -c 16 "$ENV_FILE" 2>/dev/null | grep -q 'GITCRYPT'; then
  echo "ERROR: $ENV_FILE is still git-crypt encrypted (ciphertext in the working tree)." >&2
  echo "       Run 'git-crypt unlock' first, then re-run this script." >&2
  exit 1
fi

CURRENT_VALUE="$(homelab_env_value "$KEY" "$ENV_FILE")"
CURRENT_ACCOUNT="${CURRENT_VALUE%%:*}"

if [ -z "$ACCOUNT" ]; then
  ACCOUNT="$CURRENT_ACCOUNT"
fi
if [ -z "$ACCOUNT" ]; then
  echo "ERROR: no account name found in $ENV_FILE ($KEY is missing or empty)." >&2
  echo "       Pass one explicitly: ./scripts/set-traefik-password.sh -u NAME" >&2
  exit 1
fi
case "$ACCOUNT" in
  *[:[:space:]]*)
    echo "ERROR: the account name must not contain ':' or whitespace" >&2
    echo "       (the label is a comma-separated list of user:hash pairs)." >&2
    exit 1
    ;;
esac

# --- 2. Read the new password ------------------------------------------------
NEW_PASSWORD=""
if [ "$READ_STDIN" -eq 1 ]; then
  # `read` reports failure when stdin ends without a newline, but it still fills
  # the variable -- `printf '%s' "$PW"` is the documented way to pipe in, so only
  # the empty case is an error.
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
  echo "ERROR: an empty password would make basic auth a no-op; nothing was changed." >&2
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
generate_hash() {
  local password="$1" out=""
  if command -v python3 >/dev/null 2>&1 && python3 -c 'import bcrypt' >/dev/null 2>&1; then
    out="$(HACCT="$ACCOUNT" HCOST="$BCRYPT_COST" HPW="$password" python3 - <<'PY'
import os
import sys

import bcrypt

password = os.environ["HPW"].encode("utf-8")
cost = int(os.environ["HCOST"])
try:
    hashed = bcrypt.hashpw(password, bcrypt.gensalt(rounds=cost)).decode("ascii")
except ValueError as exc:  # bcrypt >= 5: "password cannot be longer than 72 bytes"
    sys.stderr.write("bcrypt: %s\n" % exc)
    raise SystemExit(3)
sys.stdout.write("%s:%s" % (os.environ["HACCT"], hashed))
PY
)" || return 1
  elif command -v htpasswd >/dev/null 2>&1; then
    # -B selects bcrypt; its own default cost is 5, so pin the same cost the
    # deployment already uses instead of silently weakening the verifier.
    out="$(htpasswd -nbB -C "$BCRYPT_COST" "$ACCOUNT" "$password")"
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
  "$ACCOUNT":'$2'[aby]'$'[0-9][0-9]'$'*) ;;
  *)
    echo "ERROR: the generated value is not user:bcrypt-hash (got '${HASH%%:*}')." >&2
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

# --- 4. Double every `$` (compose's dotenv collapses `$$` back to `$`) -------
# The account name contains no `$`, so escaping the whole `user:hash` pair is
# the same as escaping the hash alone and keeps NEW_LINE a paste-ready value.
ESCAPED="${HASH//\$/\$\$}"
if [ "${ESCAPED//\$\$/\$}" != "$HASH" ]; then
  echo "ERROR: internal error while escaping '\$' for .env; nothing was changed." >&2
  exit 1
fi
NEW_LINE="$ESCAPED"

# --- 5. Plan ----------------------------------------------------------------
ENV_MODE="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || echo '?')"
echo "Repository:       $REPO_ROOT"
echo "Environment file: $ENV_FILE (mode $ENV_MODE)"
if [ "$CURRENT_VALUE" = "$NEW_LINE" ]; then
  echo "The stored value is already exactly this one; nothing to do."
  exit 0
fi
if [ -n "$CURRENT_VALUE" ]; then
  if [ "$ACCOUNT" = "$CURRENT_ACCOUNT" ]; then
    echo "Account:          $ACCOUNT (unchanged)"
  else
    echo "Account:          $CURRENT_ACCOUNT -> $ACCOUNT"
  fi
  CURRENT_SHOWN="${CURRENT_VALUE#"$CURRENT_ACCOUNT:"}"
  echo "Current hash:     ${CURRENT_SHOWN:0:14}… (will be replaced)"
else
  echo "Account:          $ACCOUNT (new entry, $KEY is not in the file yet)"
fi
NEW_SHOWN="${HASH#"$ACCOUNT:"}"
echo "New hash:         ${NEW_SHOWN:0:14}… (bcrypt, cost $BCRYPT_COST, $PASSWORD_BYTES bytes)"
echo "Stored as:        $KEY=$ACCOUNT:<new hash, every \"\$\" doubled for Compose>"

# --- 6. Dry run -------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
  echo
  echo "Dry run: $ENV_FILE was not modified and traefik was not recreated."
  exit 0
fi

# --- 7. Rewrite the .env line (atomically, mode preserved) ------------------
echo
echo "Rewriting $ENV_FILE ..."
ENV_FILE_PATH="$ENV_FILE" KEY_NAME="$KEY" NEW_VALUE="$NEW_LINE" python3 - <<'PY'
import os
import re
import stat
import sys
import tempfile

path = os.environ["ENV_FILE_PATH"]
key = os.environ["KEY_NAME"]
value = os.environ["NEW_VALUE"]

with open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as handle:
    lines = handle.readlines()

# Keep the indentation and an optional `export ` prefix; replace every
# assignment of the key, since Compose resolves the value as "last one wins".
pattern = re.compile(r"^([ \t]*(?:export[ \t]+)?)%s=" % re.escape(key))
out = []
replaced = 0
for line in lines:
    match = pattern.match(line)
    if match:
        replaced += 1
        out.append("%s%s=%s\n" % (match.group(1), key, value))
    else:
        out.append(line)
if replaced == 0:
    if out and not out[-1].endswith("\n"):
        out[-1] += "\n"
    out.append("%s=%s\n" % (key, value))

mode = stat.S_IMODE(os.stat(path).st_mode)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".env.traefik.")
try:
    with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
        handle.writelines(out)
    # .env is 0600 by policy (start-homelab.sh refuses anything else), so pin it
    # rather than inherit a mode that only looks unchanged.
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
sys.stdout.write("  rewrote %d line(s), mode 600 (was %o)\n" % (replaced, mode))
PY

# Read the value back through the same reader the other scripts use, so a
# quoting or escaping mistake is caught here instead of by a 401 later.
WRITTEN="$(homelab_env_value "$KEY" "$ENV_FILE")"
if [ "$WRITTEN" != "$NEW_LINE" ]; then
  echo "ERROR: the rewritten value does not read back correctly." >&2
  echo "       Inspect the '$KEY' line in $ENV_FILE by hand." >&2
  exit 1
fi
echo "  verified: $KEY reads back as written"

# --- 8. Recreate traefik so the new label takes effect ----------------------
# The middleware is a label *on* the traefik container, and labels cannot change
# on a running container: `docker restart` keeps the old hash, only a recreate
# picks up the new .env value. Nothing else needs to be touched -- the routers
# of the other services reference `auth@docker` by name.
if [ "$RECREATE" -eq 0 ]; then
  echo
  echo "Skipped the recreate (--no-recreate), so the running traefik still serves"
  echo "the old password. Apply it with:"
  echo "  source scripts/lib/compose.sh && sudo docker compose \"\${HOMELAB_COMPOSE_ARGS[@]}\" \\"
  echo "    up -d --force-recreate traefik"
  exit 0
fi

DOCKER=(docker)
if ! docker info >/dev/null 2>&1; then
  if ! command -v sudo >/dev/null 2>&1; then
    echo "ERROR: cannot reach the Docker daemon and sudo is not installed." >&2
    echo "       $ENV_FILE is already updated; recreate traefik yourself." >&2
    exit 1
  fi
  echo "Docker needs sudo on this host; priming credentials..."
  if ! sudo -v; then
    echo "ERROR: 'sudo -v' failed. $ENV_FILE is updated, but traefik was not" >&2
    echo "       recreated, so the old password is still in force." >&2
    exit 1
  fi
  DOCKER=(sudo docker)
fi
if ! "${DOCKER[@]}" info >/dev/null 2>&1; then
  echo "ERROR: still cannot reach the Docker daemon." >&2
  echo "       $ENV_FILE is already updated; recreate traefik yourself." >&2
  exit 1
fi

echo
echo "Recreating traefik (a restart would keep the old label)..."
"${DOCKER[@]}" compose "${HOMELAB_COMPOSE_ARGS[@]}" up -d --force-recreate traefik

# --- 9. Prove it: 401 without credentials, authenticated with them ----------
# `adguard.<ADMIN_DOMAIN>` is one of the routers that carry the shared `auth`
# (its own status test expects exactly 401 without credentials). The IP is
# pinned with --resolve so this checks the credential and not DNS, and -k keeps
# a missing/expired certificate from being reported as a bad password.
ADMIN_DOMAIN="$(homelab_env_address ADMIN_DOMAIN)"
if [ -z "$ADMIN_DOMAIN" ]; then
  ADMIN_DOMAIN="$(homelab_env_address STREAMING_DOMAIN)"
fi
HOST_IP="$(homelab_env_address HOMELAB_HOST_IP 192.168.1.100)"
PROBE_HOST=""
if [ -n "$ADMIN_DOMAIN" ]; then
  PROBE_HOST="adguard.$ADMIN_DOMAIN"
fi

http_status() {
  curl -s -o /dev/null --connect-timeout 5 --max-time 15 -k -w '%{http_code}' \
    --resolve "$PROBE_HOST:443:$HOST_IP" "https://$PROBE_HOST/" "$@" 2>/dev/null || true
}

echo
if [ -z "$PROBE_HOST" ] || ! command -v curl >/dev/null 2>&1; then
  echo "Skipped the live check (no admin domain readable from $ENV_FILE, or no curl)."
  echo "Verify by hand, expecting 401 without the password and a page with it:"
  echo "  curl -sI -u '$ACCOUNT:<password>' https://adguard.<admin-domain>/"
  exit 0
fi

echo "Checking https://$PROBE_HOST/ via $HOST_IP ..."
STATUS_ANON=""
for _ in $(seq 1 30); do
  STATUS_ANON="$(http_status)"
  if [ "$STATUS_ANON" = "401" ]; then
    break
  fi
  sleep 1
done
STATUS_AUTH="$(http_status -u "$ACCOUNT:$NEW_PASSWORD")"

case "$STATUS_AUTH" in
  2*|3*)
    echo "OK: authenticated request answered $STATUS_AUTH, unauthenticated $STATUS_ANON."
    ;;
  401)
    echo "ERROR: the new credentials were rejected (401)." >&2
    echo "       Usual causes: a hash stored without doubling '\$', or a traefik" >&2
    echo "       container that was not recreated. Inspect the applied label:" >&2
    echo "         ${DOCKER[*]} inspect traefik --format '{{index .Config.Labels \"traefik.http.middlewares.auth.basicauth.users\"}}'" >&2
    exit 1
    ;;
  *)
    echo "ERROR: authenticated request answered '${STATUS_AUTH:-no answer}'" >&2
    echo "       (unauthenticated: '${STATUS_ANON:-no answer}'). traefik may still be" >&2
    echo "       coming up -- re-check in a few seconds before changing anything." >&2
    exit 1
    ;;
esac

echo
echo "Done. The previous password stopped working with the recreate."
echo "  * browsers cache basic-auth per origin: open a new private window (or"
echo "    restart the browser) instead of reloading a tab that already logged in;"
echo "  * a *saved* password that the browser fills in silently is replayed and"
echo "    looks exactly like a wrong password -- remove the entry for the host"
echo "    (chrome://settings/passwords, about:logins in Firefox) before retrying;"
echo "  * if the password has non-ASCII characters, confirm it over curl too:"
echo "    terminals and browsers do not necessarily encode them identically;"
echo "  * every other client of that credential (bookmarks, apps, scripts) needs"
echo "    the new password too;"
echo "  * a note with the superseded value may still be lying around:"
echo "    ${XDG_STATE_HOME:-$HOME/.local/state}/homelab/rotated-credentials-*.txt"
echo "    -- update it, and keep the password in a password manager."

