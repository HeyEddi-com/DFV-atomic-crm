#!/usr/bin/env bash
# Pull upstream (marmelab/atomic-crm) into main, then rebase each dfv/* patch branch on top.
# Local only: nothing is pushed. Push yourself after you review the result.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
START="$(git rev-parse --abbrev-ref HEAD)"

[ -z "$(git status --porcelain)" ] || { echo "ERROR: working tree not clean" >&2; exit 1; }
git remote get-url upstream >/dev/null 2>&1 || { echo "ERROR: no 'upstream' remote" >&2; exit 1; }

echo "==> Fetching upstream"
git fetch upstream

echo "==> Fast-forwarding main to upstream/main (main carries no DFV commits)"
git checkout main
git merge --ff-only upstream/main

for branch in $(git for-each-ref --format='%(refname:short)' 'refs/heads/dfv/*'); do
  echo "==> Rebasing $branch onto main"
  git checkout "$branch"
  if ! git rebase main; then
    echo "Conflict in $branch. Fix it, run 'git rebase --continue', then rerun this script." >&2
    exit 1
  fi
done

git checkout "$START"
echo "==> Done. Review, then push, for example:"
echo "    git push origin main"
echo "    git push --force-with-lease origin <dfv/branch>"
