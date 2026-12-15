#!/bin/bash
# Database client selection. SOURCE this file and call `select_db_client`: it exports the PATH of the
# client matching DB_TYPE / *_VERSION. Clients are installed at build time (see Dockerfile.dump), so
# nothing is installed at runtime and the container runs as a non-root user.
#
# - POSTGRES_VERSION: major of the server (default: 16). Uses that pg_dump/psql when the image has it,
#   otherwise the oldest NEWER client available (pg_dump reads older servers). A server newer than every
#   client fails: use a variant with a newer Alpine base.
# - MYSQL_VERSION / MARIADB_VERSION: informational. Alpine ships the MariaDB client only (mysqldump and
#   mysql are links to mariadb-dump and mariadb), which dumps MySQL 5.7/8.0 and MariaDB servers.
# - MongoDB: mongodb-tools of the Alpine branch.
# - ClickHouse: no client (server-side BACKUP over HTTP with curl).

# Installed PostgreSQL client majors, ascending (e.g. "16 17 18")
pg_installed_versions() {
    local d
    for d in /usr/libexec/postgresql[0-9]*; do
        [ -x "$d/pg_dump" ] && printf '%s\n' "${d##*/postgresql}"
    done | sort -n | paste -sd' ' -
}

select_postgresql_client() {
    local wanted="${POSTGRES_VERSION:-16}" chosen="" v
    if ! [[ "$wanted" =~ ^[0-9]+$ ]]; then
        echo "Error: POSTGRES_VERSION must be a major version number (e.g. 16), received: $wanted"
        return 1
    fi
    local installed
    installed=$(pg_installed_versions)
    for v in $installed; do
        if [ "$v" -ge "$wanted" ]; then
            chosen="$v"
            break
        fi
    done
    if [ -z "$chosen" ]; then
        echo "Error: no PostgreSQL client >= $wanted in this image (available: ${installed:-none}). Use an image variant with a newer Alpine base."
        return 1
    fi
    if [ "$chosen" != "$wanted" ]; then
        echo "Warning: PostgreSQL $wanted client not available in this image (available: $installed); using $chosen (newer clients dump older servers)"
    fi
    export PATH="/usr/libexec/postgresql${chosen}:${PATH}"
    echo "PostgreSQL client selected: $chosen"
}

select_db_client() {
    case "$DB_TYPE" in
        postgresql)
            select_postgresql_client
            ;;
        mysql)
            echo "MySQL server ${MYSQL_VERSION:-8.0}: using the MariaDB client of the image"
            ;;
        mariadb)
            echo "MariaDB server ${MARIADB_VERSION:-11.4}: using the MariaDB client of the image"
            ;;
        mongodb)
            echo "MongoDB: using mongodb-tools of the image"
            ;;
        clickhouse)
            echo "ClickHouse: no client needed (server-side BACKUP over HTTP with curl)"
            ;;
        *)
            echo "Error: DB_TYPE must be 'postgresql', 'mysql', 'mariadb', 'mongodb' or 'clickhouse', received: $DB_TYPE"
            return 1
            ;;
    esac
}
