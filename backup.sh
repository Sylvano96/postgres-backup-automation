#!/usr/bin/env bash
#
# Back up a PostgreSQL database and its roles: encrypted and signed dumps, off-site copy,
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
# HEALTHCHECK_URL is required: without it, a run that never starts (cron
# stopped, server down, broken config) alerts nobody.
for var in DB_HOST DB_PORT DB_NAME DB_USER BACKUP_DIR RETENTION_DAYS LOG_FILE \
    GPG_RECIPIENTS GPG_SIGNING_KEY HEALTHCHECK_URL; do
  if [[ -z "${!var:-}" ]]; then
    echo "Missing $var in $CONFIG_FILE" >&2
    exit 1
  fi
done
REMOTE_DEST="${REMOTE_DEST:-}"
WEBHOOK_URL="${WEBHOOK_URL:-}"
if [[ ! "$RETENTION_DAYS" =~ ^[0-9]+$ ]]; then
  echo "RETENTION_DAYS must be a number of days: $RETENTION_DAYS" >&2
  exit 1
fi
# A hung connection or lock wait would otherwise hold the lock until the next night.
LOCK_WAIT_TIMEOUT="${LOCK_WAIT_TIMEOUT:-5min}"
DUMP_TIMEOUT="${DUMP_TIMEOUT:-6h}"
read -ra recipient_fprs <<< "$GPG_RECIPIENTS"

DATE="$(date +%Y-%m-%d_%H-%M-%S)"
readonly DATE
readonly DB_FILE="$BACKUP_DIR/${DB_NAME}_${DATE}.dump.gpg"
readonly GLOBALS_FILE="$BACKUP_DIR/${DB_NAME}_${DATE}.globals.sql.gz.gpg"
# Includes the date, so a database named "shop" never matches "shop_archive" files
# when several configurations share BACKUP_DIR.
readonly FILE_GLOB="${DB_NAME}_[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*"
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

# The URL goes through stdin: command-line arguments are visible to every
# local user in the process list, and these URLs work as secrets.
# Arguments:
#   $1: URL
#   $@: extra curl options
curl_secret() {
  local url="$1"
  shift
  curl -fsS -m 10 --retry 3 "$@" -K - <<< "url = \"$url\"" > /dev/null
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
    curl_secret "$WEBHOOK_URL" -H "Content-Type: application/json" -d "$payload" \
      || log "ERROR" "Could not send webhook alert"
  fi
  curl_secret "$HEALTHCHECK_URL/fail" --data-raw "$message" || log "ERROR" "Could not reach healthcheck"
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
    local file
    for file in "$DB_FILE" "$GLOBALS_FILE"; do
      rm -f "$file" "$file.sig" "$file.part" "$file.sig.part"
    done
  fi
  notify_failure "${failure_reason:-line $failed_line (exit code $exit_code)}"
  if (( dumps_verified )); then
    log "INFO" "Local backup kept: $DB_FILE"
  fi
}
trap 'failed_line=$LINENO' ERR
trap on_exit EXIT

# Encrypts stdin, signs the result, and renames both only once verified:
# a crash mid-write (SIGKILL, reboot) must not leave a truncated file that
# looks like a valid backup.
# Arguments:
#   $1: output file
encrypt_and_sign() {
  local output="$1" fpr keyid packets
  local -a recipients=()
  for fpr in "${recipient_fprs[@]}"; do
    recipients+=(--recipient "$fpr")
  done
  # Public keys only: this server can create backups but never read them.
  gpg --batch --yes --trust-model always "${recipients[@]}" --output "$output.part" --encrypt

  # The file must be encrypted to each expected key: not plaintext, not a substituted key.
  # gpg exits non-zero here because this server has no private key, which is expected.
  packets="$(gpg --batch --list-packets "$output.part" 2>/dev/null || true)"
  for fpr in "${recipient_fprs[@]}"; do
    keyid="$(gpg --batch --with-colons --list-keys "$fpr" | awk -F: '$1 == "sub" && $12 ~ /e/ { print $5; exit }')"
    grep -q "^:pubkey enc packet: .* keyid $keyid" <<< "$packets"
  done

  # Anyone can encrypt to a public key: the signature lets the storage server
  # and the admin reject files this server did not produce.
  gpg --batch --yes --local-user "$GPG_SIGNING_KEY" --output "$output.sig.part" --detach-sign "$output.part"
  mv "$output.part" "$output"
  mv "$output.sig.part" "$output.sig"
}

