#!/usr/bin/env bash
# deploy.sh — Single-file deployer for a dockerized app to a remote server + nginx reverse proxy
# Requirements: bash, ssh, rsync, git, curl
# Make executable: chmod +x deploy.sh

set -o errexit
set -o pipefail
set -o nounset

# -------------------------
# CONFIG / GLOBALS
# -------------------------
LOG_DIR="$(pwd)"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="${LOG_DIR}/deploy_${TIMESTAMP}.log"
DEFAULT_BRANCH="main"
SSH_OPTIONS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"
REMOTE_NGINX_SITES_AVAILABLE="/etc/nginx/sites-available"
REMOTE_NGINX_SITES_ENABLED="/etc/nginx/sites-enabled"
APP_CONTAINER_NAME="deployed_app"
RSYNC_EXCLUDES=(".git" "node_modules" "__pycache__")
CLEANUP_MODE=0

# -------------------------
# Helper functions
# -------------------------
log() {
  echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

die() {
  log "ERROR: $*"
  exit "${2:-1}"
}

info() { log "INFO: $*"; }
warn() { log "WARN: $*"; }

trap 'on_exit $?' EXIT

on_exit() {
  local code=$1
  if [ "$code" -ne 0 ]; then
    log "Script exited with code $code — check $LOG_FILE for details."
  else
    log "Script completed successfully."
  fi
}

require_binary() {
  command -v "$1" >/dev/null 2>&1 || die "Required binary '$1' not found in PATH"
}

# -------------------------
# CLI args
# -------------------------
for arg in "${@:-}"; do
  case "$arg" in
    --cleanup) CLEANUP_MODE=1 ;;
    *) ;;
  esac
done

# -------------------------
# Basic host-side validations
# -------------------------
require_binary "ssh"
require_binary "rsync"
require_binary "git"
require_binary "curl"

# -------------------------
# Input prompt & validation
# -------------------------
prompt_nonempty() {
  local prompt="$1"
  local var
  while :; do
    read -r -p "$prompt" var
    if [ -n "$var" ]; then
      echo "$var"
      return 0
    fi
    echo "Value cannot be empty."
  done
}

if [ "$CLEANUP_MODE" -eq 1 ]; then
  log "Running in CLEANUP mode. You will be prompted for remote server details."
fi

GIT_REPO_URL="$(prompt_nonempty 'Git repository URL (HTTPS): ')"
read -r -p "Personal Access Token (PAT) (will not be echoed): " -s GIT_PAT
echo
BRANCH_NAME_DEFAULT="$DEFAULT_BRANCH"
read -r -p "Branch name [${BRANCH_NAME_DEFAULT}]: " BRANCH_NAME
BRANCH_NAME="${BRANCH_NAME:-$BRANCH_NAME_DEFAULT}"

REMOTE_USER="$(prompt_nonempty 'Remote SSH username: ')"
REMOTE_HOST="$(prompt_nonempty 'Remote server IP or hostname: ')"
read -r -p "SSH private key path (default ~/.ssh/id_rsa): " SSH_KEY_PATH
SSH_KEY_PATH="${SSH_KEY_PATH:-$HOME/.ssh/id_rsa}"
APP_PORT=""
while :; do
  read -r -p "Application internal container port (e.g. 8000): " APP_PORT
  case "$APP_PORT" in
    ''|*[!0-9]* ) echo "Please enter a numeric port." ;;
    * ) break ;;
  esac
done

REMOTE_PROJECT_DIR="/home/${REMOTE_USER}/deployed_project"   # remote target directory (idempotent)
NGINX_SITE_NAME="deployed_app.conf"
REMOTE_NGINX_PATH="${REMOTE_NGINX_SITES_AVAILABLE}/${NGINX_SITE_NAME}"

