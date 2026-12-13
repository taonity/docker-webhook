#!/bin/bash

set -euo pipefail

PROJECT_NAME=${1:?Project name argument is required}
ENVIRONMENT=${2-}

# If environment is not provided or empty, use default from env var (defaults to "stage")
if [ -z "$ENVIRONMENT" ]; then
    ENVIRONMENT="${DEPLOY_DEFAULT_ENV:-stage}"
fi

: "${SHARED_DIR_PATH:?SHARED_DIR_PATH environment variable is required}"
: "${DOCKER_USERNAME:?DOCKER_USERNAME environment variable is required}"

echo "Deploying project [$PROJECT_NAME] to environment [$ENVIRONMENT]"

PROJECT_DOCKER_COMPOSE_FILE=
PROJECT_DOCKER_COMPOSE_OVERRIDE=
PROJECT_DOCKER_COMPOSE_PRODENV=
COMPOSE_PROJECT_NAME=
declare -a COMPOSE_ARGS=()
declare -a COMPOSE_CONTAINER_IDS=()
HEALTHCHECK_POLL_INTERVAL=2

print_service_logs() {
    local container_id=$1
    local service_name=$2

    echo "Logs for service [$service_name]:"
    docker logs "$container_id" || true
}

get_compose_container_ids() {
    local container_ids_output

    container_ids_output=$(docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" ps -q)

    COMPOSE_CONTAINER_IDS=()
    if [ -n "$container_ids_output" ]; then
        mapfile -t COMPOSE_CONTAINER_IDS <<< "$container_ids_output"
    fi

    if [ "${#COMPOSE_CONTAINER_IDS[@]}" -eq 0 ]; then
        echo "ERROR! Deploy for [$PROJECT_NAME] environment [$ENVIRONMENT] did not create any containers"
        exit 1
    fi
}

ensure_healthcheck_containers_are_active() {
    local container_id service_name container_status

    for container_id in "${COMPOSE_CONTAINER_IDS[@]}"; do
        service_name=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$container_id")
        container_status=$(docker inspect --format '{{.State.Status}}' "$container_id")

        case "$container_status" in
            running)
                ;;
            *)
                echo "ERROR! Service [$service_name] is in [$container_status] state after deploy"
                docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" ps
                print_service_logs "$container_id" "$service_name"
                exit 1
                ;;
        esac
    done
}

wait_for_container_healthchecks() {
    local healthcheck_timeout=${DEPLOY_HEALTHCHECK_TIMEOUT:-0}
    local start_time current_time container_id service_name health_status has_healthcheck pending_healthchecks

    if ! [[ "$healthcheck_timeout" =~ ^(0|[1-9][0-9]*)$ ]]; then
        echo "ERROR! DEPLOY_HEALTHCHECK_TIMEOUT must be a non-negative integer, got [$healthcheck_timeout]"
        exit 1
    fi

    if [ "$healthcheck_timeout" -le 0 ]; then
        return 0
    fi

    echo "Waiting up to [$healthcheck_timeout] seconds for container health checks"
    start_time=$(date +%s)

    while true; do
        has_healthcheck=false
        pending_healthchecks=false

        get_compose_container_ids
        ensure_healthcheck_containers_are_active

        for container_id in "${COMPOSE_CONTAINER_IDS[@]}"; do
            service_name=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$container_id")
            health_status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container_id")

            case "$health_status" in
                none)
                    ;;
                healthy)
                    has_healthcheck=true
                    ;;
                starting)
                    has_healthcheck=true
                    pending_healthchecks=true
                    ;;
                unhealthy)
                    echo "ERROR! Service [$service_name] failed its health check after deploy"
                    docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" ps
                    print_service_logs "$container_id" "$service_name"
                    exit 1
                    ;;
                *)
                    echo "ERROR! Service [$service_name] returned unexpected health status [$health_status]"
                    docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" ps
                    print_service_logs "$container_id" "$service_name"
                    exit 1
                    ;;
            esac
        done

        if [ "$has_healthcheck" = false ]; then
            echo "No container health checks configured for [$PROJECT_NAME] environment [$ENVIRONMENT], skipping health verification"
            return 0
        fi

        if [ "$pending_healthchecks" = false ]; then
            echo "All container health checks passed for [$PROJECT_NAME] environment [$ENVIRONMENT]"
            return 0
        fi

        current_time=$(date +%s)
        if [ $((current_time - start_time)) -ge "$healthcheck_timeout" ]; then
            echo "ERROR! Timed out waiting [$healthcheck_timeout] seconds for container health checks"
            docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" ps
            exit 1
        fi

        sleep "$HEALTHCHECK_POLL_INTERVAL"
    done
}

