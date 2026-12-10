# Operations Guide

Day-to-day work on a running site: deploying, updating, checking health, and per-service
tasks. For locking and unlocking the encrypted layers, restores and other procedures
after a reboot or failure, see the [runbook](runbook.md).

## Tools

`nix develop` in the repository opens a shell with `deploy` (deploy-rs), `agenix` and
`nixos-anywhere`. `deploy` only exists inside that shell.

## Deploying changes

Deploy from your workstation with a `path:` flake reference. `deploy.nix` and profile
files under `deployments/` are gitignored and only a `path:` reference includes them.

```bash
nix develop                                        # once per terminal
deploy --skip-checks path:.#homelab-server
deploy --skip-checks path:.#homelab-pi-storage     # builds on the Pi itself

# Build without deploying, to check for errors
nix build path:.#nixosConfigurations.homelab-server.config.system.build.toplevel
```

**Why `--skip-checks`:** before deploying, deploy-rs runs `nix flake check`, which
*builds* every check, including the Pi's `aarch64-linux` ones. An `x86_64` workstation
can't build those ("platform mismatch"), and the check needs 15–19 GB of memory in one
process. CI runs every check on each pull request, one process per check and the
`aarch64` ones on an arm runner, so skipping them locally loses nothing. To check a
change before deploying, build the host as above, or one check with
`nix build .#checks.x86_64-linux.<name>`.

Host names are `<profile>-<host-key>`. A single-profile setup that inlines
`{ deployment, hosts }` in `deploy.nix` without a `profiles` wrapper uses unprefixed
names (`server`, `pi-storage`).

deploy-rs activates the new system, then confirms it over a fresh SSH connection. If
activation fails or the host becomes unreachable, it rolls back to the previous
generation on its own.

A deploy doesn't start workload-gated services while the workload layer is locked.

### Coordinating concurrent deploys

A deploy mutates a live host, so two deploys to the *same* host must not overlap —
they would both `switch` the generation and roll back against each other. Deploys to
*different* hosts are independent and can run in parallel. `scripts/deploy-host.sh`
serializes per host with a lock keyed by the target, while leaving different hosts
parallel:

```bash
nix develop                                        # once per terminal
./scripts/deploy-host.sh homelab-server
./scripts/deploy-host.sh homelab-pi-storage
```

The wrapper takes an exclusive `flock` on `<git-common-dir>/deploy-<target>.lock`
(one shared path for the main checkout and every worktree), so a second deploy to the
same host waits instead of racing. It falls back to `nix develop --command deploy`
when `deploy` isn't already on `PATH`, and passes anything after the target through
to deploy-rs. When several agents or tabs are working from this repo, use the wrapper
rather than calling `deploy` directly — see `~/.config/opencode/skills/repo-ops` for
the coordination rule.

If a [private backup](private-backup.md) is set up, the wrapper also refreshes it after a
successful deploy: the gitignored profile, the agenix recipients and any uncommitted work
are mirrored into a private repository and pushed there when something changed.
Deploying with plain `deploy` skips that step.

A deploy ships the *working tree's* flake, so tracked files with uncommitted edits
are included. Don't leave half-finished tracked edits in the main checkout when you
deploy; finish and commit them first.

### Rolling back by hand

```bash
ssh admin@server sudo nixos-rebuild switch --rollback
```

## Updating

