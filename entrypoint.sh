#!/bin/sh
set -eu

# Helper to load values from <VAR>_FILE (Docker/Kubernetes Secrets) or <VAR>
# Usage: file_env VAR_NAME [DEFAULT]
file_env() {
    var="$1"
    file_var="${var}_FILE"
    def="${2:-}"

    eval "val=\${$var-}"
    eval "file_val=\${$file_var-}"

    if [ -n "$val" ] && [ -n "$file_val" ]; then
        echo "Error: Both $var and $file_var are set (mutually exclusive)." >&2
        exit 1
    fi

    if [ -n "$file_val" ]; then
        if [ ! -r "$file_val" ]; then
            echo "Error: Secret file '$file_val' (from $file_var) is not readable." >&2
            exit 1
        fi
        # Strip CR and at most one trailing LF (common in K8s/Docker secret mounts)
        val="$(tr -d '\r' < "$file_val")"
        val="${val%
}"
    elif [ -z "$val" ]; then
        val="$def"
    fi

    export "$var=$val"
    unset "$file_var"
}

escape_sql_str() {
    printf '%s' "$1" | sed "s/'/''/g"
}

escape_sql_ident() {
    printf '%s' "$1" | sed 's/`/``/g'
}

# Resolve both MARIADB_* and MYSQL_* variables (supporting *_FILE for each)
file_env 'MARIADB_ROOT_PASSWORD'
file_env 'MYSQL_ROOT_PASSWORD'
ROOT_PW="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"

file_env 'MARIADB_DATABASE'
file_env 'MYSQL_DATABASE'
DB_NAME="${MARIADB_DATABASE:-${MYSQL_DATABASE:-}}"

file_env 'MARIADB_USER'
file_env 'MYSQL_USER'
DB_USER="${MARIADB_USER:-${MYSQL_USER:-}}"

file_env 'MARIADB_PASSWORD'
file_env 'MYSQL_PASSWORD'
DB_PASS="${MARIADB_PASSWORD:-${MYSQL_PASSWORD:-}}"

ROOT_HOST="${MARIADB_ROOT_HOST:-${MYSQL_ROOT_HOST:-localhost}}"
ALLOW_EMPTY_ROOT="${MARIADB_ALLOW_EMPTY_ROOT_PASSWORD:-${MYSQL_ALLOW_EMPTY_ROOT_PASSWORD:-0}}"
RANDOM_ROOT="${MARIADB_RANDOM_ROOT_PASSWORD:-${MYSQL_RANDOM_ROOT_PASSWORD:-0}}"

DATADIR="/var/lib/mysql"
INITDB_PRIMARY="/docker-entrypoint-initdb.d"
INITDB_LEGACY="/var/lib/mysql-initdb.d"

ensure_compat_symlinks() {
    mkdir -p "$DATADIR" "$INITDB_PRIMARY"

    if [ ! -e "/var/lib/mysql-data" ] && [ ! -L "/var/lib/mysql-data" ]; then
        ln -s "$DATADIR" /var/lib/mysql-data
    fi

    if [ ! -e "$INITDB_LEGACY" ] && [ ! -L "$INITDB_LEGACY" ]; then
        ln -s "$INITDB_PRIMARY" "$INITDB_LEGACY"
    fi
}

if [ -z "${SOCKET:-}" ]; then
    SOCKET="$(mariadbd --help --verbose 2>/dev/null | awk '$1 == "socket" {print $2; exit}')"
    SOCKET="${SOCKET:-/run/mysqld/mysqld.sock}"
fi

SOCKET_DIR="$(dirname "$SOCKET")"
mkdir -p "$SOCKET_DIR"
ensure_compat_symlinks
chown -R mysql:mysql "$SOCKET_DIR" "$DATADIR"

