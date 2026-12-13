#!/usr/bin/env bash
# Stop OdooClaw lab environments (NRA-6288).
#
# Usage: lab/down.sh [--purge] [16|17|19|all]
#
# Without --purge the containers are removed but the named volumes
# (oclabXX-data, the databases) are kept, so the next `up.sh` reuses them.
# With --purge the volumes are removed too: the next `up.sh` reinstalls
# the environment from scratch (acceptance criterion C9).
#
# Only the lab services of the selected profiles are touched (compose
# project "oclab", container names oclabXX-*). Nothing outside the lab.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

# Same as up.sh: the compose file needs an explicit name.
export COMPOSE_FILE=docker-compose.lab.yml

PURGE=0
if [ "${1:-}" = "--purge" ]; then
  PURGE=1
  shift
fi

case "${1:-all}" in
  16|17|19|all) ;;
  *) echo "usage: $0 [--purge] [16|17|19|all]" >&2; exit 2 ;;
esac
if [ "${1:-all}" = "all" ]; then VERSIONS="16 17 19"; else VERSIONS="$1"; fi

# compose needs the env file to parse the file even for `down`
if [ ! -f .env ]; then
  cp .env.example .env
fi

for V in $VERSIONS; do
  echo "=== oclab$V down$([ "$PURGE" = 1 ] && echo ' (purge: volumes removed)') ==="
  if [ "$PURGE" = 1 ]; then
    docker compose --profile "$V" down -v --remove-orphans 2>&1 | tail -5 || true
  else
    docker compose --profile "$V" down --remove-orphans 2>&1 | tail -5 || true
  fi
done

echo "down.sh OK for: $VERSIONS"