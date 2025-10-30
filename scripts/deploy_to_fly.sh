#!/usr/bin/env bash
set -euo pipefail

# Deploys the n8n self-hosted AI stack to Fly.io using Machines.
# The script will bootstrap dependencies (Docker + flyctl), create
# the required Fly apps, volumes, and secrets, then deploy each
# service (PostgreSQL, Qdrant, optional Ollama, and n8n).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_PREFIX=""
FLY_REGION="${FLY_REGION:-cdg}"
FLY_ORG="${FLY_ORG:-personal}"
DEPLOY_OLLAMA="false"
DEPLOY_QDRANT="true"
INSTALL_DEPENDENCIES="true"
NON_INTERACTIVE="false"

declare -A DOTENV_VARS=()

usage() {
  cat <<'EOF'
Usage: ./scripts/deploy_to_fly.sh [options]

Options:
  --app-prefix <name>        Base name for the Fly apps (required in CI/non-interactive mode)
  --region <fly-region>      Fly primary region (default: cdg)
  --org <fly-org>            Fly organization slug (default: personal)
  --with-ollama              Deploy the Ollama container as part of the stack
  --without-qdrant           Skip deploying Qdrant (vector store)
  --skip-dependency-install  Do not attempt to install Docker or flyctl
  --non-interactive          Fail instead of prompting for missing input
  -h, --help                 Show this help message and exit

Environment overrides:
  APP_PREFIX, FLY_REGION, FLY_ORG, DEPLOY_OLLAMA, DEPLOY_QDRANT,
  INSTALL_DEPENDENCIES, NON_INTERACTIVE.

Prerequisites:
  - A populated .env file at the repository root.
  - Fly.io account with access to the specified organization.
EOF
}

log() {
  printf '[%s] %s\n' "$(date +"%H:%M:%S")" "$*" >&2
}

abort() {
  log "Error: $*"
  exit 1
}

sanitize_app_name() {
  local raw="$1"
  local lower
  lower="$(echo "$raw" | tr '[:upper:]' '[:lower:]')"
  lower="$(echo "$lower" | sed -e 's/[^a-z0-9-]/-/g' -e 's/--*/-/g' -e 's/^-*//' -e 's/-*$//')"
  if [[ -z "$lower" ]]; then
    echo "n8n-stack"
  else
    echo "$lower"
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --app-prefix)
        APP_PREFIX="$2"
        shift 2
        ;;
      --region)
        FLY_REGION="$2"
        shift 2
        ;;
      --org)
        FLY_ORG="$2"
        shift 2
        ;;
      --with-ollama)
        DEPLOY_OLLAMA="true"
        shift
        ;;
      --without-qdrant)
        DEPLOY_QDRANT="false"
        shift
        ;;
      --skip-dependency-install)
        INSTALL_DEPENDENCIES="false"
        shift
        ;;
      --non-interactive)
        NON_INTERACTIVE="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        usage
        abort "Unknown argument: $1"
        ;;
    esac
  done
}

detect_os() {
  case "$(uname -s)" in
    Darwin) echo "macos" ;;
    Linux) echo "linux" ;;
    *) abort "Unsupported operating system: $(uname -s)" ;;
  esac
}

require_command() {
  local cmd="$1"
  local message="${2:-}"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ -n "$message" ]]; then
      abort "$message"
    else
      abort "Missing required command: $cmd"
    fi
  fi
}

ensure_docker() {
  if command -v docker >/dev/null 2>&1; then
    return
  fi

  local os="$1"
  log "Docker not found. Attempting to install..."
  if [[ "$os" == "linux" ]]; then
    require_command curl "curl is required to install Docker. Please install curl and re-run."
    if sudo -n true >/dev/null 2>&1; then
      curl -fsSL https://get.docker.com | sudo sh
    else
      log "sudo password required to install Docker on Linux."
      curl -fsSL https://get.docker.com | sudo sh
    fi
    log "Docker installation complete. You may need to log out/in or run 'sudo usermod -aG docker $USER'."
  elif [[ "$os" == "macos" ]]; then
    if command -v brew >/dev/null 2>&1; then
      brew install --cask docker
      log "Docker Desktop installed. Please launch Docker.app once before continuing."
    else
      abort "Homebrew not found. Install Docker Desktop manually from https://www.docker.com/products/docker-desktop/."
    fi
  else
    abort "Unsupported OS for automatic Docker installation."
  fi
}

