# PostgreSQL automated backup

Bash scripts that back up a PostgreSQL database and its roles every night: encrypted and
signed dumps, an off-site copy the production server cannot alter once archived, retention
on both servers, alerts on failure and two independent dead man's switches.

## How it works

```
Production server, cron 02:00 (user pgbackup)                backup.sh
  0. flock, healthcheck /start
  1. pg_dump -Fc          | gpg encrypt (admin + escrow keys) → boutique_DATE.dump.gpg
     pg_dumpall --globals | gzip | gpg encrypt                → boutique_DATE.globals.sql.gz.gpg
     each file: written as .part, checked, signed (.sig), then renamed
  2. rsync over SSH       → inbox of the storage server, including nights missed earlier
  3. local retention      → deletes files older than RETENTION_DAYS, only once sent
  4. healthcheck ping     → on failure: Discord/Slack alert + healthcheck /fail

Storage server, cron every 15 minutes (user backupstore)     remote/storage.sh
  1. inbox → archive      → only files with a valid signature, never replacing one
  2. retention            → deletes after RETENTION_DAYS, always keeps the KEEP_LAST newest
  3. own healthcheck      → alerts if no backup arrived for MAX_AGE_HOURS

Admin workstation                                            admin/restore.sh
  checks the signature → decrypts → pg_restore into a new database
```

## Security

| Threat | Mitigation |
|---|---|
| Another local user reads the dumps | Dedicated `pgbackup` user, `umask 077`, directories in mode 700 |
| Another local user reads the webhook or healthcheck URL | URLs passed to curl on stdin, not in the process list |
| Database credentials leak | `backup_ro` is read-only: it cannot modify or drop data |
| Stolen disk or storage server | Dumps encrypted with GPG. The production server only holds the public keys |
| Lost admin private key | Every dump is also encrypted to an offline escrow key |
| Forged backup restored by the admin | Dumps are signed by the production server; `restore.sh` refuses any file without a valid signature from that key, and `pg_restore` runs no client-side commands |
| Compromised production server destroys the remote copies | Its SSH key only reaches the storage inbox (`rrsync -wo -no-del -munge`). Signed files are moved to an archive out of its reach and are never replaced |
| Secrets pushed to Git | Real configuration in `/etc/pgbackup/`, ignored by Git |
| Script changed by the backup user | Script owned by root, configuration readable but not writable by `pgbackup`. The script refuses to run as root |
| Silent failure | Required healthcheck with start and end pings on production, a second one on the storage server, and cron mail for errors raised before the script can alert |

### Known limits

- A compromised production server holds the signing key: it can send signed junk, which the
  storage server archives. It cannot alter or delete archived backups, so you have
  `RETENTION_DAYS` to notice. The roles dump is plain SQL replayed by `psql`: restore it only
  from a file whose signature `restore.sh` accepted.
- A compromised storage server can delete the archive. For protection against that, add
  immutable storage such as S3 Object Lock, or a second storage server.
- Role passwords are not backed up: only a superuser can read their hashes. Set them again
  after restoring on a new server.
- `pg_read_all_data` reads every database of the cluster. `setup/create_role.sql` shows
  narrower grants.

## Files

| File | Where it goes |
|---|---|
| `backup.sh` | Production server, `/opt/pgbackup/backup.sh` |
| `backup.conf.example` | Production server, `/etc/pgbackup/backup.conf` |
| `remote/storage.sh` | Storage server, `/usr/local/bin/pgbackup-storage` |
| `remote/storage.conf.example` | Storage server, `/etc/pgbackup/storage.conf` |
| `admin/restore.sh` | Admin workstation |
| `setup/create_role.sql` | Run once on the database |
| `setup/authorized_keys.example` | Storage server, `~backupstore/.ssh/authorized_keys` |
| `setup/logrotate.conf` | Both servers, `/etc/logrotate.d/pgbackup` |
| `setup/demo_db.sql` | Demo data for testing |

## Setup

### 1. Admin workstation: encryption keys

Create the admin key, and the escrow key on an offline machine:

```bash
gpg --quick-gen-key "Backup Admin <backup-admin@example.com>" ed25519 sign never
gpg --quick-add-key <admin fingerprint> cv25519 encr never
gpg --armor --export <admin fingerprint> > backup-admin.pub.asc
```

Do the same for `Backup Escrow` and export `backup-escrow.pub.asc`. Losing every private
key makes every backup unreadable, so keep a copy of each one offline (encrypted USB drive
in a safe), never on the servers:

```bash
gpg --armor --export-secret-keys <fingerprint> > backup-admin.secret.asc
```

GnuPG also writes a revocation certificate to `~/.gnupg/openpgp-revocs.d/`: store it with
the copy.

### 2. Production server

```bash
apt install postgresql-client gnupg gzip jq curl rsync openssh-client util-linux

useradd --system --create-home --home-dir /var/lib/pgbackup --shell /bin/bash pgbackup
install -d -o pgbackup -g pgbackup -m 700 /var/backups/postgres /var/log/pgbackup
install -D -o root -g root -m 755 backup.sh /opt/pgbackup/backup.sh
install -d -o root -g pgbackup -m 750 /etc/pgbackup
install -o root -g pgbackup -m 640 backup.conf.example /etc/pgbackup/backup.conf
install -o root -g root -m 644 setup/logrotate.conf /etc/logrotate.d/pgbackup
```