# -------------------------
# Helper: build clone URL with PAT (safe-ish)
# -------------------------
build_auth_clone_url() {
  local url="$1"
  local pat="$2"
  # Accept URLs like https://github.com/org/repo.git
  # Insert PAT: https://<PAT>@github.com/...
  if echo "$url" | grep -qE '^https://'; then
    # strip leading https://
    local rest="${url#https://}"
    echo "https://${pat}@${rest}"
  else
    die "Only HTTPS git URLs are supported by this script for PAT authentication."
  fi
}

AUTH_CLONE_URL="$(build_auth_clone_url "$GIT_REPO_URL" "$GIT_PAT")"

# -------------------------
# Stage 0: cleanup mode (remote)
# -------------------------
if [ "$CLEANUP_MODE" -eq 1 ]; then
  info "Cleanup mode enabled. Will remove deployed resources on remote."
  ssh -i "$SSH_KEY_PATH" $SSH_OPTIONS "${REMOTE_USER}@${REMOTE_HOST}" bash -s <<EOF | tee -a "$LOG_FILE"
set -e
echo "Stopping and removing docker containers named ${APP_CONTAINER_NAME} (if present)"
docker rm -f ${APP_CONTAINER_NAME} >/dev/null 2>&1 || true
if [ -f "${REMOTE_NGINX_PATH}" ]; then
  sudo rm -f "${REMOTE_NGINX_PATH}"
  sudo rm -f "${REMOTE_NGINX_SITES_ENABLED}/${NGINX_SITE_NAME}" || true
  sudo nginx -t && sudo systemctl reload nginx || true
fi
echo "Removing project directory ${REMOTE_PROJECT_DIR}"
rm -rf "${REMOTE_PROJECT_DIR}"
echo "Cleanup complete."
EOF
  exit 0
fi

# -------------------------
# Stage 1: Clone or update repo locally
# -------------------------
WORK_DIR="$(pwd)"
REPO_DIR_NAME="$(basename -s .git "$GIT_REPO_URL")"
LOCAL_REPO_PATH="${WORK_DIR}/${REPO_DIR_NAME}"

log "Using log file: $LOG_FILE"

if [ -d "$LOCAL_REPO_PATH/.git" ]; then
  info "Repository already exists locally at ${LOCAL_REPO_PATH}. Fetching and updating..."
  (cd "$LOCAL_REPO_PATH" && git fetch --all --prune) || die "git fetch failed"
  (cd "$LOCAL_REPO_PATH" && git checkout "$BRANCH_NAME") || die "git checkout $BRANCH_NAME failed"
  (cd "$LOCAL_REPO_PATH" && git pull origin "$BRANCH_NAME") || die "git pull failed"
else
  info "Cloning repository (branch: ${BRANCH_NAME})..."
  git clone --branch "$BRANCH_NAME" --single-branch "$(build_auth_clone_url "$GIT_REPO_URL" "$GIT_PAT")" "$LOCAL_REPO_PATH" \
    2>&1 | tee -a "$LOG_FILE" || die "git clone failed"
fi

# -------------------------
# Stage 2: Validate project (Dockerfile / docker-compose.yml)
# -------------------------
cd "$LOCAL_REPO_PATH" || die "Failed to cd into project directory"

if [ -f "Dockerfile" ]; then
  info "Found Dockerfile."
  PROJECT_DEPLOY_MODE="dockerfile"
