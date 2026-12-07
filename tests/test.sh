#!/usr/bin/env bash
# Offline tests: argument validation, nginx templates and the --dry-run plan. No root, no changes.
cd "$(dirname "$0")/.." || exit 1
fail=0; n=0
ok()   { n=$((n+1)); }
bad()  { n=$((n+1)); fail=$((fail+1)); echo "FAIL: $1"; }
has()  { grep -qF -- "$2" <<<"$1" && ok || bad "missing '$2' in: $3"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "unexpected '$2' in: $3" || ok; }
fails(){ local out; out=$(bash setup.sh "$@" 2>&1); local rc=$?; [[ $rc -ne 0 ]] && ok || bad "should fail: $*"; echo "$out"; }

# --- validation
has "$(fails --app nginx --dry-run)" "--app must be" "bad app"
has "$(fails --app php --dry-run)" "--domain is required" "domain required"
has "$(fails --domain 'bad domain' --app php --email a@b.co --dry-run)" "not a valid domain" "bad domain"
has "$(fails --domain x.com --app php --dry-run)" "--email is required" "email required"
has "$(fails --domain x.com --app php --email a@b.co --ssh-port 99999 --dry-run)" "--ssh-port" "bad port"
has "$(fails --domain x.com --app php --email a@b.co --php 8 --dry-run)" "--php must" "bad php"
has "$(fails --domain x.com --app php --email a@b.co --swap abc --dry-run)" "--swap must" "bad swap"
has "$(fails --bogus)" "Unknown option" "unknown option"
bash setup.sh --domain x.com --app php --skip-ssl --dry-run >/dev/null 2>&1 && ok || bad "--skip-ssl needs no email"

# --- templates (sourced, no main)
# shellcheck disable=SC1091
source setup.sh
v=$(render_vhost shop.test laravel /run/php/php8.3-fpm.sock)
has "$v" "root /var/www/shop.test/public;" "laravel root"
has "$v" 'try_files $uri $uri/ /index.php?$query_string;' "laravel try_files"
has "$v" "fastcgi_pass unix:/run/php/php8.3-fpm.sock;" "laravel socket"
v=$(render_vhost shop.test wordpress /run/php/php8.3-fpm.sock)
has "$v" 'try_files $uri $uri/ /index.php?$args;' "wp try_files"
has "$v" "location = /xmlrpc.php { deny all; }" "wp xmlrpc"
v=$(render_vhost shop.test static /x.sock)
hasnt "$v" "fastcgi_pass" "static has no php"
has "$v" "server_name shop.test www.shop.test;" "server_name"
has "$v" 'location ~ /\.(?!well-known) { deny all; }' "dotfiles"
has "$(render_default_deny)" "return 444;" "default deny"
# braces balance in every template
for app in static php laravel wordpress; do
  t=$(render_vhost a.test $app /s.sock); o=$(tr -cd '{' <<<"$t" | wc -c); c=$(tr -cd '}' <<<"$t" | wc -c)
  [[ $o -eq $c ]] && ok || bad "unbalanced braces in $app"
done

# --- dry-run plans
p=$(bash setup.sh --dry-run --domain shop.test --email a@b.co --app wordpress --php 8.3 2>&1)
has "$p" "php8.3-imagick" "wp imagick"; has "$p" "php8.3-mysql" "wp mysql"; has "$p" "mariadb-server" "wp db"
has "$p" "certbot --nginx -d shop.test" "ssl"; has "$p" "ufw allow 22/tcp" "ufw"
p=$(bash setup.sh --dry-run --domain shop.test --app static --skip-ssl --db none --swap no --no-ufw 2>&1)
hasnt "$p" "mariadb" "static no db"; hasnt "$p" "certbot --nginx -d" "skip ssl"; hasnt "$p" "ufw allow" "no ufw"; hasnt "$p" "swapfile" "no swap"; hasnt "$p" "php8" "static no php"
p=$(bash setup.sh --dry-run --app none 2>&1)
hasnt "$p" "sites-available" "app none: no vhost"; has "$p" "fail2ban" "base hardening still runs"
p=$(bash setup.sh --dry-run --domain a.test --email a@b.co --app php --ssh-port 2222 --harden-ssh 2>&1)
has "$p" "ufw allow 2222/tcp" "custom ssh port"; has "$p" "disable PasswordAuthentication" "harden ssh"
p=$(bash setup.sh --dry-run --domain a.test --email a@b.co --app laravel 2>&1)
has "$p" "install-dir=/usr/local/bin --filename=composer" "composer for laravel"

echo "$((n-fail)) of $n checks passed"
exit $((fail ? 1 : 0))
