#!/usr/bin/env bash
# server-setup: one-command Ubuntu web server (nginx + PHP-FPM + MariaDB + SSL + firewall).
# Safe to run again: every step checks what is already done.
set -Eeuo pipefail

SETUP_VERSION="0.1.0"
DOMAIN=""; EMAIL=""; APP="none"; PHP_VERSION=""; DB="mariadb"; SSH_PORT="22"
SWAP="auto"; UFW="yes"; HARDEN_SSH="no"; SKIP_SSL="no"; DRY_RUN="no"; ASSUME_YES="no"
CRED_FILE="/root/server-setup-credentials.txt"

usage() {
  cat <<USAGE
server-setup $SETUP_VERSION — Ubuntu 22.04 / 24.04

Usage: sudo bash setup.sh --domain example.com --email you@example.com [options]

  --domain NAME      site domain (its DNS A record must already point to this server)
  --email ADDR       email for Let's Encrypt
  --app TYPE         none | static | php | laravel | wordpress        (default: none)
  --php VERSION      PHP version, e.g. 8.3                            (default: Ubuntu's)
  --db TYPE          mariadb | none                                   (default: mariadb)
  --ssh-port N       your SSH port, kept open in the firewall         (default: 22)
  --swap SIZE|no     e.g. 2G; default: 2G only if the server has <2 GB RAM and no swap
  --no-ufw           do not touch the firewall
  --harden-ssh       disable SSH password login (only if a key is already installed)
  --skip-ssl         do not request a certificate
  --dry-run          print what would run, change nothing
  -y, --yes          do not ask for confirmation
  -h, --help
USAGE
}

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }

run() {  # run a command, or only show it in --dry-run
  if [[ $DRY_RUN == yes ]]; then printf '+ %s\n' "$*"; else "$@"; fi
}
sh_c() { # same for a shell snippet
  if [[ $DRY_RUN == yes ]]; then printf '+ sh: %s\n' "$1"; else bash -c "$1"; fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain) DOMAIN="${2:-}"; shift 2 ;;
      --email) EMAIL="${2:-}"; shift 2 ;;
      --app) APP="${2:-}"; shift 2 ;;
      --php) PHP_VERSION="${2:-}"; shift 2 ;;
      --db) DB="${2:-}"; shift 2 ;;
      --ssh-port) SSH_PORT="${2:-}"; shift 2 ;;
      --swap) SWAP="${2:-}"; shift 2 ;;
      --no-ufw) UFW="no"; shift ;;
      --harden-ssh) HARDEN_SSH="yes"; shift ;;
      --skip-ssl) SKIP_SSL="yes"; shift ;;
      --dry-run) DRY_RUN="yes"; shift ;;
      -y|--yes) ASSUME_YES="yes"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "Unknown option: $1" ;;
    esac
  done
}

