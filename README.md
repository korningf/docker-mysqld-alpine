# docker-mysqld-alpine

A minimal, auditable MariaDB server image built directly on the official `alpine:3.21` base image. Designed as a lightweight, zero-trust drop-in replacement for the official `mysql` / `mariadb` containers with full support for Docker Secrets and Kubernetes `StatefulSet` deployments.

## Quick Start

### Using `manage.sh`
```bash
chmod +x entrypoint.sh manage.sh

# Build locally
./manage.sh build

# Run locally (uses named volume 'mysql-data' and mounts './mysql-initdb.d' if present)
./manage.sh run

# Wipe container and 'mysql-data' volume to re-run init scripts cleanly
./manage.sh reset

# Build and push to a container registry
DOCKER_USER=youruser IMAGE_TAG=1.0.0 ./manage.sh publish
```

### Using Docker Compose (with Secrets)
```yaml
services:
  db:
    image: docker-mysqld-alpine:latest
    container_name: mysqld-alpine
    restart: unless-stopped
    ports:
      - "3306:3306"
    environment:
      MYSQL_ROOT_PASSWORD_FILE: /run/secrets/db_root_password
      MYSQL_DATABASE: myapp
      MYSQL_USER: appuser
      MYSQL_PASSWORD_FILE: /run/secrets/db_user_password
    secrets:
      - db_root_password
      - db_user_password
    volumes:
      - mysql-data:/var/lib/mysql
      - ./mysql-initdb.d:/var/lib/mysql-initdb.d
    healthcheck:
      test: ["CMD-SHELL", "mariadb-admin ping -h localhost -uroot -p\"(cat MYSQL_ROOT_PASSWORD_FILE)\""]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 20s

secrets:
  db_root_password:
    file: ./secrets/root_password.txt
  db_user_password:
    file: ./secrets/user_password.txt

volumes:
  mysql-data:
    name: mysql-data
```

### Using Kubernetes (`StatefulSet` + PVC + Optional `ConfigMap`)
Deploy using the included `k8s-statefulset.yaml`:

```bash
kubectl apply -f k8s-statefulset.yaml
```

* **Secrets:** Mounted read-only at `/run/secrets/mariadb` and read via `MYSQL_ROOT_PASSWORD_FILE` and `MYSQL_PASSWORD_FILE`.
* **Persistent Storage:** Dynamically provisioned via `volumeClaimTemplates` as `mysql-data` (`10Gi`, `ReadWriteOnce`) with `fsGroup: 101` so Alpine's `mysql` user/group can write to block storage.
* **Conditional Init Scripts:** The `mariadb-initdb` `ConfigMap` volume uses `optional: true`. If you omit the `ConfigMap` from your cluster, the Pod still starts cleanly; if you create it (`kubectl create configmap mariadb-initdb --from-file=./mysql-initdb.d/`), its files are mounted to `/var/lib/mysql-initdb.d` and executed on first boot.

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

## Environment Variables & Secrets

Both `MARIADB_*` and `MYSQL_*` prefixes are supported (`MARIADB_*` takes precedence if both are set). Every variable also supports a `*_FILE` suffix to load its value from a mounted secret file (mutually exclusive with the plain variable). Variables are evaluated only on first boot when `/var/lib/mysql` is empty.

| Variable | Secret File Variant | Required | Description |
| :--- | :--- | :---: | :--- |
| `MYSQL_ROOT_PASSWORD` / `MARIADB_ROOT_PASSWORD` | `*_FILE` | **Yes** (first boot) | Password for the `root` user (`root@localhost` and `root@%`). |
| `MYSQL_DATABASE` / `MARIADB_DATABASE` | `*_FILE` | No | Name of a database to create automatically on first boot. |
| `MYSQL_USER` / `MARIADB_USER` | `*_FILE` | No | Name of an additional non-root user to create. Requires `*_PASSWORD(_FILE)`. |
| `MYSQL_PASSWORD` / `MARIADB_PASSWORD` | `*_FILE` | Conditional | Password for the non-root user. Grants full privileges on `*_DATABASE` if set. |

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
