# DFV deployment (Supabase + Cloudflare Pages)

DFV-only files. Nothing here edits upstream files, so upstream updates rebase cleanly.

## Branch model

1. `upstream` is `marmelab/atomic-crm`. `origin` is our fork.
2. `main` mirrors `upstream/main` exactly. It never gets DFV commits.
3. Each change lives on its own branch named `dfv/<topic>`, for example `dfv/deploy-scripts`.
4. To take upstream updates, run `deploy/sync-upstream.sh`. It fast-forwards `main`, then rebases every `dfv/*` branch on top. Nothing is pushed.
5. To send one change to `origin`, push only that branch: `git push origin dfv/<topic>`.
6. To send one change to upstream as a PR, branch from `upstream/main`, cherry-pick the commits, and open the PR from the fork.
7. To run a combined DFV build, merge the branches you want into a throwaway `dfv/release` branch. Rebuild it after every sync.

## Deploy

No Terraform. One bash script drives the Supabase CLI and Wrangler.

1. `npx supabase login` and `npx wrangler login`. No other settings are required for one project.
2. `./deploy/deploy.sh init` lists your existing Supabase projects and lets you pick one (it links it), or create a new one with upstream's interactive script. It logs you in first, because upstream logs out again when it had to log in itself. If init fails, create a project in the [Supabase dashboard](https://supabase.com/dashboard) and continue with `backend`.
   Optional: `cp deploy/env.example deploy/.env.local` to override settings (gitignored).
3. `./deploy/deploy.sh backend` finds your project, links it, pushes migrations, deploys edge functions. It asks for the database password only if the CLI needs it.
4. `./deploy/deploy.sh frontend` looks up the publishable key, builds the app, writes `dist/config.js`, deploys `dist/` to Cloudflare Pages, attaches the custom domain if `SITE_URL` is set, then sets the Supabase Auth site URL and redirect URLs to the final address. The auth step uses `supabase config push` and your CLI login, shows the diff and asks before writing (`SUPABASE_YES=1` skips the question, `SKIP_AUTH=1` skips the step). Without it, invite and password reset links point to localhost.
5. `./deploy/deploy.sh domain` runs only the domain step (it lists the Pages project's domains when `SITE_URL` is unset). `./deploy/deploy.sh auth` runs only the auth step.

## Custom domain

1. Set `SITE_URL=https://crm.yourdomain.com` in `deploy/.env.local`, then run `./deploy/deploy.sh frontend` (or `domain` then `auth`).
2. The script attaches the domain to the Pages project through the Cloudflare API, using your `wrangler login` token (it has the `pages:write` scope).
3. It cannot create the DNS record: the Wrangler login has no DNS write scope. The script checks DNS (needs `dig`) and prints the record to add: `CNAME crm.yourdomain.com -> dfv-crm.pages.dev`. If the domain is on Cloudflare DNS, add it in the dashboard under DNS, Records.
4. The domain turns active once DNS resolves and the certificate is issued. Rerun `./deploy/deploy.sh domain` to see the status.
5. Setting `CLOUDFLARE_API_TOKEN` (permission: Cloudflare Pages Edit) overrides the Wrangler token, for CI.

6. Open the site once and create the first admin account.
7. Add `--dry-run` to any command to print instead of run. `./deploy/deploy.sh check` verifies settings.

Needs Node 22.18 or later (24 LTS recommended), npm, and either `npx wrangler login` or `CLOUDFLARE_API_TOKEN` plus `CLOUDFLARE_ACCOUNT_ID`.

## Notes

1. The Supabase free plan allows 2 active projects and pauses a project after about a week of inactivity (third-party sources, check supabase.com/pricing).
2. `config.js` is public. Only the publishable key goes in it, never a secret key.
3. Outgoing email (invites, password reset) uses Supabase's built-in service, which is rate limited. For real use, set custom SMTP in the dashboard under Authentication, then SMTP Settings.
4. Inbound email (Postmark) is not set up by this script. See the upstream inbound email docs.
