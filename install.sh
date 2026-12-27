#!/usr/bin/env bash
# Email server and webmail quick installer for a Linux Docker host (docker-mailserver and Roundcube).
# Safe to run again: it updates the install and keeps mailboxes, passwords, keys and settings.
#
#   curl -fsSL https://raw.githubusercontent.com/rhinopctec/email-server/main/install.sh | bash
#
# Optional settings, remembered for the next run:
#   MAIL_HOST        name of this server (default: mail.rhinopctec.pro)
#   MAIL_ADMIN       first mailbox (default: admin@ your domain)
#   MAIL_PASSWORD    password for the first mailbox (default: a random one, shown once)
#   CF_API_TOKEN     Cloudflare token with "Edit zone DNS" permission: gets a trusted Let's Encrypt certificate
#   MAIL_TLS         selfsigned (default), cloudflare (default with a token), or http (needs port 80 open)
#   MAIL_RELAY       send outgoing mail through a relay service, e.g. smtp.example.net:587 ("none" turns it off)
#   RELAY_USER, RELAY_PASSWORD   sign-in for the relay service
#   WEBMAIL_PORT     port for webmail in a browser (default: 8895; "none" turns webmail off)
#   MAIL_DIR         install folder (default: ~/docker/email-server)
#   e.g.  curl -fsSL <url> | CF_API_TOKEN=... bash
#
# Using a Let's Encrypt certificate means you accept the Let's Encrypt terms of service.
set -euo pipefail

IMAGE=ghcr.io/docker-mailserver/docker-mailserver:18
CERTBOT=certbot/dns-cloudflare:latest
WEBMAIL=roundcube/roundcubemail:1.7.x-apache
CONFIG=/tmp/docker-mailserver

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# Print a remembered setting (empty if there is none)
saved() { [ ! -f "$dir/settings" ] || sed -n "s/^$1=//p" "$dir/settings"; }

check_docker() {
  [ "$(uname -s)" = Linux ] || die "Run this on your Linux Docker host."
  command -v docker >/dev/null || die "Docker is not installed. See https://docs.docker.com/engine/install/ and run this again."
  docker info >/dev/null 2>&1 || die "Can't reach Docker. Run this as root (sudo -i), and check that Docker is running."
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is missing. Install the docker-compose-plugin package."
}

