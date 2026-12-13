# Traffic Visibility — Runbook

Every command, in order, so this can be reproduced or undone by hand. Spans two
repos: `dotfiles/server-setup` (the VPS) and `cv-astro` (the site).

- **Design:** [specs/2026-12-14-traffic-visibility-design.md](superpowers/specs/2026-12-14-traffic-visibility-design.md)
- **Plan:** [plans/2026-12-14-traffic-visibility.md](superpowers/plans/2026-12-14-traffic-visibility.md)
- **Baseline measurements:** `docs/traffic-baseline.md` (written in Phase 2)

## Access facts this runbook depends on

Established 2026-12-13 on the box:

| | |
|---|---|
| Host | `ssh hetzner1` (user `master`, groups `sudo users docker`) |
| Passwordless sudo | **No** — `sudo -n true` returns "interactive authentication is required" |
| `/opt/apps` | owned by `master` — writable, no sudo |
| `/srv`, `/etc/logrotate.d` | root-owned — **sudo required, so these steps are yours** |

That split is why the Traefik log went to `/opt/apps/traefik/log/` rather than
`/srv/traefik/`: the service already persists its certs to `./letsencrypt` in
the same directory, so the log sits beside them and needs no privilege to read.

Steps marked **[needs your sudo]** cannot be run from this session.

---

## Phase 1 — Traefik access log  ✅ done 2026-12-13

### 1.1 Archive the existing log *(do this first — it is the irreversible step)*

Traefik's access log lived on stdout, in the container's json-file. Recreating
the container starts a fresh one, so the six months existed only there.

```bash
ssh hetzner1 'mkdir -p ~/traefik-archive && docker logs traefik 2>/dev/null > ~/traefik-archive/traefik-access-2026-06-21-to-$(date +%F).log'
```

### 1.2 Verify the archive before going further

```bash
ssh hetzner1 'A=~/traefik-archive/traefik-access-*.log; wc -l < $A; grep -c "\"portfolio@docker\"" $A'
```

Measured: **751,826** total lines, **26,378** portfolio lines. If either comes
back materially lower, **stop — do not restart Traefik.**

### 1.3 Compress

```bash
ssh hetzner1 'gzip -9 ~/traefik-archive/traefik-access-*.log && ls -lh ~/traefik-archive/'
```

96 MB → 8.4 MB.

### 1.4 Back up the deployed compose

```bash
ssh hetzner1 'cp /opt/apps/traefik/docker-compose.yml ~/traefik-archive/docker-compose.yml.bak-$(date +%F)'
```

The deployed copy holds the real LE email and the bcrypt dashboard hash that
`infra/setup-traefik.sh` substituted in; the repo copy has placeholders. That
script is one-shot and interactive, so re-running it would re-prompt and
regenerate the dashboard credentials. **The deployed file is edited by hand and
the change mirrored into the repo** — accept the drift, do not re-run the script.

This backup is the rollback. To undo everything in Phase 1:

```bash
ssh hetzner1 'cp ~/traefik-archive/docker-compose.yml.bak-2026-12-13 /opt/apps/traefik/docker-compose.yml && cd /opt/apps/traefik && docker compose up -d'
```

### 1.5 Confirm the flag names against the actual binary

```bash
ssh hetzner1 'docker run --rm traefik:v3.7 --help 2>&1 | grep -iE "accesslog.(filepath|fields.headers)"'
```

Returned all three, and showed `--accesslog.fields.headers.defaultmode (Default: "drop")` —
which is precisely why every line for six months ended `"-" "-"`.

### 1.6 Apply the edit

```bash
ssh hetzner1 'mkdir -p /opt/apps/traefik/log && sed -i -e "/--accesslog=true/a\\      - \"--accesslog.filepath=/var/log/traefik/access.log\"\n      - \"--accesslog.fields.headers.names.User-Agent=keep\"\n      - \"--accesslog.fields.headers.names.Referer=keep\"" -e "\|./letsencrypt:/letsencrypt|a\\      - ./log:/var/log/traefik" /opt/apps/traefik/docker-compose.yml'
```

Then diff against the backup and confirm it added exactly four lines — three
flags and one volume.

