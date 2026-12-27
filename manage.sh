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
POD_NAME="${POD_NAME:-${HOSTNAME:-${CONTAINER_NAME}}}"
VOLUME_NAME="${VOLUME_NAME:-mysql-data}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
SOCKET="${SOCKET:-/run/mysqld/mysqld.sock}"
LOGS_DIR="${LOGS_DIR:-}"
SECRETS_DIR="${SECRETS_DIR:-}"
CONFIGMAP_NAME="${CONFIGMAP_NAME:-mariadb-config}"
KUBE_NAMESPACE="${KUBE_NAMESPACE:-default}"
FORCE_RESET="${FORCE_RESET:-0}"

INGRESS_DRAIN_CMD="${INGRESS_DRAIN_CMD:-}"
INGRESS_ADMIT_CMD="${INGRESS_ADMIT_CMD:-}"
MIGRATE_CMD="${MIGRATE_CMD:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_ARGS=(-f "${SCRIPT_DIR}/${COMPOSE_FILE}")
[ -n "${LOGS_DIR}" ] || LOGS_DIR="${SCRIPT_DIR}/logs/mariadb"
[ -n "${SECRETS_DIR}" ] || SECRETS_DIR="${SCRIPT_DIR}/secrets"
INIT_STATUS_FILE="${LOGS_DIR}/init.status"
MANAGE_LOG_FILE="${LOGS_DIR}/manage.log"

resolve_role() {
    local target="${1:-${POD_NAME}}"
    local ordinal="${target##*-}"
    case "${ordinal}" in
        0|''|*[!0-9]*) printf 'primary' ;;
        *)               printf 'replica' ;;
    esac
}

ROLE="${ROLE:-$(resolve_role "${POD_NAME}")}"

load_secret_var() {
    local var_name="$1"
    local current="${!var_name:-}"
    if [ -n "${current}" ]; then
        printf '%s' "${current}"
        return 0
    fi
    local file_var="${var_name}_FILE"
    local file_path="${!file_var:-}"
    if [ -n "${file_path}" ] && [ -r "${file_path}" ]; then
        tr -d '\r' < "${file_path}"
    fi
}

