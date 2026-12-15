#!/bin/bash
set -e

# Entrypoint for the dump container
# Selects the database client (installed at build time) and executes the dump

# Function to notify failures in Slack
notify_failure() {
    local error_msg="$1"
    local context="$2"
    if [ -f "/usr/local/bin/notify_slack.sh" ]; then
        /usr/local/bin/notify_slack.sh failure "$error_msg" "$context" || true
        export NOTIFICATION_SENT=true
    fi
}

# Trap to capture unhandled failures
cleanup_on_failure() {
    local exit_code=$?
    if [ $exit_code -ne 0 ] && [ "$NOTIFICATION_SENT" != "true" ]; then
        notify_failure "Dump process failed with exit code $exit_code" "Unexpected error during dump execution"
    fi
    exit $exit_code
}
trap cleanup_on_failure EXIT

echo "=== DumpScript Container Starting ==="
echo "DB_TYPE: $DB_TYPE"
echo "[DEBUG] Current working directory: $(pwd)"
echo "[DEBUG] Workdir /dumpscript exists: $([ -d /dumpscript ] && echo 'YES' || echo 'NO')"
echo "[DEBUG] Workdir /dumpscript permissions: $(ls -ld /dumpscript 2>/dev/null || echo 'Directory not accessible')"

# Check if we're already in the correct directory
if [ "$(pwd)" != "/dumpscript" ]; then
    echo "[DEBUG] Not in /dumpscript directory, changing to /dumpscript..."
    cd /dumpscript
    echo "[DEBUG] New working directory: $(pwd)"
else
    echo "[DEBUG] Already in /dumpscript directory, no need to change"
fi
echo "[DEBUG] DB_TYPE: $DB_TYPE"
if [ "$DB_TYPE" = "postgresql" ]; then
  echo "[DEBUG] POSTGRES_VERSION: ${POSTGRES_VERSION:-16}"
elif [ "$DB_TYPE" = "mysql" ]; then
  echo "[DEBUG] MYSQL_VERSION: ${MYSQL_VERSION:-8.0}"
elif [ "$DB_TYPE" = "mariadb" ]; then
  echo "[DEBUG] MARIADB_VERSION: ${MARIADB_VERSION:-11.4}"
elif [ "$DB_TYPE" = "mongodb" ]; then
  echo "[DEBUG] MongoDB tools bundled in the image"
elif [ "$DB_TYPE" = "clickhouse" ]; then
  echo "[DEBUG] ClickHouse: server-side BACKUP over HTTP (curl), no client needed"
fi

# Validate required variables
if [ -z "$DB_TYPE" ]; then
    error_msg="DB_TYPE must be specified (postgresql, mysql, mariadb, mongodb or clickhouse)"
    echo "Error: $error_msg"
    notify_failure "$error_msg" "Configuration validation failed in entrypoint"
    exit 1
fi

# Select the database client (installed at build time; nothing is installed at runtime)
. /usr/local/bin/db_clients.sh
if ! select_db_client; then
    notify_failure "Database client selection failed for DB_TYPE=$DB_TYPE" "Check DB_TYPE / *_VERSION and the image variant"
    exit 1
fi

# Check the client is available
case "$DB_TYPE" in
    "postgresql")
        if ! command -v pg_dump &> /dev/null; then
            error_msg="pg_dump not found in the image"
            echo "Error: $error_msg"
            notify_failure "$error_msg" "PostgreSQL client not available"
            exit 1
        fi
        echo "PostgreSQL client version: $(pg_dump --version)"
        ;;
    "mysql")
        if ! command -v mysqldump &> /dev/null; then
            error_msg="mysqldump not found in the image"
            echo "Error: $error_msg"
            notify_failure "$error_msg" "MySQL client not available"
            exit 1
        fi
        echo "MySQL client version: $(mysqldump --version)"
        ;;
    "mariadb")
        if ! command -v mariadb-dump &> /dev/null; then
            error_msg="mariadb-dump not found in the image"
            echo "Error: $error_msg"
            notify_failure "$error_msg" "MariaDB client not available"
            exit 1
        fi
        echo "MariaDB client version: $(mariadb-dump --version)"
        ;;
    "mongodb")
        if ! command -v mongodump &> /dev/null; then
            error_msg="mongodump not found in the image"
            echo "Error: $error_msg"
            notify_failure "$error_msg" "MongoDB tools not available"
            exit 1
        fi
        echo "MongoDB tools version: $(mongodump --version | head -n 1)"
        ;;
    "clickhouse")
        if ! command -v curl &> /dev/null; then
            error_msg="curl not found in the image"
            echo "Error: $error_msg"
            notify_failure "$error_msg" "ClickHouse backup needs curl (HTTP interface)"
            exit 1
        fi
        echo "curl version: $(curl --version | head -n 1)"
        ;;
esac

echo "Database client ready"
echo "=== Starting Database Dump ==="

# Execute the dump script (as a child: retention only runs after a SUCCESSFUL dump, so a broken
# dump can never keep deleting old backups until nothing is left)
NOTIFY_MARKER="${NOTIFY_MARKER:-/tmp/dumpscript.notified}"
export NOTIFY_MARKER
rm -f "$NOTIFY_MARKER"
set +e
/usr/local/bin/dump_db_to_s3.sh
rc=$?
set -e
if [ $rc -ne 0 ]; then
    [ -f "$NOTIFY_MARKER" ] && export NOTIFICATION_SENT=true
    exit $rc
fi

# Remove old backups that are outside the retention period
echo "Removing old backups..."
/usr/local/bin/remove_old_backups.sh
