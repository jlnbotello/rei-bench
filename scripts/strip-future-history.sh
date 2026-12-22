#!/usr/bin/env bash
# Run inside the task container, before the agent starts: removes every commit that is not part of
# the task's own past.
#
# Why: the SWE-bench images ship the full clone, with the upstream branches and tags. The task's fix
# is in there, newer than HEAD. With no internet at all, an agent ran
#   git log --all --grep="inline code"  ->  97f4a036d  ->  git show 97f4a036d
# and copied the upstream patch line for line. Both REI and Pi did it, in up to 16 of 50 tasks.
#
# HEAD, its history and the working tree stay as they are: looking at the past is fair, looking at
# the future is the answer.
set -euo pipefail
repo="${1:-/testbed}"
cd "$repo"

head_sha="$(git rev-parse HEAD)"
branch="$(git symbolic-ref -q HEAD || true)"

git for-each-ref --format='%(refname)' | grep -vxF "${branch:-__detached__}" | xargs -r -n1 git update-ref -d
git reflog expire --expire=now --all
git stash clear 2>/dev/null || true
rm -f .git/FETCH_HEAD .git/ORIG_HEAD
git gc -q --prune=now

if [ "$(git rev-parse HEAD)" != "$head_sha" ]; then
  echo "[ERROR] strip-future-history moved HEAD." >&2
  exit 1
fi
future="$(git rev-list --all ^HEAD | wc -l)"
if [ "$future" -ne 0 ]; then
  echo "[ERROR] $future commits newer than the task are still in $repo." >&2
  exit 1
fi
echo "[INFO] Git history ends at the task's commit: no newer commits for the agent to find."
