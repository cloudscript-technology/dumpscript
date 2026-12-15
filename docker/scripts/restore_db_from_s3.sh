#!/bin/bash
set -e

# Wait for all variables to be set in the environment
# DB_TYPE (mysql, mariadb, postgresql or mongodb), DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME
# STORAGE_BACKEND ("s3" or "azure", default: "s3")
# S3 backend: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, AWS_ROLE_ARN, AWS_REGION, S3_BUCKET, S3_KEY
# Azure backend: AZURE_STORAGE_ACCOUNT, AZURE_STORAGE_KEY or AZURE_STORAGE_SAS_TOKEN, AZURE_STORAGE_CONTAINER, S3_KEY
# CREATE_DB (optional)

notify_failure() { :; }

# DB_NAME is used as an identifier and as a positional argument to the clients: refuse anything that
# could be parsed as SQL, as a connection string (psql "host=... dbname=...") or as an option ("-x").
if [ -n "${DB_NAME:-}" ] && ! [[ "$DB_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  error_msg="DB_NAME contains unsupported characters (allowed: letters, digits, '_', '.', '-'; must not start with '-' or '.')"
  echo "Error: $error_msg"
  notify_failure "$error_msg" "Configuration validation failed"
  exit 1
fi

if [ -z "$DB_TYPE" ]; then
  echo "Error: DB_TYPE must be specified (mysql, mariadb, postgresql or mongodb)"
  exit 1
fi

# Source storage utilities
if [ -f "/usr/local/bin/storage_utils.sh" ]; then
    . /usr/local/bin/storage_utils.sh
elif [ -f "$(dirname "$0")/storage_utils.sh" ]; then
    . "$(dirname "$0")/storage_utils.sh"
else
    echo "Error: Storage utilities not found."
    exit 1
fi

# S3 credentials: static keys or the default AWS chain (IRSA / EKS Pod Identity), resolved by rclone

echo "[DEBUG] DB_TYPE: $DB_TYPE"
echo "[DEBUG] DB_HOST: $DB_HOST"
echo "[DEBUG] DB_USER: $DB_USER"
echo "[DEBUG] DB_NAME: $DB_NAME"
echo "[DEBUG] STORAGE_BACKEND: $(storage_get_backend)"
echo "[DEBUG] S3_KEY: $S3_KEY"

# Integrity check before anything from the dump is executed. RESTORE_REQUIRE_CHECKSUM=true refuses dumps
# without a <object>.sha256 sidecar (taken before the sidecar existed); default: warn and continue.
verify_dump() {
  local rc=0
  storage_verify_checksum "$S3_KEY" "$1" || rc=$?
  case "$rc" in
    0) ;;
    2)
      if [ "${RESTORE_REQUIRE_CHECKSUM:-false}" = "true" ]; then
        echo "Error: no checksum (${S3_KEY}.sha256) for this dump and RESTORE_REQUIRE_CHECKSUM=true"
        exit 1
      fi
      echo "[WARN] No checksum (${S3_KEY}.sha256) for this dump: integrity not verified"
      ;;
    *)
      echo "Error: integrity check failed for $S3_KEY: refusing to restore"
      exit 1
      ;;
  esac
}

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
  "mysql"|"mariadb"|"postgresql")
    RESTORE_FILE_GZ="dump_restore.sql.gz"
    storage_download "$S3_KEY" "$RESTORE_FILE_GZ"
    verify_dump "$RESTORE_FILE_GZ"
    gunzip -f "$RESTORE_FILE_GZ"
    ;;
  "clickhouse")
    echo "Error: automated restore is not implemented for clickhouse. Use RESTORE ... FROM S3(...) on the server (see README)."
    exit 1
    ;;
  "mongodb")
    RESTORE_FILE_GZ="dump_restore.archive.gz"
    storage_download "$S3_KEY" "$RESTORE_FILE_GZ"
    verify_dump "$RESTORE_FILE_GZ"
    ;;
  *)
    echo "Error: DB_TYPE must be 'mysql', 'mariadb', 'postgresql' or 'mongodb', received: $DB_TYPE"
    exit 1
    ;;
esac

# MariaDB client sandbox: the dump cannot run shell (`system`/`\!`) or file commands on the restore pod
SANDBOX_ARG=""
if [ "$DB_TYPE" = "mysql" ] || [ "$DB_TYPE" = "mariadb" ]; then
  if mariadb --help 2>/dev/null | grep -q -- '--sandbox'; then
    SANDBOX_ARG="--sandbox"
  else
    echo "[WARN] client without --sandbox: the dump content is trusted (shell commands in it would run)"
  fi
fi