cleanup_tmp_db() {
    if [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -f "${auth_cnf:-}"
}

run_init_dir() {
    dir="$1"
    [ -d "$dir" ] || return 0

    for f in "$dir"/*; do
        [ -e "$f" ] || continue
        case "$f" in
            *.sh)
                if [ -x "$f" ]; then
                    echo "Running init script: $f"
                    "$f"
                else
                    echo "Sourcing init script: $f"
                    ( . "$f" )
                fi
                ;;
            *.sql)
                echo "Importing SQL file: $f"
                if [ -n "$DB_NAME" ]; then
                    mariadb --defaults-extra-file="$auth_cnf" "$DB_NAME" < "$f"
                else
                    mariadb --defaults-extra-file="$auth_cnf" < "$f"
                fi
                ;;
            *.sql.gz)
                echo "Importing compressed SQL file: $f"
                if [ -n "$DB_NAME" ]; then
                    gunzip -c "$f" | mariadb --defaults-extra-file="$auth_cnf" "$DB_NAME"
                else
                    gunzip -c "$f" | mariadb --defaults-extra-file="$auth_cnf"
                fi
                ;;
            *)
                echo "Ignoring unrecognized file: $f"
                ;;
        esac
    done
}

if [ ! -d "$DATADIR/mysql" ]; then
    if [ -z "$ROOT_PW" ] && [ "$ALLOW_EMPTY_ROOT" != "1" ] && [ "$RANDOM_ROOT" != "1" ]; then
        echo "Error: MARIADB_ROOT_PASSWORD(_FILE) or MYSQL_ROOT_PASSWORD(_FILE) must be set (or enable empty/random root)." >&2
        exit 1
    fi

    if [ "$RANDOM_ROOT" = "1" ] && [ -z "$ROOT_PW" ]; then
        if command -v od >/dev/null 2>&1; then
            ROOT_PW="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
        else
            ROOT_PW="$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')"
        fi
        echo "Generated random MariaDB root password: $ROOT_PW"
    fi

    if [ -n "$DB_USER" ] && [ -z "$DB_PASS" ]; then
        echo "Error: MARIADB_PASSWORD(_FILE) or MYSQL_PASSWORD(_FILE) must be set when specifying a user." >&2
        exit 1
    fi

    echo "Initializing MariaDB data directory..."
    mariadb-install-db --user=mysql --datadir="$DATADIR" --skip-test-db --force > /dev/null

    trap cleanup_tmp_db EXIT INT TERM

    # Bypass grant checks during bootstrap so initial root credentials can be set reliably
    mariadbd --user=mysql --datadir="$DATADIR" --socket="$SOCKET" --skip-networking --skip-grant-tables &
    pid="$!"

    ready=0
    i=30
    while [ "$i" -gt 0 ]; do
        if mariadb-admin --socket="$SOCKET" ping --silent >/dev/null 2>&1; then
            ready=1
            break
        fi
        i=$((i - 1))
        sleep 1
    done

    if [ "$ready" -ne 1 ]; then
        echo "Error: MariaDB failed to start during initialization." >&2
        exit 1
    fi

    DB_NAME_IDENT="$(escape_sql_ident "$DB_NAME")"
    DB_USER_SQL="$(escape_sql_str "$DB_USER")"
    DB_PASS_SQL="$(escape_sql_str "$DB_PASS")"
    ROOT_HOST_SQL="$(escape_sql_str "$ROOT_HOST")"

    if [ -n "$ROOT_PW" ]; then
        ROOT_PW_SQL="$(escape_sql_str "$ROOT_PW")"
        mariadb --socket="$SOCKET" -u root <<-EOSQL
            SET PASSWORD FOR 'root'@'localhost' = PASSWORD('${ROOT_PW_SQL}');
            FLUSH PRIVILEGES;
EOSQL
        if [ "$ROOT_HOST" != "localhost" ]; then
            mariadb --socket="$SOCKET" -u root <<-EOSQL
                CREATE USER IF NOT EXISTS 'root'@'${ROOT_HOST_SQL}' IDENTIFIED BY '${ROOT_PW_SQL}';
                GRANT ALL PRIVILEGES ON *.* TO 'root'@'${ROOT_HOST_SQL}' WITH GRANT OPTION;
                FLUSH PRIVILEGES;
EOSQL
        fi
    else
        mariadb --socket="$SOCKET" -u root -e "FLUSH PRIVILEGES;"
    fi

    if [ -n "$DB_NAME" ]; then
        mariadb --socket="$SOCKET" -u root <<-EOSQL
            CREATE DATABASE IF NOT EXISTS \`${DB_NAME_IDENT}\`;
EOSQL
    fi

    auth_cnf="$(mktemp "$SOCKET_DIR/mariadb-auth.XXXXXX")"
    chmod 600 "$auth_cnf"
    chown mysql:mysql "$auth_cnf"
    {
        printf '[client]\n'
        printf 'socket=%s\n' "$SOCKET"
        printf 'user=root\n'
        if [ -n "$ROOT_PW" ]; then
            printf 'password=%s\n' "$ROOT_PW"
        fi
    } > "$auth_cnf"

    if [ -n "$DB_USER" ] && [ -n "$DB_PASS" ]; then
        mariadb --defaults-extra-file="$auth_cnf" <<-EOSQL
            CREATE USER IF NOT EXISTS '${DB_USER_SQL}'@'%' IDENTIFIED BY '${DB_PASS_SQL}';
EOSQL
        if [ -n "$DB_NAME" ]; then
            mariadb --defaults-extra-file="$auth_cnf" <<-EOSQL
                GRANT ALL PRIVILEGES ON \`${DB_NAME_IDENT}\`.* TO '${DB_USER_SQL}'@'%';
EOSQL
        fi
        mariadb --defaults-extra-file="$auth_cnf" -e "FLUSH PRIVILEGES;"
    fi

    run_init_dir "$INITDB_PRIMARY"
    if [ "$(readlink -f "$INITDB_LEGACY" 2>/dev/null || echo "$INITDB_LEGACY")" != "$(readlink -f "$INITDB_PRIMARY" 2>/dev/null || echo "$INITDB_PRIMARY")" ]; then
        run_init_dir "$INITDB_LEGACY"
    fi

    # Shut down the temporary --skip-grant-tables daemon before starting normal mode
    mariadb-admin --socket="$SOCKET" -u root shutdown
    wait "$pid"
    unset pid
    cleanup_tmp_db
    trap - EXIT INT TERM
    echo "MariaDB initialization complete."
fi

unset MARIADB_ROOT_PASSWORD MYSQL_ROOT_PASSWORD MARIADB_PASSWORD MYSQL_PASSWORD ROOT_PW DB_PASS

exec mariadbd --user=mysql --datadir="$DATADIR" --socket="$SOCKET" --bind-address=0.0.0.0
