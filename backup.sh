#!/usr/bin/env bash
#
# Back up a PostgreSQL database: encrypted dump, off-site copy, local rotation.
# Reports every run to a monitoring endpoint and alerts on failure.
#
# Usage: backup.sh [config_file]   (default: /etc/pgbackup/backup.conf)

set -euo pipefail
# Backups contain customer data: files must be readable by their owner only.
umask 077

if [[ $EUID -eq 0 ]]; then
  echo "Refusing to run as root, use the dedicated backup user." >&2
  exit 1
fi

CONFIG_FILE="${1:-/etc/pgbackup/backup.conf}"
# shellcheck source=backup.conf.example
source "$CONFIG_FILE"

# Fail fast on a broken config, before anything is written. No alert can be sent
# yet (the log file may be unset): the healthcheck reports the missing run instead.
for var in DB_HOST DB_PORT DB_NAME DB_USER BACKUP_DIR RETENTION_DAYS LOG_FILE GPG_RECIPIENT; do
  if [[ -z "${!var:-}" ]]; then
    echo "Missing $var in $CONFIG_FILE" >&2
    exit 1
  fi
done
REMOTE_DEST="${REMOTE_DEST:-}"
WEBHOOK_URL="${WEBHOOK_URL:-}"
HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"

readonly DATE="$(date +%Y-%m-%d_%H-%M-%S)"
readonly BACKUP_FILE="$BACKUP_DIR/${DB_NAME}_${DATE}.sql.gz.gpg"
failed_line="unknown"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2" | tee -a "$LOG_FILE"
}

# Arguments:
#   $1: failure reason
notify_failure() {
  local message="Backup of '$DB_NAME' failed on $(hostname): $1"
  log "ERROR" "$message"
  if [[ -n "$WEBHOOK_URL" ]]; then
    # jq escapes quotes and newlines, string interpolation would produce invalid JSON.
    local payload
    payload="$(jq -n --arg msg "$message" '{content: $msg, text: $msg}')"
    curl -fsS -m 10 --retry 3 -H "Content-Type: application/json" \
      -d "$payload" "$WEBHOOK_URL" > /dev/null || log "ERROR" "Could not send webhook alert"
  fi
  if [[ -n "$HEALTHCHECK_URL" ]]; then
    curl -fsS -m 10 --retry 3 --data-raw "$message" "$HEALTHCHECK_URL/fail" > /dev/null \
      || log "ERROR" "Could not reach healthcheck"
  fi
}

# An EXIT trap, not just ERR: errors raised by set -u do not trigger ERR.
on_exit() {
  local exit_code=$?
  if (( exit_code != 0 )); then
    notify_failure "line $failed_line (exit code $exit_code)"
    # A partial dump looks valid at a glance but cannot be restored.
    rm -f "$BACKUP_FILE"
  fi
}
trap 'failed_line=$LINENO' ERR
trap on_exit EXIT

log "INFO" "Starting backup of '$DB_NAME'"

# Encrypted with the admin's public key: this server can create backups but never read them.
# -w: never prompt for a password, read it from ~/.pgpass (cron has no terminal).
# awk fails the pipeline if the footer pg_dump writes last is missing (truncated dump).
pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -w "$DB_NAME" \
  | awk '{ print } /^-- PostgreSQL database dump complete$/ { complete = 1 } END { exit !complete }' \
  | gzip \
  | gpg --batch --yes --trust-model always --recipient "$GPG_RECIPIENT" \
      --output "$BACKUP_FILE" --encrypt

# Make sure the file is actually encrypted, not plaintext. gpg exits non-zero here
# because this server has no private key to decrypt with, which is expected.
packets="$(gpg --batch --list-packets "$BACKUP_FILE" 2>/dev/null || true)"
grep -q "^:pubkey enc packet" <<< "$packets"
log "INFO" "Backup verified: $BACKUP_FILE ($(du -h "$BACKUP_FILE" | cut -f1))"

if [[ -n "$REMOTE_DEST" ]]; then
  # BatchMode fails fast instead of hanging on a password prompt under cron.
  rsync -a --ignore-existing -e "ssh -o BatchMode=yes" "$BACKUP_FILE" "$REMOTE_DEST"
  log "INFO" "Copied to $REMOTE_DEST"
fi

deleted="$(find "$BACKUP_DIR" -name "${DB_NAME}_*.sql.gz.gpg" -mtime +"$RETENTION_DAYS" -print -delete | wc -l)"
log "INFO" "Removed $deleted local backup(s) older than $RETENTION_DAYS days"

if [[ -n "$HEALTHCHECK_URL" ]]; then
  curl -fsS -m 10 --retry 3 "$HEALTHCHECK_URL" > /dev/null || log "ERROR" "Could not reach healthcheck"
fi
log "INFO" "Backup completed"
