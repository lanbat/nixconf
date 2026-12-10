# Private backup of the live configuration

The public repository does not hold everything a running site needs. These live only
on the workstation that deploys:

- the deployment profile (`deploy.nix`, `deployments/<profile>/deploy.nix`, `frigate.nix`):
  your domain, addresses, keys and camera layout, all gitignored;
- `secrets/secrets.nix`, the agenix recipient list, also gitignored;
- encrypted secrets and code you have not committed or pushed yet.

Lose the workstation and you lose them. `scripts/backup-private.sh` keeps a copy in a
separate **private** git repository, and `scripts/deploy-host.sh` refreshes it after
every successful deploy, so the backup always matches what is running.

It is separate from the service backups in [backup.md](backup.md), which cover the data
on the hosts.

## What is backed up

A mirror of the working tree of the checkout that deployed:

| Included | How |
|---|---|
| Tracked files, in their working-tree state (uncommitted edits too) | `git ls-files` |
| Untracked files that are not ignored (new modules, new `.age` files) | `git ls-files --others --exclude-standard` |
| Ignored private files | the globs in `scripts/private-backup.include` |

Not included: build output (`result*`, `.pio`, `__pycache__`), other ignored files, and
your admin SSH key. Secrets are included only as the `.age` files, and the script
refuses to commit a `.age` file that is not age-encrypted.

The backup repository gets one commit per deploy that changed something,
`snapshot after deploy of <target> (<short sha> <branch>)`, on a branch named `live`.
A deploy that changed nothing makes no commit.

## One-time setup

1. Create an **empty private repository** on a host you control (a self-hosted Forgejo or
   Gitea, for example). Make no README or license. Register your SSH key there.
2. Create a worktree for the backup, next to your checkout, on a new branch `live`, and
   point its `private` remote at the repository:

   ```bash
   git worktree add -b live ../nixconf-backup HEAD
   git -C ../nixconf-backup remote add private ssh://<user>@<host>/<owner>/<repo>.git
   ```

   The remote must be named `private`. The script refuses a remote on github.com,
   gitlab.com or bitbucket.org unless `PRIVATE_BACKUP_ALLOW_PUBLIC=1` is set, because
   the profile must never reach a public repository.

3. Tell the script where the backup is. The file lives in the shared git directory, so one
   entry covers the main checkout and every worktree:

   ```bash
   echo "$(cd ../nixconf-backup && pwd)" > "$(git rev-parse --git-common-dir)/private-backup-dir"
   ```

   (Or export `PRIVATE_BACKUP_DIR` in your shell profile; it takes precedence.)

4. Take the first snapshot and push it:

   ```bash
   scripts/backup-private.sh first
   git -C ../nixconf-backup log --oneline
   ```

5. Optionally add a `RESTORE.md` to the backup branch with your own restore notes (the
   script never removes it).

With nothing configured, the script prints one line and exits 0, so the feature is off for
anyone who does not set it up.

## What a deploy does

```bash
./scripts/deploy-host.sh homelab-server          # deploy, then back up
```

1. deploy-rs runs as before, under the per-host lock.
2. If it succeeded, `scripts/backup-private.sh <target>` mirrors the checkout into the
   backup worktree, commits if anything changed and pushes `live` to `private`.
3. The deploy's exit status is the deploy's own. A backup problem is a warning.

It is skipped with `PRIVATE_BACKUP=0`, with `--dry-activate`, and when the deploy fails.
Calling `deploy ...` directly bypasses the wrapper and so the backup, so use the
wrapper (it is also the safe way to deploy from several terminals; see
[operations.md](operations.md#coordinating-concurrent-deploys)).

If the push fails (you are offline, the git host is down), the snapshot stays committed in
the backup worktree and the next run pushes it, even when that run changes nothing.

## Development workflow

Nothing about the backup changes how you develop:

1. **Work on normal branches** and open pull requests against the public repository, as
   in [CONTRIBUTING.md](../CONTRIBUTING.md). The backup never touches your branches.
2. **Deploy with the wrapper** from whichever checkout holds the change you want to run
   (the main checkout or a worktree). The snapshot is whatever that checkout contained at
   deploy time, so the backup describes what is running, not what is on a branch. The
   `live` history stays linear whichever checkout you deployed from.
3. **Never merge `live` into your work or push it to a public remote.** It holds your
   profile. Treat it as a record, not a branch to build on.
4. **A new gitignored file you cannot recreate** (another profile, a local override):
   add its glob to `scripts/private-backup.include` and commit that change.
5. **Check the backup** any time:

   ```bash
   git -C ../nixconf-backup log --oneline -5
   git -C ../nixconf-backup status            # should be clean
   git -C ../nixconf-backup diff HEAD~1 --stat
   ```

6. **Refresh without deploying** (after editing the profile, before a long trip):
   `scripts/backup-private.sh manual`.

Things to know:

- A file deleted or renamed in the checkout (and tracked there) is removed from the
  backup on the next run. Files the checkout never tracked, such as the profile and
  secrets not yet committed, are never removed by a run from a checkout that lacks them,
  so a worktree without your profile cannot erase it. Delete such a file from the backup
  worktree by hand and commit.
- The script refuses, and commits nothing, when a `*.age` file is not age-encrypted.
  Encrypt it with `agenix` or remove it.
- Several runs at once queue behind a lock on the backup repository.

## Restoring on another device

1. Install Nix (with flakes) and git, and add your SSH key (the one in the backup's
   recipients; keep a copy in a password manager).
2. Clone the backup and use its `live` branch:

   ```bash
   git clone ssh://<user>@<host>/<owner>/<repo>.git nixconf
   cd nixconf && git checkout live
   ```

3. Deploy from there. Use a `path:` reference so the ignored profile files are included:

   ```bash
   nix develop
   ./scripts/deploy-host.sh homelab-server
   ```

   (With the backup configured on the new device, this also keeps refreshing it. Point it
   at a separate worktree first, as in the setup, or run with `PRIVATE_BACKUP=0`.)

To work on upstream changes from the restored copy, add the public remote and branch from
its `master` as usual.

## Troubleshooting

| Message | Cause and fix |
|---|---|
| `no backup configured ... skipping` | Neither `PRIVATE_BACKUP_DIR` nor `<git-common-dir>/private-backup-dir` is set. See step 3 of the setup. |
| `has no remote named 'private'` | Add it: `git -C <backup> remote add private <url>`. |
| `remote 'private' points at a public host` | The remote is on GitHub, GitLab or Bitbucket. Point it at your private host. |
| `REFUSING: <file> is not age-encrypted` | A `.age` file holds plaintext. Re-encrypt it with agenix, or remove it. Nothing was committed. |
| `WARNING: push failed` | The snapshot is committed locally. Fix the connection or the key, then run `scripts/backup-private.sh` again. |
| `the backup directory must not be the checkout` | `private-backup-dir` points at the checkout being backed up. Use a separate worktree. |
