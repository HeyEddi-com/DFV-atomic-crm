#!/usr/bin/env bash
# DFV deploy script: Supabase backend + Cloudflare Pages frontend.
# Lives only in deploy/ so upstream rebases never conflict with it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${DEPLOY_ENV_FILE:-$ROOT/deploy/.env.local}"
DRY_RUN="${DRY_RUN:-0}"

usage() {
  cat <<USAGE
Usage: deploy/deploy.sh <command> [--dry-run]

Commands:
  check      Verify tools and settings, change nothing
  init       Create a new Supabase project (interactive, upstream script)
  backend    Link the Supabase project, push migrations, deploy edge functions
  frontend   Build the app, write dist/config.js, deploy dist/ to Cloudflare Pages
  all        backend, then frontend
  help       Show this text

Settings come from the environment or $ENV_FILE (see deploy/env.example).
--dry-run (or DRY_RUN=1) prints the commands instead of running them.
USAGE
}

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

run() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

load_env() {
  if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
  fi
}

need() {
  local name
  for name in "$@"; do
    [ -n "${!name:-}" ] || die "$name is not set (see deploy/env.example)"
  done
}

need_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
  done
}

node_ok() {
  node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' \
    || die "Node.js 22.18 or later is required (24 LTS recommended)"
}

cmd_check() {
  need_tools node npm npx git
  node_ok
  log "Node $(node -v), npm $(npm -v)"
  local missing=0 name
  for name in SUPABASE_PROJECT_REF SUPABASE_DB_PASSWORD VITE_SB_PUBLISHABLE_KEY CF_PAGES_PROJECT; do
    if [ -z "${!name:-}" ]; then
      printf 'missing: %s\n' "$name"
      missing=1
    fi
  done
  [ "$missing" = "0" ] || die "fill the missing settings in $ENV_FILE"
  log "Settings look complete"
}

cmd_init() {
  need_tools node npm npx
  node_ok
  cd "$ROOT"
  log "Starting upstream interactive project setup (make supabase-remote-init)"
  run make supabase-remote-init
  log "Copy the project ref, db password and publishable key into $ENV_FILE"
}

cmd_backend() {
  need_tools node npm npx
  node_ok
  need SUPABASE_PROJECT_REF SUPABASE_DB_PASSWORD
  export SUPABASE_DB_PASSWORD  # read by the Supabase CLI
  cd "$ROOT"
  log "Linking Supabase project $SUPABASE_PROJECT_REF"
  run npx supabase link --project-ref "$SUPABASE_PROJECT_REF"
  log "Pushing database migrations"
  run npx supabase db push
  log "Deploying edge functions"
  run npx supabase functions deploy --project-ref "$SUPABASE_PROJECT_REF"
  log "Backend done. Open the frontend once to create the first admin account."
}

cmd_frontend() {
  need_tools node npm npx
  node_ok
  need SUPABASE_PROJECT_REF VITE_SB_PUBLISHABLE_KEY CF_PAGES_PROJECT
  cd "$ROOT"
  export VITE_SUPABASE_URL="https://${SUPABASE_PROJECT_REF}.supabase.co"
  log "Installing dependencies"
  run npm ci --no-audit --no-fund
  log "Building the app"
  run npm run build
  log "Writing dist/config.js for $VITE_SUPABASE_URL"
  run node scripts/renderRuntimeConfig.ts dist/config.js
  # Single-page app: send every unknown path to index.html.
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] write dist/_redirects\n'
  else
    printf '/* /index.html 200\n' > dist/_redirects
  fi
  log "Deploying dist/ to Cloudflare Pages project $CF_PAGES_PROJECT"
  run npx wrangler pages deploy dist \
    --project-name "$CF_PAGES_PROJECT" \
    --branch "${CF_PAGES_BRANCH:-main}"
}

main() {
  local command="${1:-help}"
  shift || true
  for arg in "$@"; do
    case "$arg" in
      --dry-run) DRY_RUN=1 ;;
      *) die "unknown option: $arg" ;;
    esac
  done
  load_env
  case "$command" in
    check) cmd_check ;;
    init) cmd_init ;;
    backend) cmd_backend ;;
    frontend) cmd_frontend ;;
    all) cmd_backend; cmd_frontend ;;
    help|-h|--help) usage ;;
    *) usage; die "unknown command: $command" ;;
  esac
}

main "$@"
