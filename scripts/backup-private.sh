#!/usr/bin/env bash
# backup-private.sh — snapshot what was deployed into a private git repo.
#
# The profile (deploy.nix, deployments/*/), the agenix recipients and any work not yet
# pushed are not in the public repository. This mirrors the working tree of the
# checkout it lives in, including those files, into a separate private repository, so
# the live configuration can be restored on any device. See docs/private-backup.md.
#
# Usage:
#   backup-private.sh [label]      label goes in the commit message (a deploy target)
#
# scripts/deploy-host.sh runs it after every successful deploy. Run it by hand to
# refresh the backup without deploying.
#
# Where the backup lives: $PRIVATE_BACKUP_DIR, else the path in the one-line file
# <git-common-dir>/private-backup-dir (shared by every worktree). With neither, it
# does nothing and exits 0.
#
# It commits only when something changed, pushes to the remote named `private`, and
# keeps the commit if the push fails (the next run pushes it). It refuses, without
# committing, when a secret is not age-encrypted or when `private` points at a public
# host (GitHub, GitLab; PRIVATE_BACKUP_ALLOW_PUBLIC=1 overrides the second).

set -euo pipefail

label="${1:-manual}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(git -C "$script_dir" rev-parse --show-toplevel)"
include_file="$script_dir/private-backup.include"

say() { echo "backup-private: $*" >&2; }
die() { say "$*"; exit 1; }

# -- where is the backup? ---------------------------------------------------
common_dir="$(git -C "$repo" rev-parse --git-common-dir)"
case "$common_dir" in /*) ;; *) common_dir="$repo/$common_dir" ;; esac

backup="${PRIVATE_BACKUP_DIR:-}"
if [ -z "$backup" ] && [ -f "$common_dir/private-backup-dir" ]; then
  backup="$(head -n 1 "$common_dir/private-backup-dir")"
fi
if [ -z "$backup" ]; then
  say "no backup configured (set PRIVATE_BACKUP_DIR or see docs/private-backup.md); skipping"
  exit 0
fi

# -- guards -----------------------------------------------------------------
git -C "$backup" rev-parse --git-dir >/dev/null 2>&1 || die "$backup is not a git repository"
branch="$(git -C "$backup" branch --show-current)"
[ -n "$branch" ] || die "$backup has a detached HEAD; check out the backup branch"
url="$(git -C "$backup" remote get-url private 2>/dev/null)" ||
  die "$backup has no remote named 'private'"
if [ "$backup" = "$repo" ]; then
  die "the backup directory must not be the checkout being backed up"
fi
if [[ "$url" =~ (github\.com|gitlab\.com|bitbucket\.org) ]] &&
   [ "${PRIVATE_BACKUP_ALLOW_PUBLIC:-0}" != 1 ]; then
  die "remote 'private' points at a public host ($url); set PRIVATE_BACKUP_ALLOW_PUBLIC=1 only if the repository is private"
fi

# One run at a time per backup repository.
backup_common="$(git -C "$backup" rev-parse --git-common-dir)"
case "$backup_common" in /*) ;; *) backup_common="$backup/$backup_common" ;; esac
exec 8>"$backup_common/backup-private.lock"
flock 8

# -- the file set: everything in the checkout that is not build output ------
list="$(mktemp)"
trap 'rm -f "$list"' EXIT
cd "$repo"
{
  git ls-files                            # tracked, in their working-tree state
  git ls-files --others --exclude-standard # untracked and not ignored
  if [ -f "$include_file" ]; then         # ignored private files, by glob
    shopt -s globstar nullglob
    while IFS= read -r glob; do
      case "$glob" in '' | '#'*) continue ;; esac
      for path in $glob; do [ -f "$path" ] && printf '%s\n' "$path"; done
    done < "$include_file"
    shopt -u globstar nullglob
  fi
} | while IFS= read -r f; do [ -e "$f" ] && printf '%s\n' "$f"; done | sort -u > "$list"

[ -s "$list" ] || die "found no files to back up in $repo"

# Secrets must be encrypted: a plaintext one would land in a git history for good.
bad=0
while IFS= read -r f; do
  case "$f" in
    *.age)
      head -c 64 "$f" | grep -qE 'age-encryption\.org/v1|BEGIN AGE ENCRYPTED FILE' || {
        say "REFUSING: $f is not age-encrypted"
        bad=1
      }
      ;;
  esac
done < "$list"
[ "$bad" = 0 ] || die "nothing committed"

# -- mirror into the backup --------------------------------------------------
rsync -a --files-from="$list" "$repo"/ "$backup"/

# Drop what this checkout deleted or renamed: files the backup tracks, that the
# checkout's HEAD tracks too, and that are gone from its working tree. Anything else
# the backup holds (the private profile, secrets not yet committed, RESTORE.md) stays
# even when this checkout lacks it, as a checkout without them would otherwise erase
# them. Remove such a file from the backup by hand.
git -C "$backup" ls-files | sort > "$list.backup"
git -C "$repo" ls-tree -r --name-only HEAD | sort > "$list.head"
trap 'rm -f "$list" "$list.backup" "$list.head"' EXIT
comm -23 "$list.backup" "$list" | comm -12 - "$list.head" |
  while IFS= read -r f; do git -C "$backup" rm -q -f --ignore-unmatch -- "$f"; done

git -C "$backup" add -A -f .
committed=0
if ! git -C "$backup" diff --cached --quiet; then
  src_branch="$(git -C "$repo" branch --show-current)"
  src_sha="$(git -C "$repo" rev-parse --short HEAD)"
  git -C "$backup" commit -q -m "snapshot after deploy of ${label} (${src_sha} ${src_branch:-detached})"
  say "committed a snapshot of ${label} (${src_sha} ${src_branch:-detached})"
  committed=1
fi

# Push even when nothing new was committed: a snapshot whose push failed earlier is
# still waiting. Pushing an up-to-date branch is silent.
if push_out="$(git -C "$backup" push private "HEAD:refs/heads/${branch}" 2>&1)"; then
  [ "$committed" = 0 ] || say "pushed to remote 'private' (${branch})"
else
  printf '%s\n' "$push_out" >&2
  say "WARNING: push failed; the snapshot stays committed in $backup and the next run pushes it"
fi
