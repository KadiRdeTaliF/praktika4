#!/usr/bin/env bash
# MySQL (Mattermost 9.5) -> PostgreSQL. Можно перезапускать после любого сбоя.
set -euo pipefail

: "${DB_MYSQL_ROOT_PASSWORD:?не задан секрет}" "${DB_POSTGRES_PASSWORD:?не задан секрет}"
SOURCE_VERSION=v9.5.0
MA_URL=https://github.com/mattermost/migration-assist/releases/download/v0.8/migration-assist-Linux-x86_64.tar.gz
MY_DSN="root:${DB_MYSQL_ROOT_PASSWORD}@tcp(mattermost-mysql:3306)/mattermost"
PG_DSN="postgres://mmuser:${DB_POSTGRES_PASSWORD}@mattermost-postgres:5432/mattermost?sslmode=disable"
BACKUP_DIR="$HOME/mattermost-backups/$(date +%Y%m%d-%H%M%S)"
WORK=$(mktemp -d)
chmod 755 "$WORK"

mysql_q() { docker exec -e MYSQL_PWD="$DB_MYSQL_ROOT_PASSWORD" mattermost-mysql mysql -uroot -N mattermost -e "$1"; }
pg_q()    { docker exec mattermost-postgres psql -v ON_ERROR_STOP=1 -U mmuser -d "${2:-mattermost}" -Atc "$1"; }
# migration-assist запускается в контейнере внутри той же сети (ему нужен git)
ma() { docker run --rm --network mattermost_network -v "$WORK:/work" --entrypoint /work/migration-assist alpine/git "$@"; }

cleanup() {
  code=$?
  rm -rf "$WORK" 2>/dev/null || true   # в migration.load лежат пароли
  if [ $code -ne 0 ]; then echo "Сбой, возвращаю старый Mattermost"; docker start mattermost || true; fi
}
trap cleanup EXIT

[ "$(docker inspect -f '{{.State.Running}}' mattermost-mysql 2>/dev/null)" = true ] \
  || { echo "Контейнер mattermost-mysql не запущен, переносить нечего"; exit 1; }

echo "== Останавливаю приложение, чтобы данные не менялись"
docker stop mattermost

echo "== Бэкап базы и файлов"
mkdir -p "$BACKUP_DIR"
docker exec -e MYSQL_PWD="$DB_MYSQL_ROOT_PASSWORD" mattermost-mysql \
  mysqldump -uroot --single-transaction --no-tablespaces mattermost > "$BACKUP_DIR/mysql.sql"
docker run --rm -v mattermost_data:/data:ro -v "$BACKUP_DIR:/backup" alpine tar czf /backup/files.tar.gz -C /data .

echo "== Чистая база PostgreSQL (это и делает перезапуск безопасным)"
docker compose -f docker-compose.prod.yml up -d --wait db-postgres
pg_q 'DROP DATABASE IF EXISTS mattermost WITH (FORCE)' postgres
pg_q 'CREATE DATABASE mattermost OWNER mmuser' postgres
pg_q 'ALTER SCHEMA public OWNER TO mmuser'
pg_q 'ALTER USER mmuser RESET search_path' postgres

echo "== Проверка MySQL и создание схемы PostgreSQL"
curl -fsSL "$MA_URL" | tar xz -C "$WORK" migration-assist
ma mysql "$MY_DSN" --fix-artifacts --fix-unicode --fix-varchar
ma postgres "$PG_DSN" --run-migrations --mattermost-version="$SOURCE_VERSION"

echo "== Перенос данных"
ma pgloader --mysql="$MY_DSN" --postgres="$PG_DSN" --remove-null-chars > "$WORK/migration.load"
docker run --rm --network mattermost_network -v "$WORK:/work:ro" \
  mattermost/mattermost-pgloader:latest pgloader --on-error-stop /work/migration.load \
  < /dev/null 2>&1 | tee "$WORK/pgloader.log"
# pgloader может вернуть код 0 даже при ошибке, поэтому читаем лог
if grep -Eq ' (ERROR|FATAL) |KABOOM' "$WORK/pgloader.log"; then echo "pgloader завершился с ошибками"; exit 1; fi

ma postgres post-migrate --create-indexes "$PG_DSN"
# pgloader оставляет на базе search_path=mattermost, такой схемы после переноса уже нет
pg_q 'ALTER DATABASE mattermost RESET search_path'

echo "== Сверка"
for t in Users Teams Channels Posts FileInfo; do   # в MySQL имена таблиц чувствительны к регистру
  src=$(mysql_q "SELECT COUNT(*) FROM $t")
  dst=$(pg_q "SELECT COUNT(*) FROM public.$t")
  echo "$t: MySQL=$src PostgreSQL=$dst"
  [ "$src" = "$dst" ] || { echo "Количество строк не совпало"; exit 1; }
done
echo "Перенос выполнен. Бэкап: $BACKUP_DIR"