validate_args() {
  [[ $APP =~ ^(none|static|php|laravel|wordpress)$ ]] || die "--app must be none, static, php, laravel or wordpress"
  [[ $DB =~ ^(mariadb|none)$ ]] || die "--db must be mariadb or none"
  [[ $SSH_PORT =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "--ssh-port must be a number 1-65535"
  [[ -z $PHP_VERSION || $PHP_VERSION =~ ^[0-9]+\.[0-9]+$ ]] || die "--php must look like 8.3"
  if [[ $APP != none ]]; then
    [[ -n $DOMAIN ]] || die "--domain is required with --app $APP"
  fi
  if [[ -n $DOMAIN ]]; then
    [[ $DOMAIN =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]] || die "--domain is not a valid domain name: $DOMAIN"
  fi
  if [[ -n $DOMAIN && $SKIP_SSL == no ]]; then
    [[ $EMAIL =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "--email is required for SSL (or use --skip-ssl)"
  fi
  [[ $SWAP =~ ^(auto|no|[0-9]+[MG])$ ]] || die "--swap must be auto, no, or a size like 2G"
}

needs_php() { [[ $APP =~ ^(php|laravel|wordpress)$ ]]; }
needs_db()  { [[ $DB == mariadb && $APP =~ ^(laravel|wordpress)$ ]] || [[ $DB == mariadb && $APP == php ]]; }

php_packages() {
  local v="${PHP_VERSION:-}" p="php${PHP_VERSION:-}"
  local ext=(fpm cli mbstring xml curl zip gd intl bcmath)
  needs_db && ext+=(mysql)
  [[ $APP == wordpress ]] && ext+=(imagick)
  local out=() e
  for e in "${ext[@]}"; do out+=("${p}-${e}"); done
  printf '%s\n' "${out[@]}"
}

php_fpm_service() {  # name of the php-fpm unit
  if [[ -n $PHP_VERSION ]]; then echo "php${PHP_VERSION}-fpm"; else
    local v; v=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo "")
    echo "php${v}-fpm"
  fi
}

php_socket() {
  local v="${PHP_VERSION:-}"
  [[ -n $v ]] || v=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo "8.3")
  echo "/run/php/php${v}-fpm.sock"
}

web_root() { echo "/var/www/${DOMAIN}"; }

# nginx vhost text. Args: domain app socket
render_vhost() {
  local domain="$1" app="$2" sock="$3" root
  root="/var/www/${domain}"
  [[ $app == laravel ]] && root="${root}/public"
  cat <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name ${domain} www.${domain};
    root ${root};
    index index.php index.html;

    server_tokens off;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    client_max_body_size 64m;

    location ~ /\.(?!well-known) { deny all; }
NGINX
  case "$app" in
    static)
      cat <<'NGINX'

    location / { try_files $uri $uri/ =404; }
NGINX
      ;;
    php)
      cat <<NGINX

    location / { try_files \$uri \$uri/ =404; }
    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${sock};
    }
NGINX
      ;;
    laravel)
      cat <<NGINX

    location / { try_files \$uri \$uri/ /index.php?\$query_string; }
    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${sock};
    }
NGINX
      ;;
    wordpress)
      cat <<NGINX

    location / { try_files \$uri \$uri/ /index.php?\$args; }
    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${sock};
    }
    location = /xmlrpc.php { deny all; }
    location ~* /(?:uploads|files)/.*\.php\$ { deny all; }
NGINX
      ;;
  esac
  echo "}"
}

# Catch-all: requests by raw IP or unknown host get no answer.
render_default_deny() {
  cat <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 444;
}
NGINX
}

preflight() {
  [[ $DRY_RUN == yes || $EUID -eq 0 ]] || die "Run as root: sudo bash setup.sh ..."
  if [[ $DRY_RUN == no ]]; then
    [[ -r /etc/os-release ]] || die "Cannot detect the OS"
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ ${ID:-} == ubuntu ]] || die "Only Ubuntu is supported (found: ${ID:-unknown})"
    case "${VERSION_ID:-}" in 22.04|24.04) ;; *) warn "Tested for Ubuntu 22.04/24.04, found ${VERSION_ID:-?}" ;; esac
  fi
}

confirm() {
  [[ $ASSUME_YES == yes || $DRY_RUN == yes ]] && return 0
  log "Plan: domain=${DOMAIN:-none} app=$APP php=${PHP_VERSION:-default} db=$DB ssl=$([[ $SKIP_SSL == yes || -z $DOMAIN ]] && echo no || echo yes) ufw=$UFW swap=$SWAP harden-ssh=$HARDEN_SSH"
  read -r -p "Continue? [y/N] " a
  [[ $a == y || $a == Y ]] || die "Cancelled"
}

step_packages() {
  log "Updating packages"
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get update -y
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get upgrade -y
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y \
    ca-certificates curl gnupg ufw fail2ban unattended-upgrades nginx certbot python3-certbot-nginx software-properties-common unzip git
  run systemctl enable --now nginx
}

step_swap() {
  [[ $SWAP == no ]] && return 0
  local size="$SWAP"
  if [[ $SWAP == auto ]]; then
    local mem_kb=0 swap_kb=0
    if [[ $DRY_RUN == no ]]; then
      mem_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo); swap_kb=$(awk '/SwapTotal/{print $2}' /proc/meminfo)
    fi
    if (( swap_kb > 0 || mem_kb >= 2000000 )); then return 0; fi
    size="2G"
  fi
  if [[ $DRY_RUN == no && -e /swapfile ]]; then log "Swap file already exists"; return 0; fi
  log "Creating swap ($size)"
  run fallocate -l "$size" /swapfile
  run chmod 600 /swapfile
  run mkswap /swapfile
  run swapon /swapfile
  sh_c "grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab"
}

