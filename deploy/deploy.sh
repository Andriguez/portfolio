#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

REPO="andriguez/portfolio"
DC="docker compose --env-file .env --env-file .deployed -f docker-compose.prod.yml"

touch .deployed

AUTH_HEADER="$HOME/.config/portfolio/github-auth-header"
TARGET="${1:-$(curl -fsS --max-time 10 ${AUTH_HEADER:+-H @"$AUTH_HEADER"} \
    "https://api.github.com/repos/$REPO/actions/workflows/ci.yml/runs?branch=main&event=push&status=success&per_page=1" \
    | jq -r '.workflow_runs[0].head_sha // empty')}"
[[ "$TARGET" =~ ^[0-9a-f]{40}$ ]] || { echo "no valid commit sha: '$TARGET'"; exit 1; }

CURRENT=$(sed -n 's/^IMAGE_TAG=//p' .deployed)
[ "$TARGET" = "$CURRENT" ] && exit 0

echo "deploying $TARGET (current: ${CURRENT:-none})"
git fetch --quiet origin
git reset --quiet --hard "$TARGET"

export IMAGE_TAG="$TARGET"
$DC pull
/bin/bash ./backup.sh || { echo "backup failed, deploy aborted"; exit 1; }
echo "IMAGE_TAG=$TARGET" > .deployed

$DC up -d --remove-orphans --wait --wait-timeout 120 \
    || { echo "UNHEALTHY. Roll back with ./deploy.sh $CURRENT"; exit 1; }

docker image prune -af --filter "until=168h" > /dev/null
echo "deployed $TARGET"