#!/bin/bash
# The shipped smoke requires only curl and a placeholder API key, so a
# customer can verify the archive without installing a Hookdeck client.
cd "$(dirname "$0")" || exit 1

[ -f ./hookdeck-twin ] || { echo "✗ hookdeck-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./hookdeck-twin ] || chmod +x ./hookdeck-twin

# The simulator's log lives in a private directory, never at a fixed path a
# shared host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/hookdeck-twin-check.XXXXXX") || exit 1
LOG="$WORK/hookdeck-twin.log"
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
# token; the Hookdeck routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# The simulator boots an empty project, so every record below is one this script
# creates, and the reset at the end is checked to clear them all.
RYSTIC_ADDR="$BIND" ./hookdeck-twin > "$LOG" 2>&1 &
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

# Hookdeck takes a project API key as a bearer header; the simulator accepts
# any non-empty one. Every request has a deadline, so a simulator that stops
# answering fails the check instead of hanging it.
B="http://$ADDR/2026-09-01"
AUTH='Authorization: Bearer placeholder-hookdeck-key'
CURL=(curl -s --noproxy '*' --max-time 30)
api() { "${CURL[@]}" -H "$AUTH" "$@"; }

# A record's id is minted by the simulator, so it comes back out of the
# create: a hardcoded one would only ever test the not-found path.
create_source() { # <name>
  api -X POST -H 'Content-Type: application/json' "$B/sources" -d "{\"name\":\"$1\"}" -w ' %{http_code}'
}
id_of() { sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p'; }

made=$(create_source check-source)
case "$made" in
  *'"name":"check-source"'*' 200') ;;
  *) fail "creating a source did not answer 200: ${made:0:300}" ;;
esac
ID=$(printf '%s' "${made% *}" | id_of)
[ -n "$ID" ] || fail "the created source carried no id: ${made:0:300}"
read_back=$(api -w ' %{http_code}' "$B/sources/$ID")
case "$read_back" in
  *'"name":"check-source"'*' 200') ;;
  *) fail "the created source did not read back: ${read_back:0:300}" ;;
esac
listed=$(api -w ' %{http_code}' "$B/sources")
case "$listed" in
  *"\"id\":\"$ID\""*' 200') ;;
  *) fail "listing sources did not find the created source: ${listed:0:300}" ;;
esac

# A deleted source reads 410 GONE, and an id that never existed 404, as on Hookdeck.
deleted=$(api -X DELETE -o /dev/null -w '%{http_code}' "$B/sources/$ID")
[ "$deleted" = 200 ] || fail "deleting the source answered $deleted, not 200"
gone=$(api -w ' %{http_code}' "$B/sources/$ID")
case "$gone" in
  *'"code":"GONE"'*' 410') ;;
  *) fail "the deleted source did not answer 410 GONE: ${gone:0:300}" ;;
esac
missing=$(api -w ' %{http_code}' "$B/sources/src_check_missing")
case "$missing" in
  *'"code":"NOT_FOUND"'*' 404') ;;
  *) fail "an unknown source did not answer 404 NOT_FOUND: ${missing:0:300}" ;;
esac

# A second source stays in place, so the reset below has a record to clear.
kept=$(create_source check-kept)
case "$kept" in
  *'"name":"check-kept"'*' 200') ;;
  *) fail "creating a second source did not answer 200: ${kept:0:300}" ;;
esac
KEPT=$(printf '%s' "${kept% *}" | id_of)
[ -n "$KEPT" ] || fail "the second source carried no id: ${kept:0:300}"

# A webhook sent to the source's own URL is accepted without a key.
URL_ID=${KEPT#src_}
hook=$("${CURL[@]}" -X POST -H 'Content-Type: application/json' -d '{"check":true}' -w ' %{http_code}' "http://$ADDR/$URL_ID")
case "$hook" in
  *'"status":"SUCCESS"'*' 200') ;;
  *) fail "a webhook to the source's URL was not accepted: ${hook:0:300}" ;;
esac

# A request with no key would hide a client that forgot it.
anon=$("${CURL[@]}" -o /dev/null -w '%{http_code}' "$B/sources/$KEPT")
[ "$anon" = 401 ] || fail "a request with no key answered $anon, not 401"

"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
after=$(api -w ' %{http_code}' "$B/sources/$KEPT")
case "$after" in
  *'"code":"NOT_FOUND"'*' 404') ;;
  *) fail "a created source survived the reset: ${after:0:300}" ;;
esac
count=$(api -w ' %{http_code}' "$B/sources/count")
case "$count" in
  *'"count":0'*' 200') ;;
  *) fail "counting sources after the reset did not answer 0: ${count:0:300}" ;;
esac

# The simulator stays up on purpose, so there is something to point a client
# at. RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended,
# such as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$SIM_PID" 2>/dev/null
  wait "$SIM_PID" 2>/dev/null
  echo "✓ hookdeck-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ hookdeck-twin is good to go on http://$ADDR (kill $SIM_PID to stop)"
fi
