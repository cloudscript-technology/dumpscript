#!/bin/bash
set -e
set -o pipefail

# Wait for all variables to be set in the environment
# DB_TYPE (mysql, mariadb, postgresql, mongodb or clickhouse), DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME
# STORAGE_BACKEND ("s3" or "azure", default: "s3")
# S3 backend: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, AWS_ROLE_ARN, AWS_REGION, S3_BUCKET, S3_PREFIX
# Azure backend: AZURE_STORAGE_ACCOUNT, AZURE_STORAGE_KEY or AZURE_STORAGE_SAS_TOKEN, AZURE_STORAGE_CONTAINER, AZURE_STORAGE_PREFIX
# PERIODICITY, DUMP_OPTIONS (specific options for mysqldump, mariadb-dump or pg_dump; BACKUP SETTINGS for clickhouse)
# clickhouse: server-side BACKUP over HTTP, see clickhouse_backup.sh for the CLICKHOUSE_* variables
# SLACK_WEBHOOK_URL (optional) - Slack webhook URL for notifications
# SLACK_CHANNEL (optional) - Specific channel to send messages
# SLACK_USERNAME (optional) - Username that will appear as sender
# SLACK_NOTIFY_SUCCESS (optional) - If "true", also sends success notifications

# Function to notify failures in Slack
notify_failure() {
    local error_msg="$1"
    local context="$2"
    if [ -f "/usr/local/bin/notify_slack.sh" ]; then
        /usr/local/bin/notify_slack.sh failure "$error_msg" "$context" || true
        export NOTIFICATION_SENT=true
        touch "${NOTIFY_MARKER:-/tmp/dumpscript.notified}" 2>/dev/null || true
    fi
}

# Function to notify success in Slack
notify_success() {
    local s3_path="$1"
    local dump_size="$2"
    if [ -f "/usr/local/bin/notify_slack.sh" ]; then
        /usr/local/bin/notify_slack.sh success "$s3_path" "$dump_size" || true
    fi
}

# Source storage utilities
if [ -f "/usr/local/bin/storage_utils.sh" ]; then
    . /usr/local/bin/storage_utils.sh
elif [ -f "$(dirname "$0")/storage_utils.sh" ]; then
    . "$(dirname "$0")/storage_utils.sh"
else
    echo "Error: Storage utilities not found."
    notify_failure "Storage utilities not found" "Missing storage_utils.sh script"
    exit 1
fi

if [ -z "$DB_TYPE" ]; then
  error_msg="DB_TYPE must be specified (mysql, mariadb, postgresql, mongodb or clickhouse)"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Configuration validation failed"
  exit 1
fi

if [ -z "$PERIODICITY" ]; then
  error_msg="PERIODICITY must be specified (e.g., daily, weekly, monthly, yearly)"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Configuration validation failed"
  exit 1
fi

# DB_NAME is used as an identifier and as a positional argument to the clients: refuse anything that
# could be parsed as SQL, as a connection string (psql "host=... dbname=...") or as an option ("-x").
if [ -n "${DB_NAME:-}" ] && ! [[ "$DB_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  error_msg="DB_NAME contains unsupported characters (allowed: letters, digits, '_', '.', '-'; must not start with '-' or '.')"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Configuration validation failed"
  exit 1
fi

# Mask credentials that may appear inside DUMP_OPTIONS (e.g. --uri="mongodb://user:pass@host", --password=x)
mask_options() {
  printf '%s' "$1" | sed -E 's#://[^@[:space:]/]*@#://***@#g; s/(--?(password|pwd|passwd)[= ])[^[:space:]]+/\1***/g'
}
DUMP_OPTIONS_MASKED=$(mask_options "${DUMP_OPTIONS:-}")

# Create data structure for S3 path
YEAR=$(date +%Y)
MONTH=$(date +%m)
DAY=$(date +%d)

# Define dump filename based on DB_TYPE
case "$DB_TYPE" in
  "mysql"|"mariadb"|"postgresql")
    DUMP_EXT="sql"
    ;;
  "mongodb")
    DUMP_EXT="archive"
    ;;
  "clickhouse")
    # Server-side BACKUP ... TO S3()/AzureBlobStorage(): no local file, handled entirely by clickhouse_backup.sh
    if [ -f "/usr/local/bin/clickhouse_backup.sh" ]; then
      exec /usr/local/bin/clickhouse_backup.sh
    else
      exec "$(dirname "$0")/clickhouse_backup.sh"
    fi
    ;;
  *)
    error_msg="DB_TYPE must be 'mysql', 'mariadb', 'postgresql', 'mongodb' or 'clickhouse', received: $DB_TYPE"
    echo "Error: $error_msg"
    notify_failure "$error_msg" "Invalid database type configuration"
    exit 1
    ;;
