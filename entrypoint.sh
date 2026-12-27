#!/bin/sh
set -eu

# Official-style file_env: reads <VAR>_FILE if set, exports <VAR>, unsets <VAR>_FILE
file_env() {
    var="$1"
    file_var="${var}_FILE"
    default="${2:-}"

    eval "val=\${$var-}"
    eval "file_val=\${$file_var-}"

    if [ -n "$val" ] && [ -n "$file_val" ]; then
        echo "Error: both $var and $file_var are set (are exclusive)" >&2
        exit 1
    fi

    if [ -n "$file_val" ]; then
        if [ ! -r "$file_val" ]; then
            echo "Error: secret file '$file_val' for $var is not readable" >&2
            exit 1
        fi
        val="$(tr -d '\r' < "$file_val")"
        val="${val%
}"
    elif [ -z "$val" ]; then
        val="$default"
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

DATA_DIR="/var/lib/mysql"
INIT_DIR="/var/lib/mysql-initdb.d"
SOCKET="${SOCKET:-/run/mysqld/mysqld.sock}"

BOOTSTRAPPED=0
init_sql=""
pid=""

mkdir -p /run/mysqld "$DATA_DIR" "$INIT_DIR"
[ -e /var/lib/mysql-data ] || [ -L /var/lib/mysql-data ] || ln -s "$DATA_DIR" /var/lib/mysql-data
# Symlink to /docker-entrypoint-initdb.d for compatibility with Docker Compose and Kubernetes
[ -e /docker-entrypoint-initdb.d ] || [ -L /docker-entrypoint-initdb.d ] || ln -s "$INIT_DIR" /docker-entrypoint-initdb.d
chown -R mysql:mysql /run/mysqld "$DATA_DIR"

cleanup_init() {
    if [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -f "${init_sql:-}"
}

wait_for_db() {
    i=60
    while [ "$i" -gt 0 ]; do
        mariadb-admin --socket="$SOCKET" ping --silent >/dev/null 2>&1 && return 0
        i=$((i - 1))
        sleep 1
    done
    echo "error: temporary server failed to start" >&2
    exit 1
}

init_secrets() {
    file_env 'MYSQL_ROOT_PASSWORD'
    file_env 'MYSQL_DATABASE'
    file_env 'MYSQL_USER'
    file_env 'MYSQL_PASSWORD'

    if [ ! -d "$DATA_DIR/mysql" ] && [ -z "${MYSQL_ROOT_PASSWORD:-}" ]; then
        echo "error: MYSQL_ROOT_PASSWORD (or MYSQL_ROOT_PASSWORD_FILE) is required for initialization" >&2
        exit 1
    fi

    if [ -n "${MYSQL_USER:-}" ] && [ -z "${MYSQL_PASSWORD:-}" ]; then
        echo "error: MYSQL_USER specified without password" >&2
        exit 1
    fi
}

init_database() {
    [ -d "$DATA_DIR/mysql" ] && return 0

    echo "Initializing database"
    mariadb-install-db --user=mysql --datadir="$DATA_DIR" --skip-test-db --force >/dev/null

    trap cleanup_init EXIT INT TERM

    init_sql="$(mktemp /run/mysqld/init.XXXXXX.sql)"
    chmod 600 "$init_sql"
    chown mysql:mysql "$init_sql"
    {
        printf 'FLUSH PRIVILEGES;\n'
        printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$(escape_sql_str "$MYSQL_ROOT_PASSWORD")"
        [ -n "${MYSQL_DATABASE:-}" ] && printf 'CREATE DATABASE IF NOT EXISTS `%s`;\n' "$(escape_sql_ident "$MYSQL_DATABASE")"
        if [ -n "${MYSQL_USER:-}" ] && [ -n "${MYSQL_PASSWORD:-}" ]; then
            printf "CREATE USER IF NOT EXISTS '%s'@'%%' IDENTIFIED BY '%s';\n" \
                "$(escape_sql_str "$MYSQL_USER")" \
                "$(escape_sql_str "$MYSQL_PASSWORD")"
            [ -n "${MYSQL_DATABASE:-}" ] && printf "GRANT ALL PRIVILEGES ON `%s`.* TO '%s'@'%%';\n" \
                "$(escape_sql_ident "$MYSQL_DATABASE")" \
                "$(escape_sql_str "$MYSQL_USER")"
        fi
        printf 'FLUSH PRIVILEGES;\n'
    } > "$init_sql"

    mariadbd --user=mysql --datadir="$DATA_DIR" --socket="$SOCKET" --skip-networking --init-file="$init_sql" &
    pid="$!"
    wait_for_db

    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb-admin --socket="$SOCKET" -u root shutdown
    wait "$pid"
    unset pid
    rm -f "$init_sql"
    init_sql=""
    BOOTSTRAPPED=1
}

init_defaults() {
    :
}

init_scripts() {
    [ "$BOOTSTRAPPED" -eq 1 ] || return 0
    dir="$1"
    [ -d "$dir" ] || return 0

    mariadbd --user=mysql --datadir="$DATA_DIR" --socket="$SOCKET" --skip-networking &
    pid="$!"
    wait_for_db

    LC_ALL=C find "$dir" -maxdepth 1 \( -type f -o -type l \) -print0 | sort -z | while IFS= read -r -d '' path; do
        name="${path##*/}"
        case "$name" in
            *[!0-9a-z._-]*|*" "*)
                echo "$0: skipping non-POSIX/uppercase/spaced init file: $path" >&2
                continue
                ;;
        esac

        case "$name" in
            *.sh)
                if [ -x "$path" ]; then
                    echo "$0: running $path"
                    "$path"
                else
                    echo "$0: sourcing $path"
                    ( . "$path" )
                fi
                ;;
            *.sql)
                echo "$0: running $path"
                if [ -n "${MYSQL_DATABASE:-}" ]; then
                    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb --socket="$SOCKET" -u root "$MYSQL_DATABASE" < "$path"
                else
                    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb --socket="$SOCKET" -u root < "$path"
                fi
                ;;
            *)
                echo "$0: ignoring $path"
                ;;
        esac
    done

    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb-admin --socket="$SOCKET" -u root shutdown
    wait "$pid"
    unset pid
    cleanup_init
    trap - EXIT INT TERM
    echo "Database initialization complete"
}

init_secrets
init_database
init_defaults
init_scripts "$INIT_DIR"

exec mariadbd --user=mysql --datadir="$DATA_DIR" --socket="$SOCKET" --bind-address=0.0.0.0