Hosts change only when you deploy from your workstation with deploy-rs. No host
rebuilds itself: there is no `nixos-upgrade` timer and no copy of this repository
on the hosts. (Earlier versions rebuilt nightly from a clone under `/etc/nixos`,
which silently reverted any deploy the clone lacked, including changes to the
gitignored `deploy.nix`; see [Moving off the nightly rebuild](#moving-off-the-nightly-rebuild).)

To update nixpkgs and the other inputs:

```bash
nix flake update
nix build path:.#nixosConfigurations.homelab-server.config.system.build.toplevel
git commit -m "flake.lock: update" flake.lock
deploy --skip-checks path:.#homelab-server
deploy --skip-checks path:.#homelab-pi-storage
```

**Server:** a deploy activates the new system but never reboots the machine; a new
kernel only takes effect after the next manual reboot. Check whether a reboot is pending:

```bash
[ "$(readlink /run/booted-system/kernel)" = "$(readlink /run/current-system/kernel)" ] \
  && echo "up to date" || echo "reboot pending"
```

After a server reboot, unlock both layers (see `docs/runbook.md`).

**Pi:** the same applies. Run the check above on the Pi and reboot it when convenient
(`ssh admin@pi5 sudo systemctl reboot`); Clevis/Tang unlocks its drives, and
NFS-dependent services on the server briefly pause and restart as usual.

### Unattended updates

If you want updates without running `deploy` by hand, schedule the deploy itself
rather than a rebuild on the host, so the scheduled run deploys exactly what you
would have deployed. For example, a timer or cron job on the workstation that runs
`nix flake update`, builds each host (`nix build path:.#nixosConfigurations.<host>.config.system.build.toplevel`)
and then runs `deploy --skip-checks` for each host, or a CI job with SSH access to the hosts and a copy of your `deploy.nix`. The
job needs the same checkout, including the gitignored `deploy.nix` and
`deployments/<profile>/deploy.nix`, that you deploy from by hand. This repository
does not ship such automation.

### Going back to an earlier configuration

Check out a known-good commit on the workstation and deploy it, or roll back the
host by hand (see [Rolling back by hand](#rolling-back-by-hand)). Nothing on the host
will move it forward again until you next deploy.

### Moving off the nightly rebuild

Hosts installed before this change still have the `nixos-upgrade` timer and a
clone of the repository under `/etc/nixos`. Deploy every host once from a checkout
that contains the change; activation removes `nixos-upgrade.timer`,
`nixos-upgrade.service` and `nixos-upgrade-pull.service`. Confirm with:

```bash
systemctl list-timers 'nixos-upgrade*'   # lists nothing
```

The `/etc/nixos` clone is then no longer used. Once you have copied anything you
still need out of it (uncommitted changes, a `deploy.nix` newer than the workstation's),
delete it, along with the copies of
`deploy.nix` and `deployments/<profile>/` inside it and any deploy key or token you
created for it (for example `/root/.ssh/nixos_deploy`, which should also be removed
from the git host's deploy keys):

```bash
sudo rm -rf /etc/nixos
```

## Disk space (server)

The system disk is one LVM volume group, `lanbat`, with unallocated space held back
(see `hosts/server/disk.nix`).

```bash
sudo server-health        # root and workload usage, free space in the volume group
sudo vgs lanbat           # VFree: unallocated space
sudo lvs lanbat
```

Grow the host root (online):
```bash
sudo lvextend -r -L +50G lanbat/root
```

Grow the workload layer (online, while unlocked):
```bash
sudo lvextend -L +200G lanbat/workload
sudo cryptsetup resize workload       # asks for the workload passphrase
sudo resize2fs /dev/mapper/workload
```

What fills the host root: the Nix store (collected weekly, and during builds when free
space drops below 2 GiB), rootless container images under `/var/lib/containers/<account>`
(dangling images are pruned weekly by `podman-prune-<account>`), and the state of
always-on services such as Frigate recordings and InfluxDB.

```bash
sudo du -xsh /nix/store /var/lib/* 2>/dev/null | sort -h | tail
sudo nix-collect-garbage --delete-older-than 14d
```

Collection is configured per profile under `lanbat.gc` (see `modules/core/gc.nix`).
It is on by default; change the schedule, the retention window, or turn the
scheduled run off entirely:

```nix
lanbat.gc = {
  enable = true;                          # false keeps every generation
  dates = "weekly";
  options = "--delete-older-than 30d";
  minFree = 2 * 1024 * 1024 * 1024;       # collect mid-build below this
  maxFree = 10 * 1024 * 1024 * 1024;      # ... until this much is free
};
```

`minFree`/`maxFree` are a separate safety valve that keeps a build from filling
the disk, so they still apply when `enable = false`. Set `minFree = 0` to turn
that off too. Disabling collection on a host that deploys often will fill the
root filesystem, and a full root cannot build a rollback — prefer a longer
`options` window to switching it off.

The server role also reserves recovery headroom under memory and I/O pressure:

- zram can hold up to 8 GiB (or 25% of RAM, whichever is smaller); disk-backed
  swap is deliberately avoided because the host root is unencrypted;
- systemd-coredump keeps at most 2 GiB and stops collecting while less than
  15 GiB remains free; and
- Immich machine learning is limited to 2 CPUs, 8 GiB RAM and 2 GiB additional
  swap, preventing an ML retry storm from starving SSH and Authentik.

## Checking service health

```bash
# Overall status
systemctl status caddy podman-authentik-server podman-authentik-worker
systemctl status jellyfin podman-qbittorrent podman-frigate
systemctl status podman-immich-server podman-homepage podman-searxng
systemctl status postgresql-always-on redis-shared
systemctl status postgresql       # workload instance: only runs while the workload layer is unlocked
systemctl status home-assistant mosquitto samba-smbd tangd.socket
systemctl status vaultwarden grafana influxdb2

# NFS mount status
systemctl status srv-storage-a.automount srv-storage-b.automount
mountpoint /srv/storage/a /srv/storage/b

# On Pi: storage status
lsblk -f
systemctl status nfs-server storage-a-unlock storage-b-unlock
```

## Updating container images

Pin image tags and immutable manifest digests in the service files, and bump both
deliberately before deploying. A tag alone can move to different content. Containers run
rootless, so each account has its own image store. To refresh a floating tag such as
`:latest` by hand:

```bash
sudo -u immich XDG_RUNTIME_DIR=/run/user/$(id -u immich) podman pull ghcr.io/immich-app/immich-server:release
sudo systemctl restart podman-immich-server
```

## Managing Samba users

Samba uses local password storage (smbpasswd). Users must be Linux users first.

```bash
# Add a new user (declare the Linux account in modules/core/human-users.nix first)
sudo smbpasswd -a alice        # sets Samba password
sudo smbpasswd -e alice        # enable if disabled

# Remove a user
sudo smbpasswd -x alice

# List Samba users
sudo pdbedit -L

# Add a human user (declare in modules/core/human-users.nix):
#   lanbat.humanUsers.alice = { uid = 1002; groups = [ "media" ]; };
# Deploy server + Pi, then set Samba password (above).
# Per-user dirs and XFS quotas are applied by human-users.nix and
# user-storage-quotas.service on the Pi.
```

## Tang key management

Control LUKS must be unlocked before any of these commands (`sudo unlock-control`).
`/var/lib/tang` is a bind mount from `/mnt/control/tang` — it is only available
when the control layer is mounted.

```bash
# Check Tang is serving keys
curl http://localhost:7500/adv | jq

# Generate a new key (keep old key for transition period)
sudo tangd-keygen /var/lib/tang

# After rotation: re-bind each Pi LUKS volume
# (Run on Pi)
clevis luks regen -d /dev/disk/by-id/DRIVE_A_ID
clevis luks regen -d /dev/disk/by-id/DRIVE_B_ID

# Remove old key (after Pi is confirmed working with new key)
# List keys:
ls /var/lib/tang/
# The .jwk files starting with . are deprecated; delete them:
sudo rm /var/lib/tang/.OLDKEYID.jwk
```

## Checking quotas

```bash
# SSH to Pi
ssh admin@pi5

# Project quotas (per-directory)
sudo xfs_quota -x -c "report -pb -h" /mnt/storage-a
sudo xfs_quota -x -c "report -pb -h" /mnt/storage-b

# Per-user unified quotas (Syncthing, Samba, …)
sudo quota-report-users

# Set a project limit (example: cap surveillance at 500 GB)
sudo xfs_quota -x -c "limit -p bsoft=500g bhard=550g surveillance" /mnt/storage-a
```

## Accessing Bitmagnet (on-demand)

Bitmagnet starts automatically when you visit `https://bitmagnet.<domain>`.
You'll see a loading page for ~30 seconds on first access.
It stops after 3 days without requests (`onDemand.idleMinutes` in `services/bitmagnet.nix`).

To start/stop manually:
```bash
sudo systemctl start podman-bitmagnet
sudo systemctl stop podman-bitmagnet
```

## Accessing Stash (on-demand)

Stash starts when you visit `https://stash.<domain>` and stops after 30 minutes
without requests (`onDemand.idleMinutes` in `services/stash.nix`). Stash-VR
(`podman-stash-vr`) starts and stops with it. The video library is
`/srv/storage/<drive>/<libraryPath>` (default `b`, `media/adult`, the private group's folder), read-only. Only members of the Authentik group `private` get in; add them under `authentik.users` in `deploy.nix`.

To start/stop manually:
```bash
sudo systemctl start podman-stash
sudo systemctl stop podman-stash
```

Stash-VR listens on port 9666 of the server, which the firewall keeps closed, so
a VR headset cannot reach it yet. Opening it means choosing how the headset
authenticates, since Stash-VR has no login of its own.

## Frigate watchdog

Frigate can hang with its container still running (a camera's capture process dies and
is never restarted, or face recognition stops answering), and systemd cannot see that.
`frigate-watchdog` runs every minute (`services/frigate.nix`) and restarts Frigate once
one of these has lasted `settings.watchdog.minutes` (10): the API does not answer, a
camera reports 0 fps, or face recognition answers 500 "Could not process request" to a
blank test picture. It leaves Frigate alone for that long after a start, and restarts it
at most once an hour. What it saw and did is in the journal:

```bash
journalctl -u frigate-watchdog --since today
```

Turn it off with `lanbat.services.frigate.settings.watchdog.enable = false`.

## Jackett (qBittorrent search)

Jackett is at `https://jackett.<domain>`, for `authentik Admins` only. It has one
shared login and no roles, so anyone admitted can change indexers and read their
credentials; to give someone search without that, they use qBittorrent's search
tab, which reaches Jackett on loopback.

qBittorrent's Jackett plugin gets its URL and API key from
`jackett-qbittorrent-plugin`, which rewrites
`/var/lib/qbittorrent/qBittorrent/nova3/engines/jackett.json` from Jackett's
`ServerConfig.json` before every qBittorrent start. A hand-edited key is
overwritten. qBittorrent `Requires=` it, so qBittorrent does not start if the key can't
be read. The unit is inactive between runs (that is normal), and restarting Jackett
does not restart qBittorrent.

```bash
systemctl status jackett jackett-qbittorrent-plugin
journalctl -u jackett -u jackett-qbittorrent-plugin

# Pick up a regenerated or restored API key (qBittorrent re-reads it when it starts)
sudo systemctl restart podman-qbittorrent
```

### Keeping the indexers current

Indexer sites move domains and change markup all the time, and Jackett runs with
`--NoUpdates` (its store path is read-only), so its bundled definitions go stale
between bumps and a stale definition is the usual cause of
"connection error for indexer: X". `jackett-definitions` fixes that without a rebuild: at
every unlock (before Jackett starts) and every six hours (`jackett-definitions.timer`) it
asks GitHub for the newest commit touching `src/Jackett.Common/Definitions` in
`Jackett/Jackett`. If that differs from the last one it installs, it downloads those
definitions into `/var/lib/jackett/xdg/cardigann/definitions` (replacing the directory as
a whole) and restarts Jackett, which only reads definitions at startup. Where an indexer
is in both places, Jackett takes this copy and logs `Ignoring definition ID …: The indexer
already exists` for the bundled one, which is normal. Configured indexers, their
credentials and the API key are untouched.

```bash
systemctl list-timers jackett-definitions
journalctl -u jackett-definitions                       # "Installed N definitions from <sha>"
sudo systemctl start jackett-definitions                # update now
cat /var/lib/jackett/xdg/cardigann/.commit              # what is installed
```

If GitHub can't be reached the unit fails and Jackett keeps what it has.

The binary is `pkgs/jackett`, pinned to a recent upstream release rather than the older
one nixpkgs carries, because the definitions bundled in a build are what the sync falls
back on and what an unsynced Jackett would use. A definition newer than the binary can
use a feature it lacks, which breaks only that indexer (its error is in
`journalctl -u jackett`), so move the binary from time to time too:

```bash
pkgs/jackett/update.sh        # newest release: rewrites version, hash and deps.json
git diff pkgs/jackett         # review, build, then commit and deploy
```

A check fails if the locked nixpkgs ever carries a newer Jackett than this pin; then run
the script, or delete `pkgs/jackett` and the `package =` line in `services/jackett.nix`.

Jackett listens on `127.0.0.1:9117` only (`--ListenPrivate`, and the firewall keeps the
port closed): `ss -tlnp | grep 9117` should show nothing but loopback.

## Viewing logs

```bash
# Service logs
journalctl -u caddy -f
journalctl -u home-assistant -f
journalctl -u podman-frigate -f

# NFS mount events
journalctl -u srv-storage-a.mount -f

# Post-boot Clevis unlock on the Pi
journalctl -u storage-a-unlock -u storage-b-unlock -n 50
```

### Who did what (audit logs)

A service with `caddy.auditLog` (qBittorrent) has an access log that names the
Authentik user on each line and keeps page loads and actions, without the reads
its web UI polls with. Logs are kept 90 days. To list who opened qBittorrent and
what they did, newest last:

```bash
sudo jq -r 'select(.user != "" and .status < 400)
  | [(.ts | strftime("%F %T")), .user, .request.method, .request.uri] | @tsv' \
  /var/log/caddy/access-torrent.*.log
```

The times are UTC. An action is the API endpoint it called, such as
`/api/v2/torrents/add` or `/api/v2/torrents/delete`; which torrent it affected is
in qBittorrent's execution log (VueTorrent's logs page) at the same
time.

### qBittorrent settings

qBittorrent's categories and `qBittorrent.conf` are declared in the profile, under
`lanbat.services.qbittorrent.settings` (`categories` and `preferences`; see
[extensibility.md](extensibility.md#service-settings)), and written to the server
before every start. Edit them there. qBittorrent reads them only at start, so a
setting changed in the web UI works until the next restart (or deploy that
restarts qBittorrent), then reverts. Deleting a category in the web UI also
clears it from its torrents, and the restart does not put it back, so reassign
those by hand.

To see what the web UI holds now, against what is declared:

```bash
sudo cat /var/lib/qbittorrent/qBittorrent/qBittorrent.conf
sudo cat /var/lib/qbittorrent/qBittorrent/categories.json
```

The first start of a new install has no `qBittorrent.conf` yet, so the declared
preferences apply from the second start. Categories apply from the first.

## Backup status

```bash
# Check last backup
ls -lht /srv/storage/b/backups/server/ | head -5

# Run one now
sudo systemctl start backup-server
```

The nightly timer (`modules/server/backups.nix`) writes at 03:00 and keeps 7
daily snapshots. See `docs/backup.md` for what is included.

## Rebuilding Immich thumbnails

If thumbnails are lost (e.g. after restoring the server):
1. Log into Immich web UI.
2. Administration → Jobs → Generate Thumbnails → Run All.
This regenerates thumbnails from originals (on Pi storage).

## Home Assistant

```bash
# Restart HA (e.g. after config change)
sudo systemctl restart home-assistant

# HA logs
journalctl -u home-assistant -n 200

# HA config check
sudo -u hass hass --script check_config -c /var/lib/hass
```

## Grafana

```bash
# Restart Grafana (e.g. after updating grafana-env.age)
sudo systemctl restart grafana

# Check provisioned datasources loaded correctly
journalctl -u grafana -n 50
```

## InfluxDB

```bash
# Check InfluxDB is running and healthy
systemctl status influxdb2
curl -s http://localhost:8086/health

# Query via CLI (requires the operator token)
# Use localhost, not 127.0.0.1 — the firewall rule for port 8086 can block the latter.
influx query 'from(bucket:"metrics") |> range(start: -1h)' \
  --host http://localhost:8086 \
  --token "$(cat /run/agenix/influxdb-admin-token)"
```

## Authentik

```bash
# Check server and worker are running
systemctl status podman-authentik-server podman-authentik-worker

# Logs
journalctl -u podman-authentik-server -f
journalctl -u podman-authentik-worker -f

# Restart (e.g. after updating authentik-env.age)
systemctl restart podman-authentik-server podman-authentik-worker
```

### Upgrading Authentik

Authentik is pinned to a specific version in `services/authentik/default.nix`
(`authentikVersion`). It only supports sequential upgrades: do not skip a
release series. From the 2024.12 pin, the supported path is:

```
2024.12.5 → 2025.2.4 → 2025.4.4 → 2025.6.4 → 2025.8.6
→ 2025.10.4 → 2025.12.6 → 2026.2.7 → 2026.5.8 → 2026.8.5
```

Each hop is a separate commit in the upgrade branch. For every hop:

1. Read that release's notes at
   <https://docs.goauthentik.io/docs/releases>.
2. Check out the commit, deploy the server
   (`deploy --skip-checks path:.#homelab-server`), and wait for both
   `podman-authentik-server` and `podman-authentik-worker` to finish their
   migrations (`journalctl -u podman-authentik-server -u podman-authentik-worker`).
3. Sign in to `https://auth.<domain>` and open an application through
   forward-auth, then move to the next commit.

Back up the Authentik database before the first hop. Do not squash these
commits when merging: the order is the upgrade.

### Adding a user

The full model — what Nix declares vs. what is manual, the two access mechanisms, and
how each service maps the authentik identity to in-app permissions — is in
[docs/auth.md](auth.md). The day-to-day flow:

Declare the user under `lanbat.deployment.authentik` (username, name, email, and its
full group membership) and deploy. The `users` blueprint creates the user and any
missing groups, but never a password.

Then set a password via **Directory → Users → \<user\> → Actions → Update Password**,
or send an invitation email (requires email backend configuration in Authentik).

To restrict access to specific applications, put the groups that gate them in the
user's `groups` — a service's `access.groups` are what its application is bound to.

### Resetting a user password

**Directory → Users → \<user\> → Actions → Update Password**

Or via the self-service recovery flow:
`https://auth.<domain>/if/flow/default-recovery-flow/`

### Adding a new forward-auth service

1. Set `auth = "forward-auth"` and a `subdomain` in the service's `lanbat.services.<name>`.
2. Deploy. The blueprints are generated from the service descriptions
   (`services/authentik/catalogue.nix`), so the service's proxy provider, application
   and embedded-outpost entry come with it, and Authentik applies them on startup.

An OpenID Connect client works the same way: set `oidc.redirectPaths` on the service
and add its `AUTHENTIK_<NAME>_CLIENT_SECRET` to `authentik-oidc-secrets.age`.

Provider names and application slugs are how Authentik recognises its objects, so they
must not change for a service that is already deployed; `catalogue.nix` documents how
they are derived. Removing a service from a host drops it from the blueprints, but
Authentik does not delete objects a blueprint no longer lists: remove them in the UI.

## Vaultwarden

```bash
# Restart Vaultwarden (e.g. after updating vaultwarden-env.age)
sudo systemctl restart vaultwarden

# Logs
journalctl -u vaultwarden -f
```

## Forgejo

Forgejo keeps its own accounts (SQLite in `/var/lib/forgejo`, on the workload
layer). The owner admin is pre-created by `forgejo-bootstrap`; everyone else is
auto-registered on their first Authentik login. Git clients use an HTTPS
personal access token or an SSH key rather than OIDC: SSH goes through Forgejo's
own server on port 2222 (the host's admin sshd stays on 22). Manage users from
`https://git.<domain>/admin/users`.

```bash
# Restart Forgejo (e.g. after updating forgejo-env.age)
sudo systemctl restart forgejo

# Re-run the bootstrap (creates the admin / OIDC source only if missing)
sudo systemctl restart forgejo-bootstrap

# Logs
journalctl -u forgejo -f
journalctl -u forgejo-bootstrap -f
```

If `forgejo-bootstrap` fails, it retries every 30 seconds; `journalctl -u
forgejo-bootstrap` names the missing secret or the failed CLI call. The unit is
idempotent: it creates the admin only when the username is absent and adds the
Authentik auth source only when it is not already listed.
