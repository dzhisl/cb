#!/usr/bin/env bash
set -euo pipefail

APP_NAME="cf-bypass"
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PID_FILE="$APP_DIR/.${APP_NAME}.pid"
LOG_FILE="$APP_DIR/${APP_NAME}.log"

if [ -f "$APP_DIR/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$APP_DIR/.env"
  set +a
fi

PORT="${PORT:-3000}"
NODE_MAJOR="${NODE_MAJOR:-20}"

need_cmd() {
  command -v "$1" >/dev/null 2>&1
}

as_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif need_cmd sudo; then
    sudo "$@"
  else
    echo "Root privileges required. Run as root or install sudo." >&2
    exit 1
  fi
}

detect_os() {
  if [ ! -f /etc/os-release ]; then
    echo "Only Linux with /etc/os-release is supported." >&2
    exit 1
  fi

  . /etc/os-release
  case "${ID:-}" in
    ubuntu|debian) ;;
    *)
      case "${ID_LIKE:-}" in
        *debian*|*ubuntu*) ;;
        *)
          echo "Unsupported Linux distro: ${ID:-unknown}. Use Debian/Ubuntu." >&2
          exit 1
          ;;
      esac
      ;;
  esac
}

install_system_deps() {
  detect_os

  as_root apt-get update
  as_root apt-get install -y \
    ca-certificates \
    curl \
    gnupg \
    fonts-liberation \
    xdg-utils
}

install_node() {
  ensure_npm() {
    if ! need_cmd npm; then
      as_root apt-get install -y npm
    fi
  }

  if need_cmd node; then
    local major
    major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    if [ "$major" -ge "$NODE_MAJOR" ]; then
      echo "Node $(node -v) already installed."
      ensure_npm
      return
    fi
  fi

  echo "Installing Node.js ${NODE_MAJOR}.x..."
  as_root mkdir -p /etc/apt/keyrings
  curl -fsSL "https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key" \
    | as_root gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
    | as_root tee /etc/apt/sources.list.d/nodesource.list >/dev/null
  as_root apt-get update
  as_root apt-get install -y nodejs

  ensure_npm
}

install_chrome() {
  if need_cmd google-chrome || need_cmd google-chrome-stable; then
    echo "Google Chrome already installed."
    return
  fi

  echo "Installing Google Chrome..."
  as_root mkdir -p /etc/apt/keyrings
  curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
    | as_root gpg --dearmor -o /etc/apt/keyrings/google-linux-signing-keyring.gpg
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/google-linux-signing-keyring.gpg] http://dl.google.com/linux/chrome/deb/ stable main" \
    | as_root tee /etc/apt/sources.list.d/google-chrome.list >/dev/null
  as_root apt-get update

  if ! as_root apt-get install -y google-chrome-stable; then
    echo "Google Chrome install failed, falling back to distro Chromium."
    as_root apt-get install -y chromium-browser || as_root apt-get install -y chromium
  fi
}

install_npm_deps() {
  cd "$APP_DIR"
  PUPPETEER_SKIP_DOWNLOAD=true npm install
}

chrome_path() {
  if need_cmd google-chrome; then
    command -v google-chrome
  elif need_cmd google-chrome-stable; then
    command -v google-chrome-stable
  elif need_cmd chromium; then
    command -v chromium
  elif need_cmd chromium-browser; then
    command -v chromium-browser
  else
    echo ""
  fi
}

is_running() {
  [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" >/dev/null 2>&1
}

start_app() {
  cd "$APP_DIR"

  if is_running; then
    echo "$APP_NAME already running on pid $(cat "$PID_FILE")."
    return
  fi

  if [ ! -d "$APP_DIR/node_modules" ]; then
    echo "node_modules missing. Run ./run.sh init first." >&2
    exit 1
  fi

  local chrome
  chrome="$(chrome_path)"
  if [ -z "$chrome" ]; then
    echo "Chromium not found. Run ./run.sh init first." >&2
    exit 1
  fi

  echo "Starting $APP_NAME on port $PORT..."
  PORT="$PORT" CHROME_PATH="$chrome" nohup npm start >"$LOG_FILE" 2>&1 &
  echo "$!" >"$PID_FILE"
  sleep 1

  if is_running; then
    echo "$APP_NAME started: pid $(cat "$PID_FILE"), log $LOG_FILE"
  else
    echo "$APP_NAME failed to start. Last log lines:" >&2
    tail -n 80 "$LOG_FILE" >&2 || true
    exit 1
  fi
}

stop_app() {
  if ! is_running; then
    echo "$APP_NAME is not running."
    rm -f "$PID_FILE"
    return
  fi

  local pid
  pid="$(cat "$PID_FILE")"
  echo "Stopping $APP_NAME pid $pid..."
  kill "$pid" >/dev/null 2>&1 || true

  for _ in $(seq 1 20); do
    if ! kill -0 "$pid" >/dev/null 2>&1; then
      rm -f "$PID_FILE"
      echo "$APP_NAME stopped."
      return
    fi
    sleep 0.5
  done

  echo "Force stopping $APP_NAME pid $pid..."
  kill -9 "$pid" >/dev/null 2>&1 || true
  rm -f "$PID_FILE"
  echo "$APP_NAME stopped."
}

status_app() {
  if is_running; then
    echo "$APP_NAME running: pid $(cat "$PID_FILE"), port $PORT"
  else
    echo "$APP_NAME stopped."
  fi
}

show_logs() {
  touch "$LOG_FILE"
  tail -n "${LINES:-120}" -f "$LOG_FILE"
}

usage() {
  cat <<EOF
Usage:
  ./run.sh init    Install dependencies and start in background
  ./run.sh start   Start in background
  ./run.sh stop    Stop background process
  ./run.sh restart Restart background process
  ./run.sh status  Show process status
  ./run.sh logs    Follow logs

Env:
  PORT=3000
  AUTH_KEY=optional
  NODE_MAJOR=20

You can also put these values into .env.
EOF
}

case "${1:-}" in
  init)
    install_system_deps
    install_node
    install_chrome
    install_npm_deps
    start_app
    ;;
  start)
    start_app
    ;;
  stop)
    stop_app
    ;;
  restart)
    stop_app
    start_app
    ;;
  status)
    status_app
    ;;
  logs)
    show_logs
    ;;
  *)
    usage
    exit 1
    ;;
esac
