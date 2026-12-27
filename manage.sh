#!/usr/bin/env bash
set -euo pipefail

# Configuration
REGISTRY_USER="${DOCKER_USER:-korningf}"
IMAGE_NAME="docker-mysqld-alpine"
TAG="${IMAGE_TAG:-latest}"
FULL_IMAGE="${REGISTRY_USER}/${IMAGE_NAME}:${TAG}"
LOCAL_IMAGE="${IMAGE_NAME}:${TAG}"

SERVICE_NAME="${SERVICE_NAME:-db}"
CONTAINER_NAME="${CONTAINER_NAME:-mariadb}"
VOLUME_NAME="${VOLUME_NAME:-mysql-data}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
SOCKET="${SOCKET:-/run/mysqld/mysqld.sock}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_ARGS=(-f "${SCRIPT_DIR}/${COMPOSE_FILE}")

usage() {
    cat <<EOF
Usage: $0 <command>

Compose & Runtime:
  up          Start the stack with Docker Compose
  down        Stop and remove the Compose stack
  logs        Follow Compose logs
  health      Check socket health via mariadb-admin ping

Database Management:
  init        Start the Compose stack and wait until cold-boot/init completes
  reset       Stop Compose stack (with volumes) and remove ${VOLUME_NAME} if present

Image Management:
  build       Build ${FULL_IMAGE} locally
  publish     Build and push ${FULL_IMAGE} to the registry
  clean       Remove loaded ${FULL_IMAGE} (and local alias)

Verification:
  smoke       Run a minimal isolated cold-boot and connection check
  schema      Print SHOW CREATE TABLE DDL for each table in the database

Environment Overrides:
  DOCKER_USER     Registry username/namespace (default: ${REGISTRY_USER})
  IMAGE_TAG       Image tag (default: ${TAG})
  SERVICE_NAME    Compose service name (default: ${SERVICE_NAME})
  CONTAINER_NAME  Container name for smoke/health fallback (default: ${CONTAINER_NAME})
  VOLUME_NAME     Named volume for smoke/reset (default: ${VOLUME_NAME})
  COMPOSE_FILE    Compose file path (default: ${COMPOSE_FILE})
  SOCKET          MariaDB Unix socket path (default: ${SOCKET})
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

compose_container_id() {
    docker compose "${COMPOSE_ARGS[@]}" ps -q "${SERVICE_NAME}" 2>/dev/null || true
}

cmd_up() {
    docker compose "${COMPOSE_ARGS[@]}" up -d
}

cmd_down() {
    docker compose "${COMPOSE_ARGS[@]}" down
}

cmd_logs() {
    docker compose "${COMPOSE_ARGS[@]}" logs -f "${SERVICE_NAME}"
}

cmd_health() {
    local cid
    cid="$(compose_container_id)"
    if [ -n "${cid}" ]; then
        docker exec "${cid}" mariadb-admin --socket="${SOCKET}" ping --silent
    else
        docker exec "${CONTAINER_NAME}" mariadb-admin --socket="${SOCKET}" ping --silent
    fi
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

clean_image() {
    echo "Stopping Compose stack if running..."
    docker compose "${COMPOSE_ARGS[@]}" down --remove-orphans 2>/dev/null || true

    for img in "${FULL_IMAGE}" "${LOCAL_IMAGE}"; do
        if docker image inspect "${img}" >/dev/null 2>&1; then
            echo "Removing image '${img}'..."
            docker rmi -f "${img}"
        else
            echo "Image '${img}' not loaded; skipping."
        fi
    done
}

init_database() {
    cmd_up
    local cid
    cid="$(compose_container_id)"
    if [ -z "${cid}" ]; then
        echo "Error: Compose service '${SERVICE_NAME}' did not produce a container." >&2
        return 1
    fi
    wait_for_socket "${cid}" 60
    echo "Database service '${SERVICE_NAME}' (${cid}) is ready on ${SOCKET}."
}

reset_environment() {
    echo "Stopping Compose stack and removing stack volumes..."
    docker compose "${COMPOSE_ARGS[@]}" down -v --remove-orphans

    if docker volume inspect "${VOLUME_NAME}" >/dev/null 2>&1; then
        echo "Removing volume '${VOLUME_NAME}'..."
        docker volume rm "${VOLUME_NAME}"
    fi
}

smoke() {
    local smoke_name="${CONTAINER_NAME}-smoke-$$"
    local smoke_vol="${VOLUME_NAME}-smoke-$$"
    local db_name="${MYSQL_DATABASE:-appdb}"
    local root_pw="${MYSQL_ROOT_PASSWORD:-SmokeRoot!123}"

    cleanup() {
        docker rm -f "${smoke_name}" >/dev/null 2>&1 || true
        docker volume rm "${smoke_vol}" >/dev/null 2>&1 || true
    }
    trap cleanup RETURN

    docker volume create "${smoke_vol}" >/dev/null
    docker run -d \
        --name "${smoke_name}" \
        -e MYSQL_ROOT_PASSWORD="${root_pw}" \
        -e MYSQL_DATABASE="${db_name}" \
        -v "${smoke_vol}:/var/lib/mysql" \
        "${FULL_IMAGE}" >/dev/null

    wait_for_socket "${smoke_name}" 60

    docker exec -e MYSQL_PWD="${root_pw}" "${smoke_name}" \
        mariadb --socket="${SOCKET}" -u root -D "${db_name}" -e "SELECT 1 AS ok;"
}

schema() {
    local smoke_name="${CONTAINER_NAME}-schema-$$"
    local smoke_vol="${VOLUME_NAME}-schema-$$"
    local db_name="${MYSQL_DATABASE:-appdb}"
    local root_pw="${MYSQL_ROOT_PASSWORD:-SmokeRoot!123}"
    local volume_args=(-v "${smoke_vol}:/var/lib/mysql")

    cleanup() {
        docker rm -f "${smoke_name}" >/dev/null 2>&1 || true
        docker volume rm "${smoke_vol}" >/dev/null 2>&1 || true
    }
    trap cleanup RETURN

    if [ -d "${SCRIPT_DIR}/mysql-initdb.d" ]; then
        volume_args+=(-v "${SCRIPT_DIR}/mysql-initdb.d:/docker-entrypoint-initdb.d:ro")
    fi

    docker volume create "${smoke_vol}" >/dev/null
    docker run -d \
        --name "${smoke_name}" \
        -e MYSQL_ROOT_PASSWORD="${root_pw}" \
        -e MYSQL_DATABASE="${db_name}" \
        "${volume_args[@]}" \
        "${FULL_IMAGE}" >/dev/null

    wait_for_socket "${smoke_name}" 60

    local tables table
    tables="$(docker exec -e MYSQL_PWD="${root_pw}" "${smoke_name}" \
        mariadb --socket="${SOCKET}" -u root -D "${db_name}" -N -B -e "SHOW TABLES;")"

    if [ -z "${tables}" ]; then
        echo "No tables found in database '${db_name}'."
        return 0
    fi

    while IFS= read -r table; do
        [ -n "${table}" ] || continue
        echo "--- ${db_name}.${table} ---"
        docker exec -e MYSQL_PWD="${root_pw}" "${smoke_name}" \
            mariadb --socket="${SOCKET}" -u root -D "${db_name}" -e "SHOW CREATE TABLE \`${table}\`\G"
    done <<< "${tables}"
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
        clean_image
        ;;
    smoke|-s|--smoke)
        smoke
        ;;
    schema)
        schema
        ;;
    *)
        usage
        ;;
esac
