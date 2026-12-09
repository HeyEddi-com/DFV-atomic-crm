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
  auth       Point Supabase Auth at the deployed site (site URL and redirect URLs)
  all        backend, frontend, then auth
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

# Read KEY=VALUE lines from the env file. Values already set in the shell win.
load_env() {
  [ -f "$ENV_FILE" ] || return 0
  local key value
  while IFS='=' read -r key value; do
    case "$key" in ''|\#*|*[!A-Za-z0-9_]*) continue ;; esac
    value="${value%\"}"; value="${value#\"}"
    [ -n "${!key:-}" ] || export "$key=$value"
  done < "$ENV_FILE"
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

# Fill SUPABASE_PROJECT_REF and VITE_SB_PUBLISHABLE_KEY from the Supabase CLI login
# when they are not set. Pass 'ref-only' to skip the key lookup. Needs `npx supabase login` (or SUPABASE_ACCESS_TOKEN).
resolve_supabase() {
  if [ -z "${SUPABASE_PROJECT_REF:-}" ] && [ -f "$ROOT/supabase/.temp/project-ref" ]; then
    SUPABASE_PROJECT_REF="$(tr -d '[:space:]' < "$ROOT/supabase/.temp/project-ref")"
  fi
  if [ -z "${SUPABASE_PROJECT_REF:-}" ]; then
    log "Looking up your Supabase projects"
    local projects
    projects="$(cd "$ROOT" && npx supabase projects list -o json 2>/dev/null)" \
      || die "not logged in to Supabase: run 'npx supabase login' (or set SUPABASE_ACCESS_TOKEN)"
    SUPABASE_PROJECT_REF="$(printf '%s' "$projects" | node -e '
      let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
        const list = JSON.parse(s.slice(s.indexOf("[")));
        if (list.length === 0) {
          console.error("No Supabase projects found for this login.");
          console.error("Create one in the dashboard (https://supabase.com/dashboard) or run: deploy/deploy.sh init");
          process.exit(1);
        }
        if (list.length === 1) { console.log(list[0].id || list[0].ref); return; }
        console.error("Several projects found, set SUPABASE_PROJECT_REF to one of:");
        for (const p of list) console.error("  " + (p.id || p.ref) + "  " + p.name);
        process.exit(1);
      });')" || die "could not pick a project"
    log "Using project $SUPABASE_PROJECT_REF"
  fi
  if [ -z "${VITE_SB_PUBLISHABLE_KEY:-}" ] && [ "${1:-}" != "ref-only" ]; then
    log "Looking up the publishable key"
    VITE_SB_PUBLISHABLE_KEY="$(cd "$ROOT" && npx supabase projects api-keys --project-ref "$SUPABASE_PROJECT_REF" -o json 2>/dev/null | node -e '
      let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
        const keys = JSON.parse(s.slice(s.indexOf("[")));
        const k = keys.find(k => k.type === "publishable" || String(k.api_key).startsWith("sb_publishable_"));
        if (!k) process.exit(1);
        console.log(k.api_key);
      });')" || die "no publishable key found for $SUPABASE_PROJECT_REF (create one in the dashboard under API Keys)"
  fi
  export SUPABASE_PROJECT_REF VITE_SB_PUBLISHABLE_KEY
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
  for name in CF_PAGES_PROJECT; do
    if [ -z "${!name:-}" ]; then
      printf 'missing: %s\n' "$name"
      missing=1
    fi
  done
  [ "$missing" = "0" ] || die "fill the missing settings in $ENV_FILE"
  log "Settings look complete (project ref and publishable key come from your Supabase login)"
}

# Print one tab-separated line per existing project: ref, name, region.
list_projects() {
  (cd "$ROOT" && npx supabase projects list -o json 2>/dev/null) | node -e '
    let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
      const i = s.indexOf("[");
      if (i < 0) return;
      for (const p of JSON.parse(s.slice(i)) || [])
        console.log([p.id || p.ref, p.name, p.region].join("\t"));
    });'
}

