#!/usr/bin/env bash
set -euo pipefail

COMPOSE="docker-compose.yml"

if [ ! -f "$COMPOSE" ]; then
  echo "ERROR: $COMPOSE not found in $(pwd)" >&2
  exit 1
fi

# защита от повторного запуска
if grep -q "^  postgres_exporter:" "$COMPOSE"; then
  echo ">>> postgres_exporter уже есть в $COMPOSE — выхожу (ничего не меняю)"
  exit 0
fi

# проверяем, что есть секция volumes: на верхнем уровне
if ! grep -q "^volumes:" "$COMPOSE"; then
  echo "ERROR: не нашёл строку 'volumes:' в $COMPOSE — не знаю, куда вставлять" >&2
  exit 1
fi

cp "$COMPOSE" "${COMPOSE}.bak"
echo ">>> бэкап: ${COMPOSE}.bak"

# вставляем блок сервисов перед строкой "volumes:"
awk '
  BEGIN { inserted = 0 }
  /^volumes:/ && !inserted {
    print "  postgres_exporter:"
    print "    image: prometheuscommunity/postgres-exporter:latest"
    print "    container_name: pg-exporter"
    print "    environment:"
    print "      DATA_SOURCE_NAME: postgresql://postgres:${POSTGRES_PASSWORD}@primary:5432/appdb?sslmode=disable"
    print "    ports:"
    print "      - \"9187:9187\""
    print "    depends_on:"
    print "      primary:"
    print "        condition: service_healthy"
    print "    networks:"
    print "      - pgnet"
    print ""
    print "  prometheus:"
    print "    image: prom/prometheus:latest"
    print "    container_name: pg-prometheus"
    print "    volumes:"
    print "      - ./monitoring/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro"
    print "    ports:"
    print "      - \"9090:9090\""
    print "    depends_on:"
    print "      - postgres_exporter"
    print "    networks:"
    print "      - pgnet"
    print ""
    print "  grafana:"
    print "    image: grafana/grafana:latest"
    print "    container_name: pg-grafana"
    print "    environment:"
    print "      GF_AUTH_ANONYMOUS_ENABLED: \"true\""
    print "      GF_AUTH_ANONYMOUS_ORG_ROLE: \"Admin\""
    print "      GF_AUTH_DISABLE_LOGIN_FORM: \"true\""
    print "    volumes:"
    print "      - ./monitoring/grafana/provisioning:/etc/grafana/provisioning:ro"
    print "    ports:"
    print "      - \"3000:3000\""
    print "    depends_on:"
    print "      - prometheus"
    print "    networks:"
    print "      - pgnet"
    print ""
    inserted = 1
  }
  { print }
  END {
    if (!inserted) {
      print "ERROR: не удалось вставить блок" > "/dev/stderr"
      exit 1
    }
  }
' "${COMPOSE}.bak" > "$COMPOSE"

echo ">>> вставил сервисы postgres_exporter, prometheus, grafana"
echo ">>> проверяю compose..."
docker compose config >/dev/null && echo "OK: docker-compose.yml валиден"

echo ">>> сервисы в compose:"
docker compose config --services