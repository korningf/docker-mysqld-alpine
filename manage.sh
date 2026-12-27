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
SECRETS_DIR="${SECRETS_DIR:-}"
CONFIGMAP_NAME="${CONFIGMAP_NAME:-mariadb-config}"
KUBE_NAMESPACE="${KUBE_NAMESPACE:-default}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_ARGS=(-f "${SCRIPT_DIR}/${COMPOSE_FILE}")
[ -n "${SECRETS_DIR}" ] || SECRETS_DIR="${SCRIPT_DIR}/secrets"

usage() {
    cat <<EOF
Usage: $0 <command>

Image:
  build       Build ${FULL_IMAGE} locally
  dist        Build and push ${FULL_IMAGE} to the registry
  clean       Remove loaded ${FULL_IMAGE} (and local alias)

Configure:
  config      Configure service (Docker Secrets / K8S ConfigMap)
  clean       remove all configured secrets and config maps
    
Compose:
  up          Configure, Start, and Init the Database stack
  down        Gracefully Stop the Database stack 
  reset       Forcibly kill stack, purge orphans, logs, volumes, secrets

Runtime:
  init        Init the service and Start the Database stack
  halt        Halt the service and stop the Database stack
  
  start       Start the Database stack via Docker compose
  stop        Gracefully flush and Stop the Database stack

  flush       Commit transactions, Flush buffers and logs   
  kill        forcibly kill stack and service, purge orphans

  logs        follow logs
  purge       purge logs

Verification:
  ping        Check socket health via mariadb-admin ping
  schema      Show the database schema (SHOW TABLE)
  struct      Show the db creation DDL (SHOW CREATE TABLE DDL)



Environment Overrides:
  DOCKER_USER     Registry username/namespace (default: ${REGISTRY_USER})
  IMAGE_TAG       Image tag (default: ${TAG})
  SERVICE_NAME    Compose service name (default: ${SERVICE_NAME})
  CONTAINER_NAME  Container name for health/ping fallback (default: ${CONTAINER_NAME})
  VOLUME_NAME     Named volume for schema/reset (default: ${VOLUME_NAME})
  COMPOSE_FILE    Compose file path (default: ${COMPOSE_FILE})
  SOCKET          MariaDB Unix socket path (default: ${SOCKET})
  SECRETS_DIR     Directory for secret files (default: ${SECRETS_DIR})
  CONFIGMAP_NAME  Kubernetes ConfigMap name (default: ${CONFIGMAP_NAME})
  KUBE_NAMESPACE  Kubernetes namespace (default: ${KUBE_NAMESPACE})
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

target_container() {
    local cid
    cid="$(compose_container_id)"
    if [ -n "${cid}" ]; then
        printf '%s' "${cid}"
    else
        printf '%s' "${CONTAINER_NAME}"
    fi
}

cmd_up() {
    docker compose "${COMPOSE_ARGS[@]}" up -d
}

cmd_down() {
    docker compose "${COMPOSE_ARGS[@]}" down
}

cmd_halt() {
    local cid
    cid="$(compose_container_id)"
    if [ -n "${cid}" ]; then
        echo "Halting Compose service '${SERVICE_NAME}' (${cid})..."
        docker compose "${COMPOSE_ARGS[@]}" stop "${SERVICE_NAME}"
    elif docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null | grep -qx 'true'; then
        echo "Halting container '${CONTAINER_NAME}'..."
        docker stop "${CONTAINER_NAME}" >/dev/null
    else
        echo "Database '${CONTAINER_NAME}' is not running; skipping."
    fi
}

cmd_logs() {
    docker compose "${COMPOSE_ARGS[@]}" logs -f "${SERVICE_NAME}"
}

build_image() {
    echo "Building ${FULL_IMAGE}..."
    docker build -t "${FULL_IMAGE}" "${SCRIPT_DIR}"
}

dist_image() {
    if [ -z "${REGISTRY_USER}" ]; then
        echo "Error: DOCKER_USER / REGISTRY_USER cannot be empty." >&2
        exit 1
    fi
    build_image
    echo "Pushing ${FULL_IMAGE}..."
    docker push "${FULL_IMAGE}"
}

clean_image() {
    echo "Stopping Database stack if running..."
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
    echo "Stopping Database stack and removing stack volumes..."
    docker compose "${COMPOSE_ARGS[@]}" down -v --remove-orphans

    if docker volume inspect "${VOLUME_NAME}" >/dev/null 2>&1; then
        echo "Removing volume '${VOLUME_NAME}'..."
        docker volume rm "${VOLUME_NAME}"
    fi
}

prompt_secret() {
    local var_name="$1"
    local label="$2"
    local default_val="${3:-}"
    local current_val="${!var_name:-}"
    local input=""

    if [ -n "${current_val}" ]; then
        printf '%s [already set in env, press Enter to keep]: ' "${label}" >&2
        read -r input
        if [ -z "${input}" ]; then
            printf '%s' "${current_val}"
            return 0
        fi
    elif [ -n "${default_val}" ]; then
        printf '%s [%s]: ' "${label}" "${default_val}" >&2
        read -r input
        if [ -z "${input}" ]; then
            printf '%s' "${default_val}"
            return 0
        fi
    else
        printf '%s: ' "${label}" >&2
        read -r -s input
        echo >&2
    fi

    printf '%s' "${input}"
}

write_secret_file() {
    local path="$1"
    local value="$2"
    printf '%s' "${value}" > "${path}"
    chmod 0600 "${path}"
}

ensure_docker_secret() {
    local name="$1"
    local file_path="$2"

    if ! docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -qx 'active'; then
        return 0
    fi

    if docker secret inspect "${name}" >/dev/null 2>&1; then
        echo "Docker secret '${name}' already exists; skipping."
    else
        echo "Creating Docker secret '${name}'..."
        docker secret create "${name}" "${file_path}" >/dev/null
    fi
}

ensure_configmap() {
    local db_name="$1"
    local db_user="$2"

    if ! command -v kubectl >/dev/null 2>&1; then
        echo "kubectl not found; skipping ConfigMap."
        return 0
    fi

    if ! kubectl cluster-info >/dev/null 2>&1; then
        echo "No reachable Kubernetes cluster; skipping ConfigMap."
        return 0
    fi

    echo "Applying ConfigMap '${CONFIGMAP_NAME}' in namespace '${KUBE_NAMESPACE}'..."
    kubectl create configmap "${CONFIGMAP_NAME}" \
        --namespace="${KUBE_NAMESPACE}" \
        --from-literal="MYSQL_DATABASE=${db_name}" \
        --from-literal="MYSQL_USER=${db_user}" \
        --from-literal="SOCKET=${SOCKET}" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

cmd_config() {
    local root_pw app_pw db_name db_user

    mkdir -p "${SECRETS_DIR}"
    chmod 0700 "${SECRETS_DIR}"

    root_pw="$(prompt_secret "MYSQL_ROOT_PASSWORD" "MariaDB root password")"
    app_pw="$(prompt_secret "MYSQL_PASSWORD" "MariaDB app user password")"
    db_name="$(prompt_secret "MYSQL_DATABASE" "Database name" "appdb")"
    db_user="$(prompt_secret "MYSQL_USER" "App username" "appuser")"

    if [ -z "${root_pw}" ]; then
        echo "Error: MYSQL_ROOT_PASSWORD cannot be empty." >&2
        return 1
    fi

    write_secret_file "${SECRETS_DIR}/mysql_root_password.txt" "${root_pw}"
    if [ -n "${app_pw}" ]; then
        write_secret_file "${SECRETS_DIR}/mysql_password.txt" "${app_pw}"
    fi

    ensure_docker_secret "mysql_root_password" "${SECRETS_DIR}/mysql_root_password.txt"
    if [ -n "${app_pw}" ]; then
        ensure_docker_secret "mysql_password" "${SECRETS_DIR}/mysql_password.txt"
    fi

    ensure_configmap "${db_name}" "${db_user}"

    echo "Configuration complete. Secret files written to ${SECRETS_DIR}."
}


cmd_health() {
    local cid
    cid="$(target_container)"
    docker exec "${cid}" mariadb-admin --socket="${SOCKET}" ping --silent
}


ping_db() {
    local cid db_user db_pass db_name
    cid="$(target_container)"

    if ! docker inspect -f '{{.State.Running}}' "${cid}" 2>/dev/null | grep -qx 'true'; then
        echo "Error: Container '${cid}' is not running. Start it with './manage.sh up' or './manage.sh init'." >&2
        return 1
    fi

    wait_for_socket "${cid}" 60

    db_user="${MYSQL_USER:-appuser}"
    db_pass="${MYSQL_PASSWORD:-${MYSQL_PWD:-}}"
    db_name="${MYSQL_DATABASE:-}"

    if [ -n "${db_pass}" ]; then
        if [ -n "${db_name}" ]; then
            docker exec -e MYSQL_PWD="${db_pass}" "${cid}" \
                mariadb --socket="${SOCKET}" -u "${db_user}" -D "${db_name}" -e "SELECT 1 AS ok;"
        else
            docker exec -e MYSQL_PWD="${db_pass}" "${cid}" \
                mariadb --socket="${SOCKET}" -u "${db_user}" -e "SELECT 1 AS ok;"
        fi
    else
        if [ -n "${db_name}" ]; then
            docker exec "${cid}" \
                mariadb --socket="${SOCKET}" -u "${db_user}" -D "${db_name}" -e "SELECT 1 AS ok;"
        else
            docker exec "${cid}" \
                mariadb --socket="${SOCKET}" -u "${db_user}" -e "SELECT 1 AS ok;"
        fi
    fi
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
    build)
        build_image
        ;;
    dist)
        dist_image
        ;;
    clean)
        clean_image
        ;;
    config)
        cmd_config
        ;;        
    up)
        cmd_up
        ;;
    down)
        cmd_down
        ;;
    halt)
        cmd_halt
        ;;
    logs)
        cmd_logs
        ;;
    health)
        cmd_health
        ;;
    init)
        init_database
        ;;
    reset)
        reset_environment
        ;;
    ping)
        ping_db
        ;;
    schema)
        schema
        ;;
    *)
        usage
        ;;
esac