check_existing() {
  # The container name is fixed, so a second install elsewhere would collide
  local owner
  if docker container inspect mailserver >/dev/null 2>&1; then
    owner=$(docker container inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' mailserver)
    [ "$owner" = "$dir" ] || die "A container named mailserver already exists, from: ${owner:-an unknown folder}
If that is this email server, run this again with MAIL_DIR set to that folder."
  fi
}

is_running() { [ -n "$(docker ps -q --filter "name=^$1\$")" ]; }

check_ports() {
  command -v ss >/dev/null || return 0
  local port ports=()
  if ! is_running mailserver; then
    ports=(25 465 587 993)
    [ "$tls" != http ] || ports+=(80)
  fi
  if [ -n "$webmail_port" ] && { ! is_running mail-webmail || [ "$webmail_port" != "$(saved webmail_port)" ]; }; then
    [ -z "$(ss -Hltn "sport = :$webmail_port")" ] ||
      die "Port $webmail_port is already in use. Pick another one for webmail, e.g. WEBMAIL_PORT=8896"
  fi
  for port in "${ports[@]}"; do
    [ -z "$(ss -Hltn "sport = :$port")" ] ||
      die "Port $port is already in use. Find the program with: ss -ltnp 'sport = :$port'  (on Debian, port 25 is often exim4)."
  done
}

write_webmail_config() {
  local key=data/webmail/key tls_options="'verify_peer' => true"
  mkdir -p data/webmail/{config,db}
  [ -s $key ] || (umask 077; od -An -N12 -tx1 /dev/urandom | tr -d ' \n' > $key)
  [ "$tls" != selfsigned ] || tls_options+=", 'cafile' => '/etc/mailserver-cert.pem'"
  cat > data/webmail/config/custom.php <<PHP
<?php
\$config['des_key'] = '$(cat $key)';
\$config['imap_conn_options'] = ['ssl' => [$tls_options]];
\$config['smtp_conn_options'] = ['ssl' => [$tls_options]];
PHP
  chown 0:33 data/webmail/config/custom.php   # 33 is the web server user inside the container
  chmod 640 data/webmail/config/custom.php
}

write_files() {
  local f
  for f in compose.yaml mailserver.env; do [ ! -f "$f" ] || cp -p "$f" "$f.bak"; done

  {
    cat <<ENV
POSTMASTER_ADDRESS=postmaster@$domain
SPOOF_PROTECTION=1
ENABLE_FAIL2BAN=1
RSPAMD_LEARN=1
ENV
    if [ "$tls" = selfsigned ]; then
      printf 'SSL_TYPE=manual\nSSL_CERT_PATH=%s/ssl/cert.pem\nSSL_KEY_PATH=%s/ssl/key.pem\n' "$CONFIG" "$CONFIG"
    else
      echo SSL_TYPE=letsencrypt
    fi
    if [ -n "$relay" ]; then
      printf "DEFAULT_RELAY_HOST=[%s]:%s\nRELAY_USER='%s'\nRELAY_PASSWORD__FILE=%s/relay-password\n" \
        "${relay%:*}" "${relay##*:}" "$relay_user" "$CONFIG"
    fi
  } > mailserver.env

  # All webmail users share one address, so banning it would lock everybody out. Webmail limits sign-in attempts itself.
  if [ ! -f data/config/fail2ban-jail.cf ]; then
    printf '[DEFAULT]\nignoreip = 127.0.0.1/8 mail-webmail\n' > data/config/fail2ban-jail.cf
  fi

  {
    # Ports listen on IPv4 only: without an IPv6 Docker network, IPv6 visitors would all appear to come from
    # Docker's own address, and one attacker could get everybody banned.
    cat <<YAML
services:
  mailserver:
    image: $IMAGE
    container_name: mailserver
    hostname: $host
    networks:
      default:
        aliases: ["$host"]   # webmail connects by this name, so the certificate matches
    env_file: mailserver.env
    ports:
      - "0.0.0.0:25:25"     # mail from other servers
      - "0.0.0.0:465:465"   # sending from mail apps (SSL/TLS)
      - "0.0.0.0:587:587"   # sending from mail apps (STARTTLS)
      - "0.0.0.0:993:993"   # reading mail (IMAP, SSL/TLS)
    volumes:
      - ./data/mail:/var/mail
      - ./data/state:/var/mail-state
      - ./data/logs:/var/log/mail
      - ./data/config:$CONFIG
      - /etc/localtime:/etc/localtime:ro
YAML
    [ "$tls" = selfsigned ] || echo "      - ./data/certs:/etc/letsencrypt:ro"
    cat <<'YAML'
    cap_add:
      - NET_ADMIN   # lets Fail2ban block attackers
    restart: always
    stop_grace_period: 1m
    healthcheck:
      test: dms-healthcheck
      start_period: 30s
YAML
    if [ -n "$webmail_port" ]; then
      cat <<YAML

  webmail:
    image: $WEBMAIL
    container_name: mail-webmail
    environment:
      ROUNDCUBEMAIL_DEFAULT_HOST: ssl://$host
      ROUNDCUBEMAIL_DEFAULT_PORT: 993
      ROUNDCUBEMAIL_SMTP_SERVER: ssl://$host
      ROUNDCUBEMAIL_SMTP_PORT: 465
      ROUNDCUBEMAIL_USERNAME_DOMAIN: $domain
      ROUNDCUBEMAIL_UPLOAD_MAX_FILESIZE: 18M   # attachments grow by a third in transit; the server takes 25 MB
    ports:
      - "$webmail_port:80"
    volumes:
      - ./data/webmail/db:/var/roundcube/db
      - ./data/webmail/config:/var/roundcube/config:ro
YAML
      [ "$tls" != selfsigned ] || echo "      - ./data/config/ssl/cert.pem:/etc/mailserver-cert.pem:ro"
      cat <<'YAML'
    restart: always
    healthcheck:
      test: ["CMD", "php", "-r", "exit(@fsockopen('127.0.0.1', 80) ? 0 : 1);"]
      interval: 10s
      start_period: 60s
YAML
    fi
    if [ "$tls" != selfsigned ]; then
      cat <<YAML

  certbot:   # renews the certificate; the mail server picks up the new one by itself
    image: $CERTBOT
    entrypoint: ["/bin/sh", "-c", "trap exit TERM; while :; do certbot renew; sleep 12h & wait \$\$!; done"]
    volumes:
      - ./data/certs:/etc/letsencrypt
      - ./data/secrets:/secrets:ro
    restart: always
YAML
      [ "$tls" != http ] || printf '    ports:\n      - "80:80"\n'
    fi
  } > compose.yaml
}

make_certificate() {
  local args=()
  if [ "$tls" = selfsigned ]; then
    [ ! -f data/config/ssl/cert.pem ] || return 0
    say "Creating a self-signed certificate"
    mkdir -p data/config/ssl
    docker run --rm --entrypoint openssl -v "$PWD/data/config/ssl:/ssl" "$IMAGE" \
      req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$host" -addext "subjectAltName=DNS:$host" \
      -keyout /ssl/key.pem -out /ssl/cert.pem 2>/dev/null
    chmod 600 data/config/ssl/key.pem
    return
  fi
  if [ "$tls" = cloudflare ]; then
    [ -z "${CF_API_TOKEN:-}" ] ||
      (umask 077; printf 'dns_cloudflare_api_token = %s\n' "$CF_API_TOKEN" > data/secrets/cloudflare.ini)
    args=(--dns-cloudflare --dns-cloudflare-credentials /secrets/cloudflare.ini --dns-cloudflare-propagation-seconds 30)
  else
    args=(--standalone)
  fi
  [ ! -e "data/certs/live/$host/fullchain.pem" ] || return 0
  say "Requesting a Let's Encrypt certificate for $host"
  [ "$tls" != http ] || args+=(--preferred-challenges http)
  local publish=()
  [ "$tls" != http ] || publish=(-p 80:80)
  docker run --rm "${publish[@]}" -v "$PWD/data/certs:/etc/letsencrypt" -v "$PWD/data/secrets:/secrets:ro" "$CERTBOT" \
    certonly --non-interactive --agree-tos -m "$email" -d "$host" "${args[@]}"
}

# Runs the mail server's own setup tool without needing the server to be running yet.
offline_setup() {
  docker run --rm -v "$PWD/data/config:$CONFIG" "$IMAGE" setup "$@" </dev/null
}

create_mailbox() {
  local accounts=data/config/postfix-accounts.cf
  if ! grep -qsiF -- "$email|" "$accounts"; then
    say "Creating the mailbox $email"
    password=${MAIL_PASSWORD:-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')}
    offline_setup email add "$email" "$password"
    grep -qsiF -- "$email|" "$accounts" || die "The mailbox could not be created."
  fi
  if [ "$email" != "postmaster@$domain" ] &&
     ! grep -qsi "^postmaster@$domain" data/config/postfix-virtual.cf; then
    offline_setup alias add "postmaster@$domain" "$email"
  fi
}

start() {
  say "Starting the mail server (this can take a few minutes)"
  docker compose up -d --remove-orphans --wait --wait-timeout 300 || {
    docker compose logs --no-color --tail 40 || true
    die "The mail server did not start. The log above shows why."
  }
}

write_dns_records() {
  local dkim="data/config/rspamd/dkim/$domain-mail.public.dns.txt" spf="v=spf1 mx ~all"
  if [ ! -s "$dkim" ]; then
    say "Creating the DKIM signing key"
    docker compose exec -T mailserver setup config dkim domain "$domain" </dev/null >/dev/null
    [ -s "$dkim" ] || die "The DKIM key could not be created."
  fi
  [ -z "$relay" ] || spf="v=spf1 mx include:YOUR-RELAY-SERVICE ~all      (the relay service tells you what to include)"
  cat > dns-records.txt <<DNS
Add these at your DNS provider. On Cloudflare set the A record to "DNS only" (grey cloud).

Type  Name                        Value
A     $host    YOUR-PUBLIC-IP
MX    $domain    $host    (priority 10)
TXT   $domain    $spf
TXT   _dmarc.$domain    v=DMARC1; p=none; rua=mailto:postmaster@$domain
TXT   mail._domainkey.$domain    $(cat "$dkim")

Keep only one SPF record (v=spf1) per domain. If one exists, merge the two.
Changing the MX record moves ALL mail for $domain to this server.

Reverse DNS (PTR): ask your internet or hosting provider to point YOUR-PUBLIC-IP to $host
DNS
}

main() {
  local dir host email domain tls relay relay_user webmail_port password="" label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
  umask 022
  check_docker
  dir=$(realpath -m "${MAIL_DIR:-$HOME/docker/email-server}")

  # --- Settings: this run's, else the remembered ones, else the defaults ------
  host=${MAIL_HOST:-$(saved host)}
  host=${host:-mail.rhinopctec.pro}
  host=${host,,}
  [[ $host =~ ^$label(\.$label){2,}$ ]] || die "MAIL_HOST '$host' is not a full server name such as mail.example.com."
  email=${MAIL_ADMIN:-$(saved email)}
  email=${email:-admin@${host#*.}}
  email=${email,,}
  [[ $email =~ ^[a-z0-9._-]+@$label(\.$label)+$ ]] || die "MAIL_ADMIN '$email' is not a valid email address."
  domain=${email#*@}
  tls=${MAIL_TLS:-${CF_API_TOKEN:+cloudflare}}
  tls=${tls:-$(saved tls)}
  tls=${tls:-selfsigned}
  case $tls in
    selfsigned|http) ;;
    cloudflare) [ -n "${CF_API_TOKEN:-}" ] || [ -s "$dir/data/secrets/cloudflare.ini" ] || die "Set CF_API_TOKEN too." ;;
    *) die "MAIL_TLS must be selfsigned, cloudflare or http." ;;
  esac
  relay=${MAIL_RELAY:-$(saved relay)}
  [ "$relay" != none ] || relay=""
  relay_user=${RELAY_USER:-$(saved relay_user)}
  if [ -n "$relay" ]; then
    [[ $relay =~ ^[A-Za-z0-9.-]+:[0-9]+$ ]] || die "MAIL_RELAY must look like smtp.example.com:587."
    [ "${relay##*:}" != 465 ] || die "Use the relay service's STARTTLS port, usually 587, instead of 465."
    [ -n "$relay_user" ] || die "Set RELAY_USER too."
    [[ $relay_user != *"'"* ]] || die "RELAY_USER cannot contain a single quote."
    [ -n "${RELAY_PASSWORD:-}" ] || [ -s "$dir/data/config/relay-password" ] || die "Set RELAY_PASSWORD too."
  fi
  webmail_port=${WEBMAIL_PORT:-$(saved webmail_port)}
  webmail_port=${webmail_port:-8895}
  [ "$webmail_port" = none ] || { [[ $webmail_port =~ ^[1-9][0-9]{0,4}$ ]] && [ "$webmail_port" -le 65535 ]; } ||
    die "WEBMAIL_PORT must be a number from 1 to 65535, or none."
  local remember_port=$webmail_port
  [ "$webmail_port" != none ] || webmail_port=""

  # --- Install or update ------------------------------------------------------
  check_existing
  check_ports
  mkdir -p "$dir"
  cd "$dir"
  mkdir -p data/{mail,state,logs,config,certs,secrets}
  chmod 700 data/secrets
  [ -z "${RELAY_PASSWORD:-}" ] || (umask 077; printf '%s' "$RELAY_PASSWORD" > data/config/relay-password)
  write_files
  [ -z "$webmail_port" ] || write_webmail_config
  say "Downloading"
  docker compose pull
  make_certificate
  create_mailbox
  start
  write_dns_records
  printf '%s\n' "host=$host" "email=$email" "tls=$tls" "relay=$relay" "relay_user=$relay_user" \
    "webmail_port=$remember_port" > settings

  say "Your mail server is running"
  cat <<DONE

  Folder            $dir
  Email / username  $email
  Password          ${password:-(unchanged)}
  Incoming (IMAP)   $host  port 993  SSL/TLS
  Outgoing (SMTP)   $host  port 465  SSL/TLS
DONE
  if [ -n "$webmail_port" ]; then
    echo "  Webmail           http://$(hostname -I 2>/dev/null | awk '{print $1}'):$webmail_port   (not encrypted: office network only, see README)"
  fi
  if [ -n "$password" ]; then
    printf '\n  Save the password now; it is not stored in readable form.\n'
  fi
  printf '\nTo exchange mail with the internet, finish these DNS records (saved in %s/dns-records.txt):\n\n' "$dir"
  cat dns-records.txt
}

# Everything is in main() so a partly downloaded script does nothing
main "$@"
