#!/usr/bin/env bash
# fetchtax-core quickstart: self-hosted Supabase with the engine deployed and
# the fetchtax console, on one machine with Docker. See quickstart/README.md.
#
#   ./quickstart/install.sh          set up (first run) and start everything
#   ./quickstart/install.sh --down   stop everything (data stays)
#
# The first run downloads Supabase's official self-hosting setup at a pinned
# release into quickstart/supabase/ and generates its secrets there (.env).
# Every run then (re)starts the stack, applies the engine's migrations and
# deploys its edge functions, so running it again after `git pull` updates
# the engine.
#
# Environment:
#   SUPABASE_SELF_HOSTED_REF   Supabase release to set up (default below)
#   FETCHTAX_CONSOLE_PORT      console port (default 3000)
#   FETCHTAX_DOCKER_VOLUMES    true: database and files in Docker volumes,
#                              not in quickstart/supabase/volumes/ (set by
#                              the dev container for GitHub Codespaces)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
project="$here/supabase"
ref="${SUPABASE_SELF_HOSTED_REF:-self-hosted/v0.8.6}"

die() { echo "install: $*" >&2; exit 1; }
for tool in docker git openssl curl; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required (docker compose)"
docker info >/dev/null 2>&1 || die "can't reach Docker; is it running, and may this user use it?"

if [ "${1:-}" = "--down" ]; then
  [ -f "$project/.env" ] || die "nothing to stop: $project/.env doesn't exist"
  (cd "$project" && docker compose down --remove-orphans)
  exit 0
fi

if [ ! -f "$project/.env" ]; then
  echo "==> setting up Supabase ($ref) in $project"
  [ -e "$project" ] && die "$project exists but has no .env; remove it and run again"
  setup="$(mktemp)"
  trap 'rm -f "$setup"' EXIT
  curl -fsSL "https://raw.githubusercontent.com/supabase/supabase/${ref}/docker/setup.sh" -o "$setup"
  # -y: default URLs (localhost), generated secrets, no prompts.
  (cd "$here" && sh "$setup" -y --skip-deps --ref "$ref" --project-dir supabase)
fi
cd "$project"

read_env() { grep "^$1=" .env | head -n1 | cut -d= -f2- || true; }
set_env() {
  if grep -q "^$1=" .env; then
    # | can't occur in the values set here (base64, true, file lists).
    sed -i.bak "s|^$1=.*|$1=$2|" .env && rm -f .env.bak
  else
    printf '%s=%s\n' "$1" "$2" >> .env
  fi
}

echo "==> configuring"
# Sign-up without a confirmation email, so the quickstart needs no mail
# server. Set it to false and configure SMTP in .env for anything shared.
grep -q "^# fetchtax quickstart" .env || {
  set_env ENABLE_EMAIL_AUTOCONFIRM true
  printf '\n# fetchtax quickstart (quickstart/install.sh)\n' >> .env
}
if [ -z "$(read_env ADAPTER_KEY_ENCRYPTION_KEY)" ]; then
  set_env ADAPTER_KEY_ENCRYPTION_KEY "$(openssl rand -base64 32)"
fi
[ -n "$(read_env SUPABASE_PUBLISHABLE_KEY)" ] || die ".env has no SUPABASE_PUBLISHABLE_KEY; run sh utils/add-new-auth-keys.sh --update-env in $project"
compose_files="$(read_env COMPOSE_FILE)"
compose_files="${compose_files:-docker-compose.yml}"
case ":$compose_files:" in
  *":../docker-compose.fetchtax.yml:"*) ;;
  *) compose_files="$compose_files:../docker-compose.fetchtax.yml"; set_env COMPOSE_FILE "$compose_files" ;;
esac
if [ "${FETCHTAX_DOCKER_VOLUMES:-}" = true ]; then
  case ":$compose_files:" in
    *":../docker-compose.volumes.yml:"*) ;;
    *) set_env COMPOSE_FILE "$compose_files:../docker-compose.volumes.yml" ;;
  esac
fi

echo "==> starting (the first start takes a few minutes)"
# The deployment runs again on every start (a finished one-shot container
# isn't restarted by `up`), so a new version's migrations and functions apply.
docker compose rm -fsv fetchtax-deploy >/dev/null 2>&1 || true
docker compose up -d --build --remove-orphans
# Wait for the console and the engine's deployment.
for _ in $(seq 1 120); do
  state="$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' fetchtax-deploy 2>/dev/null || true)"
  case "$state" in
    "exited 0") break ;;
    "exited "*) docker logs --tail 50 fetchtax-deploy >&2; die "deploying the engine failed (docker logs fetchtax-deploy)" ;;
  esac
  sleep 5
done
[ "$state" = "exited 0" ] || die "the engine's deployment didn't finish; see docker logs fetchtax-deploy"
# The edge runtime keeps the functions it has loaded: restart it to serve the
# ones just deployed.
docker compose restart functions >/dev/null
port="${FETCHTAX_CONSOLE_PORT:-3000}"
for _ in $(seq 1 60); do
  curl -sf "http://localhost:$port/console/config" >/dev/null && break
  sleep 2
done
curl -sf "http://localhost:$port/console/config" >/dev/null || die "the console doesn't answer; see docker logs fetchtax-console"
# The edge runtime answers once it has loaded the functions: without a token,
# an entry point says 401.
engine_status() { curl -s -o /dev/null -w '%{http_code}' -X POST "http://localhost:$port/functions/v1/data-purge-expired" || true; }
for _ in $(seq 1 60); do
  [ "$(engine_status)" = 401 ] && break
  sleep 2
done
[ "$(engine_status)" = 401 ] || die "the engine's edge functions don't answer; see docker logs supabase-edge-functions"

console_url="http://localhost:$port"
studio_url="$(read_env SUPABASE_PUBLIC_URL)"
# In GitHub Codespaces, both are reached through forwarded ports.
if [ -n "${CODESPACE_NAME:-}" ] && [ -n "${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-}" ]; then
  console_url="https://$CODESPACE_NAME-$port.$GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN"
  studio_url="https://$CODESPACE_NAME-8000.$GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN"
fi

cat <<EOF

fetchtax is running.

  Console          $console_url
  Supabase Studio  $studio_url  (user $(read_env DASHBOARD_USERNAME), password: DASHBOARD_PASSWORD in $project/.env)

Next: open the console, create an account and follow quickstart/README.md.
Stop with ./quickstart/install.sh --down. Keep $project/.env safe: it holds
every key of this installation.
EOF
