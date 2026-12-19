#!/usr/bin/env bash
#
# Restore a backup on the admin workstation: check the signature, decrypt,
# and restore into a new database. Never restores over an existing database.
#
# Usage: restore.sh <signing_key_fingerprint> <backup_file> <database>
#   <backup_file> ending in .dump.gpg:         restored into the new <database>
#   <backup_file> ending in .globals.sql.gz.gpg: roles, replayed while connected to <database>

set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "Usage: $0 <signing_key_fingerprint> <backup_file> <database>" >&2
  exit 1
fi
signer="$1" backup="$2" database="$3"

if [[ ! "$signer" =~ ^[0-9A-F]{40}$ ]]; then
  echo "Expected a 40-character uppercase fingerprint, got: $signer" >&2
  exit 1
fi

# Anyone can encrypt a file to the admin public key, so only a valid signature
# from the production server's key proves the file was not forged.
status="$(gpg --batch --status-fd 1 --verify "$backup.sig" "$backup" 2> /dev/null || true)"
if ! awk -v signer="$signer" '$2 == "VALIDSIG" && ($3 == signer || $NF == signer) { ok = 1 } END { exit !ok }' <<< "$status"; then
  echo "Signature check failed: $backup is not signed by $signer" >&2
  exit 1
fi
echo "Signature OK"

case "$backup" in
  *.dump.gpg)
    # createdb fails if the database exists: a restore never overwrites data.
    createdb "$database"
    # --no-owner: objects belong to the restoring user, who does not need to be a superuser.
    gpg --batch --quiet --decrypt "$backup" \
      | pg_restore --exit-on-error --single-transaction --no-owner -d "$database"
    ;;
  *.globals.sql.gz.gpg)
    # Plain SQL replayed by psql: stop at the first error instead of reporting success.
    gpg --batch --quiet --decrypt "$backup" \
      | gunzip \
      | psql -X -v ON_ERROR_STOP=1 --single-transaction -d "$database"
    ;;
  *)
    echo "Unknown backup type: $backup" >&2
    exit 1
    ;;
esac
echo "Restore completed into '$database'"