ensure_flyctl() {
  if command -v flyctl >/dev/null 2>&1; then
    return
  fi
  log "flyctl not found. Installing..."
  require_command curl "curl is required to install flyctl. Please install curl and re-run."
  curl -L https://fly.io/install.sh | sh
  export PATH="$HOME/.fly/bin:$PATH"
  if ! command -v flyctl >/dev/null 2>&1; then
    abort "flyctl installation succeeded but flyctl is still not on PATH. Add \$HOME/.fly/bin to PATH."
  fi
}

ensure_dependencies() {
  local os
  os="$(detect_os)"
  if [[ "$INSTALL_DEPENDENCIES" == "true" ]]; then
    ensure_docker "$os"
    ensure_flyctl
  else
    log "Skipping dependency installation."
  fi

  export PATH="$HOME/.fly/bin:$PATH"
  require_command docker "Docker is required. Install it or run without --skip-dependency-install."
  require_command flyctl "flyctl is required. Install it or run without --skip-dependency-install."
  require_command python3 "python3 is required for JSON parsing."
}

load_env_file() {
  local env_file="${REPO_ROOT}/.env"
  if [[ ! -f "$env_file" ]]; then
    abort "Missing .env file at repository root. Copy .env.example and customize it first."
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ -z "$line" || "${line:0:1}" == "#" ]]; then
      continue
    fi
    if [[ "$line" =~ ^([^=]+)=(.*)$ ]]; then
      local key="${BASH_REMATCH[1]}"
      local value="${BASH_REMATCH[2]}"
      DOTENV_VARS["$key"]="${value}"
    fi
  done < "$env_file"
}

require_env_var() {
  local key="$1"
  if [[ -z "${DOTENV_VARS[$key]:-}" ]]; then
    abort "Required variable '$key' not found in .env"
  fi
}

prompt_if_needed() {
  if [[ "$NON_INTERACTIVE" == "true" ]]; then
    if [[ -z "$APP_PREFIX" ]]; then
      abort "--app-prefix is required when running in non-interactive mode."
    fi
    return
  fi

  if [[ -z "$APP_PREFIX" ]]; then
    read -r -p "Fly app prefix [self-hosted-ai]: " APP_PREFIX_INPUT
    APP_PREFIX="${APP_PREFIX_INPUT:-self-hosted-ai}"
  fi

  if [[ -z "${DOTENV_VARS[POSTGRES_PASSWORD]:-}" ]]; then
    read -r -s -p "POSTGRES_PASSWORD not set in .env. Enter password to use: " pw
    echo
    DOTENV_VARS[POSTGRES_PASSWORD]="$pw"
  fi

  if [[ "$DEPLOY_OLLAMA" != "true" ]]; then
    read -r -p "Deploy Ollama on Fly? (y/N): " ollama_choice
    if [[ "$ollama_choice" =~ ^[Yy]$ ]]; then
      DEPLOY_OLLAMA="true"
    fi
  fi
}

app_exists() {
  local app="$1"
  local json
  if ! json="$(flyctl apps list --json 2>/dev/null)"; then
    abort "Unable to list Fly apps. Ensure you are authenticated."
  fi
  if [[ -z "$json" ]]; then
    echo "false"
    return
  fi
  echo "$json" | python3 - "$app" <<'PY'
import json, sys
target = sys.argv[1]
try:
    apps = json.load(sys.stdin)
except json.decoder.JSONDecodeError:
    print("false")
    sys.exit(0)
found = any(app.get("Name") == target for app in apps)
print("true" if found else "false")
PY
}

ensure_app() {
  local app="$1"
  if [[ "$(app_exists "$app")" == "false" ]]; then
    log "Creating Fly app: $app (org: $FLY_ORG)"
    flyctl apps create "$app" --org "$FLY_ORG"
  else
    log "Fly app '$app' already exists. Skipping creation."
  fi
}

volume_id_for() {
  local app="$1"
  local volume="$2"
  local json
  json="$(flyctl volumes list --app "$app" --json 2>/dev/null || true)"
  if [[ -z "$json" ]]; then
    echo ""
    return
  fi
  echo "$json" | python3 - "$volume" <<'PY'
import json, sys
target = sys.argv[1]
try:
    vols = json.load(sys.stdin)
except json.decoder.JSONDecodeError:
    print("")
    sys.exit(0)
for volume in vols:
    name = volume.get("Name") or volume.get("name")
    if name == target:
        print(volume.get("ID") or volume.get("id") or "")
        break
else:
    print("")
PY
}