### 1.7 Validate, then restart

```bash
ssh hetzner1 'cd /opt/apps/traefik && docker compose config >/dev/null && echo VALID'
ssh hetzner1 'cd /opt/apps/traefik && docker compose up -d && sleep 6 && docker ps --filter name=traefik --format "{{.Status}}"'
```

### 1.8 Verify every routed host — not just the portfolio

Traefik is the sole ingress for the whole box. Check the hosts whose containers
are actually running:

```bash
ssh hetzner1 'for h in traefik.cyberonix.dev firas-aen.portfolio.cyberonix.dev pkm.cyberonix.dev n8n.cyberonix.dev material-storybook.cyberonix.dev portainer.cyberonix.dev; do printf "%-40s %s\n" "$h" "$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 https://$h/)"; done'
```

Measured after the change: `401` (dashboard basic-auth working), `200`, `307`,
`200`, `200`, `200`. **On any connection failure, roll back via 1.4.**

Hosts for apps that are *not* running — `pad`, `budget`, `board`, `it`, `pdf`,
`draw`, `auth-cockpit` — correctly return 404 from Traefik. That is not a
regression; those containers have never been started on this box.

### 1.9 Verify the headers are captured

```bash
ssh hetzner1 'curl -s -H "User-Agent: plan-verification-ua" -H "Referer: https://example.invalid/check" https://firas-aen.portfolio.cyberonix.dev/ -o /dev/null; sleep 2; grep plan-verification-ua /opt/apps/traefik/log/access.log | tail -1'
```

Produced, for the first time in six months:

```
167.233.128.203 - - [13/Dec/2026:23:53:25 +0000] "GET / HTTP/2.0" 200 90017 "https://example.invalid/check" "plan-verification-ua" 15 "portfolio@docker" "http://172.18.0.3:80" 4ms
```

Note the field order — GoAccess needs it in Phase 3. There is **no Host field**,
only the router name (`portfolio@docker`), which is why per-app reports are
produced by filtering on router rather than by GoAccess's virtual-host panel.

### 1.10 Move the archive where the dashboard will read it

```bash
ssh hetzner1 'mkdir -p /opt/apps/traefik/log/archive && mv ~/traefik-archive/*.log.gz /opt/apps/traefik/log/archive/ && gzip -t /opt/apps/traefik/log/archive/*.log.gz && echo "integrity OK"'
```

### 1.11 Install log rotation  **[needs your sudo]**

Not yet done. Two commands:

```bash
sudo cp ~/resources/config/dotfiles/server-setup/infra/traefik/logrotate.conf /etc/logrotate.d/traefik
```

```bash
sudo logrotate -d /etc/logrotate.d/traefik
```

The second is a dry run — read its output before trusting it. Drop the `-d` to
apply for real.

Until this is installed, `/opt/apps/traefik/log/access.log` grows without bound.
It is not urgent (6 months was 96 MB raw against 110 GB free) but it is the only
thing bounding retention now that the json-file driver no longer sees these
lines.

**What the archive stanza does and does not do:** it deletes the raw
per-request lines after 90 days. GoAccess's persisted database and generated
report survive, keeping per-IP and per-path totals but not the per-request
timeline. "Ages out" therefore means the granular record goes and the aggregate
stays.

---

## Phases 2–5 — not yet run

Commands live in the plan, task by task. Each ends at a permission gate.

| Phase | Scope | Privilege |
|---|---|---|
| 2 | `nginx.conf` probe rules + real-IP logging, Traefik rate limit | None — local build and test, then `deploy.sh` |
| 3 | GoAccess dashboard at `traffic.cyberonix.dev` | **`sudo ./goaccess/setup.sh`** for `/srv/goaccess` |
| 4 | Umami at `analytics.cyberonix.dev` | **`sudo ./umami/setup.sh`** for `/srv/umami`, plus a DNS A record (grey cloud) |
| 5 | Analytics script on the VPS target only | None |

Phases 3 and 4 need a DNS **A record** each, pointing at the VPS,
**grey-clouded** — HTTP-01 cannot complete through Cloudflare's proxy.