# Passes stdin through and fails if the footer the dump tool writes at the
# very end is missing, which means the dump was cut short.
# Arguments:
#   $1: footer line
require_footer() {
  awk -v footer="$1" '{ print } $0 == footer { found = NR } END { exit !(found && NR - found <= 5) }'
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
# Lets the healthcheck measure the duration and flag runs that never finish.
curl_secret "$HEALTHCHECK_URL/start" || log "ERROR" "Could not reach healthcheck"

# -Fc: compressed, and restored with pg_restore, which unlike psql runs no
# client-side commands. A failed or interrupted pg_dump fails the pipeline.
# -w: never prompt for a password, read it from ~/.pgpass (cron has no terminal).
# --lock-wait-timeout: give up instead of queueing behind a migration, which
# would block the application's queries behind the dump.
timeout "$DUMP_TIMEOUT" pg_dump -Fc --lock-wait-timeout="$LOCK_WAIT_TIMEOUT" \
    -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -w "$DB_NAME" \
  | encrypt_and_sign "$DB_FILE"

# pg_dump does not include roles, needed to restore on a new server.
# --no-role-passwords: password hashes are only readable by a superuser.
timeout "$DUMP_TIMEOUT" pg_dumpall -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -l "$DB_NAME" -w \
    --globals-only --no-role-passwords \
  | require_footer "-- PostgreSQL database cluster dump complete" \
  | gzip \
  | encrypt_and_sign "$GLOBALS_FILE"

dumps_verified=1
log "INFO" "Backup verified: $DB_FILE ($(du -h "$DB_FILE" | cut -f1)) + roles"

# Names of the files the storage server already received.
readonly SENT_LIST="$BACKUP_DIR/.sent"
touch "$SENT_LIST"

is_sent() {
  [[ -z "$REMOTE_DEST" ]] || grep -qxF "$1" "$SENT_LIST"
}

offsite_failed=0
if [[ -n "$REMOTE_DEST" ]]; then
  # Includes the backups of earlier nights the storage server could not receive.
  pending=()
  while IFS= read -r -d '' file; do
    if ! is_sent "$(basename "$file")"; then
      pending+=("$(basename "$file")")
    fi
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "$FILE_GLOB.gpg" -o -name "$FILE_GLOB.gpg.sig" \) -print0)
  # BatchMode fails fast instead of hanging on a password prompt under cron;
  # the other options and --timeout abort a stalled connection.
  if (( ${#pending[@]} == 0 )); then
    log "INFO" "Nothing to send"
  elif printf '%s\n' "${pending[@]}" \
      | rsync -a --ignore-existing --timeout=300 --files-from=- \
          -e "ssh -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=4" \
          "$BACKUP_DIR/" "$REMOTE_DEST"; then
    printf '%s\n' "${pending[@]}" >> "$SENT_LIST"
    log "INFO" "Copied ${#pending[@]} file(s) to $REMOTE_DEST"
  else
    # Keep going: local rotation must still run, or a long outage fills the disk.
    offsite_failed=1
    failure_reason="off-site copy failed, ${#pending[@]} file(s) waiting to be sent"
  fi
fi

# Only files the storage server received can be deleted: otherwise an outage
# longer than the retention period would lose the backups it missed.
deleted=0
while IFS= read -r -d '' file; do
  if is_sent "$(basename "$file")"; then
    rm -f "$file"
    deleted=$(( deleted + 1 ))
  fi
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "$FILE_GLOB.gpg" -o -name "$FILE_GLOB.gpg.sig" \) \
  -mtime +"$RETENTION_DAYS" -print0)
log "INFO" "Removed $deleted local file(s) older than $RETENTION_DAYS days"
# Leftovers of runs killed before their EXIT trap could clean up.
find "$BACKUP_DIR" -maxdepth 1 -type f -name "$FILE_GLOB.part" -mmin +1440 -delete
# Forget files that no longer exist, so the list does not grow forever.
if [[ -n "$REMOTE_DEST" ]]; then
  while IFS= read -r name; do
    [[ ! -e "$BACKUP_DIR/$name" ]] || echo "$name"
  done < "$SENT_LIST" > "$SENT_LIST.new"
  mv "$SENT_LIST.new" "$SENT_LIST"
fi

if (( offsite_failed )); then
  exit 1
fi

curl_secret "$HEALTHCHECK_URL" || log "ERROR" "Could not reach healthcheck"
log "INFO" "Backup completed"
