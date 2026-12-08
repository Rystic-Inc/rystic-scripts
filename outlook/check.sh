#!/bin/bash
# The shipped smoke requires only curl and a placeholder access token, so a
# customer can verify the archive without installing a Microsoft Graph SDK.
cd "$(dirname "$0")" || exit 1

[ -f ./outlook-twin ] || { echo "✗ outlook-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./outlook-twin ] || chmod +x ./outlook-twin

# The twin's log lives in a private directory, never at a fixed path a shared
# host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/outlook-twin-check.XXXXXX") || exit 1
LOG="$WORK/outlook-twin.log"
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

# A lived-in mailbox: 16 messages across six folders, eight of them in the
# Inbox and four of those unread.
WORLD=outlook_busy_inbox
RYSTIC_ADDR="$BIND" ./outlook-twin --scenario "$WORLD" > "$LOG" 2>&1 &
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

# The top-level "id" of one JSON object: nested objects (body, flag, from)
# are folded away first, so an id inside one is never taken for it.
top_id() {
  local s
  s=$(tr -d '\n')
  for _ in 1 2 3 4; do s=$(printf '%s' "$s" | sed 's/:{[^{}]*}/:0/g'); done
  printf '%s' "$s" | grep -o '"id" *: *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/'
}

# The Inbox is read by its well-known name, and its counts are the scenario's.
inbox=$(api -w ' %{http_code}' "$B/me/mailFolders/inbox")
case "$inbox" in
  *'"displayName":"Inbox"'*'"totalItemCount":8,'*'"unreadItemCount":4}'*' 200') ;;
  *) fail "the Inbox did not read with 8 messages, 4 unread: ${inbox:0:300}" ;;
esac
page=$(api -w ' %{http_code}' "$B/me/mailFolders/inbox/messages?\$select=subject,isRead&\$top=5")
case "$page" in
  *'"@odata.nextLink":"'*'"value":[{'*'"subject":"'*' 200') ;;
  *) fail "the Inbox's first five messages did not list with a next link: ${page:0:300}" ;;
esac

made=$(api -X POST -H 'Content-Type: application/json' "$B/me/messages" \
  -d '{"subject":"Check draft","body":{"contentType":"text","content":"Written by check.sh."},"toRecipients":[{"emailAddress":{"address":"check@example.com"}}]}' \
  -w ' %{http_code}')
case "$made" in
  *'"isDraft":true'*'"subject":"Check draft"'*' 201') ;;
  *) fail "creating a draft did not answer 201: ${made:0:300}" ;;
esac
ID=$(printf '%s' "${made% *}" | top_id)
[ -n "$ID" ] || fail "the created draft has no id: ${made:0:300}"
read_back=$(api -w ' %{http_code}' "$B/me/messages/$ID?\$select=subject,isDraft")
case "$read_back" in
  *'"isDraft":true'*'"subject":"Check draft"'*' 200') ;;
  *) fail "the created draft did not read back: ${read_back:0:300}" ;;
esac

# A deleted message is not found under its id, as on Microsoft Graph.
deleted=$(api -X DELETE -o /dev/null -w '%{http_code}' "$B/me/messages/$ID")
[ "$deleted" = 204 ] || fail "deleting the draft answered $deleted, not 204"
missing=$(api -w ' %{http_code}' "$B/me/messages/$ID")
case "$missing" in
  *'"code":"ErrorItemNotFound"'*' 404') ;;
  *) fail "the deleted draft did not answer 404 ErrorItemNotFound: ${missing:0:300}" ;;
esac

# A second draft stays in place, so the reset below has a message to clear.
kept=$(api -X POST -H 'Content-Type: application/json' "$B/me/messages" \
  -d '{"subject":"Check kept"}' -w ' %{http_code}')
case "$kept" in
  *'"subject":"Check kept"'*' 201') ;;
  *) fail "creating a second draft did not answer 201: ${kept:0:300}" ;;
esac

# A request with no token would hide a client that forgot it.
anon=$("${CURL[@]}" -w ' %{http_code}' "$B/me/mailFolders/inbox")
case "$anon" in
  *'InvalidAuthenticationToken'*' 401') ;;
  *) fail "a request with no token was not refused with 401: ${anon:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
emptied=$(api -w ' %{http_code}' "$B/me/messages?\$select=subject&\$top=50")
case "$emptied" in
  *'"value":[]'*' 200') ;;
  *) fail "mail survived the reset: ${emptied:0:300}" ;;
esac
# Reset leaves an empty mailbox, so the scenario is loaded again for the
# client the twin stays up for.
"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/scenario" ${ADMIN[@]+"${ADMIN[@]}"} \
  -H 'Content-Type: application/json' -d "{\"name\":\"$WORLD\"}" > /dev/null \
  || fail "reloading the scenario after reset failed"
again=$(api -w ' %{http_code}' "$B/me/mailFolders/inbox")
case "$again" in
  *'"totalItemCount":8,'*'"unreadItemCount":4}'*' 200') ;;
  *) fail "the scenario's Inbox did not load again after reset: ${again:0:300}" ;;
esac
drafts=$(api -w ' %{http_code}' "$B/me/mailFolders/drafts/messages?\$select=subject&\$top=50")
case "$drafts" in
  *'"Check kept"'*|*'"Check draft"'*) fail "a created draft survived the reset: ${drafts:0:300}" ;;
  *'"value":[{'*' 200') ;;
  *) fail "the reloaded Drafts folder did not list its draft: ${drafts:0:300}" ;;
esac

# The twin stays up on purpose, so there is something to point a client at.
# RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended, such
# as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$TWIN_PID" 2>/dev/null
  wait "$TWIN_PID" 2>/dev/null
  echo "✓ outlook-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ outlook-twin is good to go on http://$ADDR (kill $TWIN_PID to stop)"
fi
