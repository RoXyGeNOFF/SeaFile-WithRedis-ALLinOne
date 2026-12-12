> [!IMPORTANT]
> **Репозиторий больше не развивается. Используйте [seafile-docker](https://github.com/RoXyGeNOFF/seafile-docker)**: один установщик для домена и локальной сети, Seafile 13, проверенные бэкап и восстановление. Этот установщик содержит ошибку: контейнер Seafile не получает пароль базы, и первая установка не завершается.

# Seafile ALL-in-One: интерактивный установщик для Ubuntu

Один bash-скрипт, который на чистом сервере Ubuntu ставит Docker, разворачивает Seafile Community Edition за nginx с сертификатом Let's Encrypt и настраивает автозапуск и ежедневный бэкап.

## Что ставится

| Компонент | Версия | Роль |
|---|---|---|
| Docker CE + compose-plugin | из репозитория download.docker.com | среда выполнения |
| seafileltd/seafile-mc | 12.0.14 | сам Seafile CE |
| mariadb | 10.11 | база данных |
| redis | 7 | кэш и сессии |
| nginx | 1.27 | TLS-терминация и обратный прокси |
| certbot/certbot | v5.0.0 | выпуск и автопродление сертификата |

Дополнительно на хост ставятся certbot (snap или apt), UFW и cron.

## Требования

- Ubuntu 20.04, 22.04 или 24.04 (другие ОС и версии скрипт отклоняет);
- root или sudo;
- домен с A-записью, уже указывающей на этот сервер (иначе выпуск сертификата упадёт);
- открытые снаружи порты 80 и 443;
- от 4 ГБ RAM и ~10 ГБ диска под систему, плюс место под файлы пользователей.

## Быстрый старт

```bash
git clone https://github.com/RoXyGeNOFF/SeaFile-WithRedis-ALLinOne.git
cd SeaFile-WithRedis-ALLinOne
sudo bash install-ubuntu.sh
```

Скрипт задаст вопросы (домен, email, порты, каталог данных, учётка администратора) и всё сделает сам. В конце выведет URL, логин и пароль администратора.

## Что делает скрипт по шагам

1. Проверяет root и что ОС — поддерживаемая Ubuntu.
2. `apt-get update`, опционально `upgrade` (спрашивает).
3. Ставит Docker CE, compose-plugin, certbot, UFW, cron.
4. Открывает в UFW OpenSSH, 80, 443; включение UFW — по подтверждению.
5. Спрашивает параметры, генерирует пароли MariaDB/Redis, JWT-ключ и (при пустом вводе) пароль администратора.
6. Создаёт каталоги данных и пишет `.env` (права 600), `redis/redis.conf` (600), `docker-compose.yml`, `nginx/seafile.conf`.
7. Выпускает стартовый сертификат Let's Encrypt в режиме `--standalone` (порт 80 на этом шаге ещё свободен). При неудаче установка прерывается.
8. Создаёт `scripts/` — start, stop, update, backup, restore, reinstall, issue-cert.
9. Ставит cron на ежедневный бэкап в 03:00 и systemd-юнит `seafile-stack.service` для автозапуска.
10. Поднимает стек и печатает доступы.

## Переменные .env

| Переменная | Что это |
|---|---|
| `SEAFILE_VOLUME` | каталог данных Seafile (`<DATA_DIR>/seafile`) |
| `SEAFILE_MYSQL_VOLUME` | каталог данных MariaDB |
| `CERTS_DIR` | каталог сертификатов Let's Encrypt |
| `INIT_SEAFILE_MYSQL_ROOT_PASSWORD` | root-пароль MariaDB (автоген) |
| `SEAFILE_MYSQL_DB_USER` / `SEAFILE_MYSQL_DB_PASSWORD` | учётка Seafile в БД |
| `SEAFILE_MYSQL_DB_CCNET_DB_NAME` / `..._SEAFILE_DB_NAME` / `..._SEAHUB_DB_NAME` | имена трёх баз |
| `REDIS_PASSWORD` | пароль Redis (дублируется в `redis/redis.conf`) |
| `JWT_PRIVATE_KEY` | ключ подписи JWT для внутренних сервисов Seafile |
| `SEAFILE_SERVER_HOSTNAME` / `SEAFILE_SERVER_PROTOCOL` | домен и схема (https) |
| `TIME_ZONE` | часовой пояс контейнера, по умолчанию UTC |
| `INIT_SEAFILE_ADMIN_EMAIL` / `INIT_SEAFILE_ADMIN_PASSWORD` | первый администратор (применяются только при первичной инициализации) |
| `LETSENCRYPT_EMAIL` | email для Let's Encrypt |
| `HTTP_PORT` / `HTTPS_PORT` | порты хоста, которые слушает nginx |

Домен в `nginx/seafile.conf` подставляется на этапе генерации. После смены `SEAFILE_SERVER_HOSTNAME` в `.env` конфиг nginx нужно править вручную.

## Обслуживание

```bash
sudo bash scripts/start.sh       # поднять стек
sudo bash scripts/stop.sh        # остановить
sudo bash scripts/update.sh      # docker compose pull + up -d
sudo bash scripts/backup.sh      # бэкап вручную
sudo bash scripts/restore.sh <archive.tar.gz>
sudo bash scripts/issue-cert.sh  # перевыпустить сертификат (webroot, стек должен быть поднят)
sudo bash scripts/reinstall.sh   # пересоздать контейнеры и тома проекта
```

Бэкап кладётся в `<DATA_DIR>/backups` с правами 600 и содержит дамп трёх баз (`mysqldump --single-transaction`), каталог `seafile`, `.env`, `docker-compose.yml` и конфиги nginx/redis. Старые архивы старше `KEEP_DAYS` (по умолчанию 14) удаляются. Лог cron-бэкапа — `<DATA_DIR>/backups/backup.log`.

`scripts/reinstall.sh` делает `docker compose down -v` — **тома проекта, включая базу, удаляются**. Сначала бэкап.

## Как удалить

```bash
cd /путь/к/SeaFile-WithRedis-ALLinOne
sudo docker compose down -v                       # контейнеры и тома
sudo systemctl disable --now seafile-stack.service
sudo rm -f /etc/systemd/system/seafile-stack.service && sudo systemctl daemon-reload
sudo crontab -l | grep -v 'scripts/backup.sh' | sudo crontab -
sudo rm -rf /opt/seafile-data                     # ДАННЫЕ И БЭКАПЫ, безвозвратно
sudo ufw delete allow 80/tcp; sudo ufw delete allow 443/tcp
```

Docker, certbot и UFW остаются в системе — удаляйте их отдельно, если они больше не нужны.

## Ограничения и безопасность

- **Полнотекстового поиска нет.** Это Community Edition, поиск по содержимому файлов доступен только в Seafile Pro. Elasticsearch из стека убран — в CE он не использовался и только занимал память.
- **`.env` содержит все пароли открытым текстом** (root-пароль MariaDB, пароль Redis, JWT-ключ, пароль администратора). Файл создаётся с правами 600, каталог установки — 750. Не коммитьте `.env` и не кладите бэкапы в публичные хранилища: архив тоже содержит `.env`.
- **Бэкапы не шифруются и лежат на том же сервере.** Для защиты от потери сервера настройте вывоз архивов на внешнее хранилище.
- Стартовый пароль администратора печатается в консоль в конце установки — смените его после первого входа.
- MariaDB, Redis и Seafile портов на хост не публикуют, наружу смотрит только nginx (80/443).
- Сертификат продлевается контейнером certbot (проверка каждые 12 часов, webroot). Продление молча сломается, если nginx перестанет отдавать `/.well-known/acme-challenge/` — стоит завести внешний мониторинг срока действия.
- Скрипт рассчитан на **чистый сервер**: он перезаписывает `.env`, `docker-compose.yml`, `nginx/seafile.conf`, ставит systemd-юнит и правит crontab root.

## Поддержать

Если проект пригодился:

<img src="donate_qr.jpeg" alt="QR для доната" width="260">