elif [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
  info "Found docker-compose.yml."
  PROJECT_DEPLOY_MODE="compose"
else
  die "No Dockerfile or docker-compose.yml found in project root."
fi

# -------------------------
# Stage 3: Remote connectivity checks
# -------------------------
info "Testing SSH connectivity to ${REMOTE_USER}@${REMOTE_HOST}..."
ssh -i "$SSH_KEY_PATH" $SSH_OPTIONS "${REMOTE_USER}@${REMOTE_HOST}" "echo 'ok' " >/dev/null 2>&1 || die "SSH connectivity failed (check IP, username, key)"

# optional ping (best-effort)
if ping -c 1 -W 2 "$REMOTE_HOST" >/dev/null 2>&1; then
  info "Ping to remote host succeeded."
else
  warn "Ping failed (ICMP may be blocked) — continuing with SSH-only checks."
fi

# -------------------------
# Stage 4: Prepare remote environment (install docker, compose, nginx)
# -------------------------
info "Preparing remote host environment (will update packages, install docker/docker-compose/nginx if missing)."
ssh -i "$SSH_KEY_PATH" $SSH_OPTIONS "${REMOTE_USER}@${REMOTE_HOST}" bash -s <<'REMOTE_SETUP' | tee -a "$LOG_FILE"
set -e
# detect package manager (assume Debian/Ubuntu by default)
if command -v apt-get >/dev/null 2>&1; then
  PKG_UPDATE="sudo apt-get update -y"
  PKG_INSTALL="sudo apt-get install -y"
  $PKG_UPDATE
  $PKG_INSTALL ca-certificates curl gnupg lsb-release apt-transport-https >/dev/null
  # Docker install (idempotent)
  if ! command -v docker >/dev/null 2>&1; then
    echo "Installing Docker..."
    curl -fsSL https://get.docker.com | sh
  else
    echo "Docker already installed: $(docker --version)"
  fi

  # Docker Compose (attempt plugin first)
  if docker compose version >/dev/null 2>&1; then
    echo "Docker Compose plugin already available: $(docker compose version)"
  else
    echo "Installing docker-compose plugin (or legacy binary)..."
    # Try to install docker-compose plugin via apt if available, else fallback to pipless binary
    sudo apt-get install -y docker-compose-plugin >/dev/null 2>&1 || true
    if ! docker compose version >/dev/null 2>&1; then
      # fallback to standalone binary /usr/local/bin/docker-compose
      COMPOSE_URL="https://github.com/docker/compose/releases/latest/download/docker-compose-$(uname -s)-$(uname -m)"
      sudo curl -L "$COMPOSE_URL" -o /usr/local/bin/docker-compose
      sudo chmod +x /usr/local/bin/docker-compose
    fi
    docker compose version || true
  fi

  # Nginx
  if ! command -v nginx >/dev/null 2>&1; then
    sudo apt-get install -y nginx >/dev/null
    sudo systemctl enable nginx
    sudo systemctl start nginx
  else
    echo "Nginx already installed: $(nginx -v 2>&1 || true)"
  fi

  # Add remote user to docker group if not root
  if [ "$(id -u)" -ne 0 ]; then
    sudo usermod -aG docker "${USER}" || true
  fi
  # ensure services running
  sudo systemctl enable docker || true
  sudo systemctl start docker || true

  echo "Remote setup done."
else
  echo "Unsupported remote OS: apt-get not found. Manual install required."
  exit 2
fi
REMOTE_SETUP

# -------------------------
# Stage 5: Transfer files to remote
# -------------------------
info "Transferring project files to remote: ${REMOTE_HOST}:${REMOTE_PROJECT_DIR}"
RSYNC_EXCLUDE_ARGS=()
for ex in "${RSYNC_EXCLUDES[@]}"; do RSYNC_EXCLUDE_ARGS+=(--exclude="$ex"); done

rsync -az --delete "${RSYNC_EXCLUDE_ARGS[@]}" -e "ssh -i ${SSH_KEY_PATH} ${SSH_OPTIONS}" "${LOCAL_REPO_PATH}/" "${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PROJECT_DIR}/" \
  2>&1 | tee -a "$LOG_FILE" || die "rsync failed"

# -------------------------
# Stage 6: Remote deploy (build/run)
# -------------------------
info "Starting remote build and container run..."

if [ "$PROJECT_DEPLOY_MODE" = "compose" ]; then
  DEPLOY_CMDS=$(cat <<EOF
set -e
cd "${REMOTE_PROJECT_DIR}"
# Stop existing compose (idempotent)
if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
  docker compose down --remove-orphans || docker-compose down --remove-orphans || true
fi
docker compose pull || true
docker compose build --no-cache || true
docker compose up -d
EOF
)
else
  # dockerfile mode
  IMAGE_NAME="${REMOTE_USER}/${REPO_DIR_NAME}:latest"
  DEPLOY_CMDS=$(cat <<EOF
set -e
cd "${REMOTE_PROJECT_DIR}"
# stop existing container
docker rm -f ${APP_CONTAINER_NAME} >/dev/null 2>&1 || true
# remove dangling image with same name if present
docker build -t "${IMAGE_NAME}" .
# run container mapping container port to same host port
docker run -d --name ${APP_CONTAINER_NAME} -p ${APP_PORT}:${APP_PORT} "${IMAGE_NAME}"
EOF
)
fi

ssh -i "$SSH_KEY_PATH" $SSH_OPTIONS "${REMOTE_USER}@${REMOTE_HOST}" bash -s <<REMOTE_DEPLOY
$DEPLOY_CMDS
REMOTE_DEPLOY
log "Remote build/run finished."

# -------------------------
# Stage 7: Configure Nginx on remote
# -------------------------
info "Creating Nginx config to proxy port 80 -> ${APP_PORT} on remote host."

NGINX_CONF_CONTENT="$(cat <<'NGINXCONF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    server_name _;

    location / {
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_pass http://127.0.0.1:__APP_PORT__;
        proxy_read_timeout 90s;
        proxy_connect_timeout 5s;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
}
NGINXCONF
)"

