#!/usr/bin/env bash
# Runs the 9 project backends on one Ubuntu server.
#   sudo bash apps.sh install       set up the server and download all projects
#   sudo apps env NAME              paste the settings (from Render) and start it
#   sudo apps status                check every backend
#   sudo apps logs NAME             show the last log lines
#   sudo apps restart NAME          restart one backend
#   sudo apps update [NAME]         get the newest code from GitHub and restart
#   sudo apps urls                  show the public links
set -uo pipefail

BASE=${APPS_BASE:-/opt/apps}
GH=https://github.com/bhavyajain123
export NODE_ENV="" npm_config_update_notifier=false

# name | port | repo | folder | needs build | health path
APPS='quickbite|5101|quickbite|QuickBite 5/QuickBite/backend|no|/api/health
civicpulse|5102|CivicPulse|CivicPulse-AI-Integrated/backend|yes|/health
healthora|5103|healthora|healthora/backend|no|/api/health
worksphere|5104|worksphere|backend|yes|/api/health
makeitmine|5105|make-it-mine-ecommerce|backend|no|/
fincrime|5106|-FinCrime-AI|backend|yes|/api/v1/health
skyroute|5107|skyroute-backend|backend|yes|/api/health
agrimind|5108|agrimind-backend|.|no|/api/health
ercip|5109|Enterprise-Risk-Compliance-Platform|backend|yes|/'

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
names() { cut -d'|' -f1 <<<"$APPS"; }
load() {
  local line
  line=$(grep "^$1|" <<<"$APPS") || die "Unknown project '$1'. Use one of: $(names | xargs)"
  IFS='|' read -r NAME PORT REPO DIR BUILD HEALTH <<<"$line"
  SRC="$BASE/src/$NAME" ENVFILE="$BASE/env/$NAME.env"
}
as_apps() { runuser -u apps -- env HOME=/home/apps npm_config_cache=/home/apps/.npm "$@"; }
host() { echo "$1.$(tr . - <"$BASE/ip").sslip.io"; }

build() {
  load "$1"
  say "$NAME: downloading and building"
  if [ -d "$SRC/.git" ]; then
    as_apps git -C "$SRC" fetch -q --depth 1 origin main && as_apps git -C "$SRC" reset -q --hard FETCH_HEAD || return 1
  else
    as_apps git clone -q --depth 1 "$GH/$REPO" "$SRC" || return 1
  fi
  (
    cd "$SRC/$DIR" || exit 1
    as_apps npm install --include=dev --no-audit --no-fund --loglevel=error || exit 1
    [ "$BUILD" = no ] || as_apps npm run build || exit 1
  ) || return 1
  ln -sfn "$SRC/$DIR" "$BASE/run/$NAME"
}

write_service() {
  load "$1"
  local entry=server.js
  [ "$BUILD" = yes ] && entry=dist/server.js
  [ "$NAME" = agrimind ] && entry=src/server.js
  cat >"/etc/systemd/system/app-$NAME.service" <<EOF
[Unit]
Description=$NAME backend
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
User=apps
WorkingDirectory=$BASE/run/$NAME
Environment=NODE_ENV=production PORT=$PORT
ExecStart=/usr/bin/node --max-old-space-size=300 --env-file=$ENVFILE $entry
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
EOF
}

health() {
  load "$1"
  curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1:$PORT$HEALTH"
}

start_app() {
  load "$1"
  [ -s "$ENVFILE" ] || die "$NAME has no settings yet. Run: sudo apps env $NAME"
  systemctl enable -q "app-$NAME"
  systemctl restart "app-$NAME"
  printf '%s: starting' "$NAME"
  for _ in $(seq 1 20); do
    sleep 3
    printf .
    if [ "$(health "$NAME")" = 200 ]; then
      printf '\nOK  https://%s%s\n' "$(host "$NAME")" "$HEALTH"
      return 0
    fi
  done
  printf '\nPROBLEM: %s did not start. Last log lines:\n' "$NAME"
  journalctl -u "app-$NAME" -n 25 --no-pager -o cat
  return 1
}