esac

DUMP_FILE="dump_$(date +%Y%m%d_%H%M%S).${DUMP_EXT}"
DUMP_FILE_GZ="$DUMP_FILE.gz"

echo "[DEBUG] Dump file name: $DUMP_FILE"
echo "[DEBUG] Dump file with compression: $DUMP_FILE_GZ"
echo "[DEBUG] Full path for dump file: $(pwd)/$DUMP_FILE_GZ"
echo "[DEBUG] Absolute path for dump file: /dumpscript/$DUMP_FILE_GZ"

echo "Starting database dump..."
echo "[DEBUG] Current working directory: $(pwd)"
echo "[DEBUG] Workdir /dumpscript exists: $([ -d /dumpscript ] && echo 'YES' || echo 'NO')"
echo "[DEBUG] Workdir /dumpscript permissions: $(ls -ld /dumpscript 2>/dev/null || echo 'Directory not accessible')"
echo "[DEBUG] Available space in /dumpscript: $(df -h /dumpscript 2>/dev/null || echo 'Unable to check space')"
echo "[DEBUG] DB_TYPE: $DB_TYPE"
echo "[DEBUG] DB_HOST: $DB_HOST"
echo "[DEBUG] DB_USER: $DB_USER"
echo "[DEBUG] DB_NAME: $DB_NAME"
echo "[DEBUG] STORAGE_BACKEND: $(storage_get_backend)"
echo "[DEBUG] Container/Bucket: $(storage_get_container)"
echo "[DEBUG] Prefix: $(storage_get_prefix)"
echo "[DEBUG] PERIODICITY: $PERIODICITY"

# Minimum size of the compressed dump, in bytes (0 = disabled). An "empty" dump of a database that
# should hold data (e.g. mongodump of the admin database only, user without read permission) is a
# few-KB .gz that would otherwise end as success. With a minimum set, the job fails instead.
MIN_DUMP_SIZE_BYTES="${MIN_DUMP_SIZE_BYTES:-0}"
if ! [[ "$MIN_DUMP_SIZE_BYTES" =~ ^[0-9]+$ ]]; then
  error_msg="MIN_DUMP_SIZE_BYTES must be a non-negative integer (bytes), received: $MIN_DUMP_SIZE_BYTES"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Invalid minimum dump size configuration"
  exit 1
fi

# Transport encryption to the database server.
# DB_TLS_MODE: disable | prefer (default, unchanged behaviour) | require | verify-ca | verify-full
# DB_TLS_CA_FILE: CA bundle (mounted file) to verify the server certificate
DB_TLS_MODE="${DB_TLS_MODE:-prefer}"
DB_TLS_ARGS=""
case "$DB_TLS_MODE" in
  disable|prefer|require|verify-ca|verify-full) ;;
  *)
    error_msg="DB_TLS_MODE must be disable, prefer, require, verify-ca or verify-full, received: $DB_TLS_MODE"
    echo "Error: $error_msg"
    notify_failure "$error_msg" "Configuration validation failed"
    exit 1
    ;;
esac
if [ -n "${DB_TLS_CA_FILE:-}" ] && [ ! -r "$DB_TLS_CA_FILE" ]; then
  error_msg="DB_TLS_CA_FILE is not readable: $DB_TLS_CA_FILE"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Configuration validation failed"
  exit 1
