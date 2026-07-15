#!/usr/bin/env bash
# Clones the three QuickBite service repositories into this directory, so that
# docker-compose.yml can build them. Safe to re-run: existing clones are pulled.
set -euo pipefail

ORG=https://github.com/ahmedk20

for svc in core order analytics; do
  dir="${svc}-service"
  if [ -d "$dir/.git" ]; then
    echo "==> $dir exists, pulling"
    git -C "$dir" pull --ff-only
  else
    echo "==> cloning $dir"
    git clone "${ORG}/food-delivery-${svc}-service.git" "$dir"
  fi
done

echo
echo "Done. Next: docker compose up --build"
