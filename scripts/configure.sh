#!/usr/bin/env bash
# configure.sh <github-owner> [repo-name]
# Replaces the __GITHUB_OWNER__/__GITHUB_REPO__ placeholders with your values.
# Run once right after cloning, then commit.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OWNER=${1:?usage: configure.sh <github-owner> [repo-name]}
REPO=${2:-zdp-platform}
LOWER=$(echo "$OWNER" | tr '[:upper:]' '[:lower:]')   # GHCR image names must be lowercase
cd "$ROOT"
grep -rlE '__GITHUB_OWNER__|__github_owner__|__GITHUB_REPO__' \
  --exclude-dir=.git --exclude=configure.sh . | while read -r f; do
  sed -i -e "s/__GITHUB_OWNER__/$OWNER/g" -e "s/__github_owner__/$LOWER/g" -e "s/__GITHUB_REPO__/$REPO/g" "$f"
  echo "configured $f"
done
echo "Done. Image: ghcr.io/$LOWER/zdp-app   Repo: https://github.com/$OWNER/$REPO"