usage() {
    cat <<EOF
Usage: $0 <command>

Image:
  build         Build ${FULL_IMAGE} locally (detached)
  dist          Build and push ${FULL_IMAGE} to the registry (detached)
  clean         Remove loaded ${FULL_IMAGE} (and local alias, detached)

Configure:
  config        Configure service (Docker Secrets / K8S ConfigMap, detached)
  reset         Remove configured secrets, ConfigMap, volumes, and logs (detached)

Control:
  up            Configure, Start, and Init the Database stack (detached)
  down          Gracefully Stop the Database stack (detached)

Operate:
  init          Rotate/flush existing logs, start the stack, and wait for socket (detached)
  halt          Drain ingress, fence/flush, and stop the Database stack (detached)
  start         Start the Database stack via Docker compose (detached)
  stop          Gracefully flush and Stop the Database stack (detached)
  flush         Commit transactions and flush tables/buffers (keeps logs intact)
  kill          Forcibly kill stack and service, purge orphans (detached)

Migrate:
  alter         todo
  drain         todo
  load          todo (db load)
  save          todo (db unload)
  scale         todo

Monitor:
  status        Show container runtime, socket health, role, and background init status
  logs          Follow logs
  purge         Purge logs (detached)
  ping          Check socket health via mariadb-admin / SELECT 1 as MYSQL_USER
  schema        Show the database schema (SHOW TABLES)
  struct        Show the db creation DDL (SHOW CREATE TABLE DDL)

Topology Hooks:
  POD_NAME=${POD_NAME} (role=${ROLE})
  INGRESS_DRAIN_CMD, INGRESS_ADMIT_CMD, MIGRATE_CMD
EOF
    exit 1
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

is_running() {
    local name="$1"
    docker inspect -f '{{.State.Running}}' "${name}" 2>/dev/null | grep -qx 'true'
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

write_init_status() {
    local state="$1"
    local cid="$2"
    mkdir -p "${LOGS_DIR}"
    printf 'state=%s\ncid=%s\nrole=%s\npod=%s\nupdated=%s\n' \
        "${state}" "${cid}" "${ROLE}" "${POD_NAME}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        > "${INIT_STATUS_FILE}"
}

drain_ingress() {
    if [ -n "${INGRESS_DRAIN_CMD}" ]; then
        echo "Draining ingress for ${POD_NAME} (role=${ROLE})..."
        eval "${INGRESS_DRAIN_CMD}"
    fi
}

admit_ingress() {
    if [ -n "${INGRESS_ADMIT_CMD}" ]; then
        echo "Admitting ingress for ${POD_NAME} (role=${ROLE})..."
        eval "${INGRESS_ADMIT_CMD}"
    fi
}

run_migrations() {
    if [ -z "${MIGRATE_CMD}" ]; then
        return 0
    fi
    if [ "${ROLE}" != "primary" ]; then
        echo "Skipping migrations on ${POD_NAME} (role=${ROLE})."
        return 0
    fi
    echo "Running migrations on primary ${POD_NAME}..."
    eval "${MIGRATE_CMD}"
}

rotate_logs_before_start() {
    if [ -d "${LOGS_DIR}" ]; then
        local ts rotated=0
        ts="$(date +%Y%m%d-%H%M%S)"
        for log_file in "${LOGS_DIR}"/*.log; do
            [ -e "${log_file}" ] || continue
            case "${log_file}" in
                "${MANAGE_LOG_FILE}") continue ;;
            esac
            [ -s "${log_file}" ] || continue
            mv "${log_file}" "${log_file}.${ts}"
            rotated=1
        done
        if [ "${rotated}" -eq 1 ]; then
            echo "Rotated existing logs in '${LOGS_DIR}' before init."
        fi
    fi
}

# --- Image ---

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

# --- Configure ---

prompt_secret() {
    local var_name="$1"
    local label="$2"
    local default_val="${3:-}"
    local current_val
    current_val="$(load_secret_var "${var_name}")"
    local input=""

    if [ -n "${current_val}" ]; then
        printf '%s [already set, press Enter to keep]: ' "${label}" >&2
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
    chmod 0600 "${path}" 2>/dev/null || true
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

    command -v kubectl >/dev/null 2>&1 || return 0
    kubectl cluster-info >/dev/null 2>&1 || return 0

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
    chmod 0700 "${SECRETS_DIR}" 2>/dev/null || true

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
    echo "Configuration complete. Secrets in ${SECRETS_DIR}."
}

clean_config() {
    if [ -d "${SECRETS_DIR}" ]; then
        echo "Removing local secrets directory '${SECRETS_DIR}'..."
        rm -rf "${SECRETS_DIR}"
    fi

    if docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -qx 'active'; then
        for s in mysql_root_password mysql_password; do
            if docker secret inspect "${s}" >/dev/null 2>&1; then
                echo "Removing Docker secret '${s}'..."
                docker secret rm "${s}" >/dev/null || true
            fi
        done
    fi

    if command -v kubectl >/dev/null 2>&1 && kubectl cluster-info >/dev/null 2>&1; then
        if kubectl get configmap "${CONFIGMAP_NAME}" --namespace="${KUBE_NAMESPACE}" >/dev/null 2>&1; then
            echo "Deleting ConfigMap '${CONFIGMAP_NAME}' in namespace '${KUBE_NAMESPACE}'..."
            kubectl delete configmap "${CONFIGMAP_NAME}" --namespace="${KUBE_NAMESPACE}" >/dev/null
        fi
    fi
}

cmd_reset() {
    local cid
    cid="$(target_container)"
    if is_running "${cid}" && [ "${FORCE_RESET}" != "1" ]; then
        echo "Error: Database '${cid}' is still running. Stop it first (down/halt) or set FORCE_RESET=1." >&2
        return 1
    fi

    cmd_kill
    cmd_purge
    docker compose "${COMPOSE_ARGS[@]}" down -v --remove-orphans 2>/dev/null || true
    if docker volume inspect "${VOLUME_NAME}" >/dev/null 2>&1; then
        echo "Removing volume '${VOLUME_NAME}'..."
        docker volume rm "${VOLUME_NAME}"
    fi
    clean_config
}

# --- Runtime ---

cmd_start() {
    docker compose "${COMPOSE_ARGS[@]}" up -d
}

cmd_flush() {
    local cid root_pw
    cid="$(target_container)"
    if ! is_running "${cid}"; then
        echo "Error: Container '${cid}' is not running." >&2
        return 1
    fi
    root_pw="$(load_secret_var "MYSQL_ROOT_PASSWORD")"
    if [ -n "${root_pw}" ]; then
        docker exec -e MYSQL_PWD="${root_pw}" "${cid}" \
            mariadb --socket="${SOCKET}" -u root -e "FLUSH TABLES WITH READ LOCK; UNLOCK TABLES;"
    else
        docker exec "${cid}" \
            mariadb-admin --socket="${SOCKET}" flush-tables
    fi
}

cmd_stop() {
    local cid
    cid="$(target_container)"
    if is_running "${cid}"; then
        cmd_flush >/dev/null 2>&1 || true
    fi
    docker compose "${COMPOSE_ARGS[@]}" stop "${SERVICE_NAME}"
}

cmd_halt() {
    drain_ingress
    local cid
    cid="$(target_container)"
    if is_running "${cid}"; then
        if [ "${ROLE}" = "primary" ]; then
            local root_pw
            root_pw="$(load_secret_var "MYSQL_ROOT_PASSWORD")"
            if [ -n "${root_pw}" ]; then
                docker exec -e MYSQL_PWD="${root_pw}" "${cid}" \
                    mariadb --socket="${SOCKET}" -u root -e "SET GLOBAL read_only = ON;" >/dev/null 2>&1 || true
            fi
        fi
        cmd_flush >/dev/null 2>&1 || true
    fi
    if [ -n "$(compose_container_id)" ]; then
        docker compose "${COMPOSE_ARGS[@]}" stop "${SERVICE_NAME}"
    elif is_running "${CONTAINER_NAME}"; then
        docker stop "${CONTAINER_NAME}" >/dev/null
    fi
}

cmd_init() {
    rotate_logs_before_start
    cmd_start
    local cid
    cid="$(compose_container_id)"
    if [ -z "${cid}" ]; then
        write_init_status "failed" "none"
        echo "Error: Compose service '${SERVICE_NAME}' did not produce a container." >&2
        return 1
    fi

    write_init_status "running" "${cid}"
    if wait_for_socket "${cid}" 60 &&
        run_migrations &&
        if [ "${ROLE}" = "primary" ]; then
            root_pw="$(load_secret_var "MYSQL_ROOT_PASSWORD")"
            if [ -n "${root_pw}" ]; then
                docker exec -e MYSQL_PWD="${root_pw}" "${cid}" \
                    mariadb --socket="${SOCKET}" -u root -e "SET GLOBAL read_only = OFF;" >/dev/null 2>&1 || true
            fi
        fi &&
        cmd_ping >/dev/null &&
        admit_ingress
    then
        write_init_status "ready" "${cid}"
        echo "Database service '${SERVICE_NAME}' (${cid}) is ready on ${SOCKET} (role=${ROLE})."
    else
        write_init_status "failed" "${cid}"
        echo "Error: Init failed for '${SERVICE_NAME}' (${cid})." >&2
        return 1
    fi
}

cmd_kill() {
    docker compose "${COMPOSE_ARGS[@]}" kill "${SERVICE_NAME}" 2>/dev/null || true
    docker compose "${COMPOSE_ARGS[@]}" rm -f -s "${SERVICE_NAME}" 2>/dev/null || true
    docker compose "${COMPOSE_ARGS[@]}" down --remove-orphans 2>/dev/null || true
}

cmd_logs() {
    docker compose "${COMPOSE_ARGS[@]}" logs -f "${SERVICE_NAME}"
}

cmd_purge() {
    if [ -d "${LOGS_DIR}" ]; then
        echo "Purging logs in '${LOGS_DIR}'..."
        find "${LOGS_DIR}" -mindepth 1 ! -name "$(basename "${MANAGE_LOG_FILE}")" -exec rm -rf {} +
    fi

    local cid
    cid="$(target_container)"
    if is_running "${cid}"; then
        local log_json
        log_json="$(docker inspect -f '{{.LogPath}}' "${cid}" 2>/dev/null || true)"
        if [ -n "${log_json}" ] && [ -w "${log_json}" ]; then
            : > "${log_json}"
        fi
    fi
}

# --- Compose ---

cmd_up() {
    if [ ! -f "${SECRETS_DIR}/mysql_root_password.txt" ] && [ -z "${MYSQL_ROOT_PASSWORD:-}" ] && [ -z "${MYSQL_ROOT_PASSWORD_FILE:-}" ]; then
        if [ ! -t 0 ]; then
            echo "Error: Secrets missing and stdin is not a TTY; run './manage.sh config' or set *_FILE." >&2
            return 1
        fi
        cmd_config
    fi
    cmd_init
}

cmd_down() {
    cmd_stop
    docker compose "${COMPOSE_ARGS[@]}" down --remove-orphans
}

# --- Verification ---

run_app_sql() {
    local cid="$1"
    local db_name="$2"
    local sql="$3"
    local extra_flags="${4:-}"
    local db_user db_pass

    db_user="${MYSQL_USER:-appuser}"
    db_pass="$(load_secret_var "MYSQL_PASSWORD")"

    if [ -n "${db_pass}" ]; then
        docker exec -e MYSQL_PWD="${db_pass}" "${cid}" \
            mariadb --socket="${SOCKET}" -u "${db_user}" ${db_name:+-D "${db_name}"} ${extra_flags} -e "${sql}"
    else
        docker exec "${cid}" \
            mariadb --socket="${SOCKET}" -u "${db_user}" ${db_name:+-D "${db_name}"} ${extra_flags} -e "${sql}"
    fi
}

cmd_status() {
    local cid running socket_ok health_state
    cid="$(target_container)"
    running="no"
    socket_ok="no"
    health_state="none"

    if is_running "${cid}"; then
        running="yes"
        health_state="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${cid}" 2>/dev/null || echo "none")"
        if docker exec "${cid}" mariadb-admin --socket="${SOCKET}" ping --silent >/dev/null 2>&1; then
            socket_ok="yes"
        fi
    fi

    echo "service=${SERVICE_NAME} container=${cid} pod=${POD_NAME} role=${ROLE}"
    echo "running=${running} health=${health_state} socket=${socket_ok}"

    if [ -f "${INIT_STATUS_FILE}" ]; then
        echo "--- init.status ---"
        cat "${INIT_STATUS_FILE}"
    else
        echo "init_status=none"
    fi
}

cmd_ping() {
    local cid
    cid="$(target_container)"

    if ! is_running "${cid}"; then
        echo "Error: Container '${cid}' is not running." >&2
        return 1
    fi

    wait_for_socket "${cid}" 60
    run_app_sql "${cid}" "${MYSQL_DATABASE:-}" "SELECT 1 AS ok;"
}

cmd_schema() {
    local cid db_name
    cid="$(target_container)"

    if ! is_running "${cid}"; then
        echo "Error: Container '${cid}' is not running." >&2
        return 1
    fi

    db_name="${MYSQL_DATABASE:-appdb}"
    run_app_sql "${cid}" "${db_name}" "SHOW TABLES;"
}

cmd_struct() {
    local cid db_name tables table
    cid="$(target_container)"

    if ! is_running "${cid}"; then
        echo "Error: Container '${cid}' is not running." >&2
        return 1
    fi

    db_name="${MYSQL_DATABASE:-appdb}"
    tables="$(run_app_sql "${cid}" "${db_name}" "SHOW TABLES;" "-N -B")"

    if [ -z "${tables}" ]; then
        echo "No tables found in database '${db_name}'."
        return 0
    fi

    while IFS= read -r table; do
        [ -n "${table}" ] || continue
        echo "--- ${db_name}.${table} ---"
        run_app_sql "${cid}" "${db_name}" "SHOW CREATE TABLE \`${table}\`\G"
    done <<< "${tables}"
}

SUBCMD="${1:-}"
case "${SUBCMD}" in
    build|dist|clean|config|reset|up|down|init|halt|start|stop|kill|purge)
        if [ "${_MANAGE_DETACHED:-0}" != "1" ]; then
            mkdir -p "${LOGS_DIR}"
            _MANAGE_DETACHED=1 nohup "$0" "$@" >> "${MANAGE_LOG_FILE}" 2>&1 </dev/null &
            echo "Detached '${SUBCMD}' (pid=$!); see ${MANAGE_LOG_FILE} and './manage.sh status'."
            exit 0
        fi
        ;;
esac

case "${SUBCMD}" in
    build)  build_image ;;
    dist)   dist_image ;;
    clean)  clean_image ;;
    config) cmd_config ;;
    reset)  cmd_reset ;;
    up)     cmd_up ;;
    down)   cmd_down ;;
    init)   cmd_init ;;
    halt)   cmd_halt ;;
    start)  cmd_start ;;
    stop)   cmd_stop ;;
    flush)  cmd_flush ;;
    kill)   cmd_kill ;;
    status) cmd_status ;;
    logs)   cmd_logs ;;
    purge)  cmd_purge ;;
    ping)   cmd_ping ;;
    schema) cmd_schema ;;
    struct) cmd_struct ;;
    *)      usage ;;
esac
