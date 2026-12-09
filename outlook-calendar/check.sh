#!/bin/bash
# The shipped smoke requires only curl and a placeholder access token, so a
# customer can verify the archive without installing a Microsoft Graph SDK.
cd "$(dirname "$0")" || exit 1

[ -f ./outlook-calendar-twin ] || { echo "✗ outlook-calendar-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./outlook-calendar-twin ] || chmod +x ./outlook-calendar-twin

# The simulator's log lives in a private directory, never at a fixed path a
# shared host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/outlook-calendar-twin-check.XXXXXX") || exit 1
LOG="$WORK/outlook-calendar-twin.log"
SIM_PID=""
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

fail() {
  echo "✗ $1"
  [ -s "$LOG" ] && { echo "--- simulator log ---"; tail -5 "$LOG"; }
  [ -z "$SIM_PID" ] || kill "$SIM_PID" 2>/dev/null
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
# out. Either way readiness is held to the simulator this script started — its
# banner names the address it bound and its model hash, its pid must be
# alive, and /_rystic/version there must report that hash — so a port some
# other server holds can never pass as this simulator.
#   bash check.sh                   # a free port, printed at the end
#   bash check.sh localhost:18080   # serve there instead
BIND="${1:-127.0.0.1:0}"

# A simulator booted with RYSTIC_ADMIN_TOKEN gates its control routes on that
# token; the Microsoft Graph routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# One office manager's working week: three calendars and eight events, five of
# them on the default calendar, so the read half needs no seed.
SCENARIO=outlook-calendar_work_week
RYSTIC_ADDR="$BIND" ./outlook-calendar-twin --scenario "$SCENARIO" > "$LOG" 2>&1 &
SIM_PID=$!
line=""
for _ in $(seq 1 150); do
  line=$(grep -o -m 1 'listening on [^ ]* (model [^)]*)' "$LOG" 2>/dev/null) && break
  kill -0 "$SIM_PID" 2>/dev/null || fail "the simulator exited during boot (is $BIND free?)"
  sleep 0.2
done
[ -n "$line" ] || fail "the simulator printed no listening banner"
ADDR=${line#listening on }
ADDR=${ADDR%% *}
HASH=${line##*(model }
HASH=${HASH%)}
case "$ADDR" in
  :*) ADDR="127.0.0.1$ADDR" ;;   # a bare :port binds every interface; reach it on loopback
esac

got=""
for _ in $(seq 1 150); do
  kill -0 "$SIM_PID" 2>/dev/null || fail "the simulator announced $ADDR and then exited"
  got=$(curl -sf --noproxy '*' --max-time 5 "http://$ADDR/_rystic/version" 2>/dev/null \
    | sed -n 's/.*"model_hash": *"\([^"]*\)".*/\1/p')
  [ -z "$got" ] || break
  sleep 0.2
done
[ -n "$got" ] || fail "/_rystic/version on $ADDR reported no model hash"
[ "$got" = "$HASH" ] || fail "$ADDR answered model $got, not the $HASH its own banner names — that port is not this simulator's"

# Microsoft Graph takes the token as a bearer header; the simulator accepts
# any non-empty one. Every request has a deadline, so a simulator that stops
# answering fails the check instead of hanging it.
B="http://$ADDR/v1.0"
AUTH='Authorization: Bearer placeholder-token'
CURL=(curl -s --noproxy '*' --max-time 30)
api() { "${CURL[@]}" -H "$AUTH" "$@"; }

# The top-level "id" of one JSON object: nested objects are folded away
# first, so an id inside one is never taken for it.
top_id() {
  local s
  s=$(tr -d '\n')
  for _ in 1 2 3 4; do s=$(printf '%s' "$s" | sed 's/:{[^{}]*}/:0/g'); done
  printf '%s' "$s" | grep -o '"id" *: *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/'
}

# The scenario's calendars and the default calendar's events read back.
calendars=$(api -w ' %{http_code}' "$B/me/calendars")
case "$calendars" in *' 200') ;; *) fail "the caller's calendars did not list: ${calendars:0:300}" ;; esac
case "$calendars" in *'"isDefaultCalendar":true'*) ;; *) fail "no default calendar was listed: ${calendars:0:300}" ;; esac
case "$calendars" in *'"name":"Facilities"'*) ;; *) fail "the scenario's Facilities calendar was not listed: ${calendars:0:300}" ;; esac
events=$(api -w ' %{http_code}' "$B/me/events")
case "$events" in
  *'"subject":"Weekly ops sync"'*' 200') ;;
  *) fail "a seeded event did not list: ${events:0:300}" ;;
