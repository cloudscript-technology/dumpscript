#!/bin/bash
set -e

# Entrypoint for the restore container
# Selects the database client (installed at build time) and executes the restore

echo "=== DumpScript Restore Container Starting ==="
echo "DB_TYPE: $DB_TYPE"
echo "POSTGRES_VERSION: ${POSTGRES_VERSION:-16}"
echo "MYSQL_VERSION: ${MYSQL_VERSION:-8.0}"
echo "MongoDB tools: bundled in the image"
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
  echo "Error: automated restore is not implemented for clickhouse."
  echo "Run it on the server: RESTORE DATABASE <db> FROM S3('<url of the .tar.zst>', '<key>', '<secret>') -- see README (ClickHouse restore)"
  exit 1
fi

case "$DB_TYPE" in
    "postgresql")
        echo "POSTGRES_VERSION: ${POSTGRES_VERSION:-16}"
        ;;
    "mysql")
        echo "MYSQL_VERSION: ${MYSQL_VERSION:-8.0}"
        ;;
    "mariadb")
        echo "MARIADB_VERSION: ${MARIADB_VERSION:-11.4}"
        ;;
    "mongodb")
        echo "MongoDB tools bundled in the image"
        ;;
esac

# Validate required variables
if [ -z "$DB_TYPE" ]; then
    echo "Error: DB_TYPE must be specified (postgresql, mysql, mariadb or mongodb; clickhouse restore is manual)"
    exit 1
fi

# Select the database client (installed at build time; nothing is installed at runtime)
. /usr/local/bin/db_clients.sh
select_db_client

# Verify the client is available
case "$DB_TYPE" in
    "postgresql")
        if ! command -v psql &> /dev/null; then
            echo "Error: psql not found in the image"
            exit 1
        fi
        echo "PostgreSQL client version: $(psql --version)"
        ;;
    "mysql")
        if ! command -v mysql &> /dev/null; then
            echo "Error: mysql not found in the image"
            exit 1
        fi
        echo "MySQL client version: $(mysql --version)"
        ;;
    "mariadb")
        if ! command -v mysql &> /dev/null; then
            echo "Error: mysql not found in the image"
            exit 1
        fi
        echo "MariaDB client version: $(mysql --version)"
        ;;
    "mongodb")
        if ! command -v mongorestore &> /dev/null; then
            echo "Error: mongorestore not found in the image"
            exit 1
        fi
        echo "MongoDB tools version: $(mongorestore --version | head -n 1)"
        ;;
esac

echo "Database client ready"
echo "=== Starting Database Restore ==="

# Execute the restore script
exec /usr/local/bin/restore_db_from_s3.sh