step_upgrades() {
  log "Enabling automatic security updates"
  sh_c "printf 'APT::Periodic::Update-Package-Lists \"1\";\nAPT::Periodic::Unattended-Upgrade \"1\";\n' > /etc/apt/apt.conf.d/20auto-upgrades"
}

step_firewall() {
  [[ $UFW == yes ]] || { warn "Skipping firewall (--no-ufw)"; return 0; }
  log "Configuring firewall (SSH port $SSH_PORT, 80, 443)"
  run ufw allow "${SSH_PORT}/tcp"
  # Also keep every port sshd is really listening on open, so a wrong --ssh-port cannot lock you out.
  if [[ $DRY_RUN == no ]] && command -v sshd >/dev/null; then
    local p
    for p in $(sshd -T 2>/dev/null | awk '/^port /{print $2}'); do
      [[ $p == "$SSH_PORT" ]] || { log "sshd also listens on $p: keeping it open"; run ufw allow "${p}/tcp"; }
    done
  fi
  run ufw allow 80/tcp
  run ufw allow 443/tcp
  run ufw --force enable
}

step_fail2ban() {
  log "Enabling fail2ban for SSH"
  sh_c "printf '[sshd]\nenabled = true\nbackend = systemd\nport = ${SSH_PORT}\nmaxretry = 5\nbantime = 1h\n' > /etc/fail2ban/jail.d/sshd-local.conf"
  run systemctl enable --now fail2ban
  run systemctl restart fail2ban
}

step_php() {
  needs_php || return 0
  log "Installing PHP ${PHP_VERSION:-(Ubuntu default)}"
  if [[ -n $PHP_VERSION ]]; then
    run add-apt-repository -y ppa:ondrej/php
    run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get update -y
  fi
  mapfile -t pk < <(php_packages)
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y "${pk[@]}"
  local svc; svc=$(php_fpm_service)
  run systemctl enable --now "$svc"
  if [[ $APP == laravel || $APP == wordpress ]]; then
    sh_c "command -v composer >/dev/null || (curl -fsSL https://getcomposer.org/installer | php -- --install-dir=/usr/local/bin --filename=composer)"
  fi
}

gen_password() { openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24; }