validate_compose_security() {
    local compose_config

    if ! compose_config=$(docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" config --format json); then
        echo "ERROR! Unable to validate Docker Compose configuration for [$PROJECT_NAME] environment [$ENVIRONMENT]"
        return 1
    fi

    local violations
    violations=$(printf '%s\n' "$compose_config" | jq -r --arg root "$PROJECT_CACHE_PATH" '
        (.services // {} | to_entries[] | .key as $n | .value as $s | (
            (if $s.build != null then "service \($n): local build" else empty end),
            (if $s.privileged == true or $s.deploy.privileged == true then "service \($n): privileged mode" else empty end),
            (if $s.network_mode == "host" then "service \($n): network_mode host" else empty end),
            (if $s.pid == "host" then "service \($n): pid host" else empty end),
            (if $s.ipc == "host" then "service \($n): ipc host" else empty end),
            (if $s.uts == "host" then "service \($n): uts host" else empty end),
            (if $s.userns_mode == "host" then "service \($n): userns_mode host" else empty end),
            (if $s.cgroupns == "host" then "service \($n): cgroupns host" else empty end),
            (if (($s.devices // []) | length) > 0 or (($s.device_cgroup_rules // []) | length) > 0 or (($s.deploy.resources.reservations.devices // []) | length) > 0 then "service \($n): device access" else empty end),
            ($s.volumes[]? | select(.type == "bind") | select((.source | startswith($root + "/") | not) or (.source | test("(^|/)\\.\\.(/|$)"))) | "service \($n): host bind mount outside project directory \(.source)"),
            (if (($s.volumes_from // []) | length) > 0 then "service \($n): volumes_from" else empty end),
            (if (($s.cap_add // []) | length) > 0 or (($s.deploy.cap_add // []) | length) > 0 then "service \($n): added capabilities" else empty end),
            (if (($s.security_opt // []) | length) > 0 then "service \($n): security_opt" else empty end),
            (if $s.runtime != null then "service \($n): runtime override" else empty end)
        )),
        (.volumes // {} | to_entries[] | select((.value.driver != null and .value.driver != "local") or ((.value.driver_opts // {}) | length) > 0) | "volume \(.key): custom driver or driver_opts"),
        (.configs // {} | to_entries[] | select(.value.file != null) | "config \(.key): file-backed"),
        (.secrets // {} | to_entries[] | select(.value.file != null) | "secret \(.key): file-backed")
    ')

    if [ -n "$violations" ]; then
        echo "ERROR! Docker Compose configuration for [$PROJECT_NAME] environment [$ENVIRONMENT] uses a disallowed host-level configuration:"
        printf '%s\n' "$violations" | sed 's/^/  - /'
        return 1
    fi
}

# Check if project name is present in project-whitelist.list
./verify-project.sh "$PROJECT_NAME"

# Determine image name: append "-backend" suffix unless project is in no-backend-suffix.list
NO_BACKEND_SUFFIX_LIST="${SHARED_DIR_PATH}/configs/no-backend-suffix.list"
IMAGE_NAME="${PROJECT_NAME}-backend"
if [ -f "$NO_BACKEND_SUFFIX_LIST" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(echo "$line" | tr -d '\r')
        if [ "$line" = "$PROJECT_NAME" ]; then
            IMAGE_NAME="${PROJECT_NAME}"
            break
        fi
    done < "$NO_BACKEND_SUFFIX_LIST"
fi

# Use environment-specific paths
PROJECT_CACHE_PATH="/etc/webhook/cache/${PROJECT_NAME}-${ENVIRONMENT}"
PROJECT_ENVS_PATH="${SHARED_DIR_PATH}/envs/${PROJECT_NAME}-${ENVIRONMENT}"
REPO_NAME="${DOCKER_USERNAME}/${IMAGE_NAME}"
COMPOSE_PROJECT_NAME="${PROJECT_NAME}-${ENVIRONMENT}"

# Create if not exists a directory for project files
mkdir -p "$PROJECT_CACHE_PATH"
# Pull a latest repository
if ! docker pull "$REPO_NAME"; then
    echo "WARN! Failed to pull [$REPO_NAME] from registry, checking if image exists locally"
    if ! docker image inspect "$REPO_NAME" > /dev/null 2>&1; then
        echo "ERROR! Image [$REPO_NAME] not found locally either"
        exit 1
    fi
    echo "Using local image [$REPO_NAME]"
fi
# Clear the directory for project files
rm -rf "$PROJECT_CACHE_PATH"/*
# Create a temp directory for extraction
TEMP_EXTRACT_PATH="$PROJECT_CACHE_PATH/temp_extract"
mkdir -p "$TEMP_EXTRACT_PATH"
# Extract files placed in docker directory from image into temp dir
./extract-file.sh "$REPO_NAME" docker "$TEMP_EXTRACT_PATH"
# Move contents from docker subdirectory to cache path
mv "$TEMP_EXTRACT_PATH"/docker/* "$PROJECT_CACHE_PATH"/
# Clean up temp directory
rm -rf "$TEMP_EXTRACT_PATH"
chown -R 1000:1000 "$PROJECT_CACHE_PATH"
# Copy there env files if any provided
if [ -d "$PROJECT_ENVS_PATH" ]; then
    echo "Env file for project [$PROJECT_NAME] environment [$ENVIRONMENT] was found"
    cp -a "$PROJECT_ENVS_PATH"/. "$PROJECT_CACHE_PATH"/
else 
    echo "Env file for project [$PROJECT_NAME] environment [$ENVIRONMENT] was not found"
fi

PROJECT_DOCKER_COMPOSE_FILE="$PROJECT_CACHE_PATH/docker-compose.yml"
PROJECT_DOCKER_COMPOSE_OVERRIDE="$PROJECT_CACHE_PATH/docker-compose.override.yml"
PROJECT_DOCKER_COMPOSE_PRODENV="$PROJECT_CACHE_PATH/docker-compose.prodenv.yml"

# RESTART PROCESS

# Build docker compose command with override files if they exist
COMPOSE_ARGS=(-f "$PROJECT_DOCKER_COMPOSE_FILE")
if [ -f "$PROJECT_DOCKER_COMPOSE_OVERRIDE" ]; then
    echo "Docker compose override file found for [$PROJECT_NAME] environment [$ENVIRONMENT]"
    COMPOSE_ARGS+=(-f "$PROJECT_DOCKER_COMPOSE_OVERRIDE")
else
    echo "No docker compose override file for [$PROJECT_NAME] environment [$ENVIRONMENT]"
fi

if [ -f "$PROJECT_DOCKER_COMPOSE_PRODENV" ]; then
    echo "Docker compose prodenv file found for [$PROJECT_NAME] environment [$ENVIRONMENT]"
    COMPOSE_ARGS+=(-f "$PROJECT_DOCKER_COMPOSE_PRODENV")
else
    echo "No docker compose prodenv file for [$PROJECT_NAME] environment [$ENVIRONMENT]"
fi

validate_compose_security

docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" pull
docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" down
docker compose "${COMPOSE_ARGS[@]}" -p "$COMPOSE_PROJECT_NAME" up -d

wait_for_container_healthchecks