cmd_install() {
  [ "$(id -u)" = 0 ] || die "Run with sudo"
  grep -qi ubuntu /etc/os-release || die "This script needs Ubuntu"
  export DEBIAN_FRONTEND=noninteractive

  if [ -z "$(swapon --show)" ]; then
    say "Adding 4 GB swap"
    fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap -q /swapfile && swapon /swapfile &&
      echo '/swapfile none swap sw 0 0' >>/etc/fstab
  fi

  say "Installing Node.js and Caddy"
  apt-get update -q && apt-get install -yq curl git gpg nano debian-keyring debian-archive-keyring apt-transport-https || die "apt failed"
  if [[ $(node --version 2>/dev/null) != v22* ]]; then
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt-get install -yq nodejs || die "Node.js install failed"
  fi
  if ! command -v caddy >/dev/null; then
    curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt >/etc/apt/sources.list.d/caddy-stable.list
    apt-get update -q && apt-get install -yq caddy || die "Caddy install failed"
  fi

  id apps >/dev/null 2>&1 || useradd --system --create-home --shell /usr/sbin/nologin apps
  mkdir -p "$BASE"/{src,run,env}
  chown apps:apps "$BASE/src" "$BASE/env" && chmod 700 "$BASE/env"
  [ "$(realpath "$0")" = /usr/local/bin/apps ] || install -m 755 "$0" /usr/local/bin/apps

  local ip=${1:-$(curl -4fsS -m 10 https://checkip.amazonaws.com)}
  [[ $ip =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "Could not find the public IP. Run: sudo bash apps.sh install YOUR.IP"
  echo "$ip" >"$BASE/ip"

  local failed="" n
  : >/tmp/Caddyfile.new
  for n in $(names); do
    load "$n"
    write_service "$n"
    printf '%s {\n\treverse_proxy 127.0.0.1:%s\n}\n' "$(host "$n")" "$PORT" >>/tmp/Caddyfile.new
    build "$n" || failed+=" $n"
  done
  install -m 644 /tmp/Caddyfile.new /etc/caddy/Caddyfile
  systemctl daemon-reload
  systemctl enable -q caddy && systemctl restart caddy || die "Caddy did not start"

  [ -z "$failed" ] || printf '\nPROBLEM: these did not build:%s\n' "$failed"
  say "Server is ready. Next, for each project: sudo apps env NAME"
  names | xargs
}

cmd_env() {
  load "${1:?Give a project name}"
  touch "$ENVFILE" && chown apps:apps "$ENVFILE" && chmod 600 "$ENVFILE"
  nano "$ENVFILE"
  sed -i 's/\r$//' "$ENVFILE"
  start_app "$NAME"
}

cmd_status() {
  local n code
  for n in $(names); do
    load "$n"
    if [ ! -s "$ENVFILE" ]; then code="no settings yet"
    elif [ "$(health "$n")" = 200 ]; then code=OK
    else code="PROBLEM (sudo apps logs $n)"; fi
    printf '%-12s %s\n' "$n" "$code"
  done
  free -h | sed -n 1,3p
}

cmd_update() {
  local n
  for n in ${1:-$(names)}; do
    build "$n" || { echo "PROBLEM: $n did not build. The old version keeps running."; continue; }
    load "$n"
    [ ! -s "$ENVFILE" ] || start_app "$n"
  done
}

cmd=${1:-help}; shift || true
case $cmd in
  install) cmd_install "$@" ;;
  help) sed -n '2,10p' "$0" ;;
  env | status | logs | restart | update | urls)
    [ "$(id -u)" = 0 ] || die "Run with sudo"
    [ -f "$BASE/ip" ] || die "Run the install step first"
    case $cmd in
      env) cmd_env "${1:-}" ;;
      status) cmd_status ;;
      logs) load "${1:?Give a project name}"; journalctl -u "app-$NAME" -n 60 --no-pager -o cat ;;
      restart) start_app "${1:?Give a project name}" ;;
      update) cmd_update "${1:-}" ;;
      urls) for n in $(names); do echo "$n  https://$(host "$n")"; done ;;
    esac ;;
  *) die "Unknown command '$cmd'" ;;
esac
