#!/usr/bin/env bash
# Runs ON the server. Deploys one commit of origin/main, or restores the old
# version if the new one does not come up healthy.
#
#   mari-mar-deploy deploy <sha>   build, preflight, swap, verify, roll back on failure
#   mari-mar-deploy check  <sha>   build and preflight only; the live bot is not touched
#
# Installed as a copy, so a merge cannot change the deploy procedure itself:
#   scp scripts/server-deploy.sh deploy@<server>:bin/mari-mar-deploy
# CI's SSH key is pinned to it in ~/.ssh/authorized_keys and can run nothing else:
#   restrict,command="/home/deploy/bin/mari-mar-deploy" ssh-ed25519 ...
#
# Output is shown in PUBLIC GitHub Actions logs. Bot logs can hold client
# questions and docker compose quotes .env in its errors, so bot logs and all of
# stderr go to $LOG on the server; only say and die reach the caller.

set -euo pipefail

APP_DIR="${APP_DIR:-/opt/mari-mar-bot}"
HEALTH_URL="${HEALTH_URL:-http://localhost:8080/health}"
# /health caches a failed probe for 60s, so allow time for a second one.
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-150}"
LOG="${LOG:-$HOME/mari-mar-deploy.log}"

exec 2>>"$LOG"

# A dropped SSH connection must not stop the script between swap and verify.
trap '' HUP PIPE

say() {
  echo "$*" >>"$LOG"
  echo "$*" 2>/dev/null || true
}
die() { say "FAILED: $*"; exit 1; }

if [ $# -gt 0 ]; then
  action="$1" sha="${2:-}"
else
  read -r action sha _ <<<"${SSH_ORIGINAL_COMMAND:-}" || true
fi
[[ "$action" == deploy || "$action" == check ]] || die "usage: deploy|check <sha>"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "expected a full 40-character commit SHA"

cd "$APP_DIR"
exec 9>"$APP_DIR/.git/deploy.lock"
flock -w 600 9 || die "another deploy is still running"
say "=== $(date -Is) $action $sha"

git fetch --quiet origin main 2>>"$LOG" || die "cannot fetch from GitHub"
git merge-base --is-ancestor "$sha" origin/main 2>>"$LOG" || die "commit is not on main"
[ -z "$(git status --porcelain --untracked-files=no)" ] \
  || die "tracked files were edited on the server; commit or revert them first"

# git silently overwrites ignored files that the target commit tracks. Commits
# from before runtime state was untracked would replace the live ACL.
unsafe=$(git ls-tree -r --name-only "$sha" -- .env data \
  | grep -vE '^data/(assets/|[a-z]+\.example\.json$)' || true)
[ -z "$unsafe" ] || die "commit tracks live runtime files: ${unsafe//$'\n'/, }"

image=$(docker compose config --images) \
  || die "cannot read docker-compose.yml or .env (details in the server log)"
container() { docker compose ps --all --quiet bot; }

swap_to() { # <sha> <image>
  git checkout --quiet -B main "$1" 2>>"$LOG" \
    && docker tag "$2" "$image:latest" \
    && docker compose up -d --no-build --force-recreate >>"$LOG" 2>&1
}

verify() {
  local deadline=$((SECONDS + VERIFY_TIMEOUT)) id
  while [ $SECONDS -lt $deadline ]; do
    id=$(container)
    [ "$(docker inspect -f '{{.RestartCount}}' "$id")" = 0 ] || { say "container is crash-looping"; return 1; }
    if docker logs "$id" 2>&1 | grep "Application started" >/dev/null \
      && curl -fsS -m 15 "$HEALTH_URL" >/dev/null 2>>"$LOG"; then
      sleep 5
      [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$id")" = "true 0" ] && return 0
    fi
    sleep 2
  done
  say "not healthy after ${VERIFY_TIMEOUT}s"
  return 1
}

say "Building (the live bot keeps running)"
# Build from the commit itself: the working tree is mounted into the live bot.
git archive "$sha" | docker build --quiet --label "mari-mar-deploy=$image" -t "$image:$sha" - >>"$LOG" 2>&1 \
  || die "image build; live bot untouched"

say "Preflight: loading the bot with the production settings, offline"
docker run --rm --network none --env-file .env --tmpfs /app/data "$image:$sha" \
  python -c "import bot; bot.build_app()" >>"$LOG" 2>&1 \
  || die "preflight; live bot untouched (details in the server log)"

if [ "$action" = check ]; then
  say "OK: $sha builds and loads; nothing was deployed"
  exit 0
fi

prev_sha=$(git rev-parse HEAD)
prev_image=$(docker inspect -f '{{.Image}}' "$(container)") || die "no running bot to fall back to"
docker tag "$prev_image" "$image:previous"

say "Swapping ${prev_sha:0:7} -> ${sha:0:7}"
if swap_to "$sha" "$image:$sha" && verify; then
  # Keep this image and the previous one; drop older ones.
  { docker images --format '{{.Tag}}' "$image" | grep -E '^[0-9a-f]{40}$' | grep -vx "$sha" || true; } \
    | while read -r tag; do docker rmi "$image:$tag" >>"$LOG" 2>&1 || true; done
  # An image that lost its last tag still takes up disk space.
  docker image prune --force --filter "label=mari-mar-deploy=$image" >>"$LOG" 2>&1 || true
  say "OK: ${sha:0:7} is live and healthy"
  exit 0
fi

{ echo "--- bot log of the failed version"; docker compose logs --tail=200 bot; } >>"$LOG" 2>&1 || true
say "Restoring ${prev_sha:0:7}"
swap_to "$prev_sha" "$image:previous" || die "ROLLBACK FAILED, the bot may be down: check the server now"
verify || die "restored ${prev_sha:0:7}, but it is not healthy either: check Qdrant, Cohere and the server"
die "${sha:0:7} was not healthy; ${prev_sha:0:7} is live again"