ensure_volume() {
  local app="$1"
  local volume="$2"
  local size="$3"
  local id
  id="$(volume_id_for "$app" "$volume")"
  if [[ -n "$id" ]]; then
    log "Volume '$volume' already exists for app '$app' (id: $id)."
    echo "$id"
    return
  fi
  log "Creating volume '$volume' (size ${size}GB) for app '$app' in region $FLY_REGION."
  flyctl volumes create "$volume" --app "$app" --region "$FLY_REGION" --size "$size" --yes
  id="$(volume_id_for "$app" "$volume")"
  if [[ -z "$id" ]]; then
    abort "Failed to create volume '$volume' for app '$app'."
  fi
  echo "$id"
}

set_secrets() {
  local app="$1"
  shift
  if [[ $# -eq 0 ]]; then
    return
  fi
  log "Setting secrets for app '$app'."
  flyctl secrets set "$@" --app "$app" --stage >/dev/null
}

ensure_logged_in() {
  if flyctl auth whoami >/dev/null 2>&1; then
    return
  fi
  if [[ "$NON_INTERACTIVE" == "true" ]]; then
    abort "Not authenticated with Fly.io. Run 'flyctl auth login' before using --non-interactive."
  fi
  log "Authenticating with Fly.io..."
  flyctl auth login
}

deploy_with_config() {
  local app="$1"
  local config_path="$2"
  log "Deploying app '$app' using config '$config_path'."
  flyctl deploy --config "$config_path" --app "$app" --remote-only --yes
}

generate_postgres_config() {
  local path="$1"
  cat >"$path" <<EOF
app = "$POSTGRES_APP"
primary_region = "$FLY_REGION"

[build]
  image = "postgres:16-alpine"

[env]
  POSTGRES_DB = "${DOTENV_VARS[POSTGRES_DB]}"

[[mounts]]
  source = "postgres_data"
  destination = "/var/lib/postgresql/data"

[[services]]
  internal_port = 5432
  protocol = "tcp"
  auto_start_machines = true
  auto_stop_machines = "stop"
  min_machines_running = 1
EOF
}

generate_qdrant_config() {
  local path="$1"
  cat >"$path" <<EOF
app = "$QDRANT_APP"
primary_region = "$FLY_REGION"

[build]
  image = "qdrant/qdrant:latest"

[[mounts]]
  source = "qdrant_data"
  destination = "/qdrant/storage"

[[services]]
  internal_port = 6333
  protocol = "tcp"
  auto_start_machines = true
  auto_stop_machines = "stop"
  min_machines_running = 1
EOF
}

generate_ollama_config() {
  local path="$1"
  cat >"$path" <<EOF
app = "$OLLAMA_APP"
primary_region = "$FLY_REGION"

[build]
  image = "ollama/ollama:latest"

[[mounts]]
  source = "ollama_data"
  destination = "/root/.ollama"

[[services]]
  internal_port = 11434
  protocol = "tcp"
  auto_start_machines = true
  auto_stop_machines = "stop"
  min_machines_running = 1
EOF
}

generate_n8n_config() {
  local path="$1"
  {
    cat <<EOF
app = "$N8N_APP"
primary_region = "$FLY_REGION"

[build]
  image = "n8nio/n8n:latest"

[env]
  DB_TYPE = "postgresdb"
  DB_POSTGRESDB_HOST = "${POSTGRES_APP}.internal"
  DB_POSTGRESDB_PORT = "5432"
  DB_POSTGRESDB_DATABASE = "${DOTENV_VARS[POSTGRES_DB]}"
  N8N_DEFAULT_BINARY_DATA_MODE = "${DOTENV_VARS[N8N_DEFAULT_BINARY_DATA_MODE]:-filesystem}"
  N8N_DIAGNOSTICS_ENABLED = "false"
  N8N_PERSONALIZATION_ENABLED = "false"

EOF

    if [[ "$DEPLOY_QDRANT" == "true" ]]; then
      cat <<EOF
  QDRANT_URL = "http://${QDRANT_APP}.internal:6333"
  QDRANT_PORT = "6333"
EOF
    fi

    if [[ "$DEPLOY_OLLAMA" == "true" ]]; then
      cat <<EOF
  OLLAMA_HOST = "${OLLAMA_APP}.internal:11434"
EOF
    elif [[ -n "${DOTENV_VARS[OLLAMA_HOST]:-}" ]]; then
      cat <<EOF
  OLLAMA_HOST = "${DOTENV_VARS[OLLAMA_HOST]}"
EOF
    fi

    cat <<'EOF'

[http_service]
  internal_port = 5678
  force_https = true
  auto_start_machines = true
  auto_stop_machines = "stop"
  min_machines_running = 1

[[mounts]]
  source = "n8n_data"
  destination = "/home/node/.n8n"

[[mounts]]
  source = "shared_data"
  destination = "/data/shared"
EOF
  } >"$path"
}

main() {
  parse_args "$@"
  load_env_file
  prompt_if_needed

  APP_PREFIX="$(sanitize_app_name "${APP_PREFIX:-self-hosted-ai}")"
  POSTGRES_APP="${APP_PREFIX}-postgres"
  N8N_APP="${APP_PREFIX}-n8n"
  QDRANT_APP="${APP_PREFIX}-qdrant"
  OLLAMA_APP="${APP_PREFIX}-ollama"

  require_env_var "POSTGRES_USER"
  require_env_var "POSTGRES_DB"
  require_env_var "N8N_ENCRYPTION_KEY"
  require_env_var "N8N_USER_MANAGEMENT_JWT_SECRET"
  if [[ -z "${DOTENV_VARS[POSTGRES_PASSWORD]:-}" ]]; then
    abort "POSTGRES_PASSWORD is required. Add it to .env or provide via prompt."
  fi

  ensure_dependencies
  ensure_logged_in

  log "Using Fly organization: $FLY_ORG"
  log "Deploying to region: $FLY_REGION"
  log "Base app prefix: $APP_PREFIX"

  ensure_app "$POSTGRES_APP"
  ensure_app "$N8N_APP"
  if [[ "$DEPLOY_QDRANT" == "true" ]]; then
    ensure_app "$QDRANT_APP"
  fi
  if [[ "$DEPLOY_OLLAMA" == "true" ]]; then
    ensure_app "$OLLAMA_APP"
  fi

  ensure_volume "$POSTGRES_APP" "postgres_data" 10 >/dev/null
  ensure_volume "$N8N_APP" "n8n_data" 5 >/dev/null
  ensure_volume "$N8N_APP" "shared_data" 5 >/dev/null
  if [[ "$DEPLOY_QDRANT" == "true" ]]; then
    ensure_volume "$QDRANT_APP" "qdrant_data" 10 >/dev/null
  fi
  if [[ "$DEPLOY_OLLAMA" == "true" ]]; then
    ensure_volume "$OLLAMA_APP" "ollama_data" 25 >/dev/null
  fi

  set_secrets "$POSTGRES_APP" \
    "POSTGRES_USER=${DOTENV_VARS[POSTGRES_USER]}" \
    "POSTGRES_PASSWORD=${DOTENV_VARS[POSTGRES_PASSWORD]}"

  set_secrets "$N8N_APP" \
    "DB_POSTGRESDB_USER=${DOTENV_VARS[POSTGRES_USER]}" \
    "DB_POSTGRESDB_PASSWORD=${DOTENV_VARS[POSTGRES_PASSWORD]}" \
    "N8N_ENCRYPTION_KEY=${DOTENV_VARS[N8N_ENCRYPTION_KEY]}" \
    "N8N_USER_MANAGEMENT_JWT_SECRET=${DOTENV_VARS[N8N_USER_MANAGEMENT_JWT_SECRET]}"

  if [[ "$DEPLOY_QDRANT" == "true" ]]; then
    log "No secrets required for Qdrant."
  fi
  if [[ "$DEPLOY_OLLAMA" == "true" ]]; then
    log "No secrets required for Ollama."
  fi

  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' EXIT

  generate_postgres_config "${tmp_dir}/postgres.toml"
  deploy_with_config "$POSTGRES_APP" "${tmp_dir}/postgres.toml"

  if [[ "$DEPLOY_QDRANT" == "true" ]]; then
    generate_qdrant_config "${tmp_dir}/qdrant.toml"
    deploy_with_config "$QDRANT_APP" "${tmp_dir}/qdrant.toml"
  fi

  if [[ "$DEPLOY_OLLAMA" == "true" ]]; then
    generate_ollama_config "${tmp_dir}/ollama.toml"
    deploy_with_config "$OLLAMA_APP" "${tmp_dir}/ollama.toml"
  fi

  generate_n8n_config "${tmp_dir}/n8n.toml"
  deploy_with_config "$N8N_APP" "${tmp_dir}/n8n.toml"

  log "Deployment complete."
  log "Access n8n via: https://${N8N_APP}.fly.dev/"
  log "Postgres internal host: ${POSTGRES_APP}.internal:5432"
  if [[ "$DEPLOY_QDRANT" == "true" ]]; then
    log "Qdrant internal host: ${QDRANT_APP}.internal:6333"
  fi
  if [[ "$DEPLOY_OLLAMA" == "true" ]]; then
    log "Ollama internal host: ${OLLAMA_APP}.internal:11434"
  fi
}

main "$@"