step_db() {
  needs_db || return 0
  log "Installing MariaDB"
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y mariadb-server
  run systemctl enable --now mariadb
  local name user pass
  name=$(echo "${DOMAIN%%.*}" | tr -c 'a-zA-Z0-9\n' '_' | cut -c1-24)
  user="$name"
  if [[ -f $CRED_FILE ]] && grep -q "^db_name=$name\$" "$CRED_FILE" 2>/dev/null; then
    log "Database $name already created (see $CRED_FILE)"; return 0
  fi
  if [[ $DRY_RUN == yes ]]; then
    printf '+ create database %s and user %s (random password saved to %s)\n' "$name" "$user" "$CRED_FILE"; return 0
  fi
  pass=$(gen_password)
  mysql -e "CREATE DATABASE IF NOT EXISTS \`${name}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
            CREATE USER IF NOT EXISTS '${user}'@'localhost' IDENTIFIED BY '${pass}';
            ALTER USER '${user}'@'localhost' IDENTIFIED BY '${pass}';
            GRANT ALL PRIVILEGES ON \`${name}\`.* TO '${user}'@'localhost'; FLUSH PRIVILEGES;"
  umask 077
  { echo "db_name=$name"; echo "db_user=$user"; echo "db_password=$pass"; } >> "$CRED_FILE"
  log "Database credentials saved to $CRED_FILE (root only)"
}

step_site() {
  [[ -n $DOMAIN && $APP != none ]] || return 0
  log "Creating site for $DOMAIN"
  local root; root=$(web_root)
  run mkdir -p "$root"
  if [[ $DRY_RUN == no && ! -e "$root/index.html" && ! -e "$root/index.php" && $APP != laravel ]]; then
    echo "<h1>${DOMAIN}</h1><p>Server is ready.</p>" > "$root/index.html"
  fi
  [[ $APP == laravel ]] && run mkdir -p "$root/public"
  run chown -R www-data:www-data "$root"
  local vhost="/etc/nginx/sites-available/${DOMAIN}" sock; sock=$(php_socket)
  if [[ $DRY_RUN == yes ]]; then
    printf '+ write %s:\n' "$vhost"; render_vhost "$DOMAIN" "$APP" "$sock" | sed 's/^/    /'
  else
    render_vhost "$DOMAIN" "$APP" "$sock" > "$vhost"
    ln -sf "$vhost" "/etc/nginx/sites-enabled/${DOMAIN}"
  fi
  # Catch-all: no answer for raw-IP / unknown-host requests
  if [[ $DRY_RUN == yes ]]; then
    printf '+ write /etc/nginx/conf.d/00-default-deny.conf\n'
  else
    render_default_deny > /etc/nginx/conf.d/00-default-deny.conf
    rm -f /etc/nginx/sites-enabled/default
  fi
  run nginx -t
  run systemctl reload nginx
}

public_ip() { curl -fsS4 --max-time 8 https://api.ipify.org 2>/dev/null || true; }

step_ssl() {
  [[ -n $DOMAIN && $SKIP_SSL == no && $APP != none ]] || return 0
  if [[ $DRY_RUN == yes ]]; then
    printf '+ check DNS of %s points to this server\n+ certbot --nginx -d %s -d www.%s -m %s --agree-tos --redirect\n' "$DOMAIN" "$DOMAIN" "$DOMAIN" "$EMAIL"; return 0
  fi
  local ip dns
  ip=$(public_ip)
  dns=$(getent ahostsv4 "$DOMAIN" | awk 'NR==1{print $1}' || true)
  if [[ -z $dns ]]; then warn "No DNS record for $DOMAIN yet: skipping SSL. Add the A record, then run: certbot --nginx -d $DOMAIN -d www.$DOMAIN"; return 0; fi
  if [[ -n $ip && $dns != "$ip" ]]; then
    warn "$DOMAIN points to $dns but this server is $ip: skipping SSL. Fix DNS, then run: certbot --nginx -d $DOMAIN -d www.$DOMAIN"; return 0
  fi
  local www=(-d "www.$DOMAIN")
  getent ahostsv4 "www.$DOMAIN" >/dev/null 2>&1 || { warn "www.$DOMAIN has no DNS record: certificate for $DOMAIN only"; www=(); }
  certbot --nginx -d "$DOMAIN" "${www[@]}" -m "$EMAIL" --agree-tos --no-eff-email --redirect --non-interactive \
    || warn "certbot failed: the site still works on HTTP. Retry after DNS is correct."
}

step_ssh() {
  [[ $HARDEN_SSH == yes ]] || return 0
  if [[ $DRY_RUN == yes ]]; then
    printf '+ if root or a sudo user has authorized_keys: disable PasswordAuthentication and reload ssh\n'; return 0
  fi
  if ! compgen -G "/root/.ssh/authorized_keys" >/dev/null && ! compgen -G "/home/*/.ssh/authorized_keys" >/dev/null; then
    warn "No SSH key installed: NOT disabling password login (you would be locked out)."; return 0
  fi
  printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/99-server-setup.conf
  if sshd -t; then systemctl reload ssh || systemctl reload sshd; log "SSH password login disabled"
  else rm -f /etc/ssh/sshd_config.d/99-server-setup.conf; warn "sshd config test failed: change reverted"; fi
}

summary() {
  log "Done"
  [[ -n $DOMAIN && $APP != none ]] && echo "  Site root:   $(web_root)"
  [[ -f $CRED_FILE ]] && echo "  Credentials: $CRED_FILE"
  needs_php && echo "  PHP-FPM:     $(php_fpm_service)"
  [[ $UFW == yes ]] && echo "  Firewall:    ssh($SSH_PORT), 80, 443 open"
  echo "  Re-run any time: the script is idempotent."
}

main() {
  parse_args "$@"
  validate_args
  preflight
  confirm
  step_packages
  step_swap
  step_upgrades
  step_firewall
  step_fail2ban
  step_php
  step_db
  step_site
  step_ssl
  step_ssh
  summary
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
