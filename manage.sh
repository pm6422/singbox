#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
APP_SERVICE="sing-box"

# Colors (disabled automatically when not a TTY)
if [[ -t 1 ]]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_DIM='\033[2m'
  C_GREEN='\033[32m'
  C_YELLOW='\033[33m'
  C_RED='\033[31m'
  C_CYAN='\033[36m'
else
  C_RESET='' C_BOLD='' C_DIM='' C_GREEN='' C_YELLOW='' C_RED='' C_CYAN=''
fi

info()  { printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$*"; }
ok()    { printf "${C_GREEN}[OK]${C_RESET}   %s\n" "$*"; }
warn()  { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; }
err()   { printf "${C_RED}[ERR]${C_RESET}  %s\n" "$*" >&2; }

dc() {
  docker compose -f "$COMPOSE_FILE" "$@"
}

check_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Please run this script as root (e.g. sudo ./manage.sh)."
    exit 1
  fi
}

install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    return
  fi

  info "Installing Docker..."
  curl -fsSL https://get.docker.com | bash
  systemctl start docker
  systemctl enable docker

  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    ok "Docker installed: $(docker --version)"
  else
    err "Docker installation failed."
    exit 1
  fi
}

install_qrencode() {
  if command -v qrencode >/dev/null 2>&1; then
    return
  fi

  info "Installing qrencode for terminal QR code generation..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y && apt-get install -y qrencode
  elif command -v yum >/dev/null 2>&1; then
    yum install -y qrencode
  else
    warn "Unsupported package manager. Install 'qrencode' manually to display QR codes."
  fi
}

current_domain() {
  if [[ -f "config/client_links.txt" ]]; then
    grep -o "@[^:]*" config/client_links.txt 2>/dev/null | head -n 1 | tr -d '@' || true
  fi
}

