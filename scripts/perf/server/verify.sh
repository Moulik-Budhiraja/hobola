#!/bin/bash
# Calls every route the Mac app uses during a sync, with the Dev Mac token, and
# prints status codes. Publishes a throwaway note and takes it down again.
set -uo pipefail
source "$(dirname "$0")/env.sh"
B=$AUTH_URL; A="Authorization: Bearer $LOCAL_MAC_TOKEN"; T=$(mktemp)
call() {
  local m=$1 p=$2; shift 2
  local out; out=$(curl -sS -o "$T" -w '%{http_code} %{time_total}s' -X "$m" -H "$A" "$@" "$B$p")
  printf '%-6s %-48s %s  %s\n' "$m" "$p" "$out" "$(head -c ${SHOW:-160} "$T" | tr '\n' ' ')"
}
call GET /api/health
printf '%-6s %-48s %s\n' GET "/api/mac/me (no token)" "$(curl -sS -o /dev/null -w '%{http_code}' "$B/api/mac/me")"
call GET /api/mac/me
call GET /api/mac/beacon
call GET /api/mac/notes
call GET /api/mac/claims
call GET /api/mac/library
ids=$(curl -sS -H "$A" "$B/api/mac/library" | python3 -c 'import json,sys; print(json.dumps({"ids":[n["id"] for n in json.load(sys.stdin)["notes"]]}))')
call POST /api/mac/library -H 'Content-Type: application/json' -d "$ids"
call GET /api/mac/recordings
call GET /api/mac/notes/note-seed-sync
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
payload=$(cat <<JSON
{"sourceKey":"verify-script:1","spaceId":"space-proletic","folderId":"folder-hobola","title":"Verify publish","body":"Hello from @S1 and @S2.","startedAt":"$now","endedAt":"$now","durationSeconds":42,
 "transcript":[{"start":"$now","end":"$now","lines":[{"speaker":"S1","start":"$now","text":"Testing.","aside":false},{"speaker":"S2","start":"$now","text":"Works.","aside":false}]}],
 "people":[{"handle":"S1","label":"Dev","isOwner":true,"memberId":null},{"handle":"S2","label":"Jeffrey","isOwner":false,"memberId":"user-jeffrey"}]}
JSON
)
call PUT /api/mac/notes -H 'Content-Type: application/json' -d "$payload"
id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$T")
call GET "/api/mac/notes/$id"
call GET /api/mac/spaces/space-proletic/notes
call POST /api/mac/links -H 'Content-Type: application/json' -d "{\"noteId\":\"$id\",\"access\":\"space\",\"transcript\":true}"
input=$(python3 -c 'import json,urllib.parse; print(urllib.parse.quote(json.dumps({"json":{"id":"space-proletic"}})))')
call GET "/api/trpc/spaces.members?input=$input"
call DELETE "/api/mac/notes?sourceKey=verify-script%3A1"
call GET /api/mac/notes
rm -f "$T"
