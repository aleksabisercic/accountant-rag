#!/usr/bin/env bash
# Rehearses scripts/server-deploy.sh with real git, Docker and a stand-in bot.
# Proves that bad deploys leave the old version live and the ACL intact.
# Needs Docker with the compose v2 plugin.
#
#   tests/rehearse_deploy.sh             all groups, in parallel
#   tests/rehearse_deploy.sh <group>     swap | unhealthy | history | refusals

set -euo pipefail

if [ $# -eq 0 ]; then
  pids=() status=0 port=18080
  for group in swap unhealthy history refusals; do
    REHEARSAL_PORT=$port "$0" "$group" &
    pids+=($!)
    port=$((port + 1))
  done
  for pid in "${pids[@]}"; do wait "$pid" || status=1; done
  exit $status
fi
group="$1"

script="$(cd "$(dirname "$0")/.." && pwd)/scripts/server-deploy.sh"
work=$(mktemp -d)
port="${REHEARSAL_PORT:-18080}"
app="$work/rehearsal-$$"
export APP_DIR="$app" HEALTH_URL="http://localhost:$port/health" VERIFY_TIMEOUT=12 LOG="$work/log"
image="rehearsal-$$-bot"

cleanup() {
  (cd "$app" && docker compose down -t 1) >/dev/null 2>&1 || true
  docker images --format '{{.Repository}}:{{.Tag}}' "$image" | xargs -r docker rmi -f >/dev/null 2>&1 || true
  docker image prune --force --filter "label=mari-mar-deploy=$image" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

git init -q --bare -b main "$work/origin"
git clone -q "$work/origin" "$work/dev" 2>/dev/null
cd "$work/dev"
git checkout -q -B main
git config user.name rehearsal
git config user.email rehearsal@example.invalid
mkdir data
echo '{}' >data/acl.example.json
printf '.env\ndata/acl.json\n' >.gitignore
printf 'data/\n.git/\n' >.dockerignore
printf 'FROM python:3.12-slim\nWORKDIR /app\nCOPY . .\nCMD ["python", "-u", "bot.py"]\n' >Dockerfile
cat >docker-compose.yml <<YML
services:
  bot:
    build: .
    init: true
    restart: unless-stopped
    env_file: .env
    ports: ["$port:8080"]
    volumes: ["./data:/app/data", "./mode:/app/mode:ro"]
YML
cat >bot.py <<'PY'
import http.server, os, sys
os.environ["TOKEN"]
mode, version = open("mode").read().split()
if mode == "broken-import":
    raise ImportError("SECRET-CLIENT-QUESTION")
def build_app(): pass
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(503 if mode == "degraded" else 200)
        self.end_headers()
        self.wfile.write(version.encode())
    def log_message(self, *a): pass
if __name__ == "__main__":
    if mode == "crash":
        sys.exit("SECRET-CLIENT-QUESTION")
    if mode != "never-starts":
        print("Application started")
    http.server.HTTPServer(("", 8080), H).serve_forever()
PY

commit() { # <mode> <version>
  echo "$1 $2" >mode
  git add -A && git commit -qm "$2" && git push -q origin main && git rev-parse HEAD
}
live() { for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -m 2 "$HEALTH_URL" && return; sleep 1; done; }
fails=0
expect() { # <name> <ok|fail> <live version> <output pattern> <command...>
  local name="$1" want="$2" version="$3" pattern="$4" got=ok out now
  shift 4
  out=$("$@" 2>&1) || got=fail
  now=$(live)
  if [ "$got" = "$want" ] && [ "$now" = "$version" ] && [[ "$out" == *"$pattern"* ]] \
    && [[ "$out" != *SECRET* ]] && [ "$(cat "$app/data/acl.json")" = LIVE-ACL ]; then
    echo "PASS  $name (live: $now)"
  else
    echo "FAIL  $name: exit=$got live=$now"; echo "$out"; fails=$((fails + 1))
  fi
}

# History like the real one: the first commit tracks the ACL.
echo OLD-ACL >data/acl.json
git add -f data/acl.json
tracks_acl=$(commit ok v0)
git rm -q --cached data/acl.json && rm data/acl.json
v1=$(commit ok v1)

git clone -q "$work/origin" "$app"
echo TOKEN=x >"$app/.env"
echo LIVE-ACL >"$app/data/acl.json"
(cd "$app" && docker compose up -d --build) >"$work/setup" 2>&1 \
  || { echo "FAIL  $group: setup"; cat "$work/setup"; exit 1; }

case "$group" in
swap)
  v2=$(commit ok v2)
  expect "check does not deploy"            ok   v1 "nothing was deployed" "$script" check "$v2"
  expect "good commit goes live"            ok   v2 "live and healthy"     "$script" deploy "$v2"
  bad=$(commit crash v3)
  expect "startup crash rolls back"         fail v2 "crash-looping"        "$script" deploy "$bad"
  ;;
unhealthy)
  bad=$(commit broken-import v2)
  expect "import error never goes live"     fail v1 "preflight"            "$script" deploy "$bad"
  bad=$(commit degraded v3)
  expect "unhealthy bot rolls back"         fail v1 "is live again"        "$script" deploy "$bad"
  bad=$(commit never-starts v4)
  expect "bot that never polls rolls back"  fail v1 "is live again"        "$script" deploy "$bad"
  ;;
history)
  v2=$(commit ok v2)
  expect "good commit goes live"            ok   v2 "live and healthy"     "$script" deploy "$v2"
  expect "commit tracking the ACL refused"  fail v2 "data/acl.json"        "$script" deploy "$tracks_acl"
  expect "manual return to older version"   ok   v1 "live and healthy"     "$script" deploy "$v1"
  expect "recovers forward again"           ok   v2 "live and healthy"     "$script" deploy "$v2"
  v3=$(commit ok v3)
  expect "another good commit goes live"    ok   v3 "live and healthy"     "$script" deploy "$v3"
  unused=$(docker images --quiet --filter dangling=true --filter "label=mari-mar-deploy=$image")
  [ -z "$unused" ] || { echo "FAIL  superseded images left on disk: $unused"; fails=$((fails + 1)); }
  ;;
refusals)
  v2=$(commit ok v2)
  git checkout -q -b feature && echo "ok v3" >mode && git commit -qam v3 && git push -q origin feature
  expect "commit not on main refused"       fail v1 "not on main"          "$script" deploy "$(git rev-parse HEAD)"
  expect "shell injection over SSH refused" fail v1 "expected a full"      env SSH_ORIGINAL_COMMAND="deploy \$(touch\${IFS}$work/pwned);id" "$script"
  expect "any other SSH command refused"    fail v1 "usage"                env SSH_ORIGINAL_COMMAND="cat .env" "$script"
  [ ! -e "$work/pwned" ] || { echo "FAIL  injected command ran"; fails=$((fails + 1)); }
  echo 'TOKEN="SECRET' >"$app/.env"
  expect "broken .env is not printed"       fail v1 "cannot read"          "$script" deploy "$v2"
  echo TOKEN=x >"$app/.env"
  echo "# hotfix" >>"$app/bot.py"
  expect "hand edits on server not lost"    fail v1 "edited on the server" "$script" deploy "$v2"
  ;;
*) echo "unknown group: $group"; exit 2 ;;
esac

if [ "$fails" != 0 ]; then echo "$group: $fails scenario(s) failed"; exit 1; fi
echo "$group: all passed"
