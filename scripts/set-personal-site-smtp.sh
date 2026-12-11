#!/bin/bash
# set-personal-site-smtp.sh — make the personal-site contact form send real email.
#
# The form works out of the box, but it only *logs* submissions: the container
# runs nodemailer's jsonTransport whenever SMTP_HOST is empty (see the
# `personal-site-contact` bullet in AGENTS.md). Turning delivery on is five
# `.env` values plus a recreate — and the recreate is the part that gets missed,
# because the transport is built at startup, so `docker restart` keeps the old
# dry-run process. This script does the whole sequence:
#
#   1. presets host/port/TLS for a provider (or takes them explicitly),
#   2. asks for the *app* password without echoing it,
#   3. rewrites the PERSONAL_SITE_* keys in `.env` atomically at mode 600,
#   4. recreates only `personal-site-contact` (via the nine `-f` files),
#   5. reads the container's own log back and, with --test, posts one submission.
#
# Three details are load-bearing and easy to get wrong by hand:
#   * PERSONAL_SITE_DRY_RUN must be `false`: `true` forces dry-run even with
#     perfect credentials, and `env.example` ships it as `true` on purpose.
#   * PERSONAL_SITE_MAIL_FROM must be an address the account may send *as*.
#     Gmail answers 553/550 for anything else (a `no-reply@<own domain>` sender
#     on a Gmail account looks plausible and is refused), and the visitor just
#     sees the generic 500 — the reason only appears in the container log.
#   * SMTP_SECURE is not "use TLS": `true` means implicit TLS (port 465), while
#     587 upgrades with STARTTLS by itself and must keep `false`.
#
# Usage:
#   ./scripts/set-personal-site-smtp.sh --provider gmail --user you@gmail.com
#   ./scripts/set-personal-site-smtp.sh --provider brevo --user you@example.com \
#       --from 'Portfolio <you@example.com>' --require-smtp --test
#   printf '%s' "$APP_PASSWORD" | ./scripts/set-personal-site-smtp.sh \
#       --provider gmail --user you@gmail.com --pass-stdin
#   ./scripts/set-personal-site-smtp.sh --dry-run     # print the plan, write nothing
#   ./scripts/set-personal-site-smtp.sh               # re-apply what .env already holds
#
# Options:
#   --provider NAME     gmail | fastmail | brevo | smtp2go | custom. Sets the
#                       host/port/TLS defaults; later --host/--port/--ssl/
#                       --starttls flags win (argument order decides).
#       --host H        SMTP host                  (default: the value in .env)
#       --port N        SMTP port                  (default: provider or .env)
#       --ssl           SMTP_SECURE=true   — implicit TLS, normally port 465
#       --starttls      SMTP_SECURE=false  — plaintext + STARTTLS, normally 587
#       --user U        SMTP login (usually the full email address)
#       --from ADDR     From header: `you@example.com` or `Name <you@example.com>`
#       --to ADDR       where enquiries are delivered (default: the SMTP user)
#       --pass-stdin    read the app password from stdin instead of prompting
#   --require-smtp      PERSONAL_SITE_REQUIRE_SMTP=true: a missing or broken
#                       configuration then fails at startup instead of silently
#                       dry-running
#   --no-require-smtp   set it back to false (e.g. while experimenting)
#       --no-recreate   rewrite .env but leave the running container alone
#       --test          POST one self-test submission after the recreate and
#                       report the status — it really sends one email to MAIL_TO
#       --dry-run       print the plan; modify nothing
#   -h, --help          show this help
#
# Environment:
#   ENV_FILE            file to rewrite (default: ./.env)
#   PERSONAL_SITE_URL   overrides the URL used by --test
#
# Use an *app password*, never the account password: Gmail needs 2-Step
# Verification on, then <https://myaccount.google.com/apppasswords> (16 chars,
# strip the spaces); Fastmail has Settings → Privacy & Security → App passwords;
# Brevo/SMTP2GO show SMTP credentials in their dashboard. The value is stored
# quoted when it contains spaces or `#`, and a literal `$` is written as `$$`
# because Compose's dotenv would otherwise interpolate it (the same convention
# TRAEFIK_BASIC_AUTH_USERS uses).
#
# Two consequences worth knowing before flipping `REQUIRE_SMTP` on:
#   * `tests/status/test_personal_site.sh` submits the form for real, so every
#     status run sends one "[prefix] Status Check" message to MAIL_TO — a 429
#     from the limiter (5 per 10 min per IP) is a skip, not a failure.
#   * Only the five SMTP/mail values are touched here; the site's own copy
#     (site.ts, the CV request path) is unaffected by this script.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib/compose.sh
source "$REPO_ROOT/scripts/lib/compose.sh"

ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
SERVICE="personal-site-contact"

