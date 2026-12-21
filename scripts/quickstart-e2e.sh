#!/usr/bin/env bash
# End-to-end test of the self-hosting quickstart (quickstart/README.md):
# runs quickstart/install.sh, which sets up Supabase's official Docker
# Compose stack with the engine and the console, with the data sources pointed
# at the mock (tests/quickstart/mock.yml), then walks the path to a first
# DATEV export through the console (tests/quickstart/flow.test.mjs).
#
#   ./scripts/quickstart-e2e.sh          leave the stack running afterwards
#   ./scripts/quickstart-e2e.sh --down   remove it, with its data and setup
#
# Needs Docker, Node.js 22, git, openssl, curl and unzip. Everything it
# creates is local and throwaway.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

down=false
[ "${1:-}" = "--down" ] && down=true
cleanup() {
  if $down && [ -f quickstart/supabase/.env ]; then
    (cd quickstart/supabase && docker compose down -v --remove-orphans >/dev/null 2>&1) || true
    # The containers wrote files as root (database, storage, functions), so
    # remove the directory from a container too.
    docker run --rm -v "$root/quickstart:/quickstart" node:22-bookworm-slim rm -rf /quickstart/supabase >/dev/null 2>&1 || true
    rm -rf quickstart/supabase 2>/dev/null || true
  fi
}
trap cleanup EXIT

# QUICKSTART_EXTRA_COMPOSE: more override files, for example for a proxy.
export COMPOSE_FILE="docker-compose.yml:../docker-compose.fetchtax.yml:../../tests/quickstart/mock.yml${QUICKSTART_EXTRA_COMPOSE:+:$QUICKSTART_EXTRA_COMPOSE}"
./quickstart/install.sh

CONSOLE_URL="http://localhost:${FETCHTAX_CONSOLE_PORT:-3000}" node --test --test-reporter=spec tests/quickstart/*.test.mjs
