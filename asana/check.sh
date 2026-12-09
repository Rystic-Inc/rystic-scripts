#!/bin/bash
# The shipped smoke requires only curl and a placeholder access token, so a
# customer can verify the archive without installing an Asana client library.
cd "$(dirname "$0")" || exit 1

[ -f ./asana-twin ] || { echo "✗ asana-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./asana-twin ] || chmod +x ./asana-twin

# The simulator's log lives in a private directory, never at a fixed path a
# shared host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/asana-twin-check.XXXXXX") || exit 1
LOG="$WORK/asana-twin.log"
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
# token; the Asana routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# A two-week launch board: one organization, one project with four sections
# and its tasks. Booted with no scenario, the simulator holds no workspace,
# so the check boots this one.
SCENARIO=asana_launch_board
RYSTIC_ADDR="$BIND" ./asana-twin --scenario "$SCENARIO" > "$LOG" 2>&1 &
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

# Asana takes a personal access token as a bearer header; the simulator
# accepts any non-empty one. Every request has a deadline, so a simulator
# that stops answering fails the check instead of hanging it.
B="http://$ADDR/api/1.0"
AUTH='Authorization: Bearer placeholder-token'
CURL=(curl -s --noproxy '*' --max-time 30)
api() { "${CURL[@]}" -H "$AUTH" "$@"; }

# The gid of the record a list names: a list returns each record compact,
# its gid right before its name.
gid_named() { # <name>, the list's body on stdin
  grep -o "\"gid\":\"[0-9]*\",\"name\":\"$1\"" | head -1 | sed 's/^"gid":"\([0-9]*\)".*/\1/'
}

# The gid of the one record a response returns under "data": the lists and
# objects inside it (followers, memberships, workspace) hold gids of their
# own, so they are folded away first.
top_gid() {
  local s
  s=$(tr -d '\n' | sed 's/^{"data"://; s/}$//')
  for _ in 1 2 3; do s=$(printf '%s' "$s" | sed 's/\[[^][]*\]/0/g'); done
  for _ in 1 2 3 4; do s=$(printf '%s' "$s" | sed 's/:{[^{}]*}/:0/g'); done
  printf '%s' "$s" | grep -o '"gid" *: *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/'
}

# The organization's and the project's gids come from the scenario itself,
# found by name, so a rebuilt scenario cannot leave them stale.
spaces=$(api -w ' %{http_code}' "$B/workspaces")
case "$spaces" in
  *'"name":"Northwind Studio"'*' 200') ;;
  *) fail "listing workspaces did not return the scenario's organization: ${spaces:0:300}" ;;
esac
WS=$(printf '%s' "${spaces% *}" | gid_named 'Northwind Studio')
[ -n "$WS" ] || fail "the organization had no gid: ${spaces:0:300}"
projects=$(api -w ' %{http_code}' "$B/workspaces/$WS/projects")
case "$projects" in
  *'"name":"Mobile App Launch"'*' 200') ;;
  *) fail "listing the organization's projects did not return the launch board: ${projects:0:300}" ;;
esac
PROJECT=$(printf '%s' "${projects% *}" | gid_named 'Mobile App Launch')
[ -n "$PROJECT" ] || fail "the launch board had no gid: ${projects:0:300}"
tasks=$(api -w ' %{http_code}' "$B/projects/$PROJECT/tasks")
case "$tasks" in
  *'"name":"Finalize launch checklist"'*' 200') ;;
  *) fail "the launch board's tasks did not read: ${tasks:0:300}" ;;
esac

made=$(api -X POST -H 'Content-Type: application/json' "$B/tasks" \
  -d "{\"data\":{\"name\":\"Check task\",\"projects\":[\"$PROJECT\"]}}" -w ' %{http_code}')
case "$made" in
  *'"name":"Check task"'*' 201') ;;
  *) fail "creating a task did not return 201: ${made:0:300}" ;;
esac
TASK=$(printf '%s' "${made% *}" | top_gid)
[ -n "$TASK" ] || fail "the created task had no gid: ${made:0:300}"
read_back=$(api -w ' %{http_code}' "$B/tasks/$TASK")
case "$read_back" in
  *'"name":"Check task"'*' 200') ;;
  *) fail "the created task did not read back: ${read_back:0:300}" ;;
esac

# A deleted task is not found, as on Asana.
deleted=$(api -X DELETE -o /dev/null -w '%{http_code}' "$B/tasks/$TASK")
[ "$deleted" = 200 ] || fail "deleting the task returned $deleted, not 200"
missing=$(api -w ' %{http_code}' "$B/tasks/$TASK")
case "$missing" in
  *'"errors":'*' 404') ;;
  *) fail "the deleted task did not return 404: ${missing:0:300}" ;;
esac

# A second task stays in place, so the reset below has a record to clear.
kept=$(api -X POST -H 'Content-Type: application/json' "$B/tasks" \
  -d "{\"data\":{\"name\":\"Check task kept\",\"projects\":[\"$PROJECT\"]}}" -w ' %{http_code}')
case "$kept" in
  *'"name":"Check task kept"'*' 201') ;;
  *) fail "creating a second task did not return 201: ${kept:0:300}" ;;
esac

# A request with no token would hide a client that forgot it.
anon=$("${CURL[@]}" -w ' %{http_code}' "$B/workspaces")
case "$anon" in
  *'Not Authorized'*' 401') ;;
  *) fail "a request with no token was not refused with 401: ${anon:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
gone=$(api -w ' %{http_code}' "$B/workspaces")
case "$gone" in
  *'Northwind Studio'*) fail "the organization survived the reset: ${gone:0:300}" ;;
  *' 200') ;;
  *) fail "listing workspaces after the reset did not return 200: ${gone:0:300}" ;;
esac
# Reset empties the store, the organization included, so the scenario is
# loaded again for the client the simulator stays up for.
"${CURL[@]}" -f -X POST "http://$ADDR/_rystic/scenario" ${ADMIN[@]+"${ADMIN[@]}"} \
  -H 'Content-Type: application/json' -d "{\"name\":\"$SCENARIO\"}" > /dev/null \
  || fail "reloading the scenario after reset failed"
again=$(api -w ' %{http_code}' "$B/projects/$PROJECT/tasks")
case "$again" in
  *'Check task kept'*) fail "the created task survived the reset: ${again:0:300}" ;;
  *'"name":"Finalize launch checklist"'*' 200') ;;
  *) fail "the launch board's tasks did not load again after reset: ${again:0:300}" ;;
esac

# The simulator stays up on purpose, so there is something to point a client
# at. RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended,
# such as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$SIM_PID" 2>/dev/null
  wait "$SIM_PID" 2>/dev/null
  echo "✓ asana-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ asana-twin is good to go on http://$ADDR (kill $SIM_PID to stop)"
fi
