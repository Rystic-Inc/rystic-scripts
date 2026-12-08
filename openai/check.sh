#!/bin/bash
# The shipped smoke requires only curl and a placeholder API key, so a
# customer can verify the archive without installing an SDK.
cd "$(dirname "$0")" || exit 1

[ -f ./openai-twin ] || { echo "✗ openai-twin binary not found next to check.sh"; exit 1; }
# Only if it needs it: inside the released image the binary is already
# executable and owned by root while this runs as `rystic`.
[ -x ./openai-twin ] || chmod +x ./openai-twin

# The twin's log and the upload live in a private directory, never at a
# fixed path a shared host could have planted a symlink at; the trap removes it.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/openai-twin-check.XXXXXX") || exit 1
LOG="$WORK/openai-twin.log"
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
# alive and /_rystic/version there must report that hash — so a port some
# other server holds can never pass as this twin.
#   bash check.sh                   # a free port, printed at the end
#   bash check.sh localhost:18080   # serve there instead
BIND="${1:-127.0.0.1:0}"

# A twin booted with RYSTIC_ADMIN_TOKEN gates its control routes on that
# token; the OpenAI routes and /_rystic/version stay open.
ADMIN=()
[ -z "${RYSTIC_ADMIN_TOKEN:-}" ] || ADMIN=(-H "X-Rystic-Admin-Token: $RYSTIC_ADMIN_TOKEN")

# Three batches, one finished with its output file, over four stored files,
# so the read half needs no seed.
WORLD=openai_batch_ledger
RYSTIC_ADDR="$BIND" ./openai-twin --scenario "$WORLD" > "$LOG" 2>&1 &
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

# Any API key works; the twin reads it as a bearer token. No OpenAI account
# or key is involved, nothing reaches OpenAI and every request has a
# deadline, so a twin that stops answering fails the check instead of hanging it.
B="http://$ADDR"
CURL=(curl -s --noproxy '*' --max-time 30)
api() { # <method> <path> [curl args...]
  local method="$1" path="$2"
  shift 2
  "${CURL[@]}" -X "$method" "$B$path" -H 'Authorization: Bearer sk-placeholder' "$@"
}
count_batches() { grep -o '"object":"batch"' | wc -l | tr -d ' '; }
DONE=batch_694f1c3a5b8c81909d2e4f6a7b8c9d0e

done_batch=$(api GET "/v1/batches/$DONE") || fail "batches.retrieve was rejected"
echo "$done_batch" | grep -q '"status":"completed"' || fail "a seeded batch did not read back completed: ${done_batch:0:300}"
listed=$(api GET /v1/batches) || fail "batches.list was rejected"
[ "$(printf '%s' "$listed" | count_batches)" = 3 ] || fail "the scenario did not list its three batches: ${listed:0:300}"
output=$(api GET /v1/files/file-3Hd9XyNf6GtUa1QeMk8VwZ/content) || fail "files.content was rejected"
echo "$output" | grep -q '"custom_id": "ticket-1001"' || fail "the finished batch's output file did not read back: ${output:0:300}"

# A file's id is minted by the twin, so it comes back out of the upload: a
# hardcoded one would only ever test the not-found path.
printf '{"custom_id":"check-1","method":"POST","url":"/v1/embeddings","body":{"model":"text-embedding-3-small","input":"hello"}}\n' \
  > "$WORK/requests.jsonl"
created=$(api POST /v1/files -F purpose=batch -F "file=@$WORK/requests.jsonl;filename=requests.jsonl") \
  || fail "files.create was rejected"
ID=$(printf '%s' "$created" | sed -n 's/.*"id":"\(file-[^"]*\)".*/\1/p')
[ -n "$ID" ] || fail "files.create returned no id: ${created:0:300}"
read_back=$(api GET "/v1/files/$ID") || fail "reading the file back was rejected"
echo "$read_back" | grep -q '"filename":"requests.jsonl"' || fail "the uploaded file did not read back its filename: ${read_back:0:300}"
content=$(api GET "/v1/files/$ID/content") || fail "reading the file's content back was rejected"
echo "$content" | grep -q '"custom_id":"check-1"' || fail "the uploaded file's content did not read back: ${content:0:300}"

# A twin that invents a record on read is worse than one missing it: the
# caller's not-found branch would never run.
missing=$(api GET /v1/batches/batch_nosuchbatch -w ' %{http_code}')
case "$missing" in
  *'"type":"invalid_request_error"'*' 404') ;;
  *) fail "an unknown batch did not answer 404 invalid_request_error: ${missing:0:300}" ;;
esac
# The API refuses a request with no key before any lookup.
anonymous=$("${CURL[@]}" "$B/v1/batches" -w ' %{http_code}')
case "$anonymous" in
  *' 401') ;;
  *) fail "a request with no API key was not refused with 401: ${anonymous:0:300}" ;;
esac

"${CURL[@]}" -f -X POST "$B/_rystic/reset" ${ADMIN[@]+"${ADMIN[@]}"} > /dev/null || fail "reset failed"
# Reset empties the account, the scenario's records included; loading the scenario
# resets too, so this is checked before the reload.
gone=$(api GET "/v1/files/$ID" -w ' %{http_code}')
case "$gone" in *' 404') ;; *) fail "file $ID survived the reset: ${gone:0:300}" ;; esac
gone=$(api GET "/v1/batches/$DONE" -w ' %{http_code}')
case "$gone" in *' 404') ;; *) fail "batch $DONE survived the reset: ${gone:0:300}" ;; esac
# The scenario is loaded again for the client the twin stays up for.
"${CURL[@]}" -f -X POST "$B/_rystic/scenario" ${ADMIN[@]+"${ADMIN[@]}"} \
  -H 'Content-Type: application/json' -d "{\"name\":\"$WORLD\"}" > /dev/null \
  || fail "reloading the scenario after reset failed"
listed=$(api GET /v1/batches)
[ "$(printf '%s' "$listed" | count_batches)" = 3 ] || fail "the scenario did not load again after reset: ${listed:0:300}"
gone=$(api GET "/v1/files/$ID" -w ' %{http_code}')
case "$gone" in *' 404') ;; *) fail "the uploaded file came back with the scenario: ${gone:0:300}" ;; esac

# The twin stays up on purpose, so there is something to point a client at.
# RYSTIC_CHECK_STOP=1 stops it, for callers that run this unattended, such
# as CI.
if [ "${RYSTIC_CHECK_STOP:-0}" = 1 ]; then
  kill "$TWIN_PID" 2>/dev/null
  wait "$TWIN_PID" 2>/dev/null
  echo "✓ openai-twin passed its checks on $ADDR (stopped)"
else
  echo "✓ openai-twin is good to go on http://$ADDR (kill $TWIN_PID to stop)"
fi