PROVIDER=""
HOST_V="" PORT_V="" SECURE_V="" USER_V="" FROM_V="" TO_V="" REQUIRE_SMTP=""
READ_STDIN=0 DRY_RUN=0 RECREATE=1 RUN_TEST=0

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

usage_error() {
  echo "ERROR: $* (try --help)" >&2
  exit 2
}

warn() {
  echo "WARNING: $*" >&2
}

ok() {
  echo "  ok:   $*"
}

fail() {
  echo "  FAIL: $*" >&2
}

need_value() { # <option> [value...]
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
    usage_error "$1 needs a value"
  fi
}

provider_preset() {
  case "$1" in
    gmail) HOST_V=smtp.gmail.com PORT_V=587 SECURE_V=false ;;
    fastmail) HOST_V=smtp.fastmail.com PORT_V=465 SECURE_V=true ;;
    brevo) HOST_V=smtp-relay.brevo.com PORT_V=587 SECURE_V=false ;;
    smtp2go) HOST_V=mail.smtp2go.com PORT_V=2525 SECURE_V=false ;;
    custom) : ;;
    *) usage_error "unknown --provider '$1' (gmail, fastmail, brevo, smtp2go, custom)" ;;
  esac
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --provider)
      need_value "$@"
      PROVIDER="$2"
      provider_preset "$2"
      shift
      ;;
    --host) need_value "$@"; HOST_V="$2"; shift ;;
    --port) need_value "$@"; PORT_V="$2"; shift ;;
    --user) need_value "$@"; USER_V="$2"; shift ;;
    --from) need_value "$@"; FROM_V="$2"; shift ;;
    --to) need_value "$@"; TO_V="$2"; shift ;;
    --ssl) SECURE_V=true ;;
    --starttls) SECURE_V=false ;;
    --pass-stdin) READ_STDIN=1 ;;
    --require-smtp) REQUIRE_SMTP=true ;;
    --no-require-smtp) REQUIRE_SMTP=false ;;
    --no-recreate) RECREATE=0 ;;
    --test) RUN_TEST=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage_error "unknown option: $1" ;;
  esac
  shift
done

# --- 1. Preflight: .env must be plaintext and owned by this user -------------
if [ "$(id -u)" -eq 0 ]; then
  die "run this as your normal user, not with sudo. It rewrites $ENV_FILE, which has to stay owned by you so git-crypt can re-encrypt it on commit; Docker is escalated separately."
fi
if [ ! -f "$ENV_FILE" ]; then
  die "$ENV_FILE not found (copy env.example to .env and fill it in)"
fi
if head -c 16 "$ENV_FILE" 2>/dev/null | grep -q 'GITCRYPT'; then
  die "$ENV_FILE is still git-crypt encrypted (ciphertext in the working tree). Run 'git-crypt unlock' first."
fi

# --- 2. Resolve: flags win, then .env, then the provider preset --------------
cur_host="$(homelab_env_value PERSONAL_SITE_SMTP_HOST "$ENV_FILE")"
cur_port="$(homelab_env_value PERSONAL_SITE_SMTP_PORT "$ENV_FILE")"
cur_secure="$(homelab_env_value PERSONAL_SITE_SMTP_SECURE "$ENV_FILE")"
cur_user="$(homelab_env_value PERSONAL_SITE_SMTP_USER "$ENV_FILE")"
cur_pass="$(homelab_env_value PERSONAL_SITE_SMTP_PASS "$ENV_FILE")"
cur_from="$(homelab_env_value PERSONAL_SITE_MAIL_FROM "$ENV_FILE")"
cur_to="$(homelab_env_value PERSONAL_SITE_MAIL_TO "$ENV_FILE")"
cur_require="$(homelab_env_value PERSONAL_SITE_REQUIRE_SMTP "$ENV_FILE")"
cur_dry="$(homelab_env_value PERSONAL_SITE_DRY_RUN "$ENV_FILE")"

HOST_V="${HOST_V:-$cur_host}"
PORT_V="${PORT_V:-${cur_port:-587}}"
SECURE_V="${SECURE_V:-${cur_secure:-false}}"
USER_V="${USER_V:-$cur_user}"
FROM_V="${FROM_V:-$cur_from}"
REQUIRE_SMTP="${REQUIRE_SMTP:-${cur_require:-false}}"
TO_V="${TO_V:-${cur_to:-$USER_V}}"

