#!/usr/bin/env bash
# Checks every config file before anything is started. Run from the WatchTower folder.
set -euo pipefail
cd "$(dirname "$0")/.."

PROM_IMAGE=prom/prometheus:v3.4.1
AM_IMAGE=prom/alertmanager:v0.28.1

step() { printf '\n==> %s\n' "$1"; }

step "docker-compose.yml"
docker compose config -q && echo "SUCCESS"

step "prometheus.yml and alerts.yml"
docker run --rm -v "$PWD/prometheus:/p" --entrypoint promtool "$PROM_IMAGE" check config /p/prometheus.yml

step "alert unit tests"
docker run --rm -v "$PWD/prometheus:/p" -w /p/tests --entrypoint promtool "$PROM_IMAGE" test rules alerts_test.yml

step "alertmanager.yml"
docker run --rm -v "$PWD/alertmanager:/a" --entrypoint amtool "$AM_IMAGE" check-config /a/alertmanager.yml

step "Grafana dashboard JSON"
jq empty grafana/dashboards/watchtower.json && echo "SUCCESS"

printf '\nAll checks passed.\n'
