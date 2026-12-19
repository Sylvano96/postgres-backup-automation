# PostgreSQL automated backup

Bash script that backs up a PostgreSQL database every night: encrypted dump,
off-site copy, retention on both servers, alerts on failure and a dead man's switch.

## How it works

```
cron 02:00 (user pgbackup)
  └─> backup.sh
        1. pg_dump | awk | gzip | gpg  → encrypted dump, fails if truncated
        2. rsync over SSH              → write-only copy on the storage server
        3. find -mtime -delete         → local retention (7 days)
        4. curl healthcheck            → "I ran" signal; silence triggers an alert
        on any failure                 → Discord/Slack alert, partial file removed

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
createdb boutique_restore
gpg --decrypt boutique_DATE.sql.gz.gpg | gunzip | psql -d boutique_restore
```

Test a restore regularly: a backup that has never been restored is not a backup.

## Tested

- Backup, encryption, off-site copy and restore from the remote copy: data identical
- Another local user cannot read the dumps; the production server cannot decrypt them
- The `backup_ro` role cannot `DELETE`, `DROP TABLE` or `DROP DATABASE`
- The storage key cannot download, delete or open a shell
- Local (7 days) and remote (30 days) rotation
- Failures (database down, storage unreachable, quotes in the message): alert sent with valid JSON, healthcheck failure reported, no partial file left
- Missing config variable: clear error, nothing written
- Run as root: refused
- Scheduled run through cron as `pgbackup`