case "$DB_TYPE" in
  "mysql")
    export MYSQL_PWD="$DB_PASSWORD"
    # Choose client command (mysql preferred, fallback to mariadb)
    MYSQL_CLIENT_CMD="mysql"
    if ! command -v mysql >/dev/null 2>&1 && command -v mariadb >/dev/null 2>&1; then
      MYSQL_CLIENT_CMD="mariadb"
    elif ! command -v mysql >/dev/null 2>&1 && ! command -v mariadb >/dev/null 2>&1; then
      echo "Error: No MySQL/MariaDB client found (mysql or mariadb)"
      exit 1
    fi

    if [ -n "$DB_NAME" ]; then
      if [ "$CREATE_DB" = "1" ]; then
        echo "Creating MySQL database $DB_NAME..."
        $MYSQL_CLIENT_CMD $DB_TLS_ARGS $SANDBOX_ARG -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" -e "CREATE DATABASE IF NOT EXISTS \`$DB_NAME\`;"
      fi
      $MYSQL_CLIENT_CMD $DB_TLS_ARGS $SANDBOX_ARG -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" "$DB_NAME" < dump_restore.sql
    else
      echo "Restoring full MySQL instance (no DB_NAME provided)..."
      $MYSQL_CLIENT_CMD $DB_TLS_ARGS $SANDBOX_ARG -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" < dump_restore.sql
    fi
    ;;
  "mariadb")
    export MYSQL_PWD="$DB_PASSWORD"
    # Choose client command (mariadb preferred, fallback to mysql)
    MARIADB_CLIENT_CMD="mariadb"
    if ! command -v mariadb >/dev/null 2>&1 && command -v mysql >/dev/null 2>&1; then
      MARIADB_CLIENT_CMD="mysql"
    elif ! command -v mariadb >/dev/null 2>&1 && ! command -v mysql >/dev/null 2>&1; then
      echo "Error: No MariaDB/MySQL client found (mariadb or mysql)"
      exit 1
    fi

    if [ -n "$DB_NAME" ]; then
      if [ "$CREATE_DB" = "1" ]; then
        echo "Creating MariaDB database $DB_NAME..."
        $MARIADB_CLIENT_CMD $DB_TLS_ARGS $SANDBOX_ARG -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" -e "CREATE DATABASE IF NOT EXISTS \`$DB_NAME\`;"
      fi
      $MARIADB_CLIENT_CMD $DB_TLS_ARGS $SANDBOX_ARG -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" "$DB_NAME" < dump_restore.sql
    else
      echo "Restoring full MariaDB instance (no DB_NAME provided)..."
      $MARIADB_CLIENT_CMD $DB_TLS_ARGS $SANDBOX_ARG -h "$DB_HOST" -P "${DB_PORT:-3306}" -u "$DB_USER" < dump_restore.sql
    fi
    ;;
    
  "postgresql")
    export PGPASSWORD="$DB_PASSWORD"
    # --no-psqlrc: no local startup file; RESTORE_ON_ERROR_STOP=true stops at the first SQL error
    # (off by default: a dump from a newer pg_dump has harmless errors on older servers).
    # Dumps from current pg_dump minors start with \restrict, which blocks other psql meta-commands.
    PSQL_ARGS="--no-psqlrc"
    [ "${RESTORE_ON_ERROR_STOP:-false}" = "true" ] && PSQL_ARGS="$PSQL_ARGS -v ON_ERROR_STOP=1"
    if [ -n "$DB_NAME" ]; then
      if [ "$CREATE_DB" = "1" ]; then
        echo "Creating PostgreSQL database $DB_NAME..."
        psql $PSQL_ARGS -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -d postgres -c "CREATE DATABASE \"$DB_NAME\";" || echo "Database already exists."
      fi
      psql $PSQL_ARGS -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -- "$DB_NAME" < dump_restore.sql
    else
      echo "Restoring full PostgreSQL instance (pg_dumpall)..."
      psql $PSQL_ARGS -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -d postgres < dump_restore.sql
    fi
    ;;
  "mongodb")
    # Password goes through a private --config file (mode 600) instead of the command line,
    # so it never appears in `ps` / /proc/<pid>/cmdline.
    MONGO_CFG=$(mktemp) && chmod 600 "$MONGO_CFG"
    printf "password: '%s'\n" "${DB_PASSWORD//\'/\'\'}" > "$MONGO_CFG"
    trap 'rm -f "$MONGO_CFG"' EXIT
    echo "Restoring MongoDB archive..."
    # mongorestore can read gzipped archive when --gzip is provided
    if [ -n "$DB_NAME" ]; then
      if ! mongorestore $DB_TLS_ARGS --host "$DB_HOST" --port "${DB_PORT:-27017}" --username "$DB_USER" --config "$MONGO_CFG" --db "$DB_NAME" --archive --gzip < "$RESTORE_FILE_GZ"; then
        echo "Error: mongorestore failed"
        exit 1
      fi
    else
      if ! mongorestore $DB_TLS_ARGS --host "$DB_HOST" --port "${DB_PORT:-27017}" --username "$DB_USER" --config "$MONGO_CFG" --archive --gzip < "$RESTORE_FILE_GZ"; then
        echo "Error: mongorestore failed (full instance)"
        exit 1
      fi
    fi
    ;;
  
  *)
    echo "Error: DB_TYPE must be 'mysql', 'mariadb', 'postgresql' or 'mongodb', received: $DB_TYPE"
    exit 1
    ;;
esac

if [ "$DB_TYPE" = "mysql" ] || [ "$DB_TYPE" = "mariadb" ] || [ "$DB_TYPE" = "postgresql" ]; then
  rm -f dump_restore.sql
else
  rm -f "$RESTORE_FILE_GZ"
fi

echo "Restore completed for database $DB_TYPE: $DB_NAME"
