#!/usr/bin/env bash
set -uo pipefail

# ---------- настройки ----------
APP_URL="http://localhost:5001"
GRAFANA_URL="http://localhost:3000"
PROM_URL="http://localhost:9090"
EXPORTER_URL="http://localhost:9187"

PASS=0
FAIL=0
declare -a FAILED

ok()   { PASS=$((PASS+1)); printf "  \033[32m[OK]\033[0m   %s\n" "$1"; }
fail() { FAIL=$((FAIL+1)); FAILED+=("$1"); printf "  \033[31m[FAIL]\033[0m %s\n" "$1"; }
info() { printf "\n\033[1m== %s ==\033[0m\n" "$1"; }

# ждать, пока контейнер healthy (до N сек)
wait_healthy() {
  local name="$1" timeout="${2:-60}" i=0
  while [ $i -lt "$timeout" ]; do
    local st
    st=$(docker inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null || echo "none")
    [ "$st" = "healthy" ] && return 0
    sleep 1; i=$((i+1))
  done
  return 1
}

# ждать HTTP 200 на URL
wait_http() {
  local url="$1" timeout="${2:-30}" i=0
  while [ $i -lt "$timeout" ]; do
    code=$(curl -s -o /dev/null -w "%{http_code}" "$url" 2>/dev/null || echo "000")
    [ "$code" = "200" ] && return 0
    sleep 1; i=$((i+1))
  done
  return 1
}

echo "=============================================="
echo " Проверка Лабы 4 — PostgreSQL replication"
echo "=============================================="

# =========================================================
info "Часть 0-1: контейнеры и репликация"
# =========================================================

# все контейнеры запущены?
for c in pg-primary pg-replica pg-app pg-exporter pg-prometheus pg-grafana; do
  st=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || echo "missing")
  if [ "$st" = "running" ]; then ok "контейнер $c запущен"; else fail "контейнер $c: $st"; fi
done

# primary healthy
if wait_healthy pg-primary 30; then ok "pg-primary healthy"; else fail "pg-primary не healthy"; fi

# репликация: пишем в primary, читаем с реплики
TEST_TXT="check-$(date +%s)"
docker exec pg-primary psql -U postgres -d appdb -c \
  "INSERT INTO items (txt) VALUES ('$TEST_TXT');" >/dev/null 2>&1 \
  && ok "INSERT в primary" || fail "INSERT в primary"

sleep 2
REPL_OUT=$(docker exec pg-replica psql -U postgres -d appdb -tAc \
  "SELECT count(*) FROM items WHERE txt='$TEST_TXT';" 2>/dev/null || echo "0")
if [ "$REPL_OUT" = "1" ]; then ok "запись доехала до реплики"; else fail "запись НЕ доехала до реплики (count=$REPL_OUT)"; fi

# streaming state
STATE=$(docker exec pg-primary psql -U postgres -tAc \
  "SELECT state FROM pg_stat_replication LIMIT 1;" 2>/dev/null || echo "")
if [ "$STATE" = "streaming" ]; then ok "pg_stat_replication.state = streaming"; else fail "state = '$STATE' (ожидалось streaming)"; fi

# =========================================================
info "Часть 2: сервис read/write splitting"
# =========================================================

if wait_http "$APP_URL/" 30; then ok "главная страница отвечает"; else fail "главная страница не отвечает"; fi

# POST /create -> 302
C=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$APP_URL/create")
[ "$C" = "302" ] && ok "POST /create → 302" || fail "POST /create → $C (ожидалось 302)"

# GET /api/items -> 200 + JSON
BODY=$(curl -s "$APP_URL/api/items")
echo "$BODY" | grep -q '"id"' && ok "GET /api/items возвращает JSON" || fail "GET /api/items: $BODY"

# POST /load -> 302
C=$(curl -s -o /dev/null -w "%{http_code}" -X POST --data "n=100" "$APP_URL/load")
[ "$C" = "302" ] && ok "POST /load (n=100) → 302" || fail "POST /load → $C"

# =========================================================
info "Часть 3: replication lag (пауза/нагрузка/resume)"
# =========================================================

docker exec pg-replica psql -U postgres -c "SELECT pg_wal_replay_pause();" >/dev/null 2>&1 \
  && ok "pg_wal_replay_pause()" || fail "pg_wal_replay_pause()"

curl -s -X POST --data "n=2000" "$APP_URL/load" -o /dev/null
sleep 2

LAG=$(docker exec pg-primary psql -U postgres -tAc \
  "SELECT pg_wal_lsn_diff(sent_lsn, replay_lsn) FROM pg_stat_replication LIMIT 1;" 2>/dev/null | tr -d ' ')
if [ -n "$LAG" ] && [ "$LAG" -gt 0 ] 2>/dev/null; then
  ok "лаг зафиксирован: $LAG байт"
else
  fail "лаг не зафиксирован (lag=$LAG)"
fi

docker exec pg-replica psql -U postgres -c "SELECT pg_wal_replay_resume();" >/dev/null 2>&1 \
  && ok "pg_wal_replay_resume()" || fail "pg_wal_replay_resume()"

sleep 3
LAG2=$(docker exec pg-primary psql -U postgres -tAc \
  "SELECT pg_wal_lsn_diff(sent_lsn, replay_lsn) FROM pg_stat_replication LIMIT 1;" 2>/dev/null | tr -d ' ')
if [ "$LAG2" = "0" ]; then ok "после resume лаг = 0"; else fail "после resume лаг = $LAG2 (ожидалось 0)"; fi

# =========================================================
info "Часть 4: CAP — асинхронность (запись не ждёт реплику)"
# =========================================================