cmd_init() {
  need_tools node npm npx
  node_ok
  cd "$ROOT"
  # Upstream's init logs out again when it had to log in itself. Logging in first keeps the session.
  if ! npx supabase projects list >/dev/null 2>&1; then
    log "Logging in to Supabase first, so the login survives init"
    run npx supabase login
  fi

  local lines=() line choice index=0
  while IFS= read -r line; do
    [ -n "$line" ] && lines+=("$line")
  done < <(list_projects)

  if [ "${#lines[@]}" -gt 0 ]; then
    printf 'Existing Supabase projects:\n'
    for line in "${lines[@]}"; do
      index=$((index + 1))
      printf '  %d) %s\n' "$index" "$(printf '%s' "$line" | awk -F'\t' '{print $2 "  (" $1 ", " $3 ")"}')"
    done
    printf '  n) Create a new project\n'
    if [ ! -t 0 ]; then
      die "not interactive: set SUPABASE_PROJECT_REF to one of the refs above and run 'backend', or run init in a terminal"
    fi
    read -r -p "Choose a project to use, or n for a new one: " choice
    case "$choice" in
      n|N) ;;
      ''|*[!0-9]*) die "invalid choice: $choice" ;;
      *)
        [ "$choice" -ge 1 ] && [ "$choice" -le "${#lines[@]}" ] || die "invalid choice: $choice"
        local ref
        ref="$(printf '%s' "${lines[$((choice - 1))]}" | cut -f1)"
        log "Using existing project $ref"
        run npx supabase link --project-ref "$ref"
        log "Linked. Next: ./deploy/deploy.sh backend"
        return 0
        ;;
    esac
  fi

  log "Starting upstream interactive project setup (make supabase-remote-init)"
  run make supabase-remote-init
  log "Done. Next: ./deploy/deploy.sh backend (the project is found from your login)"
}

cmd_backend() {
  need_tools node npm npx
  node_ok
  resolve_supabase
  # Optional: the Supabase CLI reads it from the environment, else it asks when needed.
  [ -z "${SUPABASE_DB_PASSWORD:-}" ] || export SUPABASE_DB_PASSWORD
  cd "$ROOT"
  log "Linking Supabase project $SUPABASE_PROJECT_REF"
  run npx supabase link --project-ref "$SUPABASE_PROJECT_REF"
  log "Pushing database migrations (roles and seed data included, as upstream's init does)"
  run npx supabase db push --include-roles --include-seed
  log "Setting the SB_PUBLISHABLE_KEY secret the edge functions read"
  run npx supabase secrets set "SB_PUBLISHABLE_KEY=$VITE_SB_PUBLISHABLE_KEY" --project-ref "$SUPABASE_PROJECT_REF"
  log "Deploying edge functions"
  run npx supabase functions deploy --project-ref "$SUPABASE_PROJECT_REF"
  log "Backend done. Open the frontend once to create the first admin account."
}

cmd_frontend() {
  need_tools node npm npx
  node_ok
  need CF_PAGES_PROJECT
  resolve_supabase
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

# Point Supabase Auth at the deployed site, so invite and password reset links stop using localhost.
# Uses the Management API: needs SUPABASE_ACCESS_TOKEN, or the CLI's ~/.supabase/access-token file.
cmd_auth() {
  need_tools curl node
  need CF_PAGES_PROJECT
  resolve_supabase ref-only
  local site="${SITE_URL:-https://${CF_PAGES_PROJECT}.pages.dev}"
  site="${site%/}"
  local api="https://api.supabase.com/v1/projects/${SUPABASE_PROJECT_REF}/config/auth"
  log "Setting Supabase Auth site URL to $site"
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] PATCH %s site_url=%s, add %s/auth-callback.html and %s/** to the redirect list\n' "$api" "$site" "$site" "$site"
    return 0
  fi
  local token="${SUPABASE_ACCESS_TOKEN:-}"
  if [ -z "$token" ] && [ -f "$HOME/.supabase/access-token" ]; then
    token="$(tr -d '[:space:]' < "$HOME/.supabase/access-token")"
  fi
  [ -n "$token" ] || die "no Supabase access token: set SUPABASE_ACCESS_TOKEN (https://supabase.com/dashboard/account/tokens)"
  local header current body
  header="$(printf 'header = "Authorization: Bearer %s"\n' "$token")"
  current="$(curl -fsS -K - "$api" <<< "$header")" || die "could not read the current auth settings (check the token and project ref)"
  # Keep existing redirect URLs, add ours once.
  body="$(printf '%s' "$current" | SITE="$site" node -e '
    let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
      const site = process.env.SITE;
      const list = String(JSON.parse(s).uri_allow_list || "").split(",").map(x => x.trim()).filter(Boolean);
      for (const url of [site + "/auth-callback.html", site + "/**"]) if (!list.includes(url)) list.push(url);
      console.log(JSON.stringify({ site_url: site, uri_allow_list: list.join(",") }));
    });')"
  curl -fsS -X PATCH -K - -H "Content-Type: application/json" -d "$body" "$api" >/dev/null <<< "$header" \
    || die "could not update the auth settings"
  log "Auth site URL and redirect URLs updated"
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
    auth) cmd_auth ;;
    all) cmd_backend; cmd_frontend; cmd_auth ;;
    help|-h|--help) usage ;;
    *) usage; die "unknown command: $command" ;;
  esac
}

main "$@"
