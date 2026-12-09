# DFV deployment: Supabase + Cloudflare Pages

DFV-only files, in one folder. Nothing here edits an upstream file, so upstream updates rebase without conflicts.

What gets deployed:

1. Backend: a Supabase project (Postgres, auth, REST API, edge functions).
2. Frontend: the built app as static files on Cloudflare Pages.
3. Auth settings: Supabase Auth is pointed at the deployed address, so invite and password reset links work.
4. Optional: a custom domain on the Pages project.

No Terraform. One bash script, `deploy/deploy.sh`, drives the Supabase CLI and Wrangler.

## Prerequisites

1. Node 22.18 or later (24 LTS recommended) and npm.
2. A Supabase account and a Cloudflare account.
3. `npx supabase login` and `npx wrangler login` done once in your terminal.
4. `dig` (optional, used to check DNS for a custom domain).

## First deploy

Run from the repo root.

1. `./deploy/deploy.sh init`
   1. Lists your Supabase projects and lets you pick one (it links it), or create a new one with upstream's interactive script.
   2. Logs you in first, because upstream's init logs out again when it had to log in itself.
   3. Skip it if you already know the project exists: `backend` finds it. If init fails, create a project in the [Supabase dashboard](https://supabase.com/dashboard) instead.
   4. Dashboard form: keep "Enable Data API" checked. The other two boxes (grant API access, enable RLS on new tables) can stay unchecked, because the repo's schema grants access and enables RLS itself (`supabase/schemas/05_policies.sql`, `06_grants.sql`).
2. `./deploy/deploy.sh backend`
   1. Finds your project (linked project first, then your only project) and links it.
   2. Pushes migrations with roles and seed data, as upstream's init does.
   3. Sets the `SB_PUBLISHABLE_KEY` secret that the edge functions read.
   4. Deploys the edge functions.
   5. Asks for the database password only if the CLI needs it.
3. `./deploy/deploy.sh frontend`
   1. Looks up the publishable key from your login and builds the app.
   2. Writes `dist/config.js` (public values only) and a `_redirects` file for the single-page app.
   3. Makes sure the Pages project `CF_PAGES_PROJECT` (default `dfv-crm`) exists and has `CF_PAGES_BRANCH` as its production branch, then deploys `dist/` to it.
   4. If `SITE_URL` is a custom domain, attaches it to the Pages project (see below).
   5. Sets the Supabase Auth site URL and redirect list with `supabase config push`. It shows the diff and asks before writing. Only those two settings change.
4. Open the site and create the first admin account. The first sign-up becomes the admin.

`./deploy/deploy.sh all` runs `backend` then `frontend`. Add `--dry-run` to any command to print instead of run. `./deploy/deploy.sh check` verifies tools and settings.

## Commands

| Command | What it does |
|---|---|
| `check` | Verify tools and settings, change nothing |
| `init` | Pick an existing Supabase project, or create one |
| `backend` | Link, push migrations, set the secret, deploy edge functions |
| `frontend` | Build, write `config.js`, deploy to Pages, attach domain, set auth URL |
| `domain` | Only the domain step. Lists the project's domains when `SITE_URL` is unset |
| `auth` | Only the Supabase Auth site URL step |
| `all` | `backend`, then `frontend` |

## Settings

Everything is optional for a single project after the two logins. To override, copy `deploy/env.example` to `deploy/.env.local` (gitignored). Values set in the shell win over the file.

| Setting | Default | Use |
|---|---|---|
| `CF_PAGES_PROJECT` | `dfv-crm` | Pages project name, created on first deploy |
| `CF_PAGES_BRANCH` | `main` | Branch Cloudflare treats as production |
| `SITE_URL` | `https://<CF_PAGES_PROJECT>.pages.dev` | Public address. Set it for a custom domain |
| `SUPABASE_PROJECT_REF` | linked or only project | Needed when you have several projects and none is linked |
| `SUPABASE_DB_PASSWORD` | asked if needed | Only if the CLI prompts for it |
| `VITE_SB_PUBLISHABLE_KEY` | looked up | Public key written to `config.js` |
| `SUPABASE_ACCESS_TOKEN`, `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | none | For CI or machines without a CLI login |
| `SKIP_AUTH=1` | off | Skip the auth step in `frontend` |
| `SUPABASE_YES=1` | off | Skip the confirmation in `supabase config push` |

## Custom domain

1. Set `SITE_URL=https://crm.yourdomain.com` in `deploy/.env.local`.
2. Run `./deploy/deploy.sh frontend` (or `domain`, then `auth`).
3. The script attaches the domain to the Pages project through the Cloudflare API, using your `wrangler login` token. That token has the `pages:write` scope.
4. It cannot create the DNS record: the Wrangler login has no DNS write scope. The script checks DNS (needs `dig`) and prints the record to add: `CNAME crm.yourdomain.com -> dfv-crm.pages.dev`. If the domain is on Cloudflare DNS, add the record in the dashboard under DNS, Records.
5. The domain turns active once DNS resolves and the certificate is issued. Rerun `./deploy/deploy.sh domain` to see the status.
6. The auth step replaces the redirect list, so the `pages.dev` address stops being an allowed redirect. Invite and reset links use the custom domain only.
7. A `CLOUDFLARE_API_TOKEN` with the permission Cloudflare Pages Edit overrides the Wrangler token.

## Branch model

1. `upstream` is `marmelab/atomic-crm`. `origin` is our fork.
2. `main` is upstream's `main` plus our merged patches on top. We deploy from `main`.
3. Each change is developed on its own branch named `dfv/<topic>`, for example `dfv/deploy-scripts`, then merged into `main`. Keep changes small and isolated so each branch can be sent upstream on its own.
4. To take upstream updates, run `deploy/sync-upstream.sh`. It rebases `main` onto `upstream/main`, then rebases every `dfv/*` branch on top. It pushes nothing and stops on conflicts.
5. Rebasing rewrites `main`, so push it with `git push --force-with-lease origin main` after you review the result.
6. To send one change to `origin` without merging it, push only that branch: `git push origin dfv/<topic>`.
7. To send one change upstream, branch from `upstream/main`, cherry-pick the commits, and open a PR from the fork.

## Notes and limits

1. The Supabase free plan allows 2 active projects and pauses a project after about a week of inactivity. These numbers come from third-party sources, so check [supabase.com/pricing](https://supabase.com/pricing).
2. Supabase's built-in email is rate limited and may only deliver to your project team's addresses. Fine for a demo. For real users, set custom SMTP in the dashboard under Authentication, then SMTP Settings.
3. `config.js` is public. Only the publishable key goes in it, never a secret key.
4. Inbound email (Postmark) is not set up by this script. See the upstream inbound email docs.
5. Do not edit `deploy/deploy.sh` while a deploy is running. Bash reads a script as it runs, and a changed file makes it run garbage after the end of the run.

## Troubleshooting

1. "Nothing is here yet" on the `pages.dev` address: the deploys went to the Preview environment because the project's production branch is not `CF_PAGES_BRANCH`. `deploy.sh frontend` now fixes the branch before deploying. Check with `npx wrangler pages deployment list --project-name dfv-crm` (the Environment column must say Production).
2. "No Supabase projects found for this login": you are logged in as a different account than the dashboard. Run `npx supabase logout`, then `npx supabase login`.
3. "not logged in to Supabase": the login was removed. Upstream's `make supabase-remote-init` logs out when it had to log in itself. `deploy.sh init` avoids that.
4. Invite or password reset links point to localhost, or the reset link lands on the login page: the auth step has not run, or ran with an older version. Run `./deploy/deploy.sh auth`. The Supabase site URL must be `<site>/auth-callback.html`, because the app only reads the recovery tokens there. Custom email templates are not an option on free projects that use Supabase's default email provider.
5. Custom domain stays pending: the DNS record is missing or has not propagated. Run `./deploy/deploy.sh domain` to see the status and the record to add.
