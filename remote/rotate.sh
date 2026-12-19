#!/usr/bin/env bash
#
# Run on the storage server. The production server cannot delete remote
# backups (write-only key), so retention is enforced here.
#
# Usage: rotate.sh <backup_dir> <retention_days>

set -euo pipefail

find "$1" -name "*.sql.gz.gpg" -mtime +"$2" -print -delete
