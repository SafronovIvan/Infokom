#!/usr/bin/env bash
set -uo pipefail

APP_URL="http://localhost:5001"
GRAFANA_URL="http://localhost:3000"
PROM_URL="http://localhost:9090"

pause() {
  echo
  echo "=============================================="
  echo "  $1"
  echo "=============================================="
  echo "  Нажми ENTER, когда сделаешь скрин..."
  read -r
}

echo ">>> поднимаю стек (на случай, если не запущен)"
docker compose up -d --build
echo ">>> жду healthy primary..."
for i in $(seq 1 60); do
  st=$(docker inspect -f '{{.State.Health.Status}}' pg-primary 2>/dev/null || echo "none")
  [ "$st" = "healthy" ] && break
  sleep 1
done

# ---------------------------------------------------------
# СКРИН 1: репликация
# ---------------------------------------------------------
docker exec pg-primary psql -U postgres -d appdb -c \
  "CREATE TABLE IF NOT EXISTS items (id serial primary key, txt text, ts timestamptz default now());" >/dev/null
docker exec pg-primary psql -U postgres -d appdb -c \
  "INSERT INTO items (txt) VALUES ('hello from primary');" >/dev/null
sleep 2
echo
echo "--- primary: pg_stat_replication ---"
docker exec pg-primary psql -U postgres -c \
  "SELECT client_addr, state, sent_lsn, replay_lsn FROM pg_stat_replication;"
echo
echo "--- replica: данные с primary ---"
docker exec pg-replica psql -U postgres -d appdb -c "SELECT * FROM items;"
pause "СКРИН 01: репликация (primary + replica + streaming)"

# ---------------------------------------------------------
# СКРИН 2: сервис
# ---------------------------------------------------------
echo
echo "--- открываю браузер на $APP_URL ---"
open "$APP_URL" 2>/dev/null || true
pause "СКРИН 02: главная страница сервиса (кнопки Создать/Налить/Записи)"

# ---------------------------------------------------------
# СКРИН 3: лаг
# ---------------------------------------------------------
echo
echo ">>> ставлю реплику на паузу и лью нагрузку..."
docker exec pg-replica psql -U postgres -c "SELECT pg_wal_replay_pause();" >/dev/null
curl -s -X POST --data "n=5000" "$APP_URL/load" -o /dev/null
sleep 2

echo
echo "--- лаг на primary ---"
docker exec pg-primary psql -U postgres -c \
  "SELECT client_addr, pg_wal_lsn_diff(sent_lsn, replay_lsn) AS lag_bytes, replay_lag FROM pg_stat_replication;"

echo
echo "--- что видит сервис с реплики (свежих load-... НЕТ) ---"
curl -s "$APP_URL/api/items" | head -c 400; echo
echo
echo ">>> открываю /list в браузере — свежих записей нет"
open "$APP_URL/list" 2>/dev/null || true
pause "СКРИН 03: лаг — /list без свежих load-... + lag_bytes на терминале"

# ---------------------------------------------------------
# СКРИН 4: дашборд с лагом
# ---------------------------------------------------------
echo
echo ">>> открываю Grafana, дашборд Lab4"
open "$GRAFANA_URL/d/lab4-replication" 2>/dev/null || true
echo ">>> подожди 10-15 секунд, пока Prometheus наберёт точки — на панели 'Replication lag (bytes)' будет полка"
sleep 12
pause "СКРИН 04: Grafana-дашборд с полкой лага"

# ---------------------------------------------------------
# СКРИН 5: лаг ушёл
# ---------------------------------------------------------
docker exec pg-replica psql -U postgres -c "SELECT pg_wal_replay_resume();" >/dev/null
echo ">>> resume. жду 3 сек..."
sleep 3
echo
echo "--- лаг после resume ---"
docker exec pg-primary psql -U postgres -c \
  "SELECT client_addr, pg_wal_lsn_diff(sent_lsn, replay_lsn) AS lag_bytes FROM pg_stat_replication;"
echo
echo "--- /api/items: свежие load-... на месте ---"
curl -s "$APP_URL/api/items" | head -c 400; echo
open "$APP_URL/list" 2>/dev/null || true
pause "СКРИН 05: лаг ушёл (lag_bytes=0, /list полный)"

# ---------------------------------------------------------
# СКРИН 6: failover — primary упал
# ---------------------------------------------------------
echo
echo ">>> роняю primary..."
docker stop pg-primary >/dev/null
sleep 2
echo
echo "--- запись (ожидаем 500) ---"
curl -s -o /dev/null -w "create: %{http_code}\n" -X POST "$APP_URL/create"
echo "--- чтение (работает) ---"
curl -s -o /dev/null -w "list: %{http_code}\n" "$APP_URL/api/items"
open "$APP_URL" 2>/dev/null || true
echo ">>> в браузере нажми 'Создать запись' — увидишь 500"
pause "СКРИН 06: primary упал — /create → 500, /list работает"

# ---------------------------------------------------------
# СКРИН 7: промоушен
# ---------------------------------------------------------
echo
echo ">>> промоушен реплики..."
docker exec pg-replica psql -U postgres -c "SELECT pg_promote();" >/dev/null
sleep 3
echo
echo "--- pg_is_in_recovery на реплике (ожидаем f) ---"
docker exec pg-replica psql -U postgres -c "SELECT pg_is_in_recovery();"
pause "СКРИН 07: pg_promote() → t, pg_is_in_recovery() = f"

# ---------------------------------------------------------
# СКРИН 8: сервис восстановлен
# ---------------------------------------------------------
echo
echo ">>> переключаю app на бывшую реплику..."
docker stop pg-app >/dev/null 2>&1
docker rm pg-app >/dev/null 2>&1
docker run -d --name pg-app --network lab3_pgnet -p 5001:5000 \
  -e PRIMARY_DSN="postgresql://postgres:postgres@replica:5432/appdb" \
  -e REPLICA_DSN="postgresql://postgres:postgres@replica:5432/appdb" \
  lab3-app >/dev/null
sleep 4
echo
echo "--- запись после переключения (ожидаем 302) ---"
curl -s -o /dev/null -w "create: %{http_code}\n" -X POST "$APP_URL/create"
open "$APP_URL" 2>/dev/null || true
echo ">>> в браузере нажми 'Создать запись' — работает, редирект на главную"
pause "СКРИН 08: сервис восстановлен после failover (/create → 302)"

# ---------------------------------------------------------
# Восстановление
# ---------------------------------------------------------
echo
echo ">>> возвращаю всё в исходное..."
docker compose down -v --remove-orphans >/dev/null 2>&1
docker rm -f pg-app >/dev/null 2>&1
docker compose up -d --build >/dev/null
echo ">>> жду healthy..."
for i in $(seq 1 60); do
  st=$(docker inspect -f '{{.State.Health.Status}}' pg-primary 2>/dev/null || echo "none")
  [ "$st" = "healthy" ] && break
  sleep 1
done
echo
echo ">>> готово. стек снова в исходном состоянии."
docker compose ps