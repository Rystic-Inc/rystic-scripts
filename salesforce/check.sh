#!/bin/bash
# The shipped smoke requires only curl and a placeholder access token, so a
# customer can verify the archive without installing a Salesforce client library.
cd "$(dirname "$0")" || exit 1

[ -f ./salesforce-twin ] || { echo "✗ salesforce-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./salesforce-twin ] || chmod +x ./salesforce-twin

# The simulator's log lives in a private directory, never at a fixed path a
# shared host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/salesforce-twin-check.XXXXXX") || exit 1
LOG="$WORK/salesforce-twin.log"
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
# token; the Salesforce routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# The simulator boots an empty org, so every record below is one this script
# creates, and the reset at the end is checked to clear them all.
RYSTIC_ADDR="$BIND" ./salesforce-twin > "$LOG" 2>&1 &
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

# Salesforce takes an access token as a bearer header; the simulator accepts
# any non-empty one. Every request has a deadline, so a simulator that stops
# answering fails the check instead of hanging it.
B="http://$ADDR/services/data/v68.0"
AUTH='Authorization: Bearer 00D000000000000!placeholder'
CURL=(curl -s --noproxy '*' --max-time 30)
api() { "${CURL[@]}" -H "$AUTH" "$@"; }
soql() { api -G --data-urlencode "q=$1" -w ' %{http_code}' "$B/query"; }

# A record's id is minted by the simulator, so it comes back out of the
# create: a hardcoded one would only ever test the not-found path.
create_account() { # <name>
  api -X POST -H 'Content-Type: application/json' "$B/sobjects/Account" -d "{\"Name\":\"$1\"}" -w ' %{http_code}'
}
id_of() { sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p'; }

made=$(create_account 'Check Account')
case "$made" in
  *'"success":true'*' 201') ;;
  *) fail "creating an account did not answer 201: ${made:0:300}" ;;
esac
ID=$(printf '%s' "${made% *}" | id_of)
[ -n "$ID" ] || fail "the created account carried no id: ${made:0:300}"
read_back=$(api -w ' %{http_code}' "$B/sobjects/Account/$ID")
case "$read_back" in
  *'"Name":"Check Account"'*' 200') ;;
  *) fail "the created account did not read back: ${read_back:0:300}" ;;
esac
found=$(soql "SELECT Id, Name FROM Account WHERE Name = 'Check Account'")
case "$found" in
  *"\"Id\":\"$ID\""*' 200') ;;
  *) fail "a SOQL query did not find the created account: ${found:0:300}" ;;
esac
case "$found" in
  *'"totalSize":1,'*|*'"totalSize":1}'*) ;;
  *) fail "a SOQL query for the created account did not count one record: ${found:0:300}" ;;
esac

# A deleted record is not found, as on Salesforce.
deleted=$(api -X DELETE -o /dev/null -w '%{http_code}' "$B/sobjects/Account/$ID")
[ "$deleted" = 204 ] || fail "deleting the account answered $deleted, not 204"
missing=$(api -w ' %{http_code}' "$B/sobjects/Account/$ID")
case "$missing" in
  *'"errorCode":"NOT_FOUND"'*' 404') ;;
  *) fail "the deleted account did not answer 404 NOT_FOUND: ${missing:0:300}" ;;
esac

# A second account stays in place, so the reset below has a record to clear.
kept=$(create_account 'Check Kept')
case "$kept" in
  *'"success":true'*' 201') ;;
  *) fail "creating a second account did not answer 201: ${kept:0:300}" ;;
esac
KEPT=$(printf '%s' "${kept% *}" | id_of)
[ -n "$KEPT" ] || fail "the second account carried no id: ${kept:0:300}"

# A request with no token would hide a client that forgot it.
anon=$("${CURL[@]}" -w ' %{http_code}' "$B/sobjects/Account/$KEPT")
case "$anon" in
  *'"errorCode":"INVALID_SESSION_ID"'*' 401') ;;
  *) fail "a request with no token was not refused with 401: ${anon:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
gone=$(api -w ' %{http_code}' "$B/sobjects/Account/$KEPT")
case "$gone" in
  *'"errorCode":"NOT_FOUND"'*' 404') ;;
  *) fail "a created account survived the reset: ${gone:0:300}" ;;
esac
empty=$(soql "SELECT Id FROM Account")
case "$empty" in
  *'"records":[]'*' 200') ;;
  *) fail "querying accounts after the reset did not answer an empty 200: ${empty:0:300}" ;;
esac
case "$empty" in
  *'"totalSize":0,'*|*'"totalSize":0}'*) ;;
  *) fail "querying accounts after the reset did not count zero records: ${empty:0:300}" ;;
esac

# The simulator stays up on purpose, so there is something to point a client
# at. RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended,
# such as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$SIM_PID" 2>/dev/null
  wait "$SIM_PID" 2>/dev/null
  echo "✓ salesforce-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ salesforce-twin is good to go on http://$ADDR (kill $SIM_PID to stop)"
fi
