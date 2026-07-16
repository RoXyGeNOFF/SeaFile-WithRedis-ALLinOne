#!/usr/bin/env bash
set -euo pipefail
RED=$(tput setaf 1 || true); GREEN=$(tput setaf 2 || true); YELLOW=$(tput setaf 3 || true); RESET=$(tput sgr0 || true)
need_sudo(){ if [ "$EUID" -ne 0 ]; then echo "${RED}Нужен root: sudo bash install-ubuntu.sh${RESET}"; exit 1; fi; }
confirm(){ read -r -p "$1 [y/N]: " ans; [[ "$ans" =~ ^[Yy]$ ]]; }
command_exists(){ command -v "$1" >/dev/null 2>&1; }
ubuntu_version_check(){
  [ -r /etc/os-release ] || { echo "${RED}Не найден /etc/os-release — ОС не определяется${RESET}"; exit 1; }
  . /etc/os-release
  echo "Обнаружена: ${PRETTY_NAME:-unknown}"
  [ "${ID:-}" = "ubuntu" ] || { echo "${RED}Поддерживается только Ubuntu${RESET}"; exit 1; }
  case "${VERSION_ID:-}" in
    20.04|22.04|24.04) ;;
    *) echo "${RED}Поддерживаются Ubuntu 20.04/22.04/24.04, найдена ${VERSION_ID:-неизвестно}${RESET}"; exit 1 ;;
  esac
}
apt_update_upgrade(){ apt-get update -y; if confirm "Выполнить upgrade?"; then DEBIAN_FRONTEND=noninteractive apt-get upgrade -y; fi; }
install_packages(){
  apt-get install -y ca-certificates curl gnupg lsb-release wget git ufw cron
  if ! command_exists docker; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" | tee /etc/apt/sources.list.d/docker.list >/dev/null
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
  fi
  if ! command_exists certbot; then
    if command_exists snap; then snap install core; snap refresh core; snap install --classic certbot; ln -sf /snap/bin/certbot /usr/bin/certbot; else apt-get install -y certbot; fi
  fi
}
setup_ufw(){ ufw allow OpenSSH || true; ufw allow 80/tcp || true; ufw allow 443/tcp || true; if confirm "Включить UFW?"; then ufw --force enable; fi; }
valid_domain(){ [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9-]+)+$ ]]; }
valid_email(){ [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; }
ask_input(){
  while :; do read -rp "Домен (seafile.example.com): " DOMAIN; valid_domain "$DOMAIN" && break; echo "${YELLOW}Некорректный домен, пример: seafile.example.com${RESET}"; done
  while :; do read -rp "Email для Let's Encrypt: " EMAIL; valid_email "$EMAIL" && break; echo "${YELLOW}Некорректный email${RESET}"; done
  read -rp "HTTP порт [80]: " HTTP_PORT; HTTP_PORT=${HTTP_PORT:-80}
  read -rp "HTTPS порт [443]: " HTTPS_PORT; HTTPS_PORT=${HTTPS_PORT:-443}
  read -rp "Каталог данных [/opt/seafile-data]: " DATA_DIR; DATA_DIR=${DATA_DIR:-/opt/seafile-data}
  while :; do read -rp "Email администратора [admin@${DOMAIN}]: " ADMIN_EMAIL; ADMIN_EMAIL=${ADMIN_EMAIL:-admin@${DOMAIN}}; valid_email "$ADMIN_EMAIL" && break; echo "${YELLOW}Некорректный email${RESET}"; done
  read -rp "Пароль администратора (пусто=автоген): " ADMIN_PASS; if [ -z "$ADMIN_PASS" ]; then ADMIN_PASS=$(openssl rand -base64 12); fi
  MYSQL_ROOT_PASSWORD=$(openssl rand -base64 18); SEAFILE_DB_PASSWORD=$(openssl rand -base64 18); REDIS_PASSWORD=$(openssl rand -base64 18); JWT_KEY=$(openssl rand -hex 40)
  export DOMAIN EMAIL HTTP_PORT HTTPS_PORT DATA_DIR ADMIN_EMAIL ADMIN_PASS MYSQL_ROOT_PASSWORD SEAFILE_DB_PASSWORD REDIS_PASSWORD JWT_KEY
}
prepare_dirs(){
  mkdir -p "${DATA_DIR}/seafile" "${DATA_DIR}/mysql" "${DATA_DIR}/certs" "${DATA_DIR}/backups" "nginx/www" "redis"
  chmod -R 750 "${DATA_DIR}"
  chmod 700 "${DATA_DIR}/backups"
  chmod 750 .
}
write_env(){
cat > .env <<EOF
SEAFILE_VOLUME=${DATA_DIR}/seafile
SEAFILE_MYSQL_VOLUME=${DATA_DIR}/mysql
CERTS_DIR=${DATA_DIR}/certs
INIT_SEAFILE_MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD}
SEAFILE_MYSQL_DB_USER=seafile
SEAFILE_MYSQL_DB_PASSWORD=${SEAFILE_DB_PASSWORD}
SEAFILE_MYSQL_DB_CCNET_DB_NAME=ccnet_db
SEAFILE_MYSQL_DB_SEAFILE_DB_NAME=seafile_db
SEAFILE_MYSQL_DB_SEAHUB_DB_NAME=seahub_db
REDIS_PASSWORD=${REDIS_PASSWORD}
JWT_PRIVATE_KEY=${JWT_KEY}
SEAFILE_SERVER_HOSTNAME=${DOMAIN}
SEAFILE_SERVER_PROTOCOL=https
TIME_ZONE=UTC
INIT_SEAFILE_ADMIN_EMAIL=${ADMIN_EMAIL}
INIT_SEAFILE_ADMIN_PASSWORD=${ADMIN_PASS}
LETSENCRYPT_EMAIL=${EMAIL}
HTTP_PORT=${HTTP_PORT}
HTTPS_PORT=${HTTPS_PORT}
EOF
chown root:root .env
chmod 600 .env
}
write_redis_conf(){
  # Пароль держим в файле, а не в argv: аргументы командной строки видны в ps aux и docker inspect.
  cat > redis/redis.conf <<CONF
requirepass ${REDIS_PASSWORD}
CONF
  # 999 — uid/gid пользователя redis внутри официального образа redis:7; иначе он не прочитает файл с правами 600.
  chown 999:999 redis/redis.conf 2>/dev/null || true
  chmod 600 redis/redis.conf
}
write_compose(){
cat > docker-compose.yml <<'YML'
version: "3.9"
services:
  db:
    image: mariadb:10.11
    restart: unless-stopped
    environment:
      - MYSQL_ROOT_PASSWORD=${INIT_SEAFILE_MYSQL_ROOT_PASSWORD}
      - MYSQL_LOG_CONSOLE=true
      - MARIADB_AUTO_UPGRADE=1
    command: ["--character-set-server=utf8mb4","--collation-server=utf8mb4_unicode_ci","--transaction-isolation=READ-COMMITTED","--binlog-format=ROW"]
    volumes: [ "${SEAFILE_MYSQL_VOLUME}:/var/lib/mysql" ]

  redis:
    image: redis:7
    restart: unless-stopped
    command: ["redis-server","/usr/local/etc/redis/redis.conf"]
    volumes:
      - "${SEAFILE_VOLUME}/redis:/data"
      - "./redis/redis.conf:/usr/local/etc/redis/redis.conf:ro"

  seafile:
    image: seafileltd/seafile-mc:12.0.14
    depends_on: [ db, redis ]
    environment:
      - SEAFILE_MYSQL_DB_HOST=db
      - SEAFILE_MYSQL_DB_PORT=3306
      - SEAFILE_MYSQL_DB_USER=${SEAFILE_MYSQL_DB_USER}
      - SEAFILE_MYSQL_DB_PASSWORD=${SEAFILE_MYSQL_DB_PASSWORD}
      - SEAFILE_MYSQL_DB_CCNET_DB_NAME=${SEAFILE_MYSQL_DB_CCNET_DB_NAME}
      - SEAFILE_MYSQL_DB_SEAFILE_DB_NAME=${SEAFILE_MYSQL_DB_SEAFILE_DB_NAME}
      - SEAFILE_MYSQL_DB_SEAHUB_DB_NAME=${SEAFILE_MYSQL_DB_SEAHUB_DB_NAME}
      - CACHE_PROVIDER=redis
      - REDIS_HOST=redis
      - REDIS_PORT=6379
      - REDIS_PASSWORD=${REDIS_PASSWORD}
      - JWT_PRIVATE_KEY=${JWT_PRIVATE_KEY}
      - SEAFILE_SERVER_HOSTNAME=${SEAFILE_SERVER_HOSTNAME}
      - SEAFILE_SERVER_PROTOCOL=${SEAFILE_SERVER_PROTOCOL}
      - TIME_ZONE=${TIME_ZONE}
      - INIT_SEAFILE_ADMIN_EMAIL=${INIT_SEAFILE_ADMIN_EMAIL}
      - INIT_SEAFILE_ADMIN_PASSWORD=${INIT_SEAFILE_ADMIN_PASSWORD}
    volumes: [ "${SEAFILE_VOLUME}:/shared" ]
    restart: unless-stopped

  nginx:
    image: nginx:1.27
    depends_on: [ seafile ]
    ports: [ "${HTTP_PORT}:80", "${HTTPS_PORT}:443" ]
    volumes:
      - "./nginx/seafile.conf:/etc/nginx/conf.d/default.conf:ro"
      - "${CERTS_DIR}:/etc/letsencrypt:ro"
      - "./nginx/www:/var/www/certbot:ro"
      - "${SEAFILE_VOLUME}:/shared:ro"
    restart: unless-stopped

  certbot:
    image: certbot/certbot:v5.0.0
    volumes:
      - "${CERTS_DIR}:/etc/letsencrypt"
      - "./nginx/www:/var/www/certbot"
    entrypoint: "/bin/sh -c 'trap exit TERM; while :; do certbot renew --webroot -w /var/www/certbot; sleep 12h & wait $${!}; done'"
    restart: unless-stopped
YML
}
write_nginx(){
# Разделитель НЕ в кавычках: ${DOMAIN} должен подставиться здесь.
# Переменные самого nginx ($host и т.п.) экранированы \$, чтобы дойти до файла как есть.
cat > nginx/seafile.conf <<NGX
server {
    listen 80;
    server_name ${DOMAIN};
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://\$host\$request_uri; }
}
server {
    listen 443 ssl;
    server_name ${DOMAIN};
    ssl_certificate /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_ciphers HIGH:!aNULL:!MD5;
    client_max_body_size 2G;
    proxy_read_timeout 3600s;
    location /seafhttp {
        rewrite ^/seafhttp(.*)\$ \$1 break;
        proxy_pass http://seafile:8082;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
    location / {
        proxy_pass http://seafile:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
    location /media { alias /shared/seafile/seahub/media; }
}
NGX
mkdir -p nginx/www
}
initial_cert(){
  echo "Выпускаю стартовый сертификат для ${DOMAIN}..."
  # standalone, а не webroot: nginx ещё не поднят (без сертификата он и не стартует), отдавать ACME-челлендж некому.
  # Порт 80 на этом этапе свободен, certbot поднимает свой временный HTTP-сервер.
  if ! docker run --rm -p 80:80 -v "${DATA_DIR}/certs:/etc/letsencrypt" certbot/certbot:v5.0.0 certonly \
      --standalone -d "${DOMAIN}" --email "${EMAIL}" --agree-tos --no-eff-email --non-interactive; then
    echo "${RED}Не удалось выпустить сертификат для ${DOMAIN}.${RESET}"
    echo "${YELLOW}Проверьте: A-запись домена указывает на этот сервер, порт 80 открыт и свободен, лимиты Let's Encrypt не исчерпаны.${RESET}"
    exit 1
  fi
}
write_scripts(){
  mkdir -p scripts
  printf '#!/usr/bin/env bash\nset -e\ndocker compose up -d\n' > scripts/start.sh
  printf '#!/usr/bin/env bash\nset -e\ndocker compose down\n' > scripts/stop.sh
  printf '#!/usr/bin/env bash\nset -e\ndocker compose pull && docker compose up -d\n' > scripts/update.sh
  cat > scripts/backup.sh <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# .env читаем ключ-в-ключ, а не через source: пароль админа может содержать пробелы и кавычки.
env_get(){ sed -n "s/^$1=//p" .env; }
SEAFILE_VOLUME=$(env_get SEAFILE_VOLUME)
DB_ROOT_PASSWORD=$(env_get INIT_SEAFILE_MYSQL_ROOT_PASSWORD)
DB_CCNET=$(env_get SEAFILE_MYSQL_DB_CCNET_DB_NAME)
DB_SEAFILE=$(env_get SEAFILE_MYSQL_DB_SEAFILE_DB_NAME)
DB_SEAHUB=$(env_get SEAFILE_MYSQL_DB_SEAHUB_DB_NAME)
KEEP_DAYS=${KEEP_DAYS:-14}
BACKUP_DIR="${SEAFILE_VOLUME%/seafile}/backups"
TS=$(date +"%Y%m%d-%H%M%S")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
umask 077
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"

# Дамп БД снимаем через --single-transaction: InnoDB отдаёт консистентный срез без блокировки записи.
docker compose exec -T db mysqldump --single-transaction -uroot -p"${DB_ROOT_PASSWORD}" \
  --databases "${DB_CCNET}" "${DB_SEAFILE}" "${DB_SEAHUB}" \
  | gzip > "$WORK/databases.sql.gz"

cp .env docker-compose.yml "$WORK/"
cp -r nginx "$WORK/nginx"
if [ -d redis ]; then cp -r redis "$WORK/redis"; fi

OUT="${BACKUP_DIR}/backup-${TS}.tar.gz"
tar -czf "$OUT" -C "$WORK" . -C "${SEAFILE_VOLUME%/seafile}" seafile
chmod 600 "$OUT"
find "$BACKUP_DIR" -maxdepth 1 -name 'backup-*.tar.gz' -mtime "+${KEEP_DAYS}" -delete
echo "Backup: $OUT"
BASH
  cat > scripts/restore.sh <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ARCHIVE="${1:-}"
[ -f "$ARCHIVE" ] || { echo "Usage: scripts/restore.sh <archive.tar.gz>"; exit 1; }
ARCHIVE=$(readlink -f "$ARCHIVE")
env_get(){ sed -n "s/^$1=//p" .env; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
tar -xzf "$ARCHIVE" -C "$WORK"

docker compose down || true
cp "$WORK/.env" "$WORK/docker-compose.yml" .
chmod 600 .env
# Значения читаем уже из восстановленного .env — пароли в архиве могут отличаться от текущих.
SEAFILE_VOLUME=$(env_get SEAFILE_VOLUME)
DB_ROOT_PASSWORD=$(env_get INIT_SEAFILE_MYSQL_ROOT_PASSWORD)
rm -rf nginx && cp -r "$WORK/nginx" nginx
if [ -d "$WORK/redis" ]; then rm -rf redis; cp -r "$WORK/redis" redis; fi
if [ -d "$WORK/seafile" ]; then rm -rf "${SEAFILE_VOLUME}"; cp -r "$WORK/seafile" "${SEAFILE_VOLUME}"; fi

# БД должна подняться раньше, чем в неё зальётся дамп; seafile стартуем уже после восстановления.
docker compose up -d db
until docker compose exec -T db mysqladmin ping -uroot -p"${DB_ROOT_PASSWORD}" --silent >/dev/null 2>&1; do sleep 2; done
gunzip -c "$WORK/databases.sql.gz" | docker compose exec -T db mysql -uroot -p"${DB_ROOT_PASSWORD}"
echo "Восстановлено. Запустите: docker compose up -d"
BASH
  cat > scripts/reinstall.sh <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
read -rp "Переустановить стек? [y/N]: " ans; [[ "$ans" =~ ^[Yy]$ ]] || exit 0
# Только образы/тома этого проекта: docker system prune -af снёс бы и посторонние проекты на хосте.
docker compose down -v --remove-orphans || true
docker compose pull
docker compose up -d
BASH
  cat > scripts/issue-cert.sh <<'BASH'
#!/usr/bin/env bash
set -e
DOMAIN=$(grep SEAFILE_SERVER_HOSTNAME .env | cut -d= -f2)
EMAIL=$(grep LETSENCRYPT_EMAIL .env | cut -d= -f2)
DATA_DIR=$(grep SEAFILE_VOLUME .env | cut -d= -f2 | sed 's#/seafile$##')
mkdir -p "$DATA_DIR/certs" nginx/www
docker run --rm -v "${DATA_DIR}/certs:/etc/letsencrypt" -v "${PWD}/nginx/www:/var/www/certbot" certbot/certbot:v5.0.0 certonly \
  --webroot -w /var/www/certbot -d "${DOMAIN}" --email "${EMAIL}" --agree-tos --no-eff-email
BASH
  chmod +x scripts/*.sh
}
setup_cron_systemd(){
  if ! crontab -l 2>/dev/null | grep -qF "scripts/backup.sh"; then
    (crontab -l 2>/dev/null; echo "0 3 * * * cd \"$(pwd)\" && /usr/bin/bash scripts/backup.sh >> \"${DATA_DIR}/backups/backup.log\" 2>&1") | crontab -
  fi
  cat > /etc/systemd/system/seafile-stack.service <<UNIT
[Unit]
Description=Seafile Docker Stack
After=docker.service
Requires=docker.service
[Service]
Type=oneshot
WorkingDirectory=$(pwd)
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable seafile-stack.service
}
stack_up(){ docker compose pull && docker compose up -d; }
health_check(){ docker compose ps; echo "https://${DOMAIN}/"; echo "Admin: ${ADMIN_EMAIL}"; echo "Pass: ${ADMIN_PASS}"; }

main(){ need_sudo; ubuntu_version_check; apt_update_upgrade; install_packages; setup_ufw; ask_input; prepare_dirs; write_env; write_redis_conf; write_compose; write_nginx; initial_cert; write_scripts; setup_cron_systemd; stack_up; health_check; echo "${GREEN}Готово!${RESET}"; }
main "$@"
