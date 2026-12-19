#!/usr/bin/env bash
#
# Run on the storage server. The production server cannot delete remote
# backups (write-only key), so retention is enforced here.
#
# Usage: rotate.sh <backup_dir> <retention_days>

set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <backup_dir> <retention_days>" >&2
  exit 1
fi
if [[ ! -d "$1" ]]; then
  echo "Not a directory: $1" >&2
  exit 1
fi
if [[ ! "$2" =~ ^[0-9]+$ ]]; then
  echo "Retention must be a number of days: $2" >&2
  exit 1
fi

find "$1" -name "*.sql.gz.gpg" -mtime +"$2" -print -delete