esac

# An event's id is minted by the simulator, so it comes back out of the
# create: a hardcoded one would only ever test the not-found path.
event() { # <subject> <start hour>
  printf '{"subject":"%s","start":{"dateTime":"2026-03-12T%s:00:00","timeZone":"UTC"},"end":{"dateTime":"2026-03-12T%s:30:00","timeZone":"UTC"}}' "$1" "$2" "$2"
}
made=$(api -X POST -H 'Content-Type: application/json' "$B/me/events" -d "$(event 'Check event' 10)" -w ' %{http_code}')
case "$made" in
  *'"subject":"Check event"'*' 201') ;;
  *) fail "creating an event did not answer 201: ${made:0:300}" ;;
esac
ID=$(printf '%s' "${made% *}" | top_id)
[ -n "$ID" ] || fail "the created event carried no id: ${made:0:300}"
read_back=$(api -w ' %{http_code}' "$B/me/events/$ID")
case "$read_back" in
  *'"subject":"Check event"'*' 200') ;;
  *) fail "the created event did not read back: ${read_back:0:300}" ;;
esac
case "$read_back" in
  *'"start":{"dateTime":"2026-03-12T10:00:00.0000000","timeZone":"UTC"}'*) ;;
  *) fail "the created event did not keep its start: ${read_back:0:300}" ;;
esac

# A deleted event is not found, as on Microsoft Graph.
deleted=$(api -X DELETE -o /dev/null -w '%{http_code}' "$B/me/events/$ID")
[ "$deleted" = 204 ] || fail "deleting the event answered $deleted, not 204"
missing=$(api -w ' %{http_code}' "$B/me/events/$ID")
case "$missing" in
  *'"code":"ErrorItemNotFound"'*' 404') ;;
  *) fail "the deleted event did not answer 404 ErrorItemNotFound: ${missing:0:300}" ;;
esac

# A second event stays in place, so the reset below has an item to clear.
kept=$(api -X POST -H 'Content-Type: application/json' "$B/me/events" -d "$(event 'Check kept' 11)" -w ' %{http_code}')
case "$kept" in
  *'"subject":"Check kept"'*' 201') ;;
  *) fail "creating a second event did not answer 201: ${kept:0:300}" ;;
esac
KEPT=$(printf '%s' "${kept% *}" | top_id)
[ -n "$KEPT" ] || fail "the second event carried no id: ${kept:0:300}"

# A request with no token would hide a client that forgot it.
anon=$("${CURL[@]}" -w ' %{http_code}' "$B/me/calendars")
case "$anon" in
  *'InvalidAuthenticationToken'*' 401') ;;
  *) fail "a request with no token was not refused with 401: ${anon:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
gone=$(api -w ' %{http_code}' "$B/me/events/$KEPT")
case "$gone" in
  *'"code":"ErrorItemNotFound"'*' 404') ;;
  *) fail "a created event survived the reset: ${gone:0:300}" ;;
esac
gone=$(api "$B/me/calendars")
case "$gone" in *'"name":"Facilities"'*) fail "the scenario's calendars survived the reset: ${gone:0:300}" ;; esac
# Reset clears the scenario's user, calendars and events, so the scenario is
# loaded again for the client the simulator stays up for.
"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/scenario" ${ADMIN[@]+"${ADMIN[@]}"} \
  -H 'Content-Type: application/json' -d "{\"name\":\"$SCENARIO\"}" > /dev/null \
  || fail "reloading the scenario after reset failed"
again=$(api -w ' %{http_code}' "$B/me/calendars")
case "$again" in
  *'"name":"Facilities"'*' 200') ;;
  *) fail "the scenario's calendars did not load again after reset: ${again:0:300}" ;;
esac
listed=$(api -w ' %{http_code}' "$B/me/events")
case "$listed" in
  *'"Check kept"'*|*'"Check event"'*) fail "a created event survived the reset: ${listed:0:300}" ;;
  *'"subject":"Weekly ops sync"'*' 200') ;;
  *) fail "listing the reloaded scenario's events did not answer its seeded ones: ${listed:0:300}" ;;
esac

# The simulator stays up on purpose, so there is something to point a client
# at. RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended,
# such as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$SIM_PID" 2>/dev/null
  wait "$SIM_PID" 2>/dev/null
  echo "✓ outlook-calendar-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ outlook-calendar-twin is good to go on http://$ADDR (kill $SIM_PID to stop)"
fi
