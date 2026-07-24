#!/usr/bin/env bash
# Merge a base ref into the current branch, resolving lockfile-only conflicts.
#
# Runs inside the checked-out head branch. Merges the base ref; when the only
# conflicts are lockfiles, regenerates them against the merged manifest and
# commits. Side effects (push, gh pr create) are left to the caller.
#
# Input:  $1 - base ref to merge (e.g. origin/master).
# Prerequisites:
#   - the current branch is the head branch to sync into;
#   - git user.name/user.email are configured (the resolved path commits);
#   - the toolchain for the detected lockfile (cargo/npm) is on PATH.
# Output: verdict=noop|clean|resolved|conflict, written to $GITHUB_OUTPUT (or
#         stdout when unset). noop: the merge changed nothing and head is not
#         pushed. A non-zero exit means a real error (git/cargo/npm), never a
#         conflict: a conflict is a valid, handled outcome.
set -euo pipefail

base="${1:?base ref required}"

# Single source for lockfile detection and regen: a name added here is matched
# by both loops below, so it can never be classified resolvable yet skipped at
# regen. The command reconciles the lock with the merged manifest while keeping
# already-locked versions (cargo update would upgrade the whole graph instead).
declare -A lockcmd=(
  ["Cargo.lock"]="cargo fetch"
  ["package-lock.json"]="npm install --package-lock-only --ignore-scripts"
)

emit() {
  echo "verdict=$1" >> "${GITHUB_OUTPUT:-/dev/stdout}"
}

# A successful merge can leave head's tree unchanged, either already up to date
# or a real merge of identical edits on both sides. Pushing that reruns head CI
# for nothing, so a run that changes nothing reports noop, not clean.
before="$(git rev-parse HEAD)"
unchanged() { git diff --quiet "$before" HEAD; }

# Clean merge (including a lockfile that merged textually) - ready to push. A
# textual lock merge is not reconciled with the merged manifest here; the
# downstream CI on head catches the rare lock that merges clean yet ends up
# semantically stale.
if git merge --no-edit "$base"; then
  if unchanged; then
    emit noop
    exit 0
  fi
  emit clean
  exit 0
fi

# All unmerged paths. git ls-files -u reports every conflict class (content,
# modify/delete, rename); --diff-filter=U does not surface all of them.
mapfile -t conflicts < <(git ls-files -u | cut -f2 | sort -u)

# Merge failed with no conflicts - an anomaly (dirty tree, rejected hook), not
# lockfile-only. Abort and fail loudly instead of entering the resolve branch.
if [ "${#conflicts[@]}" -eq 0 ]; then
  git merge --abort 2> /dev/null || true
  echo "merge failed without conflicts" >&2
  exit 1
fi

echo "conflicting files:" >&2
printf '%s\n' "${conflicts[@]}" >&2

# Lockfile-only? Each conflict must be a known root lockfile (full-path match, so
# a lockfile in a subdirectory does not qualify) in a real both-modified conflict
# (stages 2 and 3 present). A modify/delete - one side dropped the lock - is
# structural, not routine churn: escalate it to a PR like any source conflict.
lock_only=true
for f in "${conflicts[@]}"; do
  cmd="${lockcmd[$f]:-}"
  stages="$(git ls-files -u -- "$f" | awk '{print $3}')"
  if [ -n "$cmd" ] \
    && printf '%s\n' "$stages" | grep -qx 2 \
    && printf '%s\n' "$stages" | grep -qx 3; then
    continue
  fi
  lock_only=false
done

# Real conflict: abort the merge and hand the verdict back.
# The caller opens the delivery PR (head -> base) to resolve it on the head branch.
if [ "$lock_only" != true ]; then
  git merge --abort
  emit conflict
  exit 0
fi

# Lockfile-only. Take each conflicted lock from the base side,
# then regenerate it against the merged manifest.
# Base wins: a bump lost on head is re-proposed by the bot on its next cycle;
# a security pin lost from base has no bot to re-apply it.
# npm --ignore-scripts: regen must not run dependency lifecycle scripts.
for f in "${conflicts[@]}"; do
  git checkout --theirs -- "$f"
  git add -- "$f"
  ${lockcmd[$f]}
  git add -- "$f"
done

git commit --no-edit
emit resolved