# при паузе реплики запись в primary всё равно проходит
docker exec pg-replica psql -U postgres -c "SELECT pg_wal_replay_pause();" >/dev/null 2>&1
C=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$APP_URL/create")
[ "$C" = "302" ] && ok "при паузе реплики запись в primary проходит (уклон в A)" || fail "запись при паузе реплики → $C"
docker exec pg-replica psql -U postgres -c "SELECT pg_wal_replay_resume();" >/dev/null 2>&1

# =========================================================
info "Часть 5: failover (ручной)"
# =========================================================

docker stop pg-primary >/dev/null 2>&1 && ok "pg-primary остановлен" || fail "docker stop pg-primary"

sleep 2
C=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$APP_URL/create")
if [ "$C" = "500" ] || [ "$C" = "502" ] || [ "$C" = "000" ]; then
  ok "запись при упавшем primary → $C (ожидаемо ошибка)"
else
  fail "запись при упавшем primary → $C (ожидалось 500/502)"
fi

C=$(curl -s -o /dev/null -w "%{http_code}" "$APP_URL/api/items")
[ "$C" = "200" ] && ok "чтение при упавшем primary работает" || fail "чтение при упавшем primary → $C"

# промоушен
docker exec pg-replica psql -U postgres -c "SELECT pg_promote();" >/dev/null 2>&1
sleep 3
INREC=$(docker exec pg-replica psql -U postgres -tAc "SELECT pg_is_in_recovery();" 2>/dev/null | tr -d ' ')
if [ "$INREC" = "f" ]; then ok "реплика промоучена (pg_is_in_recovery=f)"; else fail "промоушен не удался (pg_is_in_recovery=$INREC)"; fi

# переключить app на бывшую реплику
docker stop pg-app >/dev/null 2>&1
docker rm pg-app >/dev/null 2>&1
docker run -d --name pg-app --network lab3_pgnet -p 5001:5000 \
  -e PRIMARY_DSN="postgresql://postgres:postgres@replica:5432/appdb" \
  -e REPLICA_DSN="postgresql://postgres:postgres@replica:5432/appdb" \
  lab3-app >/dev/null 2>&1
sleep 4

C=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$APP_URL/create")
[ "$C" = "302" ] && ok "после переключения запись работает (302)" || fail "после переключения запись → $C"

# =========================================================
info "Часть 6: мониторинг"
# =========================================================

# exporter
N=$(curl -s "$EXPORTER_URL/metrics" | grep -c '^pg_' || echo 0)
[ "$N" -gt 0 ] 2>/dev/null && ok "postgres_exporter отдаёт $N метрик" || fail "postgres_exporter не отдаёт метрики"

# prometheus up
UP=$(curl -s "$PROM_URL/api/v1/query?query=pg_up" | grep -o '"value":\[[^]]*\]' | grep -o '"1"' | head -1)
if [ "$UP" = '"1"' ]; then ok "Prometheus видит pg_up=1"; else
  # primary мы остановили — это ожидаемо, что pg_up=0. Проверим, что таргет вообще есть
  TGT=$(curl -s "$PROM_URL/api/v1/targets" | grep -o '"health":"[^"]*"' | head -1)
  [ -n "$TGT" ] && ok "Prometheus знает про таргет ($TGT)" || fail "Prometheus не знает про таргет"
fi

# grafana
if wait_http "$GRAFANA_URL/api/health" 15; then ok "Grafana отвечает"; else fail "Grafana не отвечает"; fi
DASH=$(curl -s "$GRAFANA_URL/api/search?query=Lab4" | grep -c '"uid"' || echo 0)
[ "$DASH" -gt 0 ] 2>/dev/null && ok "дашборд Lab4 найден в Grafana" || fail "дашборд Lab4 не найден"

# =========================================================
info "Восстановление исходного состояния"

# сброс с диагностикой
if ! docker compose down -v --remove-orphans; then
  fail "down -v"
fi

# добить остатки по именам (на случай Created/Exited)
docker rm -f pg-primary pg-replica pg-app pg-exporter pg-prometheus pg-grafana 2>/dev/null || true
docker volume rm lab3_pgdata-primary lab3_pgdata-replica 2>/dev/null || true

# поднять с выводом ошибок
if docker compose up -d --build; then
  ok "up -d --build"
else
  fail "up -d --build — см. вывод выше"
  docker compose ps -a
  docker compose logs --tail=30
  exit 1
fi

echo "ждём primary healthy..."
if wait_healthy pg-primary 60; then
  ok "pg-primary снова healthy"
else
  fail "pg-primary не поднялся"
  docker compose logs --tail=40 pg-primary
  exit 1
fi

echo "ждём, пока реплика подключится (до 60 сек)..."
i=0
STATE=""
while [ $i -lt 60 ]; do
  STATE=$(docker exec pg-primary psql -U postgres -tAc \
    "SELECT state FROM pg_stat_replication LIMIT 1;" 2>/dev/null | tr -d ' ')
  [ "$STATE" = "streaming" ] && break
  sleep 1; i=$((i+1))
done
if [ "$STATE" = "streaming" ]; then
  ok "репликация восстановлена (streaming)"
else
  fail "репликация после восстановления: state='$STATE'"
  docker compose logs --tail=30 pg-replica
fi
# =========================================================
echo
echo "=============================================="
printf " ИТОГО: \033[32m%d OK\033[0m, \033[31m%d FAIL\033[0m\n" "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo " Провалены:"
  for f in "${FAILED[@]}"; do echo "   - $f"; done
  exit 1
else
  echo " Всё работает ✅"
fi
echo "=============================================="