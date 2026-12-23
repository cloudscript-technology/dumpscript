#!/bin/bash
# Run with bash tests/retention.sh. Only rclone and the clock are stubbed.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

export STORAGE_BACKEND=s3 S3_BUCKET=test S3_PREFIX=db PERIODICITY=daily RETENTION_DAYS=7
export DELETIONS="$tmp/deletions"
date() {
    if [ "$1" = "+%s" ]; then
        echo 1798027200  # 2026-12-23 12:00 UTC
    else
        command date "$@"
    fi
}
rclone() {
    case "$1" in
        lsjson) cat "$LISTING" ;;
        deletefile) echo "$2" >> "$DELETIONS" ;;
        *) return 1 ;;
    esac
}
export -f date rclone

check_retention() {
    : > "$DELETIONS"
    LISTING="$tmp/list.json" RETENTION_MIN_KEEP="$1" bash docker/scripts/remove_old_backups.sh
    diff -u "$tmp/expected" "$DELETIONS"
}

# Only one backup is within the age window. Keep Dec 10 as well, even though
# it is the largest object and appears first in the listing.
cat > "$tmp/list.json" <<'JSON'
[
  {"ModTime":"2026-12-10T00:00:00Z","Size":900,"IsDir":false,"Path":"2026/12/10/dump_20261210_000000.sql.gz"},
  {"ModTime":"2026-12-09T00:00:00Z","Size":500,"IsDir":false,"Path":"2026/12/09/dump_20261209_000000.sql.gz"},
  {"ModTime":"2026-12-23T00:00:00Z","Size":100,"IsDir":false,"Path":"2026/12/23/dump_20261223_000000.sql.gz"},
  {"ModTime":"2026-12-23T00:00:00Z","Size":80,"IsDir":false,"Path":"2026/12/23/dump_20261223_000000.sql.gz.sha256"}
]
JSON
cat > "$tmp/expected" <<'EOF'
:s3:test/db/daily/2026/12/09/dump_20261209_000000.sql.gz
:s3:test/db/daily/2026/12/09/dump_20261209_000000.sql.gz.sha256
EOF
check_retention 2

# All backups expired. The default minimum protects the later dump on the same day.
cat > "$tmp/list.json" <<'JSON'
[
  {"ModTime":"2026-12-01T10:00:00Z","Size":100,"IsDir":false,"Path":"2026/12/01/dump_20261201_100000.tar.zst"},
  {"ModTime":"2026-12-01T11:00:00Z","Size":900,"IsDir":false,"Path":"2026/12/01/dump_20261201_110000.tar.zst"}
]
JSON
cat > "$tmp/expected" <<'EOF'
:s3:test/db/daily/2026/12/01/dump_20261201_100000.tar.zst
:s3:test/db/daily/2026/12/01/dump_20261201_100000.tar.zst.sha256
EOF
check_retention ""
