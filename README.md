# docker-mysqld-alpine

A minimal, auditable MariaDB server image built directly on the official `alpine:3.21` base image. Designed as a lightweight, zero-trust drop-in replacement for the official `mysql` / `mariadb` containers.

## Quick Start

### Using `manage.sh`
```bash
chmod +x entrypoint.sh manage.sh

# Build locally
./manage.sh build

# Run locally (uses named volume 'mysql-data' and mounts './mysql-initdb.d' if present)
./manage.sh run

# Build and push to a container registry
DOCKER_USER=youruser IMAGE_TAG=1.0.0 ./manage.sh publish
```

### Using `docker run`
```bash
docker run -d \
  --name mysqld-alpine \
  -e MYSQL_ROOT_PASSWORD=supersecret \
  -e MYSQL_DATABASE=myapp \
  -e MYSQL_USER=appuser \
  -e MYSQL_PASSWORD=apppassword \
  -v mysql-data:/var/lib/mysql \
  -p 3306:3306 \
  docker-mysqld-alpine:latest
```

## Environment Variables

Both `MARIADB_*` and `MYSQL_*` prefixes are supported (`MARIADB_*` takes precedence if both are set). Variables are evaluated only on first boot when `/var/lib/mysql` is empty.

| Variable | Required | Description |
| :--- | :---: | :--- |
| `MYSQL_ROOT_PASSWORD` / `MARIADB_ROOT_PASSWORD` | **Yes** (first boot) | Password for the `root` user (`root@localhost` and `root@%`). |
| `MYSQL_DATABASE` / `MARIADB_DATABASE` | No | Name of a database to create automatically on first boot. |
| `MYSQL_USER` / `MARIADB_USER` | No | Name of an additional non-root user to create. Requires `*_PASSWORD`. |
| `MYSQL_PASSWORD` / `MARIADB_PASSWORD` | Conditional | Password for the non-root user. If `*_DATABASE` is set, the user is granted full privileges on that database. |

## Directories & Symlinks

To keep storage organized under `/var/lib` while remaining compatible with standard Docker Compose and Kubernetes manifests:

| Container Path | Type | Target / Purpose |
| :--- | :--- | :--- |
| `/var/lib/mysql` | Real Directory (`VOLUME`) | Persistent database data directory (`datadir`). |
| `/var/lib/mysql-initdb.d` | Real Directory | First-boot initialization scripts (`.sh`, `.sql`, `.sql.gz`). |
| `/docker-mysql-data` | Symlink | Points to `/var/lib/mysql`. |
| `/docker-entrypoint-initdb.d` | Symlink | Points to `/var/lib/mysql-initdb.d` (official image compatibility). |

## Initialization Scripts

When `/var/lib/mysql` is initialized for the first time, any files placed in `/var/lib/mysql-initdb.d` (or `/docker-entrypoint-initdb.d`) execute in alphabetical order:

* **`.sh`**: Executed if executable (`chmod +x`), otherwise sourced in the current shell.
* **`.sql`**: Imported via `mariadb`. Automatically targets `MYSQL_DATABASE` if set.
* **`.sql.gz`**: Decompressed and imported via `mariadb`. Automatically targets `MYSQL_DATABASE` if set.

To mount local initialization scripts:
```bash
mkdir -p ./mysql-initdb.d
# Add 01-schema.sql, 02-seed.sql, etc.
./manage.sh run
```
