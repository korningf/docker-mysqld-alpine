#!/usr/bin/env bash
set -euo pipefail

# Configuration
REGISTRY_USER="${DOCKER_USER:-korningf}"
IMAGE_NAME="docker-mysqld-alpine"
TAG="${IMAGE_TAG:-latest}"
FULL_IMAGE="${REGISTRY_USER}/${IMAGE_NAME}:${TAG}"
LOCAL_IMAGE="${IMAGE_NAME}:${TAG}"

CONTAINER_NAME="${CONTAINER_NAME:-mysqld-alpine}"
VOLUME_NAME="${VOLUME_NAME:-mysql-data}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
SOCKET="${SOCKET:-/run/mysqld/mysqld.sock}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<EOF
Usage: $0 <command>

Compose & Runtime:
  up          Start the stack with Docker Compose
  down        Stop and remove the Compose stack
  logs        Follow Compose logs
  health      Check socket health via mariadb-admin ping

Database Management:
  init        Start ${CONTAINER_NAME} and wait until cold-boot/init completes
  reset       Stop/remove ${CONTAINER_NAME} and delete ${VOLUME_NAME} volume

Image Management:
  build       Build ${FULL_IMAGE} locally
  publish     Build and push ${FULL_IMAGE} to the registry
  clean       Remove loaded ${FULL_IMAGE} (and local alias) and prune unused images

Verification:
  smoke       Run an isolated cold-boot, init, ignore, and restart smoke test

Environment Overrides:
  DOCKER_USER   Registry username/namespace (default: ${REGISTRY_USER})
  IMAGE_TAG     Image tag (default: ${TAG})
  CONTAINER_NAME Container name for init/reset/health (default: ${CONTAINER_NAME})
  VOLUME_NAME   Data volume name for init/reset (default: ${VOLUME_NAME})
  COMPOSE_FILE  Compose file path (default: ${COMPOSE_FILE})
  SOCKET        MariaDB Unix socket path (default: ${SOCKET})
EOF
    exit 1
}

wait_for_socket() {
    local name="$1"
    local retries="${2:-60}"
    local i="$retries"
    while [ "$i" -gt 0 ]; do
        if docker exec "$name" mariadb-admin --socket="${SOCKET}" ping --silent >/dev/null 2>&1; then
            return 0
        fi
        i=$((i - 1))
        sleep 1
    done
    echo "Error: Container '${name}' did not become ready on ${SOCKET}." >&2
    docker logs --tail 50 "$name" >&2 || true
    return 1
}

cmd_up() {
    docker compose -f "${SCRIPT_DIR}/${COMPOSE_FILE}" up -d
}

cmd_down() {
    docker compose -f "${SCRIPT_DIR}/${COMPOSE_FILE}" down
}

cmd_logs() {
    docker compose -f "${SCRIPT_DIR}/${COMPOSE_FILE}" logs -f
}

cmd_health() {
    docker exec "${CONTAINER_NAME}" mariadb-admin --socket="${SOCKET}" ping --silent
}

build_image() {
    echo "Building ${FULL_IMAGE}..."
    docker build -t "${FULL_IMAGE}" "${SCRIPT_DIR}"
}

publish_image() {
    if [ -z "${REGISTRY_USER}" ]; then
        echo "Error: DOCKER_USER / REGISTRY_USER cannot be empty." >&2
        exit 1
    fi
    build_image
    echo "Pushing ${FULL_IMAGE}..."
    docker push "${FULL_IMAGE}"
}

clean_images() {
    echo "Stopping/removing container '${CONTAINER_NAME}' if present..."
    docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true

    for img in "${FULL_IMAGE}" "${LOCAL_IMAGE}"; do
        if docker image inspect "${img}" >/dev/null 2>&1; then
            echo "Removing image '${img}'..."
            docker rmi -f "${img}"
        else
            echo "Image '${img}' not loaded; skipping."
        fi
    done

    echo "Pruning dangling/unused Docker images..."
    docker image prune -f
}

init_database() {
    local volume_args=(-v "${VOLUME_NAME}:/var/lib/mysql")
    if [ -d "${SCRIPT_DIR}/mysql-initdb.d" ]; then
        echo "Mounting ${SCRIPT_DIR}/mysql-initdb.d -> /docker-entrypoint-initdb.d..."
        volume_args+=(-v "${SCRIPT_DIR}/mysql-initdb.d:/docker-entrypoint-initdb.d:ro")
    fi

    if docker ps -a --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
        if docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null | grep -qx 'true'; then
            echo "Container '${CONTAINER_NAME}' is already running."
        else
            echo "Starting existing container '${CONTAINER_NAME}'..."
            docker start "${CONTAINER_NAME}" >/dev/null
        fi
    else
        echo "Initializing and starting '${CONTAINER_NAME}' from ${FULL_IMAGE}..."
        docker run -d \
            --name "${CONTAINER_NAME}" \
            -e MYSQL_ROOT_PASSWORD=supersecret \
            -e MYSQL_DATABASE=myapp \
            -e MYSQL_USER=appuser \
            -e MYSQL_PASSWORD=apppassword \
            "${volume_args[@]}" \
            -p 3306:3306 \
            "${FULL_IMAGE}" >/dev/null
    fi

    wait_for_socket "${CONTAINER_NAME}" 60
    echo "Database '${CONTAINER_NAME}' is ready on ${SOCKET} (port 3306)."
}

