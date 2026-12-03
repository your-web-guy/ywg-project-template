#!/usr/bin/env bash
#
# provision.sh: wire a new project from ywg-project-template to Cloudflare.
# Setup guide Part 2, Step 4.
#
# What it does:
#   1. Confirms wrangler and gh are logged in, and finds the Cloudflare account ID.
#   2. Fills the [PROJECT-NAME] placeholder in wrangler.toml, both deploy workflows,
#      src/services/seo.ts and index.html, and [DOMAIN] (the production domain)
#      in seo.ts, index.html and wrangler.toml's commented custom-domain routes.
#   3. Makes sure the GitHub environments `staging` and `production` exist.
#   4. Pushes CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID to both environments.
#
# What it doesn't do:
#   - Mint the API token. Cloudflare has no CLI for that, so it's one dashboard
#     step (Part 2, Step 4.2; the script prints the click path when it asks).
#   - Create D1 or R2. That's a per-project decision (Part 2, Step 4.3), and
#     each needs a production and a staging copy (see wrangler.toml).
#   - Deploy. Deploys only happen through GitHub Actions: merge to `staging`
#     for staging, to `main` for production. Never run `wrangler deploy` by hand.
#     The Worker is created by its first deploy; there's no dashboard project.
#
# Usage, from the repo root:
#   ./scripts/provision.sh [project-name]
#
# Set CF_ACCOUNT_ID to skip account detection, PROJECT_DOMAIN to skip the
# domain prompt. Safe to re-run.

set -euo pipefail

PROJECT_NAME="${1:-}"
if [[ -z "$PROJECT_NAME" ]]; then
  echo "Usage: $0 [project-name]"
  echo "Example: $0 arizona-pacific-plastics"
  exit 1
fi

