#!/usr/bin/env bash
#
# Back up a PostgreSQL database and its roles: encrypted dumps, off-site copy,
# local rotation. Reports every run to a monitoring endpoint and alerts on failure.
#
# Usage: backup.sh [config_file]   (default: /etc/pgbackup/backup.conf)

# -E: functions inherit the ERR trap, so failures inside them report their line.
set -Eeuo pipefail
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

DATE="$(date +%Y-%m-%d_%H-%M-%S)"
readonly DATE
readonly DB_FILE="$BACKUP_DIR/${DB_NAME}_${DATE}.sql.gz.gpg"
readonly GLOBALS_FILE="$BACKUP_DIR/${DB_NAME}_${DATE}.globals.sql.gz.gpg"
failed_line="unknown"
failure_reason=""
dumps_verified=0

# Never fatal: a full disk must not prevent the alert from being sent.
log() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2"
  echo "$line"
  echo "$line" >> "$LOG_FILE" 2> /dev/null || true
}

# Arguments:
#   $1: failure reason
notify_failure() {
  local message
  message="Backup of '$DB_NAME' failed on $(hostname): $1"
  log "ERROR" "$message"
  if [[ -n "$WEBHOOK_URL" ]]; then
    local payload
    # jq escapes quotes and newlines, string interpolation would produce invalid JSON.
    payload="$(jq -n --arg msg "$message" '{content: $msg, text: $msg}' 2> /dev/null)" \
      || payload='{"content": "Backup failed, see the server logs", "text": "Backup failed, see the server logs"}'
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
  if (( exit_code == 0 )); then
    return
  fi
  # Every remaining step must run, even if one of them fails.
  set +e
  # Clean up before alerting: on a full disk, removing the partial dump frees space.
  if (( ! dumps_verified )); then
    # A partial dump looks valid at a glance but cannot be restored.
    rm -f "$DB_FILE" "$GLOBALS_FILE" "$DB_FILE.part" "$GLOBALS_FILE.part"
  fi
  notify_failure "${failure_reason:-line $failed_line (exit code $exit_code)}"
  if (( dumps_verified )); then
    log "INFO" "Local backup kept: $DB_FILE"
  fi
}
trap 'failed_line=$LINENO' ERR
trap on_exit EXIT

# Writes to a temporary name and renames only once verified: a crash mid-write
# (SIGKILL, reboot) must not leave a truncated file that looks like a valid backup.
# Arguments:
#   $1: line the dump tool writes at the very end, its absence means the dump was cut short
#   $2: output file
#   $@: dump command
dump_encrypted() {
  local footer="$1" output="$2"
  shift 2
  # Encrypted with the admin's public key: this server can create backups but never read them.
  # The footer must be among the last lines, a table row with the same text must not count.
  "$@" \
    | awk -v footer="$footer" '{ print } $0 == footer { found = NR } END { exit !(found && NR - found <= 5) }' \
    | gzip \
    | gpg --batch --yes --trust-model always --recipient "$GPG_RECIPIENT" \
        --output "$output.part" --encrypt

  # Make sure the file is actually encrypted, not plaintext. gpg exits non-zero here
  # because this server has no private key to decrypt with, which is expected.
  local packets
  packets="$(gpg --batch --list-packets "$output.part" 2>/dev/null || true)"
  grep -q "^:pubkey enc packet" <<< "$packets"
  mv "$output.part" "$output"
}

mkdir -p "$(dirname "$LOG_FILE")"
# Two overlapping runs would compete for disk and I/O; a still-running backup
# at the next schedule also means something is stuck.
exec 9> "$BACKUP_DIR/.backup.lock"
if ! flock -n 9; then
  failure_reason="previous backup still running"
  exit 1
fi

log "INFO" "Starting backup of '$DB_NAME'"

# -w: never prompt for a password, read it from ~/.pgpass (cron has no terminal).
dump_encrypted "-- PostgreSQL database dump complete" "$DB_FILE" \
  pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -w "$DB_NAME"

# pg_dump does not include roles, needed to restore on a new server.
# --no-role-passwords: password hashes are only readable by a superuser.
dump_encrypted "-- PostgreSQL database cluster dump complete" "$GLOBALS_FILE" \
  pg_dumpall -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -l "$DB_NAME" -w \
    --globals-only --no-role-passwords

dumps_verified=1
log "INFO" "Backup verified: $DB_FILE ($(du -h "$DB_FILE" | cut -f1)) + roles"

if [[ -n "$REMOTE_DEST" ]]; then
  # BatchMode fails fast instead of hanging on a password prompt under cron.
  rsync -a --ignore-existing -e "ssh -o BatchMode=yes" "$DB_FILE" "$GLOBALS_FILE" "$REMOTE_DEST"
  log "INFO" "Copied to $REMOTE_DEST"
fi

deleted="$(find "$BACKUP_DIR" -name "${DB_NAME}_*.sql.gz.gpg" -mtime +"$RETENTION_DAYS" -print -delete | wc -l)"
log "INFO" "Removed $deleted local file(s) older than $RETENTION_DAYS days"
# Leftovers of runs killed before their EXIT trap could clean up.
find "$BACKUP_DIR" -name "${DB_NAME}_*.part" -mmin +1440 -delete

if [[ -n "$HEALTHCHECK_URL" ]]; then
  curl -fsS -m 10 --retry 3 "$HEALTHCHECK_URL" > /dev/null || log "ERROR" "Could not reach healthcheck"
fi
log "INFO" "Backup completed"