setup_configurations() {
  local mode="${1:-}"
  info "Setting up configuration directory..."
  mkdir -p config www
  chmod 755 config www

  if [[ ! -f "config/users.txt" ]]; then
    info "users.txt not found. Creating default config/users.txt with 'admin'..."
    printf 'admin\n' > config/users.txt
  fi

  local USERS=()
  local line clean_line
  while IFS= read -r line || [[ -n "$line" ]]; do
    clean_line="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ -n "$clean_line" && ! "$clean_line" =~ ^# ]]; then
      USERS+=("$clean_line")
    fi
  done < config/users.txt

  if [[ ${#USERS[@]} -eq 0 ]]; then
    err "No valid users found in config/users.txt. Please add at least one username."
    exit 1
  fi

  local CONNECTION_ADDRESS=""
  CONNECTION_ADDRESS="$(current_domain)"
  if [[ "$mode" == "prompt" && -n "$CONNECTION_ADDRESS" ]]; then
    printf "${C_YELLOW}Current configured domain: %s${C_RESET}\n" "$CONNECTION_ADDRESS"
    local keep_addr
    read -r -p "Keep this domain? [Y/n]: " keep_addr
    if [[ "${keep_addr,,}" == "n" ]]; then
      CONNECTION_ADDRESS=""
    fi
  fi

  local USER_DOMAIN
  while [[ -z "$CONNECTION_ADDRESS" ]]; do
    printf "${C_YELLOW}------------------------------------------${C_RESET}\n"
    read -r -p "Enter the domain name bound to Sing-box (e.g. us.example.com): " USER_DOMAIN
    printf "${C_YELLOW}------------------------------------------${C_RESET}\n"

    USER_DOMAIN="$(echo "$USER_DOMAIN" | tr -d '[:space:]')"
    if [[ -z "$USER_DOMAIN" ]]; then
      err "Domain name is required (raw IP deployment is not supported)."
    elif echo "$USER_DOMAIN" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || [[ "$USER_DOMAIN" == *:* ]]; then
      err "Raw IP address ($USER_DOMAIN) is not supported. Please enter a valid domain name."
    elif ! echo "$USER_DOMAIN" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$'; then
      err "Invalid domain name format: $USER_DOMAIN"
    else
      CONNECTION_ADDRESS="$USER_DOMAIN"
    fi
  done

  info "Configuring Sing-box native ACME (Let's Encrypt) for ${CONNECTION_ADDRESS}..."
  mkdir -p config/acme
  chmod 755 config/acme

  rm -f config/*_client.json
  mkdir -p config/subs
  find config/subs -name "*.json" -delete

  local USERS_JSON=""
  local NEW_CLIENT_LINKS=""
  local first=true
  local username UUID EXISTING_LINE LINK SUB_HASH

  for username in "${USERS[@]}"; do
    UUID=""
    if [[ -f "config/config.json" ]]; then
      UUID="$(python3 -c "import json; c = json.load(open('config/config.json')); us = c['inbounds'][0]['users']; print(next((u.get('password', u.get('uuid', '')) for u in us if u['name'] == '$username'), ''))" 2>/dev/null || true)"
      if [[ -z "$UUID" && -f "config/client_links.txt" ]]; then
        EXISTING_LINE="$(grep "^${username}: trojan://" config/client_links.txt 2>/dev/null || grep "^${username}: vless://" config/client_links.txt 2>/dev/null || true)"
        if [[ -n "$EXISTING_LINE" ]]; then
          UUID="$(echo "$EXISTING_LINE" | cut -d '/' -f 3 | cut -d '@' -f 1)"
        fi
      fi
    fi

    if [[ -n "$UUID" ]]; then
      UUID="$(echo "$UUID" | tr -d '\r\n')"
    else
      if [[ -f /proc/sys/kernel/random/uuid ]]; then
        UUID="$(tr -d '\r\n' < /proc/sys/kernel/random/uuid)"
      elif command -v uuidgen >/dev/null 2>&1; then
        UUID="$(uuidgen | tr '[:upper:]' '[:lower:]' | tr -d '\r\n')"
      elif command -v python3 >/dev/null 2>&1; then
        UUID="$(python3 -c "import uuid; print(uuid.uuid4())" | tr -d '\r\n')"
      elif command -v openssl >/dev/null 2>&1; then
        UUID="$(openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/')"
      else
        UUID="$(docker run --rm ghcr.io/sagernet/sing-box:latest generate uuid 2>/dev/null | tr -d '\r\n')"
      fi
      info "Generated a new password/UUID for user '${username}'."
    fi

    if [[ "$first" == true ]]; then
      first=false
    else
      USERS_JSON="${USERS_JSON},"
    fi
    USERS_JSON="${USERS_JSON}{\"name\": \"${username}\", \"password\": \"${UUID}\"}"

    LINK="trojan://${UUID}@${CONNECTION_ADDRESS}:443?sni=${CONNECTION_ADDRESS}#singbox-${username}"
    NEW_CLIENT_LINKS="${NEW_CLIENT_LINKS}${username}: ${LINK}"$'\n'

    cat <<EOF > "config/${username}_client.json"
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag": "dns-remote",
        "type": "udp",
        "server": "8.8.8.8",
        "detour": "proxy"
      },
      {
        "tag": "dns-local",
        "type": "local"
      }
    ]
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": [
        "172.19.0.1/30"
      ],
      "auto_route": true,
      "strict_route": true,
      "stack": "mixed"
    }
  ],
  "outbounds": [
    {
      "type": "trojan",
      "tag": "proxy",
      "server": "$CONNECTION_ADDRESS",
      "server_port": 443,
      "password": "$UUID",
      "tls": {
        "enabled": true,
        "server_name": "$CONNECTION_ADDRESS",
        "insecure": false
      }
    },
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy",
    "default_domain_resolver": {
      "server": "dns-local"
    },
    "rules": [
      {
        "inbound": [
          "tun-in"
        ],
        "action": "sniff"
      },
      {
        "protocol": "dns",
        "action": "hijack-dns"
      },
      {
        "ip_is_private": true,
        "outbound": "direct"
      }
    ]
  }
}
EOF
    SUB_HASH="$(printf '%s' "$UUID" | openssl dgst -md5 | awk '{print $NF}')"
    cp "config/${username}_client.json" "config/subs/${SUB_HASH}.json"
  done

  cat <<EOF > config/config.json
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag": "dns-local",
        "type": "local"
      }
    ]
  },
  "route": {
    "default_domain_resolver": {
      "server": "dns-local"
    }
  },
  "certificate_providers": [
    {
      "type": "acme",
      "tag": "acme-cf",
      "domain": [
        "$CONNECTION_ADDRESS"
      ],
      "email": "admin@$CONNECTION_ADDRESS",
      "data_directory": "/etc/sing-box/acme"
    }
  ],
  "inbounds": [
    {
      "type": "trojan",
      "tag": "trojan-in",
      "listen": "::",
      "listen_port": 443,
      "users": [
        $USERS_JSON
      ],
      "tls": {
        "enabled": true,
        "certificate_provider": "acme-cf",
        "alpn": [
          "http/1.1"
        ]
      },
      "fallback": {
        "server": "sub-server",
        "server_port": 80
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

  printf '%s' "$NEW_CLIENT_LINKS" > config/client_links.txt
}

# --- Commands ---

cmd_deploy() {
  install_docker
  setup_configurations "prompt"

  info "Deploying Sing-box containers..."
  dc up -d --force-recreate

  sleep 3
  if dc ps --status running --services | grep -qx "$APP_SERVICE"; then
    ok "Sing-box deployed successfully."
    echo ""
    dc ps
    echo ""
    cmd_show_links
  else
    err "Sing-box container failed to start. Recent logs:"
    dc logs --tail=20 "$APP_SERVICE"
  fi
}

cmd_upgrade() {
  info "Pulling latest Sing-box & sub-server images..."
  dc pull
  info "Recreating containers..."
  dc up -d
  ok "Upgrade completed."
  echo ""
  info "Current running Sing-box version:"
  dc exec -T "$APP_SERVICE" sing-box version 2>/dev/null | head -n 1 || true
  echo ""
  dc ps
  echo ""
  local prune_ans
  read -r -p "Clean up unused dangling Docker images? [y/N]: " prune_ans
  if [[ "${prune_ans,,}" == "y" ]]; then
    docker image prune -f
    ok "Dangling images cleaned."
  fi
}

cmd_logs() {
  info "Streaming logs for ${APP_SERVICE} (press Ctrl+C to return to menu)..."
  echo ""
  trap 'true' INT
  dc logs -f --tail=100 "$APP_SERVICE" || true
  trap - INT
}

cmd_status() {
  echo ""
  dc ps -a
}

cmd_restart() {
  info "Restarting Sing-box stack..."
  dc restart
  ok "Restarted Sing-box stack."
  dc ps
}

cmd_stop() {
  local ans
  read -r -p "Stop Sing-box containers? (config/ directory is preserved) [y/N]: " ans
  if [[ "${ans,,}" != "y" ]]; then
    info "Cancelled."
    return
  fi
  dc down
  ok "Sing-box stopped. Persistent config/ is intact."
}

cmd_show_links() {
  if [[ ! -f "config/client_links.txt" ]]; then
    err "No configurations found. Run [1] Deploy / Start first."
    return
  fi

  install_qrencode

  local has_qrencode=false
  if command -v qrencode >/dev/null 2>&1; then
    has_qrencode=true
  fi

  printf "${C_YELLOW}------------------------------------------${C_RESET}\n"
  printf "${C_YELLOW}       Client Trojan Links & QR Codes     ${C_RESET}\n"
  printf "${C_YELLOW}------------------------------------------${C_RESET}\n"

  local i=1
  local line user_name link_url uuid_extracted conn_addr_extracted sub_hash_extracted sub_url_val url_encoded_sub singbox_import_link
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" ]] && continue
    user_name="$(echo "$line" | cut -d ':' -f 1)"
    link_url="$(echo "$line" | cut -d ' ' -f 2-)"
    printf "%d. ${C_YELLOW}[User: %s]${C_RESET}\n" "$i" "$user_name"
    printf "Trojan Share Link: ${C_GREEN}%s${C_RESET}\n" "$link_url"
    if [[ "$has_qrencode" == true ]]; then
      printf "${C_DIM}[QR Code for Trojan Share Link]${C_RESET}\n"
      qrencode -t ansiutf8 "$link_url"
    fi

    uuid_extracted="$(echo "$link_url" | cut -d '/' -f 3 | cut -d '@' -f 1)"
    conn_addr_extracted="$(echo "$link_url" | cut -d '@' -f 2 | cut -d ':' -f 1)"
    sub_hash_extracted="$(printf '%s' "$uuid_extracted" | openssl dgst -md5 | awk '{print $NF}')"
    sub_url_val="https://${conn_addr_extracted}/subs/${sub_hash_extracted}.json"
    url_encoded_sub="$(python3 -c "import urllib.parse; print(urllib.parse.quote('''$sub_url_val'''))" 2>/dev/null || printf '%s' "$sub_url_val" | sed 's/:/%3A/g; s/\//%2F/g')"
    singbox_import_link="sing-box://import-remote-profile?url=${url_encoded_sub}#singbox-${user_name}"

    printf "Sing-box Client Import Link: ${C_CYAN}%s${C_RESET}\n" "$singbox_import_link"
    if [[ "$has_qrencode" == true ]]; then
      printf "${C_DIM}[QR Code for Sing-box Client Import]${C_RESET}\n"
      qrencode -t ansiutf8 "$singbox_import_link"
    fi

    printf "Profile Subscription URL: ${C_GREEN}%s${C_RESET}\n\n" "$sub_url_val"
    i=$((i + 1))
  done < config/client_links.txt
  printf "${C_YELLOW}------------------------------------------${C_RESET}\n"
}

cmd_add_user() {
  if [[ ! -f "config/users.txt" ]]; then
    err "Configuration folder not found. Run [1] Deploy / Start first."
    return
  fi

  local new_username
  read -r -p "Enter new username to add: " new_username
  new_username="$(echo "$new_username" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

  if [[ -z "$new_username" ]]; then
    err "Username cannot be empty."
    return
  fi

  if [[ ! "$new_username" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    err "Invalid username '${new_username}'. Only letters, numbers, '-' and '_' are allowed."
    return
  fi

  if grep -Fxq "$new_username" config/users.txt; then
    err "User '${new_username}' already exists."
    return
  fi

  echo "$new_username" >> config/users.txt
  info "Adding user '${new_username}'..."
  setup_configurations
  dc up -d
  dc restart "$APP_SERVICE"
  ok "User '${new_username}' added successfully."
}

cmd_delete_user() {
  if [[ ! -f "config/users.txt" ]]; then
    err "Configuration folder not found. Run [1] Deploy / Start first."
    return
  fi

  local i=1
  local display_users=()
  local line clean_line
  while IFS= read -r line || [[ -n "$line" ]]; do
    clean_line="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ -n "$clean_line" && ! "$clean_line" =~ ^# ]]; then
      display_users+=("$clean_line")
      echo "  ${i}) ${clean_line}"
      i=$((i + 1))
    fi
  done < config/users.txt

  if [[ ${#display_users[@]} -le 1 ]]; then
    warn "Only one user exists ('${display_users[0]:-}'). At least one active user is required."
    return
  fi

  local choice
  read -r -p "Enter the number of the user to delete [1-${#display_users[@]}]: " choice
  if [[ ! "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#display_users[@]} )); then
    err "Invalid selection."
    return
  fi

  local target_user="${display_users[$((choice - 1))]}"
  local confirm
  read -r -p "Delete user '${target_user}'? [y/N]: " confirm
  if [[ "${confirm,,}" != "y" ]]; then
    info "Deletion cancelled."
    return
  fi

  grep -Fxv "$target_user" config/users.txt > config/users.txt.tmp || true
  mv config/users.txt.tmp config/users.txt

  info "Removing user '${target_user}' from configuration..."
  setup_configurations
  dc up -d
  dc restart "$APP_SERVICE"
  ok "User '${target_user}' deleted successfully."
}

cmd_uninstall() {
  echo ""
  printf "${C_RED}${C_BOLD}WARNING: Uninstall Sing-box${C_RESET}\n"
  local remove_config remove_images confirm
  read -r -p "Also delete config/ directory (users, ACME certs & subscriptions)? [y/N]: " remove_config
  read -r -p "Also remove Docker images used by this stack? [y/N]: " remove_images

  echo ""
  read -r -p "Type 'uninstall' to confirm: " confirm
  if [[ "$confirm" != "uninstall" ]]; then
    info "Uninstall cancelled."
    return
  fi

  local down_args=("down")
  [[ "${remove_images,,}" == "y" ]] && down_args+=("--rmi" "all")

  dc "${down_args[@]}"
  if [[ "${remove_config,,}" == "y" ]]; then
    rm -rf config
    ok "Deleted config/ directory."
  fi
  ok "Sing-box has been uninstalled."
}

print_menu() {
  local status_text domain_text
  status_text="$(dc ps --format '{{.State}}' "$APP_SERVICE" 2>/dev/null | head -n 1 || true)"
  status_text="${status_text:-not running}"
  domain_text="$(current_domain)"
  domain_text="${domain_text:-unconfigured}"

  echo ""
  printf "${C_BOLD}========================================${C_RESET}\n"
  printf "${C_BOLD}   Sing-box Management Console${C_RESET}\n"
  printf "${C_DIM}   Status: %s | Domain: %s${C_RESET}\n" "$status_text" "$domain_text"
  printf "${C_BOLD}========================================${C_RESET}\n"
  echo "  1) Deploy / Start        (configure domain/ACME + up -d)"
  echo "  2) Upgrade               (pull latest image & recreate)"
  echo "  3) View Logs             (follow last 100 lines)"
  echo "  4) Status                (docker compose ps)"
  echo "  5) Restart               (restart sing-box & sub-server)"
  echo "  6) Stop                  (docker compose down, keeps config)"
  echo "  7) Show Links & QR       (Trojan links, subscription URL & QR)"
  echo "  8) Add User              (incremental add, keeps existing users)"
  echo "  9) Delete User           (remove user & reload)"
  echo " 10) Uninstall             (remove containers, optional config & images)"
  echo "  0) Exit"
  printf "${C_BOLD}----------------------------------------${C_RESET}\n"
}

run_interactive() {
  local choice
  while true; do
    print_menu
    read -r -p "Select an option [0-10]: " choice
    echo ""
    case "$choice" in
      1)  cmd_deploy ;;
      2)  cmd_upgrade ;;
      3)  cmd_logs ;;
      4)  cmd_status ;;
      5)  cmd_restart ;;
      6)  cmd_stop ;;
      7)  cmd_show_links ;;
      8)  cmd_add_user ;;
      9)  cmd_delete_user ;;
      10) cmd_uninstall ;;
      0|q|Q) info "Bye."; exit 0 ;;
      *) warn "Invalid option: $choice" ;;
    esac
    echo ""
    read -r -p "Press Enter to continue..." _
  done
}

main() {
  check_root
  if [[ $# -eq 0 ]]; then
    run_interactive
  fi
  case "$1" in
    deploy|start|up) cmd_deploy ;;
    upgrade|update)  cmd_upgrade ;;
    logs)            cmd_logs ;;
    status|ps)       cmd_status ;;
    restart)         cmd_restart ;;
    stop|down)       cmd_stop ;;
    links)           cmd_show_links ;;
    add-user)        cmd_add_user ;;
    del-user)        cmd_delete_user ;;
    uninstall)       cmd_uninstall ;;
    -h|--help|help)
      echo "Usage: $0 [deploy|upgrade|logs|status|restart|stop|links|add-user|del-user|uninstall]"
      ;;
    *)
      err "Unknown command: $1"
      exit 1
      ;;
  esac
}

main "$@"