# Worker names: lowercase letters, digits and hyphens, 63 characters at most.
# The staging Worker adds "-staging", so the base name gets 55.
if [[ ! "$PROJECT_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,53}[a-z0-9])?$ ]]; then
  echo "\"$PROJECT_NAME\" isn't a valid Worker name: use lowercase letters, digits and hyphens, 55 characters at most."
  exit 1
fi

if [[ ! -d ".git" || ! -f "wrangler.toml" ]]; then
  echo "Run this from the project repo root (needs .git and wrangler.toml)."
  exit 1
fi

for cmd in gh bunx perl; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd. Install it and re-run."; exit 1; }
done

echo "== 1. Check logins =="
gh auth status >/dev/null 2>&1 || { echo "Not logged in to gh. Run: gh auth login"; exit 1; }
REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
echo "GitHub repo: $REPO"

ACCOUNT_ID="${CF_ACCOUNT_ID:-}"
if [[ -z "$ACCOUNT_ID" ]]; then
  # Run whoami from an empty folder. Inside the repo, wrangler reads
  # wrangler.toml first and rejects the unfilled "[PROJECT-NAME]" as a Worker
  # name, so whoami fails on a fresh clone even when you're logged in. Pinned
  # to package.json's wrangler so it's the version the deploys use.
  WRANGLER_VERSION=$(grep -oE '"wrangler": *"[^"]+"' package.json | grep -oE '[0-9][^"]*' || true)
  #
  # --json, because plain whoami exits 0 when you're logged out. --json exits
  # non-zero and prints {"loggedIn":false}, so the two failures can be told
  # apart without matching wrangler's prose (its help text also says "not
  # authenticated").
  WHOAMI_DIR=$(mktemp -d)
  if ! WHOAMI=$(cd "$WHOAMI_DIR" && bunx "wrangler@${WRANGLER_VERSION:-latest}" whoami --json 2>"$WHOAMI_DIR/stderr"); then
    if grep -qE '"loggedIn": *false' <<<"$WHOAMI"; then
      echo "Not logged in to wrangler. Run: bunx wrangler login"
    else
      cat "$WHOAMI_DIR/stderr"
      echo "wrangler whoami failed (output above). Fix that, or set CF_ACCOUNT_ID to skip this check."
    fi
    rm -rf "$WHOAMI_DIR"
    exit 1
  fi
  rm -rf "$WHOAMI_DIR"
  # Each account's "id" line is followed by its "name" line.
  ACCOUNTS=$(grep -A1 -E '"id": *"[a-f0-9]{32}"' <<<"$WHOAMI" | grep -oE '"(id|name)": *"[^"]*"' | cut -d'"' -f4 | paste - - || true)
  IDS=$(cut -f1 <<<"$ACCOUNTS" | grep . | sort -u || true)
  COUNT=$(grep -c . <<<"$IDS" || true)
  if [[ "$COUNT" -eq 1 ]]; then
    ACCOUNT_ID="$IDS"
  else
    if [[ "$COUNT" -gt 1 ]]; then
      echo "More than one Cloudflare account:"
      sed 's/^/  /' <<<"$ACCOUNTS"
    fi
    read -r -p "Paste the Cloudflare Account ID to use: " ACCOUNT_ID
  fi
fi
if [[ ! "$ACCOUNT_ID" =~ ^[a-f0-9]{32}$ ]]; then
  echo "\"$ACCOUNT_ID\" doesn't look like a Cloudflare Account ID (32 hex characters)."
  exit 1
fi
echo "Cloudflare account: $ACCOUNT_ID"

echo ""
echo "== 2. Fill in the project name =="
NAME_FILES=(wrangler.toml .github/workflows/deploy-staging.yml .github/workflows/deploy-production.yml
  src/services/seo.ts index.html)
for f in "${NAME_FILES[@]}"; do
  if [[ -f "$f" ]] && grep -q '\[PROJECT-NAME\]' "$f"; then
    perl -pi -e "s/\\[PROJECT-NAME\\]/${PROJECT_NAME}/g" "$f"
    echo "Updated $f"
  fi
done
grep -q "^name = \"${PROJECT_NAME}\"" wrangler.toml \
  || echo "Warning: wrangler.toml's name isn't \"${PROJECT_NAME}\". Check it before the first deploy."

echo ""
echo "== 2b. Fill in the production domain =="
# The canonical and og:url on every page point here, on staging too, so it's
# the domain the site will live on, not the workers.dev URL. wrangler.toml
# only gets it in commented-out routes: nothing attaches until Step 6.4.
DOMAIN_FILES=(src/services/seo.ts index.html wrangler.toml)
if grep -q '\[DOMAIN\]' "${DOMAIN_FILES[@]}" 2>/dev/null; then
  DOMAIN="${PROJECT_DOMAIN:-}"
  [[ -z "$DOMAIN" ]] && read -r -p "Production domain, no https:// (e.g. example.com; Enter to skip): " DOMAIN
  if [[ -z "$DOMAIN" ]]; then
    echo "Skipped. [DOMAIN] is still in ${DOMAIN_FILES[*]}: fill it before the first deploy."
  elif [[ ! "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]]; then
    echo "\"$DOMAIN\" doesn't look like a bare domain. Re-run, or fill [DOMAIN] by hand."
  else
    perl -pi -e "s/\\[DOMAIN\\]/${DOMAIN}/g" "${DOMAIN_FILES[@]}"
    echo "Set the production domain to ${DOMAIN}"
  fi
else
  echo "Already filled."
fi

echo ""
echo "== 3. GitHub environments =="
for ENV in staging production; do
  gh api --silent -X PUT "repos/${REPO}/environments/${ENV}"
  echo "Environment ready: ${ENV}"
done

echo ""
echo "== 4. Cloudflare API token =="
echo "If you don't have one for this project yet (setup guide Part 2, Step 4.2):"
echo "  dash.cloudflare.com -> profile icon (top right) -> Settings -> API credentials -> API tokens"
echo "  -> Create token -> \"Edit Cloudflare Workers\" template."
echo "  Name it \"${PROJECT_NAME} Edit Cloudflare Workers\"."
echo "  The permissions come grouped in policy cards. Set each card's scope with its pencil icon:"
echo "    Zone policy:    Include -> All zones from an account -> your account (custom domains need it)."
echo "    Account policy: Include -> your account. Using D1? Add D1 -> Edit here."
echo "    User policy:    leave it."
echo "  No expiration, no IP filtering. Cloudflare shows the token once: save it in 1Password."
read -r -s -p "Paste the API token (input hidden, Enter to skip): " CF_API_TOKEN
echo ""

if [[ -z "$CF_API_TOKEN" ]]; then
  echo "Skipped. Re-run this script once you have the token."
else
  for ENV in staging production; do
    printf '%s' "$CF_API_TOKEN" | gh secret set CLOUDFLARE_API_TOKEN --env "$ENV" --repo "$REPO"
    printf '%s' "$ACCOUNT_ID" | gh secret set CLOUDFLARE_ACCOUNT_ID --env "$ENV" --repo "$REPO"
    echo "Secrets set on: ${ENV}"
  done
fi
unset CF_API_TOKEN

echo ""
echo "Done. Next:"
echo "  1. If D1 or R2 is needed (Part 2, Step 4.3), create a production AND a staging copy with the"
echo "     commands in wrangler.toml's comments, then uncomment both blocks and paste in the IDs."
echo "  2. Write each route's title and description in src/services/seo.ts (and the"
echo "     home page's in index.html) from the approved route inventory, and add the"
echo "     1200x630 social card at public/og/${PROJECT_NAME}.png."
echo "  3. Commit wrangler.toml, the deploy workflows, seo.ts and index.html on dev."
echo "  4. The first deploy happens when dev is merged into staging (Part 2, Step 6)."
