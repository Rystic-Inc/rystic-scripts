#!/bin/bash
# The shipped smoke requires only curl and a placeholder access token, so a
# customer can verify the archive without installing a Microsoft Graph SDK.
cd "$(dirname "$0")" || exit 1

[ -f ./onedrive-twin ] || { echo "✗ onedrive-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./onedrive-twin ] || chmod +x ./onedrive-twin

# The twin's log lives in a private directory, never at a fixed path a shared
# host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/onedrive-twin-check.XXXXXX") || exit 1
LOG="$WORK/onedrive-twin.log"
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
# token; the Microsoft Graph routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# A newly provisioned drive with the root folder and its two default folders.
# Booted with no scenario, the simulator holds no drive, as a personal
# account's drive belongs to that account alone, so the check boots this one.
WORLD=onedrive_fresh_drive
RYSTIC_ADDR="$BIND" ./onedrive-twin --scenario "$WORLD" > "$LOG" 2>&1 &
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

# Microsoft Graph takes the token as a bearer header; the twin accepts any
# non-empty one. Every request has a deadline, so a twin that stops answering
# fails the check instead of hanging it.
B="http://$ADDR/v1.0"
AUTH='Authorization: Bearer placeholder-token'
CURL=(curl -s --noproxy '*' --max-time 30)
api() { "${CURL[@]}" -H "$AUTH" "$@"; }

# The top-level "id" of one JSON object: nested objects (owner, parentReference)
# carry ids of their own, so they are folded away first.
top_id() {
  local s
  s=$(tr -d '\n')
  for _ in 1 2 3 4; do s=$(printf '%s' "$s" | sed 's/:{[^{}]*}/:0/g'); done
  printf '%s' "$s" | grep -o '"id" *: *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/'
}

# The ids come from the scenario itself, the caller's drive and its root, so
# a rebuilt scenario cannot leave them stale.
drive=$(api -w ' %{http_code}' "$B/me/drive")
case "$drive" in
  *'"driveType":"personal"'*' 200') ;;
  *) fail "the caller's drive did not read: ${drive:0:300}" ;;
esac
DRIVE=$(printf '%s' "${drive% *}" | top_id)
[ -n "$DRIVE" ] || fail "the caller's drive carried no id: ${drive:0:300}"
root=$(api -w ' %{http_code}' "$B/drives/$DRIVE/root")
case "$root" in *'"root":{'*' 200') ;; *) fail "the drive's root did not read: ${root:0:300}" ;; esac
ROOT=$(printf '%s' "${root% *}" | top_id)
[ -n "$ROOT" ] || fail "the drive's root carried no id: ${root:0:300}"

children=$(api -w ' %{http_code}' "$B/drives/$DRIVE/items/$ROOT/children")
case "$children" in
  *'"name":"Documents"'*'"name":"Pictures"'*' 200') ;;
  *) fail "the root's children did not list Documents and Pictures: ${children:0:300}" ;;
esac

made=$(api -X POST -H 'Content-Type: application/json' "$B/drives/$DRIVE/items/$ROOT/children" \
  -d '{"name":"Check folder","folder":{},"@microsoft.graph.conflictBehavior":"fail"}' -w ' %{http_code}')
case "$made" in
  *'"name":"Check folder"'*' 201') ;;
  *) fail "creating a folder did not answer 201: ${made:0:300}" ;;
esac
ID=$(printf '%s' "${made% *}" | top_id)
[ -n "$ID" ] || fail "the created folder carried no id: ${made:0:300}"
read_back=$(api -w ' %{http_code}' "$B/drives/$DRIVE/items/$ID")
case "$read_back" in
  *'"name":"Check folder"'*' 200') ;;
  *) fail "the created folder did not read back: ${read_back:0:300}" ;;
esac

# A deleted item is not found, as on Microsoft Graph.
deleted=$(api -X DELETE -o /dev/null -w '%{http_code}' "$B/drives/$DRIVE/items/$ID")
[ "$deleted" = 204 ] || fail "deleting the folder answered $deleted, not 204"
missing=$(api -w ' %{http_code}' "$B/drives/$DRIVE/items/$ID")
case "$missing" in
  *'"code":"itemNotFound"'*' 404') ;;
  *) fail "the deleted folder did not answer 404 itemNotFound: ${missing:0:300}" ;;
esac

# A second folder stays in place, so the reset below has an item to clear.
kept=$(api -X POST -H 'Content-Type: application/json' "$B/drives/$DRIVE/items/$ROOT/children" \
  -d '{"name":"Check kept","folder":{},"@microsoft.graph.conflictBehavior":"fail"}' -w ' %{http_code}')
case "$kept" in
  *'"name":"Check kept"'*' 201') ;;
  *) fail "creating a second folder did not answer 201: ${kept:0:300}" ;;
esac

# A request with no token would hide a client that forgot it.
anon=$("${CURL[@]}" -w ' %{http_code}' "$B/me/drive")
case "$anon" in
  *'InvalidAuthenticationToken'*' 401') ;;
  *) fail "a request with no token was not refused with 401: ${anon:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
gone=$(api -w ' %{http_code}' "$B/me/drive")
case "$gone" in
  *'"code":"itemNotFound"'*' 404') ;;
  *) fail "the drive survived the reset: ${gone:0:300}" ;;
esac
# Reset empties the store, drive included, so the scenario is loaded again
# for the client the twin stays up for.
"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/scenario" ${ADMIN[@]+"${ADMIN[@]}"} \
  -H 'Content-Type: application/json' -d "{\"name\":\"$WORLD\"}" > /dev/null \
  || fail "reloading the scenario after reset failed"
again=$(api -w ' %{http_code}' "$B/me/drive")
case "$again" in
  *"\"id\":\"$DRIVE\""*' 200') ;;
  *) fail "the scenario's drive did not load again after reset: ${again:0:300}" ;;
esac
listed=$(api -w ' %{http_code}' "$B/drives/$DRIVE/items/$ROOT/children")
case "$listed" in
  *'"Check kept"'*|*'"Check folder"'*) fail "a created folder survived the reset: ${listed:0:300}" ;;
  *'"name":"Documents"'*'"name":"Pictures"'*' 200') ;;
  *) fail "listing the reloaded root's children did not answer its two folders: ${listed:0:300}" ;;
esac

# The twin stays up on purpose, so there is something to point a client at.
# RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended, such
# as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$TWIN_PID" 2>/dev/null
  wait "$TWIN_PID" 2>/dev/null
  echo "✓ onedrive-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ onedrive-twin is good to go on http://$ADDR (kill $TWIN_PID to stop)"
fi
