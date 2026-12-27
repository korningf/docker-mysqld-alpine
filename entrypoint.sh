#!/bin/sh
set -eu

DATA_DIR="${MYSQL_DATADIR:-/var/lib/mysql}"
SOCKET="${SOCKET:-/run/mysqld/mysqld.sock}"
RUN_DIR="$(dirname "$SOCKET")"
POD_NAME="${POD_NAME:-${HOSTNAME:-mariadb}}"

load_file_env() {
    var_name="$1"
    file_var="${var_name}_FILE"
    eval "file_path=\${$file_var:-}"
    if [ -n "$file_path" ] && [ -r "$file_path" ]; then
        val="$(tr -d '\r' < "$file_path")"
        export "$var_name=$val"
    fi
}

resolve_role() {
    ordinal="${POD_NAME##*-}"
    case "$ordinal" in
        0|''|*[!0-9]*) printf 'primary' ;;
        *)               printf 'replica' ;;
    esac
}

load_file_env MYSQL_ROOT_PASSWORD
load_file_env MYSQL_PASSWORD

ROLE="${ROLE:-$(resolve_role)}"

mkdir -p "$RUN_DIR" "$DATA_DIR"
chown -R mysql:mysql "$RUN_DIR" "$DATA_DIR"

# Cold-boot initialization only when the data directory has no system tables yet.
if [ ! -d "$DATA_DIR/mysql" ]; then
    if [ -z "${MYSQL_ROOT_PASSWORD:-}" ]; then
        echo "Error: MYSQL_ROOT_PASSWORD or MYSQL_ROOT_PASSWORD_FILE is required on first boot." >&2
        exit 1
    fi

    echo "Initializing MariaDB data directory in $DATA_DIR (role=$ROLE)..."
    mariadb-install-db --user=mysql --datadir="$DATA_DIR" --skip-test-db >/dev/null

    mariadbd --user=mysql --datadir="$DATA_DIR" --socket="$SOCKET" --skip-networking &
    pid="$!"

    i=60
    while [ "$i" -gt 0 ]; do
        if mariadb-admin --socket="$SOCKET" ping --silent >/dev/null 2>&1; then
            break
        fi
        i=$((i - 1))
        sleep 1
    done

    if ! mariadb-admin --socket="$SOCKET" ping --silent >/dev/null 2>&1; then
        echo "Error: Temporary MariaDB instance failed to start during init." >&2
        kill "$pid" >/dev/null 2>&1 || true
        wait "$pid" >/dev/null 2>&1 || true
        exit 1
    fi

    ROOT_PW_SQL="$(printf '%s' "$MYSQL_ROOT_PASSWORD" | sed "s/'/''/g")"
    mariadb --socket="$SOCKET" -u root <<EOSQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '${ROOT_PW_SQL}';
DELETE FROM mysql.global_priv WHERE User='' OR (User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1'));
EOSQL

    if [ -n "${MYSQL_DATABASE:-}" ]; then
        DB_IDENT="$(printf '%s' "$MYSQL_DATABASE" | sed 's/`/``/g')"
        mariadb --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" \
            -e "CREATE DATABASE IF NOT EXISTS \`${DB_IDENT}\`;"
    fi

    if [ -n "${MYSQL_USER:-}" ] && [ -n "${MYSQL_PASSWORD:-}" ]; then
        USER_SQL="$(printf '%s' "$MYSQL_USER" | sed "s/'/''/g")"
        PASS_SQL="$(printf '%s' "$MYSQL_PASSWORD" | sed "s/'/''/g")"
        mariadb --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" <<EOSQL
CREATE USER IF NOT EXISTS '${USER_SQL}'@'%' IDENTIFIED BY '${PASS_SQL}';
CREATE USER IF NOT EXISTS '${USER_SQL}'@'localhost' IDENTIFIED BY '${PASS_SQL}';
EOSQL
        if [ -n "${MYSQL_DATABASE:-}" ]; then
            DB_IDENT="$(printf '%s' "$MYSQL_DATABASE" | sed 's/`/``/g')"
            mariadb --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" <<EOSQL
GRANT ALL PRIVILEGES ON \`${DB_IDENT}\`.* TO '${USER_SQL}'@'%';
GRANT ALL PRIVILEGES ON \`${DB_IDENT}\`.* TO '${USER_SQL}'@'localhost';
EOSQL
        fi
    fi

    mariadb --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" -e "FLUSH PRIVILEGES;"

    # Run optional init scripts only on primary (or single-node) cold boots.
    if [ "$ROLE" = "primary" ] && [ -d /docker-entrypoint-initdb.d ]; then
        for f in /docker-entrypoint-initdb.d/*; do
            [ -e "$f" ] || continue
            case "$f" in
                *.sql)    mariadb --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" < "$f" ;;
                *.sql.gz) gunzip -c "$f" | mariadb --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" ;;
                *.sh)     [ -x "$f" ] && "$f" ;;
            esac
        done
    fi

    mariadb-admin --socket="$SOCKET" -u root -p"$MYSQL_ROOT_PASSWORD" shutdown
    wait "$pid"
fi

set -- mariadbd --user=mysql --datadir="$DATA_DIR" --socket="$SOCKET"

if [ "$ROLE" = "replica" ]; then
    set -- "$@" --read-only=ON
fi

# Append any extra flags passed to the container (e.g., --log-bin, --server-id=2).
if [ "$#" -gt 4 ]; then
    exec "$@"
else
    exec "$@"
fi
