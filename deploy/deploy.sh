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
  frontend   Build the app, write dist/config.js, deploy dist/ to Cloudflare Pages,
             attach the custom domain if SITE_URL is set, then set the Supabase Auth site URL
             (SKIP_AUTH=1 skips the auth step)
  domain     Attach SITE_URL's custom domain to Cloudflare Pages and check DNS (lists domains if unset)
  auth       Only the Auth site URL step, to rerun it alone (frontend already runs it)
  all        backend, then frontend (which includes auth)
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

# Make sure the Pages project exists and treats CF_PAGES_BRANCH as production. Wrangler creates a missing
# project on first deploy using the current git branch as production branch, which would turn every
# deploy to CF_PAGES_BRANCH into a preview and leave the project address empty.
ensure_pages_project() {
  local prod="${CF_PAGES_BRANCH:-main}"
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] ensure Pages project %s has production branch %s\n' "$CF_PAGES_PROJECT" "$prod"
    return 0
  fi
  local account base response current
  account="$(cf_account)"
  base="/accounts/${account}/pages/projects/${CF_PAGES_PROJECT}"
  response="$(cf_api GET "$base")"
  if printf '%s' "$response" | cf_ok 2>/dev/null; then
    current="$(printf '%s' "$response" | node -e '
      let s = ""; process.stdin.on("data", d => s += d).on("end", () => console.log(JSON.parse(s).result.production_branch || ""));')"
    if [ "$current" != "$prod" ]; then
      log "Pages production branch is '$current', setting it to '$prod'"
      response="$(cf_api PATCH "$base" "{\"production_branch\":\"${prod}\"}")"
      printf '%s' "$response" | cf_ok || die "could not set the production branch"
    fi
  else
    log "Creating Pages project $CF_PAGES_PROJECT with production branch $prod"
    run npx wrangler pages project create "$CF_PAGES_PROJECT" --production-branch "$prod"
  fi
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
  ensure_pages_project
  log "Deploying dist/ to Cloudflare Pages project $CF_PAGES_PROJECT"
  run npx wrangler pages deploy dist \
    --project-name "$CF_PAGES_PROJECT" \
    --branch "${CF_PAGES_BRANCH:-main}"
  # Custom domain: attach it to the Pages project before the auth step uses it.
  case "${SITE_URL:-}" in
    ''|*.pages.dev|*.pages.dev/) ;;
    *) cmd_domain ;;
  esac
  # The site URL is now known: point Supabase Auth at it, so invite and reset links stop using localhost.
  if [ "${SKIP_AUTH:-0}" = "1" ]; then
    log "Skipping the Supabase Auth site URL step (SKIP_AUTH=1)"
  else
    cmd_auth
  fi
}

# --- Cloudflare API helpers (for custom domains) ---------------------------------------------
# Token: CLOUDFLARE_API_TOKEN, else the OAuth token from `npx wrangler login` (it has pages:write).
cf_token() {
  local token="${CLOUDFLARE_API_TOKEN:-}"
  if [ -z "$token" ]; then
    # Running wrangler refreshes the stored token when it has expired.
    (cd "$ROOT" && npx wrangler whoami >/dev/null 2>&1) \
      || die "not logged in to Cloudflare: run 'npx wrangler login' (or set CLOUDFLARE_API_TOKEN)"
    local file="${XDG_CONFIG_HOME:-$HOME/.config}/.wrangler/config/default.toml"
    [ -f "$file" ] || file="$HOME/.wrangler/config/default.toml"
    token="$(sed -n 's/^oauth_token *= *"\(.*\)"/\1/p' "$file" 2>/dev/null | head -1)"
  fi
  [ -n "$token" ] || die "no Cloudflare token found: run 'npx wrangler login' (or set CLOUDFLARE_API_TOKEN)"
  printf '%s' "$token"
}

cf_account() {
  if [ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ]; then
    printf '%s' "$CLOUDFLARE_ACCOUNT_ID"
    return 0
  fi
  local ids count
  ids="$(cd "$ROOT" && npx wrangler whoami 2>/dev/null | grep -oE '[0-9a-f]{32}' | sort -u)"
  count="$(printf '%s\n' "$ids" | grep -c .)" || true
  [ "$count" = "1" ] || die "found $count Cloudflare accounts: set CLOUDFLARE_ACCOUNT_ID"
  printf '%s' "$ids"
}

# cf_api METHOD PATH [JSON_BODY]: prints the JSON response. The token goes in on stdin, not argv.
cf_api() {
  local method="$1" path="$2" body="${3:-}" token
  token="$(cf_token)"
  if [ -n "$body" ]; then
    curl -sS -X "$method" -K - -H "Content-Type: application/json" -d "$body" \
      "https://api.cloudflare.com/client/v4$path" <<< "header = \"Authorization: Bearer $token\""
  else
    curl -sS -X "$method" -K - "https://api.cloudflare.com/client/v4$path" \
      <<< "header = \"Authorization: Bearer $token\""
  fi
}

