#!/bin/bash

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP_ROOT=$(mktemp -d)
trap 'if [[ -n "${TMP_ROOT:-}" && -d "$TMP_ROOT" ]]; then rm -rf "$TMP_ROOT"; fi' EXIT

SCRIPT_DIR="$TMP_ROOT/scripts"
MOCK_BIN="$TMP_ROOT/bin"
SHARED_DIR="$TMP_ROOT/shared"
WEBHOOK_ROOT="$TMP_ROOT/webhook"
DOCKER_LOG="$TMP_ROOT/docker.log"
ESCAPED_WEBHOOK_ROOT=$(printf '%s\n' "$WEBHOOK_ROOT" | sed 's#[/&]#\\&#g')

mkdir -p "$SCRIPT_DIR" "$MOCK_BIN" "$SHARED_DIR/envs" "$SHARED_DIR/configs" "$WEBHOOK_ROOT/cache"

sed "s#/etc/webhook#$ESCAPED_WEBHOOK_ROOT#g" "$REPO_ROOT/assets/scripts/restart-project.sh" > "$SCRIPT_DIR/restart-project.sh"

cat > "$SCRIPT_DIR/verify-project.sh" <<'EOF'
#!/bin/bash
exit 0
EOF

cat > "$SCRIPT_DIR/extract-file.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
mkdir -p "$3/docker"
cat > "$3/docker/docker-compose.yml" <<'YAML'
services:
  app:
    image: example/app:latest
YAML
if [ "${MOCK_INCLUDE_PRODENV:-0}" = "1" ]; then
  cat > "$3/docker/docker-compose.prodenv.yml" <<'YAML'
services:
  app:
    environment:
      APP_ENV: production
YAML
fi
EOF

cat > "$MOCK_BIN/docker" <<'EOF'
#!/bin/bash
set -euo pipefail

cmd=$1
shift

case "$cmd" in
  pull|rm)
    exit 0
    ;;
  create)
    echo mock-container
    ;;
  cp)
    destination=$2
    mkdir -p "$destination/docker"
    if [ "${MOCK_EXTRACT_SYMLINK:-0}" = "1" ]; then
      rm -rf "$destination/docker"
      ln -s "$(dirname "$destination")/outside" "$destination/docker"
    else
      echo "services: {}" > "$destination/docker/docker-compose.yml"
    fi
    ;;
  logs)
    echo "mock logs for $1"
    exit 0
    ;;
  inspect)
    format=$2
    case "$format" in
      *com.docker.compose.service*)
        echo "app"
        ;;
      *'.State.Status'*)
        echo "${MOCK_CONTAINER_STATUS:-running}"
        ;;
      *'.State.Health'*)
        echo "${MOCK_HEALTH_STATUS:-none}"
        ;;
      *)
        exit 1
        ;;
    esac
    ;;
  compose)
    if [ -n "${MOCK_DOCKER_LOG:-}" ]; then
      printf '%s\n' "$*" >> "$MOCK_DOCKER_LOG"
    fi
    subcmd=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -f|-p)
          shift 2
          ;;
        *)
          subcmd=$1
          shift
          break
          ;;
      esac
    done

    case "$subcmd" in
      config)
        if [ "${MOCK_UNSAFE_COMPOSE:-0}" = "privileged" ]; then
          echo '{"services":{"app":{"privileged":true}}}'
        elif [ "${MOCK_UNSAFE_COMPOSE:-0}" = "bind" ]; then
          echo '{"services":{"app":{"volumes":[{"type":"bind","source":"/host","target":"/host"}]}}}'
        else
          echo '{"services":{"app":{"image":"example/app:latest"}}}'
        fi
        exit 0
        ;;
      pull|down|up)
        exit 0
        ;;
      ps)
        if [ "${1:-}" = "-q" ]; then
          if [ "${MOCK_NO_CONTAINERS:-0}" = "1" ]; then
            exit 0
          fi
          echo "container-1"
        else
          echo "NAME STATUS"
        fi
        exit 0
        ;;
      *)
        echo "unsupported compose subcommand: $subcmd" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    echo "unsupported docker command: $cmd" >&2
    exit 1
    ;;
esac
EOF