fi
case "$DB_TYPE" in
  postgresql)
    export PGSSLMODE="$DB_TLS_MODE"
    [ -n "${DB_TLS_CA_FILE:-}" ] && export PGSSLROOTCERT="$DB_TLS_CA_FILE"
    ;;
  mysql|mariadb)
    case "$DB_TLS_MODE" in
      disable) DB_TLS_ARGS="--skip-ssl" ;;
      require) DB_TLS_ARGS="--ssl --skip-ssl-verify-server-cert" ;;
      verify-ca|verify-full) DB_TLS_ARGS="--ssl --ssl-verify-server-cert" ;;
    esac
    [ -n "${DB_TLS_CA_FILE:-}" ] && [ "$DB_TLS_MODE" != "disable" ] && DB_TLS_ARGS="$DB_TLS_ARGS --ssl-ca=$DB_TLS_CA_FILE"
    ;;
  mongodb)
    case "$DB_TLS_MODE" in
      # mongodb-tools: --tlsInsecure skips certificate and hostname checks (no CA-only mode)
      require) DB_TLS_ARGS="--ssl --tlsInsecure" ;;
      verify-ca|verify-full) DB_TLS_ARGS="--ssl" ;;
    esac
    [ -n "${DB_TLS_CA_FILE:-}" ] && [ -n "$DB_TLS_ARGS" ] && DB_TLS_ARGS="$DB_TLS_ARGS --sslCAFile=$DB_TLS_CA_FILE"
    ;;
esac
if [ "$DB_TLS_MODE" = "disable" ] || [ "$DB_TLS_MODE" = "prefer" ]; then
  echo "[WARN] DB_TLS_MODE=$DB_TLS_MODE: the database connection may be unencrypted (credentials and data in clear text). Use DB_TLS_MODE=verify-full (+ DB_TLS_CA_FILE) when the server supports TLS."
fi
echo "[DEBUG] DB_TLS_MODE: $DB_TLS_MODE"