Database role, then its password in `.pgpass`, written with an editor so it stays out of
the shell history:

```bash
sudo -u postgres psql -d boutique -f setup/create_role.sql
sudo -u pgbackup install -m 600 /dev/null /var/lib/pgbackup/.pgpass
sudo -u pgbackup nano /var/lib/pgbackup/.pgpass   # localhost:5432:boutique:backup_ro:PASSWORD
```

GPG: import the public keys, after checking their fingerprints with the admin over another
channel, and create the signing key:

```bash
sudo -u pgbackup gpg --import backup-admin.pub.asc backup-escrow.pub.asc
sudo -u pgbackup gpg --batch --passphrase '' \
  --quick-gen-key "pgbackup signing <pgbackup@prod.example.com>" ed25519 sign never
sudo -u pgbackup gpg --list-keys --with-colons | grep '^fpr'
sudo -u pgbackup gpg --armor --export <signing fingerprint> > pgbackup-signing.pub.asc
```

Put the fingerprints in `/etc/pgbackup/backup.conf` (`GPG_RECIPIENTS`, `GPG_SIGNING_KEY`),
and give `pgbackup-signing.pub.asc` to the storage server and to the admin.

SSH key for the storage server. Check the host key fingerprint against the one shown on the
storage server by `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` before trusting it:

```bash
sudo -u pgbackup ssh-keygen -t ed25519 -N '' -f /var/lib/pgbackup/.ssh/id_ed25519
ssh-keyscan -t ed25519 backup-host > backup-host.key
ssh-keygen -lf backup-host.key
sudo -u pgbackup tee -a /var/lib/pgbackup/.ssh/known_hosts < backup-host.key
```

Test, then schedule. Normal output already goes to `LOG_FILE`; cron mails error output,
which catches errors raised before the script can send an alert (needs a mail server):

```bash
sudo -u pgbackup /opt/pgbackup/backup.sh
sudo crontab -u pgbackup - <<'EOF'
MAILTO=ops@example.com
0 2 * * * /opt/pgbackup/backup.sh > /dev/null
EOF
```

### 3. Storage server

```bash
apt install gnupg rsync curl util-linux

useradd --create-home --shell /bin/bash backupstore
install -d -o backupstore -g backupstore -m 700 /srv/backups/incoming /srv/backups/boutique
install -D -o root -g root -m 755 remote/storage.sh /usr/local/bin/pgbackup-storage
install -d -o root -g backupstore -m 750 /etc/pgbackup
install -o root -g backupstore -m 640 remote/storage.conf.example /etc/pgbackup/storage.conf
sudo -u backupstore gpg --import pgbackup-signing.pub.asc
```

Set `SIGNING_KEY` in `/etc/pgbackup/storage.conf`, add the production key to
`~backupstore/.ssh/authorized_keys` as in `setup/authorized_keys.example`, then:

```bash
sudo crontab -u backupstore - <<'EOF'
MAILTO=ops@example.com
*/15 * * * * /usr/local/bin/pgbackup-storage >> /home/backupstore/storage.log
EOF
```

## Restore

On the admin workstation, preferably in a disposable VM or container. Import the signing
key once with `gpg --import pgbackup-signing.pub.asc`, then fetch the files with your own
access to the storage server (the production key cannot download):

```bash
scp admin@backup-host:/srv/backups/boutique/boutique_DATE.* .

# On a new server only, recreate the roles first, as a superuser
admin/restore.sh <signing fingerprint> boutique_DATE.globals.sql.gz.gpg postgres

admin/restore.sh <signing fingerprint> boutique_DATE.dump.gpg boutique_restore
```

`restore.sh` refuses a file without a valid signature, never writes into an existing
database, and stops at the first error. Objects belong to the restoring user
(`--no-owner`).

A backup that has never been restored is not a backup: restore the latest one regularly,
for example every month, and check its content:

```bash
admin/restore.sh <signing fingerprint> boutique_DATE.dump.gpg restore_test
psql -d restore_test -c "SELECT count(*) FROM clients"
dropdb restore_test
```

## Tested

ShellCheck reports no warnings. A 34-case test run passed on a single machine: the storage
server was simulated over SSH to localhost, and the webhook and healthchecks by a local HTTP
endpoint. It covers:

- Backup, signing, archiving on the storage server, and restore with `restore.sh`
- The escrow key decrypts on its own; the production server cannot decrypt
- Forged backups are rejected at restore; a restore never overwrites a database
- Signed overwrite of an archived file and symlinks in the inbox are rejected, with an alert
- The storage key cannot download or open a shell; `backup_ro` cannot delete data
- Storage server unreachable: alert, local backup kept, missed nights sent once it is back
- Database down, full disk, overlapping run, table locked by a migration: alert, no partial file
- Invalid configuration (missing healthcheck, non-numeric retention) is refused
- Local rotation leaves other databases' files alone; with no new backups for 40 days, the
  storage server keeps the 7 newest and alerts

Not tested: a real second server, a real Discord or healthchecks.io endpoint, large
databases, and the 30-second SSH connection timeout (the test network fails immediately).
