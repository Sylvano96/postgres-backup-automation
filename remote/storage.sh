#!/usr/bin/env bash
#
# Run on the storage server, every 15 minutes from cron.
#
# The production key can only write to INCOMING_DIR, and could overwrite
# files there. Each signed upload is moved to ARCHIVE_DIR, out of that key's
# reach, so a compromised production server cannot alter archived backups.
# Retention is enforced here, always keeping the newest backups.
#
# Usage: storage.sh [config_file]   (default: /etc/pgbackup/storage.conf)

set -Eeuo pipefail
umask 077

CONFIG_FILE="${1:-/etc/pgbackup/storage.conf}"
# shellcheck source-path=SCRIPTDIR source=storage.conf.example
source "$CONFIG_FILE"

for var in INCOMING_DIR ARCHIVE_DIR SIGNING_KEY RETENTION_DAYS KEEP_LAST MAX_AGE_HOURS; do
  if [[ -z "${!var:-}" ]]; then
    echo "Missing $var in $CONFIG_FILE" >&2
    exit 1
  fi
done
for var in RETENTION_DAYS KEEP_LAST MAX_AGE_HOURS; do
  if [[ ! "${!var}" =~ ^[0-9]+$ ]]; then
    echo "$var must be a number: ${!var}" >&2
    exit 1
  fi
done
HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"

readonly NAME_PATTERN='^[A-Za-z0-9_-]+_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.(dump|globals\.sql\.gz)\.gpg$'
problems=()

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2"
}

# Arguments:
#   $1: file whose detached signature ($1.sig) must come from SIGNING_KEY
has_valid_signature() {
  local status
  status="$(gpg --batch --status-fd 1 --verify "$1.sig" "$1" 2> /dev/null || true)"
  awk -v signer="$SIGNING_KEY" '$2 == "VALIDSIG" && ($3 == signer || $NF == signer) { ok = 1 } END { exit !ok }' <<< "$status"
}

report() {
  [[ -n "$HEALTHCHECK_URL" ]] || return 0
  local url="$HEALTHCHECK_URL"
  if (( ${#problems[@]} )); then
    url="$url/fail"
  fi
  # URL passed on stdin: command-line arguments are visible to every local user.
  curl -fsS -m 10 --retry 3 --data-raw "${problems[*]:-ok}" -K - <<< "url = \"$url\"" > /dev/null \
    || log "ERROR" "Could not reach healthcheck"
}

on_exit() {
  local exit_code=$?
  set +e
  if (( exit_code != 0 )); then
    problems+=("storage.sh failed with exit code $exit_code")
  fi
  local problem
  for problem in "${problems[@]}"; do
    log "WARN" "$problem"
  done
  report
}
trap on_exit EXIT

exec 9> "$ARCHIVE_DIR/.storage.lock"
if ! flock -n 9; then
  problems+=("previous run still running")
  exit 1
fi

# 1. Archive signed uploads.
while IFS= read -r -d '' file; do
  name="$(basename "$file")"
  # Symlinks could point into the archive: they are handled with the other unexpected entries below.
  if [[ -L "$file" || ! -f "$file" || ! "$name" =~ $NAME_PATTERN ]]; then
    continue
  fi
  if [[ ! -e "$file.sig" ]]; then
    # rsync sends the signature right after the file; give it time to arrive.
    if [[ -n "$(find "$file" -maxdepth 0 -mmin +60)" ]]; then
      problems+=("rejected $name: no signature")
      rm -f "$file"
    fi
    continue
  fi
  if [[ -L "$file.sig" ]] || ! has_valid_signature "$file"; then
    problems+=("rejected $name: invalid signature")
    rm -f "$file" "$file.sig"
    continue
  fi
  if [[ -e "$ARCHIVE_DIR/$name" ]]; then
    # An archived backup is never replaced: this is an attempt to overwrite it.
    problems+=("rejected $name: already archived")
    rm -f "$file" "$file.sig"
    continue
  fi
  mv -n "$file.sig" "$ARCHIVE_DIR/$name.sig"
  mv -n "$file" "$ARCHIVE_DIR/$name"
  # Retention uses the arrival time, not a timestamp chosen by the sender.
  touch "$ARCHIVE_DIR/$name" "$ARCHIVE_DIR/$name.sig"
  log "INFO" "Archived $name"
done < <(find "$INCOMING_DIR" -maxdepth 1 -name '*.gpg' -print0)

# Everything else left in the inbox: symlinks, unexpected names, signatures
# without their file, rsync temp files of interrupted transfers.
while IFS= read -r -d '' file; do
  if [[ -L "$file" || -n "$(find "$file" -maxdepth 0 -mmin +1440)" ]]; then
    problems+=("removed unexpected $(basename "$file") from the inbox")
    rm -rf "$file"
  fi
done < <(find "$INCOMING_DIR" -mindepth 1 -maxdepth 1 -print0)

# 2. Retention: delete backups older than RETENTION_DAYS, but always keep the
# KEEP_LAST newest, so nothing is deleted if new backups stop arriving.
mapfile -t dumps < <(find "$ARCHIVE_DIR" -maxdepth 1 -name '*.dump.gpg' -printf '%T@ %f\n' | sort -rn | cut -d' ' -f2)
for (( i = KEEP_LAST; i < ${#dumps[@]}; i++ )); do
  dump="$ARCHIVE_DIR/${dumps[i]}"
  if [[ -n "$(find "$dump" -maxdepth 0 -mtime +"$RETENTION_DAYS")" ]]; then
    prefix="${dump%.dump.gpg}"
    rm -f "$dump" "$dump.sig" "$prefix.globals.sql.gz.gpg" "$prefix.globals.sql.gz.gpg.sig"
    log "INFO" "Deleted $(basename "$prefix"), older than $RETENTION_DAYS days"
  fi
done

# 3. Independent check: alert if no backup arrived recently, even when the
# production server's own monitoring is broken.
if [[ -z "$(find "$ARCHIVE_DIR" -maxdepth 1 -name '*.dump.gpg' -mmin -$(( MAX_AGE_HOURS * 60 )))" ]]; then
  problems+=("no backup received in the last $MAX_AGE_HOURS hours")
fi