case "$DB_TYPE" in
  "mysql")
    export MYSQL_PWD="$DB_PASSWORD"
    DUMP_CMD="mysqldump"
    if [ "${MYSQL_VERSION:-}" = "5.7" ]; then
      if command -v mysqldump >/dev/null 2>&1; then
        DUMP_CMD="mysqldump"
      elif command -v mariadb-dump >/dev/null 2>&1; then
        DUMP_CMD="mariadb-dump"
      else
        error_msg="No mysqldump or mariadb-dump available for MySQL 5.7"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MySQL 5.7 client not found - ensure mysql-client or mariadb-client is installed"
        exit 1
      fi
    fi
    if [ -n "$DB_NAME" ]; then
      echo "[DEBUG] Command: $DUMP_CMD $DUMP_OPTIONS_MASKED -h $DB_HOST -P ${DB_PORT:-3306} -u $DB_USER $DB_NAME | gzip > $DUMP_FILE_GZ"
      echo "Executing $DUMP_CMD..."
      if ! $DUMP_CMD $DUMP_OPTIONS $DB_TLS_ARGS -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" "$DB_NAME" | gzip > "$DUMP_FILE_GZ"; then
        error_msg="$DUMP_CMD execution failed"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MySQL dump process failed - check database connectivity and credentials"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    else
      echo "[DEBUG] Command: $DUMP_CMD $DUMP_OPTIONS_MASKED --all-databases -h $DB_HOST -P ${DB_PORT:-3306} -u $DB_USER | gzip > $DUMP_FILE_GZ"
      echo "Executing $DUMP_CMD (all databases)..."
      if ! $DUMP_CMD $DUMP_OPTIONS $DB_TLS_ARGS --all-databases -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" | gzip > "$DUMP_FILE_GZ"; then
        error_msg="$DUMP_CMD execution failed (all databases)"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MySQL full instance dump failed - check permissions and connectivity"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    fi
    ;;
  "mariadb")
    export MYSQL_PWD="$DB_PASSWORD"
    if [ -n "$DB_NAME" ]; then
      echo "[DEBUG] Command: mariadb-dump $DUMP_OPTIONS_MASKED -h $DB_HOST -P ${DB_PORT:-3306} -u $DB_USER $DB_NAME | gzip > $DUMP_FILE_GZ"
      echo "Executing mariadb-dump..."
      if ! mariadb-dump $DUMP_OPTIONS $DB_TLS_ARGS -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" "$DB_NAME" | gzip > "$DUMP_FILE_GZ"; then
        error_msg="mariadb-dump execution failed"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MariaDB dump process failed - check database connectivity and credentials"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    else
      echo "[DEBUG] Command: mariadb-dump $DUMP_OPTIONS_MASKED --all-databases -h $DB_HOST -P ${DB_PORT:-3306} -u $DB_USER | gzip > $DUMP_FILE_GZ"
      echo "Executing mariadb-dump (all databases)..."
      if ! mariadb-dump $DUMP_OPTIONS $DB_TLS_ARGS --all-databases -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" | gzip > "$DUMP_FILE_GZ"; then
        error_msg="mariadb-dump execution failed (all databases)"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MariaDB full instance dump failed - check permissions and connectivity"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    fi
    ;;
  "postgresql")
    export PGPASSWORD="$DB_PASSWORD"
    if [ -n "$DB_NAME" ]; then
      echo "[DEBUG] Command: pg_dump $DUMP_OPTIONS_MASKED -h $DB_HOST -p ${DB_PORT:-5432} -U $DB_USER $DB_NAME | gzip > $DUMP_FILE_GZ"
      echo "Executing pg_dump (single database)..."
      if ! pg_dump $DUMP_OPTIONS -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -- "$DB_NAME" | gzip > "$DUMP_FILE_GZ"; then
        error_msg="pg_dump execution failed"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "PostgreSQL dump process failed - check database connectivity and credentials"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    else
      echo "[DEBUG] Command: pg_dumpall $DUMP_OPTIONS_MASKED -h $DB_HOST -p ${DB_PORT:-5432} -U $DB_USER | gzip > $DUMP_FILE_GZ"
      echo "Executing pg_dumpall (all databases)..."
      if ! pg_dumpall $DUMP_OPTIONS -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" | gzip > "$DUMP_FILE_GZ"; then
        error_msg="pg_dumpall execution failed"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "PostgreSQL full instance dump failed - check permissions and connectivity"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    fi
    ;;
  "mongodb")
    # Password goes through a private --config file (mode 600) instead of the command line,
    # so it never appears in `ps` / /proc/<pid>/cmdline.
    MONGO_CFG=$(mktemp) && chmod 600 "$MONGO_CFG"
    printf "password: '%s'\n" "${DB_PASSWORD//\'/\'\'}" > "$MONGO_CFG"
    trap 'rm -f "$MONGO_CFG"' EXIT
    # mongodump outputs to stdout when using --archive; --gzip compresses the output
    if [ -n "$DB_NAME" ]; then
      echo "[DEBUG] Command: mongodump $DUMP_OPTIONS_MASKED --host $DB_HOST --port ${DB_PORT:-27017} --username $DB_USER --config <file> --db $DB_NAME --archive --gzip > $DUMP_FILE_GZ"
      echo "Executing mongodump..."
      if ! mongodump $DUMP_OPTIONS $DB_TLS_ARGS --host "$DB_HOST" --port "${DB_PORT:-27017}" --username "$DB_USER" --config "$MONGO_CFG" --db "$DB_NAME" --archive --gzip > "$DUMP_FILE_GZ"; then
        error_msg="mongodump execution failed"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MongoDB dump process failed - check database connectivity and credentials"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    else
      echo "[DEBUG] Command: mongodump $DUMP_OPTIONS_MASKED --host $DB_HOST --port ${DB_PORT:-27017} --username $DB_USER --config <file> --archive --gzip > $DUMP_FILE_GZ"
      echo "Executing mongodump (all databases)..."
      if ! mongodump $DUMP_OPTIONS $DB_TLS_ARGS --host "$DB_HOST" --port "${DB_PORT:-27017}" --username "$DB_USER" --config "$MONGO_CFG" --archive --gzip > "$DUMP_FILE_GZ"; then
        error_msg="mongodump execution failed (all databases)"
        echo "Error: $error_msg"
        notify_failure "$error_msg" "MongoDB full instance dump failed - check permissions and connectivity"
        rm -f "$DUMP_FILE_GZ"
        exit 1
      fi
    fi
    ;;
  *)
    error_msg="DB_TYPE must be 'mysql', 'mariadb', 'postgresql', 'mongodb' or 'clickhouse', received: $DB_TYPE"
    echo "Error: $error_msg"
    notify_failure "$error_msg" "Invalid database type configuration"
    exit 1
    ;;
esac

# Check if the file was created and is not empty
echo "[DEBUG] Checking if dump file was created..."
echo "[DEBUG] Looking for file: $DUMP_FILE_GZ"
echo "[DEBUG] File exists check: $([ -f "$DUMP_FILE_GZ" ] && echo 'YES' || echo 'NO')"
echo "[DEBUG] Current directory contents:"
ls -la . 2>/dev/null || echo "Unable to list directory contents"
echo "[DEBUG] Files matching dump pattern:"
ls -la dump_* 2>/dev/null || echo "No files matching dump pattern found"

