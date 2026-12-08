#!/bin/bash
# The shipped smoke requires only curl and a placeholder bearer token, so a
# customer can verify the archive without installing an SDK.
cd "$(dirname "$0")" || exit 1

[ -f ./google-calendar-twin ] || { echo "✗ google-calendar-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./google-calendar-twin ] || chmod +x ./google-calendar-twin

# The twin's log lives in a private directory, never at a fixed path a shared
# host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/google-calendar-twin-check.XXXXXX") || exit 1
LOG="$WORK/google-calendar-twin.log"
TWIN_PID=""
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

fail() {
  echo "✗ $1"
  [ -s "$LOG" ] && { echo "--- twin log ---"; tail -5 "$LOG"; }
  [ -z "$TWIN_PID" ] || kill "$TWIN_PID" 2>/dev/null
  exit 1
}

# A released build refuses to boot without a credential: resolve it as the CLI
# does, and export both builds' variables since each ignores the other's.
RHOME="${RYSTIC_HOME:-$HOME/.rystic}"
# A token file a deployment names or mounts comes before the saved login, and
# one named or mounted but unusable stops the check rather than falling through.
trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; printf '%s' "${v%"${v##*[![:space:]]}"}"; }
token_from() { # <path> <where it came from>
  { [ ! -d "$1" ] && [ -r "$1" ]; } || fail "$2 ($1) is not a readable file"
  RYSTIC_TOKEN=$(trim "$(cat "$1")")
  [ -n "$RYSTIC_TOKEN" ] || fail "$2 ($1) is empty — it should hold the API key (rys_…)"
}
RYSTIC_TOKEN=$(trim "${RYSTIC_TOKEN:-}")
TOKEN_FILE=$(trim "${RYSTIC_TOKEN_FILE:-}")
SECRET=/run/secrets/rystic_token
if [ -z "$RYSTIC_TOKEN" ] && [ -n "$TOKEN_FILE" ]; then
  token_from "$TOKEN_FILE" '$RYSTIC_TOKEN_FILE'
elif [ -z "$RYSTIC_TOKEN" ] && { [ -e "$SECRET" ] || [ -L "$SECRET" ]; }; then
  token_from "$SECRET" 'the rystic_token secret'
fi
if [ -z "${RYSTIC_TOKEN:-}" ] && [ -f "$RHOME/config.json" ]; then
  RYSTIC_TOKEN=$(sed -n 's/.*"token" *: *"\([^"]*\)".*/\1/p' "$RHOME/config.json" | head -n 1)
fi
if [ -z "${RYSTIC_TOKEN:-}" ] && [ -s "$RHOME/token" ]; then
  RYSTIC_TOKEN=$(tr -d ' \t\r\n' < "$RHOME/token")
fi
[ -z "${RYSTIC_TOKEN:-}" ] || export RYSTIC_TOKEN
if [ -z "${RYSTIC_LICENSE:-}" ]; then
  for candidate in ./rystic-license.json "$RHOME/rystic-license.json"; do
    [ -f "$candidate" ] && { export RYSTIC_LICENSE="$candidate"; break; }
  done
fi
# A note, not a failure: an unstamped snapshot boots with neither.
[ -n "${RYSTIC_TOKEN:-}${RYSTIC_LICENSE:-}" ] || echo "note: no API key or license found — fine for an unstamped build; a released build refuses to boot without one (rystic login rys_…)"

# Where to serve: the address given, else a loopback port the kernel hands
# out. Either way readiness is held to the twin this script started — its
# banner names the address it bound and its model hash, its pid must be
# alive, and /_rystic/version there must report that hash — so a port some
# other server holds can never pass as this twin.
#   bash check.sh                   # a free port, printed at the end
#   bash check.sh localhost:18080   # serve there instead
BIND="${1:-127.0.0.1:0}"

# A twin booted with RYSTIC_ADMIN_TOKEN gates its control routes on that
# token; the Calendar routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# Maya Chen's work week: her primary calendar and a shared team calendar
# with ten events between them, so the read half needs no seed.
WORLD=google-calendar_busy_week
RYSTIC_ADDR="$BIND" ./google-calendar-twin --scenario "$WORLD" > "$LOG" 2>&1 &
TWIN_PID=$!
line=""
for _ in $(seq 1 150); do
  line=$(grep -o -m 1 'listening on [^ ]* (model [^)]*)' "$LOG" 2>/dev/null) && break
  kill -0 "$TWIN_PID" 2>/dev/null || fail "twin exited during boot (is $BIND free?)"
  sleep 0.2
done
[ -n "$line" ] || fail "twin printed no listening banner"
ADDR=${line#listening on }
ADDR=${ADDR%% *}
HASH=${line##*(model }
HASH=${HASH%)}
case "$ADDR" in
  :*) ADDR="127.0.0.1$ADDR" ;;   # a bare :port binds every interface; reach it on loopback
esac

got=""
for _ in $(seq 1 150); do
  kill -0 "$TWIN_PID" 2>/dev/null || fail "twin announced $ADDR and then exited"
  got=$(curl -sf --noproxy '*' --max-time 5 "http://$ADDR/_rystic/version" 2>/dev/null \
    | sed -n 's/.*"model_hash": *"\([^"]*\)".*/\1/p')
  [ -z "$got" ] || break
  sleep 0.2
done
[ -n "$got" ] || fail "/_rystic/version on $ADDR reported no model hash"
[ "$got" = "$HASH" ] || fail "$ADDR answered model $got, not the $HASH its own banner names — that port is not this twin's"

# Any bearer token speaks as the account's own user; no Google project, OAuth
# client or token is involved, and no invitation is sent anywhere. Every
# request has a deadline, so a twin that stops answering fails the check
# instead of hanging it.
B="http://$ADDR"
CURL=(curl -s --noproxy '*' --max-time 30)
cal() { # <method> <path under /calendar/v3> [curl args...]
  local method="$1" path="$2"
  shift 2
  "${CURL[@]}" -X "$method" "$B/calendar/v3$path" -H 'Authorization: Bearer ya29.placeholder' "$@"
}

calendars=$(cal GET /users/me/calendarList) || fail "calendarList.list was rejected"
echo "$calendars" | grep -q '"summary":"Platform Team"' || fail "the scenario's team calendar was not listed: ${calendars:0:300}"
echo "$calendars" | grep -q '"primary":true' || fail "the scenario's primary calendar was not listed: ${calendars:0:300}"
week=$(cal GET '/calendars/primary/events?singleEvents=true&orderBy=startTime&maxResults=50') || fail "events.list was rejected"
echo "$week" | grep -q '"summary":"Sprint planning"' || fail "a seeded event did not read back: ${week:0:300}"

# An event's id is minted by the twin, so it comes back out of the insert: a
# hardcoded one would only ever test the not-found path.
created=$(cal POST /calendars/primary/events -H 'Content-Type: application/json' \
  -d '{"summary":"rystic check","start":{"date":"2026-02-12"},"end":{"date":"2026-02-13"}}') \
  || fail "events.insert was rejected"
ID=$(printf '%s' "$created" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[ -n "$ID" ] || fail "events.insert returned no id: ${created:0:300}"
read_back=$(cal GET "/calendars/primary/events/$ID") || fail "reading the event back was rejected"
echo "$read_back" | grep -q '"summary":"rystic check"' || fail "the inserted event did not read back its summary: ${read_back:0:300}"
echo "$read_back" | grep -q '"start":{"date":"2026-02-12"}' || fail "the inserted event did not keep its date: ${read_back:0:300}"
listed=$(cal GET '/calendars/primary/events?q=rystic%20check') || fail "events.list with q was rejected"
echo "$listed" | grep -q "\"id\":\"$ID\"" || fail "a search did not find the inserted event: ${listed:0:300}"

# A twin that invents a record on read is worse than one missing it: the
# caller's not-found branch would never run.
missing=$(cal GET /calendars/primary/events/0123456789abcdef -w ' %{http_code}')
case "$missing" in
  *'"reason":"notFound"'*' 404') ;;
  *) fail "an unknown event did not answer 404 notFound: ${missing:0:300}" ;;
esac
# Google Calendar refuses a request with no credential before any lookup.
anonymous=$("${CURL[@]}" "$B/calendar/v3/users/me/calendarList" -w ' %{http_code}')
case "$anonymous" in
  *'"reason":"authError"'*' 401') ;;
  *) fail "a request with no bearer token was not refused with 401: ${anonymous:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "$B/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