cat > "$MOCK_BIN/jq" <<'EOF'
#!/bin/bash
cat >/dev/null
if [ "${MOCK_UNSAFE_COMPOSE:-0}" != "0" ]; then
  echo "service app: mock violation"
fi
EOF

cat > "$MOCK_BIN/chown" <<'EOF'
#!/bin/bash
exit 0
EOF

chmod +x \
  "$SCRIPT_DIR/restart-project.sh" \
  "$SCRIPT_DIR/verify-project.sh" \
  "$SCRIPT_DIR/extract-file.sh" \
  "$MOCK_BIN/jq" \
  "$MOCK_BIN/docker" \
  "$MOCK_BIN/chown"

printf 'project\n' > "$SHARED_DIR/configs/project-whitelist.list"
sed 's/\r$//' "$REPO_ROOT/assets/scripts/extract-file.sh" > "$TMP_ROOT/extract-file.sh"

run_extract_file() {
  local expected_exit=$1
  shift

  set +e
  env PATH="$MOCK_BIN:$PATH" "$@" bash "$TMP_ROOT/extract-file.sh" \
    example/image docker "$TMP_ROOT/extraction"
  local status=$?
  set -e

  if [ "$status" -ne "$expected_exit" ]; then
    echo "Expected extraction exit code $expected_exit, got $status" >&2
    exit 1
  fi
}

mkdir -p "$TMP_ROOT/outside"
run_extract_file 0
if [ ! -f "$TMP_ROOT/extraction/docker/docker-compose.yml" ]; then
  echo "Expected extracted Docker Compose file" >&2
  exit 1
fi
rm -rf "$TMP_ROOT/extraction"
run_extract_file 1 MOCK_EXTRACT_SYMLINK=1

run_restart_project() {
  local expected_exit=$1
  shift

  set +e
  (
    cd "$SCRIPT_DIR"
    PATH="$MOCK_BIN:$PATH" \
      SHARED_DIR_PATH="$SHARED_DIR" \
      DOCKER_USERNAME=tester \
      "$@" \
      ./restart-project.sh project stage
  ) >/dev/null 2>&1
  local status=$?
  set -e

  if [ "$status" -ne "$expected_exit" ]; then
    echo "Expected exit code $expected_exit, got $status" >&2
    exit 1
  fi
}

bash -n "$SCRIPT_DIR/restart-project.sh"
run_restart_project 0 env DEPLOY_HEALTHCHECK_TIMEOUT=5 MOCK_CONTAINER_STATUS=running MOCK_HEALTH_STATUS=healthy
run_restart_project 0 env MOCK_CONTAINER_STATUS=running MOCK_HEALTH_STATUS=none
run_restart_project 0 env MOCK_CONTAINER_STATUS=exited MOCK_HEALTH_STATUS=none
run_restart_project 1 env DEPLOY_HEALTHCHECK_TIMEOUT=5 MOCK_CONTAINER_STATUS=exited MOCK_HEALTH_STATUS=none
run_restart_project 1 env DEPLOY_HEALTHCHECK_TIMEOUT=5 MOCK_CONTAINER_STATUS=running MOCK_HEALTH_STATUS=unhealthy
run_restart_project 1 env DEPLOY_HEALTHCHECK_TIMEOUT=1 MOCK_CONTAINER_STATUS=running MOCK_HEALTH_STATUS=starting
run_restart_project 1 env DEPLOY_HEALTHCHECK_TIMEOUT=5 MOCK_NO_CONTAINERS=1
run_restart_project 1 env MOCK_UNSAFE_COMPOSE=privileged
run_restart_project 1 env MOCK_UNSAFE_COMPOSE=bind

: > "$DOCKER_LOG"
run_restart_project 0 env MOCK_INCLUDE_PRODENV=1 MOCK_DOCKER_LOG="$DOCKER_LOG"
if [ "$(grep -c -- "-f $WEBHOOK_ROOT/cache/project-stage/docker-compose.prodenv.yml" "$DOCKER_LOG")" -ne 4 ]; then
  echo "Expected docker-compose.prodenv.yml in all deployment compose commands" >&2
  exit 1
fi

echo "restart-project.sh tests passed"
