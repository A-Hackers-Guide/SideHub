#!/bin/bash
# Clones (or updates) the upstream projects SideHub is built from into upstream/.
# With --pinned, checks out the exact commits in upstream.lock (reproducible builds).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p upstream
while read -r name commit url; do
  [ -z "$name" ] && continue
  if [ ! -d "upstream/$name/.git" ]; then
    git clone --recurse-submodules "$url" "upstream/$name"
  else
    git -C "upstream/$name" fetch --all --tags --prune
  fi
  if [ "${1:-}" = "--pinned" ]; then
    git -C "upstream/$name" checkout -q "$commit"
  else
    git -C "upstream/$name" pull -q --ff-only || true
  fi
  git -C "upstream/$name" submodule update --init --recursive -q
  echo "$name $(git -C upstream/$name rev-parse --short HEAD)"
done < upstream.lock