# Reads a Cloudflare JSON response on stdin. Exit 0 when success is true, else prints the errors.
cf_ok() {
  node -e '
    let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
      let r; try { r = JSON.parse(s); } catch { console.error("unreadable response: " + s.slice(0, 200)); process.exit(1); }
      if (r.success) process.exit(0);
      for (const e of r.errors || []) console.error("Cloudflare error " + e.code + ": " + e.message);
      process.exit(1);
    });'
}

# Prints "name<TAB>status" per custom domain of the Pages project (stdin: the list response).
cf_domain_lines() {
  node -e '
    let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
      for (const d of JSON.parse(s).result || []) console.log(d.name + "\t" + d.status);
    });'
}

# Attach the custom domain from SITE_URL to the Pages project. Without a custom SITE_URL it only
# lists the domains. It cannot create the DNS record: the Wrangler login has no DNS write scope.
cmd_domain() {
  need_tools curl node npx
  need CF_PAGES_PROJECT
  local host="${SITE_URL:-}"
  host="${host#*://}"
  host="${host%%/*}"
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] attach %s to Pages project %s through the Cloudflare API, then check its CNAME\n' "${host:-<none>}" "$CF_PAGES_PROJECT"
    return 0
  fi
  local account base response lines
  account="$(cf_account)"
  base="/accounts/${account}/pages/projects/${CF_PAGES_PROJECT}/domains"
  response="$(cf_api GET "$base")"
  printf '%s' "$response" | cf_ok || die "could not list the domains of Pages project $CF_PAGES_PROJECT"
  lines="$(printf '%s' "$response" | cf_domain_lines)"
  log "Domains on Pages project $CF_PAGES_PROJECT:"
  printf '%s\n' "$lines" | sed 's/^/    /'

  case "$host" in
    ''|*.pages.dev) return 0 ;;
  esac

  if printf '%s\n' "$lines" | cut -f1 | grep -qx "$host"; then
    log "$host is already attached"
  else
    log "Attaching $host"
    response="$(cf_api POST "$base" "{\"name\":\"${host}\"}")"
    printf '%s' "$response" | cf_ok || die "could not attach $host"
  fi

  local target="${CF_PAGES_PROJECT}.pages.dev" cname=""
  if command -v dig >/dev/null 2>&1; then
    cname="$(dig +short CNAME "$host" | sed 's/\.$//')"
  fi
  if [ "$cname" = "$target" ]; then
    log "DNS is ready: $host points to $target"
  else
    log "DNS check: create this record at your DNS provider (the Wrangler login cannot write DNS records):"
    printf '    CNAME  %s  ->  %s\n' "$host" "$target"
    printf '    If the domain is on Cloudflare DNS, add it in the dashboard (DNS, Records), proxied.\n'
  fi
  log "The domain turns active once DNS resolves and the certificate is issued. Check with: deploy.sh domain"
}

# Point Supabase Auth at the deployed site, so invite and password reset links stop using localhost.
# The Supabase site URL is set to <site>/auth-callback.html on purpose: emails without an explicit redirect
# (invite, password reset) send the user to the site URL with the tokens in the URL fragment, and the app
# only understands them on /auth-callback.html, which rewrites them into its #/auth-callback route.
# Custom email templates would be the alternative, but Supabase refuses them on free projects that use
# its default email provider.
# Uses `supabase config push` with a minimal config: it uses your CLI login, shows the exact diff and
# asks before writing. Settings the file does not declare are left unchanged.
cmd_auth() {
  need_tools npx
  need CF_PAGES_PROJECT
  resolve_supabase ref-only
  local site="${SITE_URL:-https://${CF_PAGES_PROJECT}.pages.dev}"
  site="${site%/}"
  local callback="${site}/auth-callback.html"
  log "Setting Supabase Auth site URL to $callback (redirect list becomes $callback and $site/**)"
  local dir
  dir="$(mktemp -d)"
  mkdir -p "$dir/supabase"
  cat > "$dir/supabase/config.toml" <<TOML
project_id = "${SUPABASE_PROJECT_REF}"

[auth]
site_url = "${callback}"
additional_redirect_urls = ["${callback}", "${site}/**"]
TOML
  local status=0
  run npx supabase config push --project-ref "$SUPABASE_PROJECT_REF" --workdir "$dir" || status=$?
  rm -rf "$dir"
  [ "$status" -eq 0 ] || die "supabase config push failed (exit $status)"
  log "Auth settings done"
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
    domain) cmd_domain ;;
    all) cmd_backend; cmd_frontend ;;
    help|-h|--help) usage ;;
    *) usage; die "unknown command: $command" ;;
  esac
}

main "$@"