reset_environment() {
    echo "Removing container '${CONTAINER_NAME}'..."
    docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true

    if docker volume inspect "${VOLUME_NAME}" >/dev/null 2>&1; then
        echo "Removing volume '${VOLUME_NAME}'..."
        docker volume rm "${VOLUME_NAME}"
    else
        echo "Volume '${VOLUME_NAME}' does not exist; skipping."
    fi
}

smoke_test() {
    local smoke_name="${CONTAINER_NAME}-smoke-$$"
    local smoke_vol="${VOLUME_NAME}-smoke-$$"
    local tmp_init
    tmp_init="$(mktemp -d)"
    local root_pw="SmokeRoot!123"
    local app_pw="SmokeApp!123"
    local rc=0

    cleanup() {
        docker rm -f "${smoke_name}" >/dev/null 2>&1 || true
        docker volume rm "${smoke_vol}" >/dev/null 2>&1 || true
        rm -rf "${tmp_init}"
    }
    trap cleanup RETURN

    printf 'CREATE TABLE smoke (id INT PRIMARY KEY);\n' > "${tmp_init}/01-init.sql"
    printf '#!/bin/sh\necho "SMOKE_HOOK_OK"\n' > "${tmp_init}/02-hook.sh"
    chmod 0755 "${tmp_init}/02-hook.sh"
    : > "${tmp_init}/99-ignore.sql.gz"

    echo "Running smoke test against ${FULL_IMAGE}..."
    docker volume create "${smoke_vol}" >/dev/null
    docker run -d \
        --name "${smoke_name}" \
        -e MYSQL_ROOT_PASSWORD="${root_pw}" \
        -e MYSQL_DATABASE="myapp" \
        -e MYSQL_USER="appuser" \
        -e MYSQL_PASSWORD="${app_pw}" \
        -v "${smoke_vol}:/var/lib/mysql" \
        -v "${tmp_init}:/docker-entrypoint-initdb.d:ro" \
        "${FULL_IMAGE}" >/dev/null

    wait_for_socket "${smoke_name}" 60

    local logs
    logs="$(docker logs "${smoke_name}" 2>&1)"
    grep -q '01-init.sql' <<<"${logs}" || { echo "FAIL: 01-init.sql did not run" >&2; rc=1; }
    grep -q 'SMOKE_HOOK_OK' <<<"${logs}" || { echo "FAIL: 02-hook.sh did not run" >&2; rc=1; }
    grep -qE 'ignoring .*/99-ignore\.sql\.gz' <<<"${logs}" || { echo "FAIL: 99-ignore.sql.gz was not ignored" >&2; rc=1; }

    if docker exec "${smoke_name}" ps aux 2>/dev/null | grep -qF -- "${root_pw}"; then
        echo "FAIL: root password leaked in process list" >&2
        rc=1
    fi

    docker restart "${smoke_name}" >/dev/null
    wait_for_socket "${smoke_name}" 60

    local tables
    tables="$(docker exec -e MYSQL_PWD="${app_pw}" "${smoke_name}" \
        mariadb --socket="${SOCKET}" -u appuser -D myapp -N -e 'SHOW TABLES;')"
    if [ "${tables}" != "smoke" ]; then
        echo "FAIL: expected table 'smoke' after restart, got '${tables}'" >&2
        rc=1
    fi

    local restart_logs
    restart_logs="$(docker logs "${smoke_name}" 2>&1 | tail -n 30)"
    if grep -q 'Initializing database' <<<"${restart_logs}"; then
        echo "FAIL: database re-initialized on restart" >&2
        rc=1
    fi

    if [ "${rc}" -eq 0 ]; then
        echo "SMOKE TEST PASSED"
    fi
    return "${rc}"
}

case "${1:-}" in
    up)
        cmd_up
        ;;
    down)
        cmd_down
        ;;
    logs|loags)
        cmd_logs
        ;;
    health)
        cmd_health
        ;;
    init)
        init_database
        ;;
    reset|--reset)
        reset_environment
        ;;
    build|-b|--build)
        build_image
        ;;
    publish|-p|--publish)
        publish_image
        ;;
    clean|-c|--clean)
        clean_images
        ;;
    smoke|-s|--smoke)
        smoke_test
        ;;
    *)
        usage
        ;;
esac
