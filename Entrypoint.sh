#!/bin/sh
set -e

ROOT_PW="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}"
DB_NAME="${MARIADB_DATABASE:-$MYSQL_DATABASE}"
DB_USER="${MARIADB_USER:-$MYSQL_USER}"
DB_PASS="${MARIADB_PASSWORD:-$MYSQL_PASSWORD}"

# Initialize data directory if empty
if [ ! -d "/var/lib/mysql/mysql" ]; then
    if [ -z "$ROOT_PW" ]; then
        echo "Error: MARIADB_ROOT_PASSWORD or MYSQL_ROOT_PASSWORD must be set."
        exit 1
    fi

    if [ -n "$DB_USER" ] && [ -z "$DB_PASS" ]; then
        echo "Error: MARIADB_PASSWORD or MYSQL_PASSWORD must be set when specifying a user."
        exit 1
    fi

    echo "Initializing MariaDB data directory..."
    mariadb-install-db --user=mysql --datadir=/var/lib/mysql > /dev/null

    # Start temporary local-only server to configure users, database, and init scripts
    mariadbd --user=mysql --datadir=/var/lib/mysql --skip-networking &
    pid="$!"

    for i in $(seq 30 -1 0); do
        if mariadb-admin ping --silent; then
            break
        fi
        sleep 1
    done

    if [ "$i" = 0 ]; then
        echo "Error: MariaDB failed to start during initialization."
        exit 1
    fi

    # Configure root user and optional database
    mariadb -u root <<-EOSQL
        FLUSH PRIVILEGES;
        ALTER USER 'root'@'localhost' IDENTIFIED BY '${ROOT_PW}';
        CREATE USER IF NOT EXISTS 'root'@'%' IDENTIFIED BY '${ROOT_PW}';
        GRANT ALL PRIVILEGES ON *.* TO 'root'@'%' WITH GRANT OPTION;
        ${DB_NAME:+CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`; }
        FLUSH PRIVILEGES;
EOSQL

    # Configure optional non-root user
    if [ -n "$DB_USER" ] && [ -n "$DB_PASS" ]; then
        mariadb -u root -p"${ROOT_PW}" <<-EOSQL
            CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASS}';
            ${DB_NAME:+GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'%';}
            FLUSH PRIVILEGES;
EOSQL
    fi

    # Execute initialization scripts in /docker-entrypoint-initdb.d
    for f in /docker-entrypoint-initdb.d/*; do
        [ -e "$f" ] || continue
        case "$f" in
            *.sh)
                if [ -x "$f" ]; then
                    echo "Running init script: $f"
                    "$f"
                else
                    echo "Sourcing init script: $f"
                    . "$f"
                fi
                ;;
            *.sql)
                echo "Importing SQL file: $f"
                mariadb -u root -p"${ROOT_PW}" ${DB_NAME:+"$DB_NAME"} < "$f"
                ;;
            *.sql.gz)
                echo "Importing compressed SQL file: $f"
                gunzip -c "$f" | mariadb -u root -p"${ROOT_PW}" ${DB_NAME:+"$DB_NAME"}
                ;;
            *)
                echo "Ignoring unrecognized file: $f"
                ;;
        esac
    done

    mariadb-admin -u root -p"${ROOT_PW}" shutdown
    wait "$pid"
    echo "MariaDB initialization complete."
fi

# Start MariaDB in the foreground
exec mariadbd --user=mysql --datadir=/var/lib/mysql --bind-address=0.0.0.0