# Reset clears the scenario's calendars and events; loading the scenario
# resets too, so this is checked before the reload.
gone=$(cal GET "/calendars/primary/events/$ID" -w ' %{http_code}')
case "$gone" in *' 404') ;; *) fail "the inserted event survived the reset: ${gone:0:300}" ;; esac
gone=$(cal GET /users/me/calendarList)
case "$gone" in *'Platform Team'*) fail "the scenario's team calendar survived the reset: ${gone:0:300}" ;; esac
# The scenario is loaded again for the client the twin stays up for.
"${CURL[@]}" -f -X POST "$B/_rystic/scenario" ${ADMIN[@]+"${ADMIN[@]}"} \
  -H 'Content-Type: application/json' -d "{\"name\":\"$WORLD\"}" > /dev/null \
  || fail "reloading the scenario after reset failed"
calendars=$(cal GET /users/me/calendarList)
echo "$calendars" | grep -q '"summary":"Platform Team"' || fail "the scenario did not load again after reset: ${calendars:0:300}"
# The twin stays up on purpose, so there is something to point a client at.
# RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended, such
# as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$TWIN_PID" 2>/dev/null
  wait "$TWIN_PID" 2>/dev/null
  echo "✓ google-calendar-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ google-calendar-twin is good to go on http://$ADDR (kill $TWIN_PID to stop)"
fi