if [ ! -f "$DUMP_FILE_GZ" ]; then
  error_msg="Dump file was not created"
  echo "Error: $error_msg"
  echo "[DEBUG] Expected file: $DUMP_FILE_GZ"
  echo "[DEBUG] Current working directory: $(pwd)"
  echo "[DEBUG] Directory contents:"
  ls -la . 2>/dev/null || echo "Unable to list directory contents"
  notify_failure "$error_msg" "File system issue - dump file creation failed"
  exit 1
fi

# Check if the file has content
if [ ! -s "$DUMP_FILE_GZ" ]; then
  error_msg="Dump file is empty"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Database dump resulted in empty file - check database contents and permissions"
  rm -f "$DUMP_FILE_GZ"
  exit 1
fi

# Check if the compressed file is valid
if ! gzip -t "$DUMP_FILE_GZ"; then
  error_msg="Dump file is corrupted"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "File compression failed - dump file is corrupted"
  rm -f "$DUMP_FILE_GZ"
  exit 1
fi

DUMP_SIZE=$(stat -c%s "$DUMP_FILE_GZ")
if [ "$MIN_DUMP_SIZE_BYTES" -gt 0 ] && [ "$DUMP_SIZE" -lt "$MIN_DUMP_SIZE_BYTES" ]; then
  error_msg="Dump file is smaller than the minimum expected size ($DUMP_SIZE < $MIN_DUMP_SIZE_BYTES bytes)"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Dump looks empty or incomplete - check credentials, permissions and DB_NAME"
  rm -f "$DUMP_FILE_GZ"
  exit 1
fi
echo "Dump file created successfully. Size: $DUMP_SIZE bytes"
echo "[DEBUG] File location details:"
echo "[DEBUG] - File name: $DUMP_FILE_GZ"
echo "[DEBUG] - Full path: $(pwd)/$DUMP_FILE_GZ"
echo "[DEBUG] - Absolute path: /dumpscript/$DUMP_FILE_GZ"
echo "[DEBUG] - File size: $DUMP_SIZE bytes"
echo "[DEBUG] - File permissions: $(ls -l "$DUMP_FILE_GZ" 2>/dev/null || echo 'Unable to get file info')"
echo "[DEBUG] - File owner: $(stat -c '%U:%G' "$DUMP_FILE_GZ" 2>/dev/null || echo 'Unable to get owner info')"
echo "[DEBUG] - Directory contents after creation:"
ls -la . 2>/dev/null || echo "Unable to list directory contents"

# Construct the remote path: prefix/periodicity/year/month/day/file
STORAGE_PREFIX=$(storage_get_prefix)
REMOTE_PATH="${STORAGE_PREFIX}/${PERIODICITY}/${YEAR}/${MONTH}/${DAY}/${DUMP_FILE_GZ}"
DISPLAY_PATH=$(storage_display_path "$REMOTE_PATH")
echo "[DEBUG] REMOTE_PATH: $REMOTE_PATH"
echo "[DEBUG] DISPLAY_PATH: $DISPLAY_PATH"

# Upload using the storage abstraction (S3 credentials: static keys or the default AWS chain, e.g.
# IRSA / EKS Pod Identity, refreshed by rclone itself)
echo "Uploading to $(storage_get_backend) storage..."
echo "Destination path: $DISPLAY_PATH"

if ! storage_upload "$DUMP_FILE_GZ" "$REMOTE_PATH"; then
  error_msg="Failed to upload after multiple attempts"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Storage upload failed even after multiple retries - check storage permissions, network connectivity, and credentials"
  rm -f "$DUMP_FILE_GZ"
  exit 1
fi

echo "Upload completed successfully"

# Integrity sidecar (<object>.sha256), verified by the restore before anything is executed
if ! storage_upload_checksum "$DUMP_FILE_GZ" "$REMOTE_PATH"; then
  echo "Warning: failed to upload the SHA-256 checksum of $DISPLAY_PATH (the dump itself is stored)"
fi

rm "$DUMP_FILE_GZ"

echo "Dump completed successfully: $DISPLAY_PATH"

# Send success notification if configured
notify_success "$DISPLAY_PATH" "$DUMP_SIZE"
