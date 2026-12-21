#!/usr/bin/env bash
# Fail when anything that looks like a secret or personal data is about to be
# committed. Runs after every pull and in CI.
#
# A false positive can be allowed by adding an extended regex, one per line,
# to .secretscan-allow. Every allowed line should say why in the PR.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

patterns=(
  'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'        # JWTs, incl. Supabase keys
  '(sk|rk)_(live|test)_[A-Za-z0-9]+'                  # Stripe secret / restricted keys
  'whsec_[A-Za-z0-9]+'                                # Stripe webhook secrets
  'shp(at|ss|ca|pa)_[A-Fa-f0-9]+'                     # Shopify tokens
  'sb_secret_[A-Za-z0-9_-]+'                          # Supabase secret keys
  'chat\.googleapis\.com/v1/spaces/[^"]*key='         # Google Chat webhooks
  '-----BEGIN [A-Z ]*PRIVATE KEY-----'
  '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'   # e-mail addresses
)

allow_file="$root/.secretscan-allow"
# Every file git would commit: tracked, and untracked but not ignored. Ignored
# files, such as the quickstart's generated keys in quickstart/supabase/, are
# never committed, so they aren't scanned.
files=()
while IFS= read -r -d '' file; do
  case "$file" in
    LICENSE|scripts/check-secrets.sh|.secretscan-allow) continue ;;
  esac
  [ -f "$file" ] && files+=("./$file")
done < <(git ls-files -z --cached --others --exclude-standard)
hits=$(
  for p in "${patterns[@]}"; do
    [ "${#files[@]}" -eq 0 ] || grep -EnIH -e "$p" "${files[@]}" || true
  done | sort -u
)
if [ -n "$hits" ] && [ -s "$allow_file" ]; then
  hits=$(printf '%s\n' "$hits" | grep -vEf <(grep -vE '^\s*(#|$)' "$allow_file") || true)
fi

if [ -n "$hits" ]; then
  echo "Possible secrets or personal data found:" >&2
  printf '%s\n' "$hits" | cut -c1-200 >&2
  exit 1
fi
echo "check-secrets: clean"