# --- 3. Validate -------------------------------------------------------------
if [ -z "$HOST_V" ]; then
  die "no SMTP host: pass --provider NAME (gmail, fastmail, brevo, smtp2go) or --host HOSTNAME. PERSONAL_SITE_SMTP_HOST being empty is exactly what keeps the form in dry-run."
fi
case "$HOST_V" in
  *[[:space:]/*]*) die "--host '$HOST_V' is not a bare hostname (no scheme, no path)" ;;
esac
case "$PORT_V" in
  '' | *[!0-9]*) die "--port '$PORT_V' is not a number" ;;
esac
if [ "$PORT_V" -lt 1 ] || [ "$PORT_V" -gt 65535 ]; then
  die "--port $PORT_V is out of range"
fi
case "$SECURE_V" in
  true | false) : ;;
  *) die "SMTP_SECURE must be true or false (got '$SECURE_V'); use --ssl / --starttls" ;;
esac
if [ "$SECURE_V" = true ] && [ "$PORT_V" != 465 ]; then
  warn "SMTP_SECURE=true with port $PORT_V: implicit TLS is normally 465 (587 upgrades with STARTTLS)"
fi
if [ "$SECURE_V" = false ] && [ "$PORT_V" = 465 ]; then
  warn "port 465 needs SMTP_SECURE=true; with false the handshake fails"
fi

# Address out of either `addr@host` or `Name <addr@host>`.
addr_of() {
  local value="$1"
  case "$value" in
    *'<'*'>'*)
      value="${value##*<}"
      value="${value%%>*}"
      ;;
  esac
  printf '%s' "$value"
}

if [ -z "$FROM_V" ] && [ -n "$USER_V" ]; then
  FROM_V="$USER_V"
fi
if [ -z "$FROM_V" ]; then
  die "no From address: pass --from 'Name <you@example.com>' (or --user)"
fi
from_addr="$(addr_of "$FROM_V")"
case "$from_addr" in
  '' | *[[:space:]]* | '@'* | *'@' | *'@'*'@'*) die "--from '$FROM_V' does not contain a usable address" ;;
  *@*.*) : ;;
  *) die "--from '$FROM_V' does not contain a usable address (missing @ or domain)" ;;
esac
case "$from_addr" in
  *@example.com | *@example.org | *@example.net)
    warn "MAIL_FROM is still a documentation placeholder ('$from_addr') — no provider will accept it"
    ;;
esac
case "$from_addr" in
  no-reply@* | noreply@*)
    warn "MAIL_FROM is a no-reply@ address: fine only if that mailbox really exists on this account"
    ;;
esac
if [ -n "$USER_V" ]; then
  user_addr="$(addr_of "$USER_V")"
  case "$user_addr" in
    *@*) : ;;
    *) warn "the SMTP login '$USER_V' has no '@' — most providers need the full address here" ;;
  esac
  if [ "${user_addr##*@}" != "${from_addr##*@}" ]; then
    warn "MAIL_FROM is on '${from_addr##*@}' but the SMTP login is on '${user_addr##*@}':"
    warn "  providers refuse a sender the account does not own (Gmail: 553/550), so use"
    warn "  the account's own address or first verify that domain with the relay."
  fi
fi
if [ -z "$USER_V" ]; then
  warn "no SMTP login given: the relay must accept anonymous senders (unusual)"
fi

# --- 4. App password (never echoed, never printed back) ----------------------
PASS_V="$cur_pass"
if [ -z "$USER_V" ]; then
  PASS_V=""
elif [ "$READ_STDIN" -eq 1 ]; then
  if ! IFS= read -r PASS_V && [ -z "$PASS_V" ]; then
    die "--pass-stdin expected the app password on stdin"
  fi
  PASS_V="${PASS_V%$'\r'}"
elif [ -t 0 ]; then
  prompt="SMTP app password for $USER_V"
  if [ -n "$cur_pass" ]; then
    prompt="$prompt (empty keeps the stored one)"
  fi
  read -rsp "$prompt: " typed
  echo
  if [ -n "$typed" ]; then
    read -rsp "Repeat to confirm: " typed_check
    echo
    if [ "$typed" != "$typed_check" ]; then
      typed="" typed_check=""
      die "the two passwords differ; nothing was changed"
    fi
    PASS_V="$typed"
  fi
  typed="" typed_check=""
else
  if [ -z "$PASS_V" ]; then
    die "no password stored and stdin is not a terminal: pipe one in with --pass-stdin, or run this on a terminal"
  fi
  echo "Using the app password already stored in $ENV_FILE."
fi
if [ -n "$USER_V" ] && [ -z "$PASS_V" ]; then
  die "an SMTP login without a password fails the handshake (535); pass --pass-stdin or run this on a terminal"
fi

# --- 5. Plan ----------------------------------------------------------------
# How a value is written to .env: a literal `$` becomes `$$` (Compose's dotenv
# would otherwise interpolate it) and anything with whitespace, `#` or angle
# brackets is quoted, because `.env` is line-oriented.
env_repr() {
  local value="$1"
  case "$value" in
    *'"'*) die "a value contains a double quote; edit $ENV_FILE by hand (nothing was changed)" ;;
  esac
  value="${value//\$/\$\$}"
  case "$value" in
    *[[:space:]\#\'\<\>\(\)]* | '') printf '"%s"' "$value" ;;
    *) printf '%s' "$value" ;;
  esac
}

echo "Repository:       $REPO_ROOT"
echo "Environment file: $ENV_FILE (mode $(stat -c '%a' "$ENV_FILE" 2>/dev/null || echo '?'))"
echo "Provider:         ${PROVIDER:-custom}"
if [ "$SECURE_V" = true ]; then
  echo "Host / port:      $HOST_V:$PORT_V (implicit TLS)"
else
  echo "Host / port:      $HOST_V:$PORT_V (plaintext + STARTTLS)"
fi
echo "Login:            ${USER_V:-<none>}"
echo "From:             $FROM_V"
echo "Deliver to:       ${TO_V:-<none>}"
if [ -n "$PASS_V" ]; then
  if [ "$PASS_V" = "$cur_pass" ]; then
    echo "Password:         <stored, ${#PASS_V} chars, unchanged>"
  else
    echo "Password:         <new, ${#PASS_V} chars>"
  fi
else
  echo "Password:         <none>"
fi
echo "Dry-run switch:   PERSONAL_SITE_DRY_RUN -> false (true forces dry-run even with good credentials)"
echo "Strict startup:   PERSONAL_SITE_REQUIRE_SMTP -> $REQUIRE_SMTP"

KEYS=() VALUES=()
add_update() {
  KEYS+=("$1")
  VALUES+=("$(env_repr "$2")")
}
add_update PERSONAL_SITE_SMTP_HOST "$HOST_V"
add_update PERSONAL_SITE_SMTP_PORT "$PORT_V"
add_update PERSONAL_SITE_SMTP_SECURE "$SECURE_V"
add_update PERSONAL_SITE_SMTP_USER "$USER_V"
add_update PERSONAL_SITE_SMTP_PASS "$PASS_V"
add_update PERSONAL_SITE_MAIL_FROM "$FROM_V"
if [ -n "$TO_V" ]; then
  add_update PERSONAL_SITE_MAIL_TO "$TO_V"
fi
add_update PERSONAL_SITE_DRY_RUN false
add_update PERSONAL_SITE_REQUIRE_SMTP "$REQUIRE_SMTP"

changed=1
if [ "$HOST_V" = "$cur_host" ] && [ "$PORT_V" = "$cur_port" ] && [ "$SECURE_V" = "$cur_secure" ] &&
  [ "$USER_V" = "$cur_user" ] && [ "$PASS_V" = "$cur_pass" ] && [ "$FROM_V" = "$cur_from" ] &&
  [ "$REQUIRE_SMTP" = "$cur_require" ] && [ "$cur_dry" = false ] &&
  { [ -z "$TO_V" ] || [ "$TO_V" = "$cur_to" ]; }; then
  changed=0
fi
if [ "$changed" -eq 0 ]; then
  echo
  echo "$ENV_FILE already holds this configuration; only the recreate is left."
fi

# --- 6. Dry run -------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
  echo
  echo "Dry run: $ENV_FILE was not modified and $SERVICE was not recreated."
  exit 0
fi

# --- 7. Rewrite .env (atomic, mode 600, comments preserved) ------------------
if [ "$changed" -eq 1 ]; then
  echo
  echo "Rewriting $ENV_FILE ..."
  updates_file="$(mktemp)"
  # shellcheck disable=SC2064  # expand now: the variable is cleared below
  trap "rm -f -- '$updates_file'" EXIT
  : > "$updates_file"
  for i in "${!KEYS[@]}"; do
    printf '%s\0%s\0' "${KEYS[$i]}" "${VALUES[$i]}" >> "$updates_file"
  done
  ENV_FILE_PATH="$ENV_FILE" UPDATES_PATH="$updates_file" python3 - <<'PY'
import os
import re
import stat
import tempfile

path = os.environ["ENV_FILE_PATH"]
with open(os.environ["UPDATES_PATH"], "rb") as handle:
    fields = handle.read().split(b"\0")
pairs = [
    (fields[i].decode("utf-8"), fields[i + 1].decode("utf-8"))
    for i in range(0, len(fields) - 1, 2)
]

with open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as handle:
    lines = handle.readlines()

out = list(lines)
retouched = 0
appended = []
for key, value in pairs:
    # Commands resolves a key as "last assignment wins", so replace all of them.
    pattern = re.compile(r"^([ \t]*(?:export[ \t]+)?)%s=" % re.escape(key))
    hits = 0
    for index, line in enumerate(out):
        match = pattern.match(line)
        if match:
            out[index] = "%s%s=%s\n" % (match.group(1), key, value)
            hits += 1
    if hits == 0:
        if out and not out[-1].endswith("\n"):
            out[-1] += "\n"
        out.append("%s=%s\n" % (key, value))
        appended.append(key)
    else:
        retouched += hits

mode = stat.S_IMODE(os.stat(path).st_mode)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(path)), prefix=".env.smtp.")
try:
    with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as handle:
        handle.writelines(out)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
print(
    "  rewrote %d line(s), added %s, mode 600 (was %o)"
    % (retouched, ", ".join(appended) or "nothing", mode)
)
PY
  rm -f -- "$updates_file"
  trap - EXIT

  # Read every key back through the same reader the other scripts use, so a
  # quoting or escaping mistake is caught here instead of as a 535 later.
  for i in "${!KEYS[@]}"; do
    expect="${VALUES[$i]}"
    case "$expect" in
      '"'*'"') expect="${expect:1:${#expect}-2}" ;;
    esac
    got="$(homelab_env_value "${KEYS[$i]}" "$ENV_FILE")"
    if [ "$got" != "$expect" ]; then
      die "the rewritten '${KEYS[$i]}' line does not read back correctly; inspect it by hand in $ENV_FILE"
    fi
  done
  ok "every rewritten key reads back as written (through homelab_env_value, the reader Compose mimics)"
fi

# --- 8. Recreate the contact service ----------------------------------------
# The transport is built once at startup from these variables and the container
# environment is fixed when it is created, so `docker restart` would keep the
# dry-run process: only a recreate reads the new .env.
if [ "$RECREATE" -eq 0 ]; then
  echo
  echo "Skipped the recreate (--no-recreate); the running $SERVICE is still on the old"
  echo "configuration. Apply it with:"
  echo "  source scripts/lib/compose.sh && sudo docker compose \"\${HOMELAB_COMPOSE_ARGS[@]}\" \\"
  echo "    up -d --force-recreate $SERVICE"
  exit 0
fi

DOCKER=(docker)
if ! docker info >/dev/null 2>&1; then
  if ! command -v sudo >/dev/null 2>&1; then
    die "cannot reach the Docker daemon and sudo is not installed; $ENV_FILE is updated, but $SERVICE was not recreated"
  fi
  echo
  echo "Docker needs sudo on this host; priming credentials..."
  if ! sudo -v; then
    die "'sudo -v' failed; $ENV_FILE is updated, but $SERVICE was not recreated"
  fi
  DOCKER=(sudo docker)
fi

echo
echo "Recreating $SERVICE ..."
if ! "${DOCKER[@]}" compose "${HOMELAB_COMPOSE_ARGS[@]}" up -d --force-recreate "$SERVICE"; then
  die "the recreate failed; $ENV_FILE is updated. Fix the compose output above and retry."
fi

# --- 9. Verify against the container itself --------------------------------
echo
echo "Verifying ..."
sleep 2

container_host="$("${DOCKER[@]}" inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$SERVICE" 2>/dev/null | sed -n 's/^SMTP_HOST=//p' || true)"
if [ "$container_host" = "$HOST_V" ]; then
  ok "the container was created with SMTP_HOST=$HOST_V (the recreate read .env)"
else
  fail "the container's SMTP_HOST is '${container_host:-<unset>}', expected '$HOST_V'"
  fail "  that is the dry-run condition — check the compose file's mapping and re-run"
fi

logs="$("${DOCKER[@]}" logs --tail 80 "$SERVICE" 2>&1 || true)"
case "$logs" in
  *'listening on :3000'*', dry run'*)
    fail "the service is still in dry-run: submissions are logged, nothing is sent"
    fail "  SMTP_HOST is empty, or PERSONAL_SITE_DRY_RUN is still true"
    ;;
  *'listening on :3000 (production)'*)
    ok "the service is live: '[contact] listening on :3000 (production)' without ', dry run'"
    ;;
  *'REQUIRE_SMTP=true but SMTP_HOST is not configured'*)
    fail "REQUIRE_SMTP=true fired at startup: SMTP_HOST did not reach the container"
    ;;
  *'listening on :3000'*)
    ok "the service is listening (mode line found, wording differs from the expected one)"
    ;;
  *)
    fail "no startup line found in the last 80 log lines — is $SERVICE running?"
    "${DOCKER[@]}" logs --tail 20 "$SERVICE" 2>&1 | sed 's/^/    /' >&2 || true
    ;;
esac
case "$logs" in
  *'Invalid login'* | *'535'*)
    fail "the provider refused the login (535/Invalid login): wrong user, or the account password instead of an app password"
    ;;
esac

# --- 10. Optional end-to-end self-test --------------------------------------
if [ "$RUN_TEST" -eq 1 ]; then
  url="${PERSONAL_SITE_URL:-$(homelab_env_value PERSONAL_SITE_URL "$ENV_FILE")}"
  echo
  if [ -z "$url" ]; then
    fail "--test needs PERSONAL_SITE_URL in .env (or in the environment)"
  else
    url="${url%/}"
    echo "Posting a self-test submission to $url/api/contact ..."
    stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    body="$(printf '{"name":"SMTP self-test","email":"selftest@example.com","subject":"SMTP self-test","message":"Automated self-test from scripts/set-personal-site-smtp.sh at %s — safe to delete."}' "$stamp")"
    response="$(mktemp)"
    status="$(curl -s -o "$response" -w '%{http_code}' -X POST \
      -H 'Content-Type: application/json' --data-binary "$body" \
      --connect-timeout 10 --max-time 30 "$url/api/contact" 2>/dev/null || true)"
    case "$status" in
      200)
        ok "the endpoint accepted it (HTTP 200), which means it really sent one mail:"
        echo "        From: $FROM_V"
        echo "        To:   ${TO_V:-$USER_V}"
        echo "        Look in that inbox — and in spam once, because a first message"
        echo "        from a new sending account often lands there."
        ;;
      429)
        warn "HTTP 429: the limiter allows 5 submissions per 10 min per IP; wait and rerun --test"
        ;;
      500)
        fail "HTTP 500: the endpoint could not deliver (the visitor only sees 'email me directly')"
        echo "      The reason is in the log:" >&2
        "${DOCKER[@]}" logs --tail 30 "$SERVICE" 2>&1 |
          grep -i -e 'delivery failed' -e 'Invalid login' -e 'ECONN' -e 'ETIMEDOUT' -e '553' -e '550' |
          sed 's/^/    /' >&2 || true
        ;;
      400)
        fail "HTTP 400: the payload was rejected — that is a bug in this script, not in your config"
        ;;
      '')
        fail "no response from $url/api/contact (is the site reachable from this host?)"
        ;;
      *)
        fail "HTTP $status from $url/api/contact (expected 200)"
        head -c 300 "$response" >&2 || true
        ;;
    esac
    rm -f -- "$response"
  fi
fi

# --- 11. What is left -------------------------------------------------------
echo
echo "Next:"
if [ "$REQUIRE_SMTP" = true ]; then
  echo "  * Delivery is on and a missing SMTP_HOST is fatal at startup. Nothing else to do;"
  echo "    'sudo bash tests/status/test_personal_site.sh' now sends one real message per run."
else
  echo "  * Delivery is on, but a broken configuration would still fall back to dry-run"
  echo "    (and only log). Make it fail loudly once one test message has arrived:"
  echo "        ./scripts/set-personal-site-smtp.sh --require-smtp"
fi
echo "  * The full provider table, the four rules and the log signatures live in"
echo "    personal-site/README.md § 'Delivering the form by email (SMTP)'."
echo "  * .env is git-crypt protected: commit it normally, and never paste the app"
echo "    password into an issue, a doc or a chat."
