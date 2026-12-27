#!/usr/bin/env bash
set -euo pipefail

# Configuration
REGISTRY_USER="${DOCKER_USER:-korningf}"
IMAGE_NAME="docker-mysqld-alpine"
TAG="${IMAGE_TAG:-latest}"
FULL_IMAGE="${REGISTRY_USER}/${IMAGE_NAME}:${TAG}"
LOCAL_IMAGE="${IMAGE_NAME}:${TAG}"

CONTAINER_NAME="mysqld-alpine"
VOLUME_NAME="mysql-data"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat <<EOF
Usage: $0 <command>

Commands:
  build     Build ${FULL_IMAGE} locally
  publish   Build and push ${FULL_IMAGE} to the registry
  run       Run ${FULL_IMAGE} locally with default dev credentials
  reset     Stop/remove ${CONTAINER_NAME} and delete ${VOLUME_NAME} volume
  clean     Remove loaded ${FULL_IMAGE} (and local alias) and prune unused image layers

Environment Overrides:
  DOCKER_USER   Registry username/namespace (default: ${REGISTRY_USER})
  IMAGE_TAG     Image tag (default: ${TAG})
EOF
    exit 1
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

run_container() {
    echo "Starting ${CONTAINER_NAME} from ${FULL_IMAGE}..."
    docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true

    local volume_args=(-v "${VOLUME_NAME}:/var/lib/mysql")
    if [ -d "${SCRIPT_DIR}/mysql-initdb.d" ]; then
        echo "Mounting ${SCRIPT_DIR}/mysql-initdb.d -> /docker-entrypoint-initdb.d..."
        volume_args+=(-v "${SCRIPT_DIR}/mysql-initdb.d:/docker-entrypoint-initdb.d")
    fi

    docker run -d \
        --name "${CONTAINER_NAME}" \
        -e MYSQL_ROOT_PASSWORD=supersecret \
        -e MYSQL_DATABASE=myapp \
        -e MYSQL_USER=appuser \
        -e MYSQL_PASSWORD=apppassword \
        "${volume_args[@]}" \
        -p 3306:3306 \
        "${FULL_IMAGE}"

    sleep 2
    if ! docker ps --filter "name=^/${CONTAINER_NAME}$" --filter "status=running" --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
        echo "Error: Container '${CONTAINER_NAME}' exited. Recent logs:" >&2
        docker logs --tail 50 "${CONTAINER_NAME}" >&2 || true
        return 1
    fi

    echo "Container '${CONTAINER_NAME}' (${FULL_IMAGE}) is running on port 3306."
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

case "${1:-}" in
    build|-b|--build)
        build_image
        ;;
    publish|-p|--publish)
        publish_image
        ;;
    run|-r|--run)
        run_container
        ;;
    reset|--reset)
        reset_environment
        ;;
    clean|-c|--clean)
        clean_images
        ;;
    *)
        usage
        ;;
esac
