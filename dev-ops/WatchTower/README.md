# WatchTower

Monitoring, dashboards and alerting for Reyla Logistics' three backend services.

Reyla runs an order service, a tracking service and a notification service. Each of them went down at least once last month, and every time the team heard about it from a customer. There were no dashboards and no alerts, and the logs were spread across three terminal windows.

This project puts Prometheus, Grafana, Blackbox Exporter and Alertmanager around those services so the team can see what's going on and gets told when something breaks. The service code itself is unchanged.

## Contents

1. [Architecture](#architecture)
2. [Project layout](#project-layout)
3. [Getting started](#getting-started)
4. [Metrics collection](#metrics-collection)
5. [Dashboard](#dashboard)
6. [Alert rules](#alert-rules)
7. [Testing the alerts](#testing-the-alerts)
8. [Logs](#logs)
9. [Bonus: Alertmanager](#bonus-alertmanager)
10. [Design notes](#design-notes)
11. [Known issues and next steps](#known-issues-and-next-steps)

## Architecture

![WatchTower architecture](docs/images/architecture.png)

All eight containers sit on one Docker bridge network called `watchtower`, so they talk to each other by service name (for example `http://order-service:3001`).

How it fits together:

1. Every 15 seconds Prometheus pulls `/metrics` from each service. The services don't know Prometheus exists; they just expose the endpoint.
2. Prometheus can't check an HTTP status code by itself, so for health it asks the Blackbox Exporter to call each service's `/health`. The result comes back as `probe_success`, which is 1 if the response was a 200 and 0 otherwise.
3. Prometheus evaluates the alert rules every 15 seconds. When a rule stays true for its `for` duration, the alert fires and is sent to Alertmanager.
4. Alertmanager decides who hears about it. Critical alerts go to the on-call endpoint and warnings to the team endpoint. Here both endpoints are a small echo container standing in for Slack or PagerDuty.
5. Grafana only reads from Prometheus. It doesn't store any metrics of its own.

## Project layout

```
WatchTower/
├── docker-compose.yml             
├── .env.example                   
├── app/                           
├── blackbox/blackbox.yml          
├── prometheus/
│   ├── prometheus.yml             
│   ├── alerts.yml                 
│   └── tests/alerts_test.yml      
├── alertmanager/alertmanager.yml  
├── grafana/
│   ├── provisioning/              
│   └── dashboards/watchtower.json 
├── scripts/validate.sh            
└── docs/                          
```

## Getting started

You need Docker with the Compose plugin, plus `curl` and `jq` for the checks below.

```bash
cd dev-ops/WatchTower
cp .env.example .env        
./scripts/validate.sh       
docker compose up --build -d
```

`validate.sh` runs `docker compose config`, `promtool check config`, the alert unit tests, `amtool check-config` and a JSON check on the dashboard. It stops at the first failure.

Once the stack is up:

| What | URL |
|---|---|
| order-service | http://localhost:3001/health |
| tracking-service | http://localhost:3002/health |
| notification-service | http://localhost:3003/health |
| Prometheus | http://localhost:9090 |
| Grafana | http://localhost:3000 (user and password from `.env`) |
| Alertmanager | http://localhost:9093 |
| Blackbox Exporter | http://localhost:9115 |

To check everything is working:

```bash
docker compose ps --format '{{.Service}}: {{.Status}}'
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[].health' | sort | uniq -c
curl -s localhost:9090/api/v1/rules | jq -r '.data.groups[].rules[].name'
```

You should see 8 containers running (the three apps marked healthy), 9 targets up, and the three rule names.

![Stack verification](docs/images/stack-verification.png)

The 9 targets are the three services, the three health probes, and Prometheus, Blackbox Exporter and Alertmanager scraping themselves.

![Prometheus targets, part 1](docs/images/prometheus-targets-1.png)
![Prometheus targets, part 2](docs/images/prometheus-targets-2.png)

The graphs are empty until there's some traffic. I used this loop while taking the screenshots:

```bash
while true; do
  curl -s -XPOST localhost:3001/orders -H 'content-type: application/json' -d '{"item":"parcel","quantity":2}' >/dev/null
  curl -s localhost:3002/track/SHP-001 >/dev/null
  curl -s localhost:3002/track/UNKNOWN >/dev/null   # gives a 404
  curl -s -XPOST localhost:3003/notify -H 'content-type: application/json' \
       -d '{"recipient":"ops@reyla.test","message":"Out for delivery"}' >/dev/null
  sleep 1
done
```

`docker compose down` stops everything and keeps the metric history. `docker compose down -v` also deletes the volumes, for a clean start.

## Metrics collection

Prometheus scrapes every 15 seconds. There are three groups of jobs in `prometheus/prometheus.yml`:

- `services` scrapes `/metrics` on the three apps. This gives `http_requests_total` (labelled by method, route and status) and `up`.
- `health-probes` goes through the Blackbox Exporter to hit each app's `/health`. This gives `probe_success`.
- `prometheus`, `blackbox-exporter` and `alertmanager` scrape the monitoring tools themselves, so I'd notice if one of them died.

All three apps export the same metric name and nothing in the metric says which app it came from, so each target gets a static `service` label (`order-service`, `tracking-service`, `notification-service`). That lets every query group with `sum by (service)`.

The probe job needs some relabelling, because the configured target is the health URL but the request has to go to the exporter:

```yaml
relabel_configs:
  - source_labels: [__address__]        
    target_label: __param_target        
  - source_labels: [__param_target]
    target_label: instance              
  - target_label: __address__
    replacement: blackbox-exporter:9115 
```

In `blackbox/blackbox.yml` I set `valid_status_codes: [200]`. By default Blackbox accepts any 2xx, and the brief asks specifically for "non-200".

## Dashboard

The dashboard is called **WatchTower – Service Overview** and is in the WatchTower folder. It refreshes every 15 seconds.

Nobody has to import it. When Grafana starts it reads `grafana/provisioning/`:

- `datasources/prometheus.yml` creates the Prometheus datasource with a fixed UID (`prometheus`). The dashboard JSON refers to that UID, so the panels still work on a fresh install.
- `dashboards/dashboards.yml` loads every JSON file in `grafana/dashboards/`. UI edits are turned off (`allowUiUpdates: false`), so the file in git is the only version. To change the dashboard, edit it in the UI, export the JSON and commit it.

One thing worth knowing about the traffic panels: they all filter out `route=~"/metrics|/health"`. Prometheus scrapes and the health probes add about 8 requests a minute to each service, all returning 200. If I counted them, the request rate would be inflated and the error rate would look better than it really is.

The screenshots below were taken during and after the outage test in [Testing the alerts](#testing-the-alerts), so some of them show tracking-service going down.

### Health Probes

`probe_success{job="health-probes"}`, shown as UP (green) or DOWN (red). This is the "current health status" panel: did `/health` return 200 on the last check?

![Health Probes panel](docs/images/grafana-panel-health.png)

### Scrape Status

`up{job="services"}`, shown as SCRAPING or NOT SCRAPING. It answers a different question from the panel above: can Prometheus still collect metrics from the service? A service can be up for users while its metrics are missing, or the other way round.

![Scrape Status panel](docs/images/grafana-panel-scrape-status.png)

### Request Rate

```promql
sum by (service) (rate(http_requests_total{job="services", route!~"/metrics|/health"}[$__rate_interval]))
```

Requests per second per service. `$__rate_interval` lets Grafana choose a window that always covers at least four scrapes, so the graph keeps working when you zoom in or out. In the screenshot, the tracking-service line disappears between about 22:03 and 22:06. That's the outage test.

![Request Rate panel](docs/images/grafana-panel-request-rate.png)

### 5xx Error Rate

```promql
sum by (service) (rate(http_requests_total{job="services", status=~"5..", route!~"/metrics|/health"}[5m]))
/
sum by (service) (rate(http_requests_total{job="services", route!~"/metrics|/health"}[5m]))
```

This is the same expression the `HighErrorRate` alert uses, so the graph and the alert always agree. A dashed line marks the 5% threshold. None of the services can currently return a 5xx, so the panel shows "No 5xx errors".

![5xx Error Rate panel](docs/images/grafana-panel-error-rate.png)

### Requests by Status

The same traffic broken down by HTTP status code. The 404s come from looking up a shipment ID that doesn't exist, and the 400s from requests with missing fields. You can see a dip in every series while tracking-service was down.

![Requests by Status panel](docs/images/grafana-panel-requests-by-status.png)

### Uptime % (24h)

```promql
avg_over_time(probe_success{job="health-probes"}[24h])
```

The share of successful probes over the last 24 hours. The screenshot was taken shortly after the outage test, and tracking-service has dropped to 89.38%. The number is that low because Prometheus only had about half an hour of data at the time, so roughly three minutes of downtime is a big share of it. Over a full day the same outage would be closer to 99.8%.

![Uptime panel after the outage](docs/images/grafana-panel-uptime-outage.png)

## Alert rules

The rules are in `prometheus/alerts.yml`, loaded through `rule_files` in `prometheus.yml`.

| Alert | Condition | For | Severity |
|---|---|---|---|
| `ServiceDown` | `probe_success{job="health-probes"} == 0` | 1m | critical |
| `HighErrorRate` | 5xx requests divided by all requests over `[5m]`, above 0.05 | 1m | warning |
| `ServiceNotScraping` | `up{job="services"} == 0` | 2m | warning |

Each rule has a `summary` and `description` that include the service name, for example "tracking-service is DOWN", so whoever gets the alert knows which service is affected straight away.

Some notes on why the rules look the way they do:

- The `for` clause is what makes "for more than 1 minute" work. An alert is pending first and only fires if the condition holds for the whole period, so a single failed probe doesn't page anyone.
- `ServiceNotScraping` uses `up` because Prometheus writes that metric itself after every scrape attempt. It still exists when the service is completely gone, which is exactly the case this alert needs to catch.
- `ServiceDown` and `ServiceNotScraping` can fire separately. If `/health` starts returning 503 while `/metrics` still works, only ServiceDown fires. If a config mistake breaks scraping while users are fine, only ServiceNotScraping fires. When the whole container dies, both are true, and Alertmanager suppresses the second one (see [Bonus: Alertmanager](#bonus-alertmanager)).
- `HighErrorRate` is a ratio rather than a count, because ten errors out of ten requests is very different from ten out of ten thousand.

![Alert rules in Prometheus](docs/images/prometheus-rules-1.png)
![Alert rules in Prometheus, continued](docs/images/prometheus-rules-2.png)

## Testing the alerts

I tested the rules in two ways: unit tests with `promtool`, and a real outage on the running stack.

### Unit tests

`prometheus/tests/alerts_test.yml` feeds made-up metric data into the real rule file and checks which alerts fire and when. Every test also includes a healthy service, to confirm that only the broken one alerts.

- **ServiceDown.** tracking-service's probe is 0 the whole time and order-service's is 1. At 30 seconds nothing should be firing yet. At 75 seconds ServiceDown should be firing for tracking-service only, with the exact labels and annotation text.
- **HighErrorRate.** order-service gets 1,400 good and 100 failed requests per step, which is 6.7% errors. I also added 1,000 `/metrics` and `/health` requests per step. At 8 minutes the alert should fire with "6.667% of requests…". If the `/metrics|/health` filter ever broke, those extra requests would bring the ratio down to 4% and the test would fail, so the filter is tested as well.
- **ServiceNotScraping.** notification-service's `up` is 0 and order-service's is 1. Nothing at 1 minute, then firing for notification-service only at 150 seconds.

```bash
docker run --rm -v "$PWD/prometheus:/p" -w /p/tests --entrypoint promtool \
  prom/prometheus:v3.4.1 test rules alerts_test.yml
```

```
  SUCCESS
```

![promtool output](docs/images/promtool-unit-tests.png)

HighErrorRate is only covered by the unit test. None of the three services has a code path that returns a 5xx (the worst they return is 400 or 404), and the brief doesn't allow changing the business logic. So there's no real way to trigger it on the live stack.

### Live outage test

For ServiceDown and ServiceNotScraping I stopped a real service and watched what happened:

```bash
date +%T; docker compose stop tracking-service
watch -n5 "curl -s localhost:9090/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.labels.service) \(.state)\"'"
```

I ran the stop at 22:02:17. The container took about 10 seconds to exit (see [Known issues](#known-issues-and-next-steps)). The full log is in [`docs/outputs/chaos-test-timeline.txt`](docs/outputs/chaos-test-timeline.txt).

| Time after stop | Prometheus | Alertmanager | Webhook |
|---|---|---|---|
| 30s | ServiceDown pending, ServiceNotScraping pending | nothing yet | nothing |
| 80s | ServiceDown firing | ServiceDown active | ServiceDown sent to `/critical` |
| 160s | both firing | ServiceNotScraping suppressed by the inhibit rule | nothing new |
| 170s | I started tracking-service again | | |
| 310s | no alerts | no alerts | ServiceDown resolved sent to `/critical` |

So ServiceDown fired after its 1 minute and went to on-call. ServiceNotScraping fired after 2 minutes but was suppressed, because ServiceDown was already firing for the same service, which means on-call only got one notification. When the service came back, both alerts cleared and a "resolved" message was sent.

![Both alerts pending](docs/images/chaos-02-alerts-pending.png)

This is what Alertmanager showed at the 160 second mark (saved in [`docs/outputs/amtool-inhibited.txt`](docs/outputs/amtool-inhibited.txt)):

```
$ docker compose exec alertmanager amtool alert query --inhibited --alertmanager.url=http://localhost:9093
Alertname           Starts At                Summary                                    State
ServiceNotScraping  2026-12-05 20:04:46 UTC  Prometheus cannot scrape tracking-service  suppressed

$ docker compose exec alertmanager amtool alert query --alertmanager.url=http://localhost:9093
Alertname    Starts At                Summary                   State
ServiceDown  2026-12-05 20:03:46 UTC  tracking-service is DOWN  active
```

And this is what the webhook received:

```bash
docker compose logs --no-log-prefix webhook-sink | grep '^{' \
  | jq -c '.json | {receiver, status, alerts: [.alerts[] | {alertname: .labels.alertname, service: .labels.service, status}]}'
```

```json
{"receiver":"oncall-webhook","status":"firing","alerts":[{"alertname":"ServiceDown","service":"tracking-service","status":"firing"}]}
{"receiver":"oncall-webhook","status":"resolved","alerts":[{"alertname":"ServiceDown","service":"tracking-service","status":"resolved"}]}
```

![Webhook receiving the ServiceDown alert](docs/images/chaos-03-webhook-firing.png)

Once tracking-service was back, Alertmanager was empty again:

![Alertmanager after recovery](docs/images/alertmanager-after-recovery.png)

To see ServiceNotScraping fire on its own, you'd break scraping without breaking the service, for example by changing tracking-service's port in `prometheus.yml` to a wrong value and reloading Prometheus. The unit test above already covers that case.

## Logs

The services already write JSON lines to stdout. In `docker-compose.yml` every container uses Docker's `json-file` log driver, defined once as a YAML anchor:

```yaml
x-logging: &default-logging
  driver: json-file
  options:
    max-size: "10m"
    max-file: "3"
    tag: "{{.Name}}"
```

The `max-size` and `max-file` options matter. Without rotation, a busy or crash-looping container can slowly fill the disk. With these settings each container keeps at most 30 MB of logs.

To check the driver is in use:

```
$ docker inspect order-service --format '{{.HostConfig.LogConfig.Type}} {{json .HostConfig.LogConfig.Config}}'
json-file {"max-file":"3","max-size":"10m","tag":"{{.Name}}"}
```

### Live logs from all services

```bash
docker compose logs -f --tail=20 order-service tracking-service notification-service
```

```
tracking-service      | {"level":"info","service":"tracking-service","msg":"Listening on port 3002"}
order-service         | {"level":"info","service":"order-service","msg":"Listening on port 3001"}
notification-service  | {"level":"info","service":"notification-service","msg":"Listening on port 3003"}
notification-service  | {"level":"info","service":"notification-service","event":"notification_sent","recipient":"ops@reyla.test","message":"Out for delivery"}
notification-service  | {"level":"info","service":"notification-service","event":"notification_sent","recipient":"ops@reyla.test","message":"Out for delivery"}
```

`-f` keeps following new output and `--tail=20` starts with the last 20 lines from each service. Every line is prefixed with the service name, so three terminal windows become one.

### Only errors from one service

```bash
docker compose logs --no-log-prefix notification-service | jq -cR 'fromjson? | select(.level == "error")'
```

`--no-log-prefix` removes the service name from the front of each line so that `jq` gets plain JSON. `-R` with `fromjson?` reads each line as text and tries to parse it; the `?` means a line that isn't JSON (a stack trace, for example) is skipped instead of breaking the command. `select` keeps only error entries.

Right now this prints nothing, because none of the services ever logs at `error` level (see [Known issues](#known-issues-and-next-steps)). To show the filter works, swap in another level:

```
$ docker compose logs --no-log-prefix notification-service | jq -cR 'fromjson? | select(.level == "info" and .event == "notification_sent")'
{"level":"info","service":"notification-service","event":"notification_sent","recipient":"ops@reyla.test","message":"Out for delivery"}
{"level":"info","service":"notification-service","event":"notification_sent","recipient":"ops@reyla.test","message":"Out for delivery"}
```

## Bonus: Alertmanager

For the bonus I added Alertmanager, plus a `webhook-sink` container (`mendhak/http-https-echo`) that logs every request it receives. The sink stands in for Slack, Teams or PagerDuty. Swapping in a real one means changing one URL.

I picked this bonus because alerts that nobody receives don't solve Reyla's problem. Prometheus works out that something is wrong; Alertmanager decides who gets told and how often. Keeping the two separate means the notification setup can change without touching the alert rules.

```yaml
route:
  receiver: team-webhook
  group_by: [alertname, service]
  group_wait: 10s
  group_interval: 1m
  repeat_interval: 4h
  routes:
    - matchers: [severity = "critical"]
      receiver: oncall-webhook
      group_wait: 0s

receivers:
  - name: oncall-webhook
    webhook_configs: [{ url: http://webhook-sink:8080/critical, send_resolved: true }]
  - name: team-webhook
    webhook_configs: [{ url: http://webhook-sink:8080/warning, send_resolved: true }]

inhibit_rules:
  - source_matchers: [alertname = "ServiceDown"]
    target_matchers: [alertname = "ServiceNotScraping"]
    equal: [service]
```

- Critical alerts (ServiceDown) go to `/critical` with no wait. Everything else goes to `/warning`. Routing is by the `severity` label, so a new rule only needs the right severity to be routed correctly.
- Alerts with the same name and service are grouped into one notification, and a reminder is sent every 4 hours while an alert keeps firing.
- `send_resolved` sends a follow-up when the problem clears, so on-call isn't left guessing.
- The inhibit rule is the part I like most. When a container dies, ServiceDown and ServiceNotScraping both fire for the same root cause. While ServiceDown is firing for a service, ServiceNotScraping for that same service is held back. The outage test above shows it working.

## Design notes

- **Blackbox Exporter for ServiceDown.** Prometheus can't read a status code from `/health` by itself, and checking from outside is closer to what a customer actually experiences than "the process is running".
- **Docker healthchecks as well.** The compose healthchecks tell Docker whether a container is healthy (`docker compose ps` shows it). The probes tell people, through the dashboard and alerts. They do different jobs.
- **Same query in the dashboard and the alert.** If the error-rate graph and the alert disagreed, nobody would trust either of them.
- **Fixed UIDs and provisioning.** The datasource and dashboard come out identical on any machine and changes go through git.
- **Pinned image versions** (`prom/prometheus:v3.4.1`, `grafana/grafana:12.0.2` and so on). With `latest`, an upgrade could arrive unannounced and break the stack.
- **Read-only config mounts and named volumes.** Containers can't change their own config, and metric history survives `docker compose down`.
- **`.env` for configuration.** Ports, names and the Grafana login all come from `.env`, which is git-ignored. `.env.example` is the committed template.

One trade-off: Prometheus doesn't expand environment variables in `static_configs`, so the internal ports 3001 to 3003 are written directly in `prometheus.yml`. The host ports come from `.env`. If you change an internal port, change it in both places.