# PostgreSQL automated backup

Bash script that backs up a PostgreSQL database and its roles every night: encrypted
dumps, off-site copy, retention on both servers, alerts on failure and a dead man's switch.

## How it works

```
cron 02:00 (user pgbackup)
  └─> backup.sh
        0. flock                       → refuses to run if the previous backup is still running
        1. pg_dump | awk | gzip | gpg  → encrypted database dump, fails if truncated
           pg_dumpall --globals-only   → encrypted roles dump (pg_dump does not include them)
        2. rsync over SSH              → write-only copy on the storage server
        3. find -mtime -delete         → local retention (7 days)
        4. curl healthcheck            → "I ran" signal; silence triggers an alert
        on any failure                 → Discord/Slack alert; partial dumps removed,
                                         verified dumps kept if a later step fails

cron 04:30 on the storage server (user backupstore)
  └─> remote/rotate.sh                 → remote retention (30 days)
```

## Security

| Threat | Mitigation |
|---|---|
| Another local user reads the dumps | Dedicated `pgbackup` user, `umask 077`, directories in mode 700 |
| Backup credentials leak | `backup_ro` role is read-only (`pg_read_all_data`): it cannot modify or drop data |
| Stolen disk or storage server | Dumps encrypted with GPG. The production server holds only the public key and cannot decrypt them |
| Production server compromised | Its SSH key is restricted with `rrsync -wo -no-del`: upload only, no download, no deletion, no shell |
| Secrets pushed to Git | Real config in `/etc/pgbackup/`, ignored by Git. Only `backup.conf.example` is committed |
| Script modified by the backup user | Script owned by root, config readable but not writable by `pgbackup`. The script refuses to run as root |
| Silent failure (server down, cron stopped) | Dead man's switch via `HEALTHCHECK_URL` |

**Known limit:** the write-only key cannot delete files, but it could overwrite one with the
same name. For full ransomware protection, use immutable storage (e.g. S3 Object Lock).

## Files

| File | Purpose |
|---|---|
| `backup.sh` | Backup script, deployed to `/opt/pgbackup/` |
| `backup.conf.example` | Configuration template for `/etc/pgbackup/backup.conf` |
| `remote/rotate.sh` | Retention on the storage server |
| `setup/create_role.sql` | Read-only PostgreSQL role |
| `setup/authorized_keys.example` | SSH restriction on the storage server |
| `setup/demo_db.sql` | Demo data for testing |

## Setup

Requirements on the production server:

```bash
apt install postgresql-client gnupg gzip jq curl rsync openssh-client util-linux
```

On the admin workstation, create the encryption key pair and keep the private key there:

```bash
gpg --quick-gen-key "Backup Admin <backup-admin@example.com>" ed25519 sign never
gpg --quick-add-key <fingerprint> cv25519 encr never
gpg --armor --export backup-admin@example.com > backup-admin.pub.asc
```

On the production server:

```bash
useradd --system --create-home --home-dir /var/lib/pgbackup --shell /bin/bash pgbackup
install -d -o pgbackup -g pgbackup -m 700 /var/backups/postgres /var/log/pgbackup
install -o root -g root -m 755 backup.sh /opt/pgbackup/backup.sh
install -d -o root -g pgbackup -m 750 /etc/pgbackup
install -o root -g pgbackup -m 640 backup.conf.example /etc/pgbackup/backup.conf   # then edit it

sudo -u postgres psql -f setup/create_role.sql
sudo -u pgbackup sh -c 'echo "localhost:5432:boutique:backup_ro:PASSWORD" > ~/.pgpass && chmod 600 ~/.pgpass'
sudo -u pgbackup gpg --import backup-admin.pub.asc
sudo -u pgbackup ssh-keygen -t ed25519 -N ''     # add the public key on the storage server
sudo -u pgbackup ssh-keyscan backup-host >> ~pgbackup/.ssh/known_hosts

sudo -u pgbackup /opt/pgbackup/backup.sh         # test manually first
echo "0 2 * * * /opt/pgbackup/backup.sh >> /var/log/pgbackup/cron.log 2>&1" | sudo crontab -u pgbackup -
```

On the storage server, restrict the key as in `setup/authorized_keys.example` and schedule
`remote/rotate.sh /srv/backups/boutique 30` in the `backupstore` crontab.

## Restore

On the admin workstation, which holds the private key:

```bash
# On a new server, recreate the roles first. Passwords are not included
# (only a superuser can read them): set them again with ALTER ROLE ... PASSWORD.
gpg --decrypt boutique_DATE.globals.sql.gz.gpg | gunzip | psql -d postgres

createdb boutique_restore
gpg --decrypt boutique_DATE.sql.gz.gpg | gunzip | psql -d boutique_restore
```

Test a restore regularly: a backup that has never been restored is not a backup.

## Tested

ShellCheck reports no warnings. Manual test run on a single machine (storage server
simulated over SSH to localhost, webhook and healthcheck simulated by a local endpoint):

- Backup, encryption, off-site copy and restore from the remote copy: data identical
- Roles dump contains the database roles
- Another local user cannot read the dumps; the production server cannot decrypt them
- The `backup_ro` role cannot `DELETE`, `DROP TABLE` or `DROP DATABASE`
- The storage key cannot download, delete or open a shell
- Local (7 days) and remote (30 days) rotation; `rotate.sh` rejects invalid arguments
- Database down: alert sent with valid JSON, healthcheck failure reported, no partial file left
- Storage server unreachable: alert sent, verified local backup kept
- Overlapping run: refused with an alert
- Quotes in the alert message: valid JSON
- Missing config variable: clear error, nothing written
- Run as root: refused
- Scheduled run through cron as `pgbackup`
