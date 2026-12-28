#!/usr/bin/env bash
# GitHub disables scheduled workflows after 60 days without repository
# activity. If main has not moved in 45 days, record a dated heartbeat so
# the daily upstream check keeps running even when upstream is quiet or
# the update is failing. No-op otherwise; never an empty daily commit.
set -euo pipefail

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
head_sha="$(git rev-parse HEAD)"
last_commit_epoch="$(git log -1 --format=%ct HEAD)"
now_epoch="$(date +%s)"
age_days=$(( (now_epoch - last_commit_epoch) / 86400 ))
echo "main last moved $age_days day(s) ago."
if [ "$age_days" -lt 45 ]; then
  exit 0
fi

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
mkdir -p .github
printf 'last-activity: %s\nupstream-version: %s\n' \
  "$(date -u +%Y-%m-%d)" "$(tr -d '[:space:]' < .github/upstream-version)" \
  > .github/last-activity
git add .github/last-activity
git commit -m "Record activity so the scheduled upstream check stays enabled"
push_url="origin"
if [ -n "${GH_TOKEN:-}" ]; then
  push_url="https://x-access-token:${GH_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"
fi
# Fast-forward only. A failed push is success only when main actually
# moved meanwhile; auth/protection/network failures must surface so the
# failure report fires before the schedule is disabled.
if ! git push "$push_url" "HEAD:refs/heads/main"; then
  git fetch origin main
  if [ "$(git rev-parse origin/main)" != "$head_sha" ]; then
    echo "main moved meanwhile; heartbeat not needed."
    exit 0
  fi
  echo "Heartbeat push failed and main has not moved; schedule disablement risk remains."
  exit 1
fi
