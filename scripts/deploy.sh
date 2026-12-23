#!/usr/bin/env bash
# Deploys origin/main from a laptop. Merging to main does this by itself; use
# this only when GitHub Actions is unavailable. It skips the tests, but the
# server still does its preflight, health check and rollback.
#
#   ./scripts/deploy.sh          latest main
#   ./scripts/deploy.sh <sha>    a specific commit on main, e.g. to roll back

set -euo pipefail

SERVER="${MARI_MAR_BOT_SERVER:-deploy@178.105.109.233}"
sha="${1:-$(git ls-remote origin refs/heads/main | cut -f1)}"

# shellcheck disable=SC2029  # $sha is meant to expand here
ssh "$SERVER" "bin/mari-mar-deploy deploy $sha"