# inject port
NGINX_CONF_CONTENT="${NGINX_CONF_CONTENT//__APP_PORT__/${APP_PORT}}"

# send config
ssh -i "$SSH_KEY_PATH" $SSH_OPTIONS "${REMOTE_USER}@${REMOTE_HOST}" bash -s <<REMOTE_NGINX
set -e
sudo tee "${REMOTE_NGINX_PATH}" > /dev/null <<'EOF'
${NGINX_CONF_CONTENT}
EOF
sudo ln -sf "${REMOTE_NGINX_PATH}" "${REMOTE_NGINX_SITES_ENABLED}/${NGINX_SITE_NAME}"
sudo nginx -t
sudo systemctl reload nginx
REMOTE_NGINX

log "Nginx configured and reloaded."

# -------------------------
# Stage 8: Validation
# -------------------------
info "Validating remote deployment state."

ssh -i "$SSH_KEY_PATH" $SSH_OPTIONS "${REMOTE_USER}@${REMOTE_HOST}" bash -s <<REMOTE_VAL | tee -a "$LOG_FILE"
set -e
echo "Docker status:"
sudo systemctl is-active docker || true
echo "Listing containers (docker ps):"
docker ps --filter "name=${APP_CONTAINER_NAME}" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
# If service has HEALTHCHECK, show it
if docker inspect --format='{{json .State.Health}}' ${APP_CONTAINER_NAME} >/dev/null 2>&1; then
  echo "Container health:"
  docker inspect --format='{{.State.Health.Status}}' ${APP_CONTAINER_NAME} || true
fi
# quick curl test from remote host
if command -v curl >/dev/null 2>&1; then
  echo "Local curl to app (remote host):"
  if curl -sS -m 5 "http://127.0.0.1:${APP_PORT}" | head -c 200; then
    echo -e "\n[OK] App responded locally on remote host."
  else
    echo -e "\n[WARN] App did not respond locally on remote host."
  fi
fi
REMOTE_VAL

# external test (from local machine)
info "Testing remote HTTP via this machine (curl to remote host port 80)..."
if curl -sS -m 8 "http://${REMOTE_HOST}" | head -c 200 >/dev/null 2>&1; then
  log "External HTTP test passed (remote host returned a response on port 80)."
else
  warn "External HTTP test failed (no response on port 80). Maybe firewall or Nginx issue."
fi

log "Deployment log saved to: $LOG_FILE"
exit 0
