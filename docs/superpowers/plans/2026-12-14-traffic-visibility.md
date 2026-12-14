# Traffic Visibility and Bot Defence — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the portfolio's real traffic legible to Firas alone, and stop serving a designed 404 page to vulnerability scanners.

**Architecture:** Two dashboards over two sources — GoAccess over Traefik's access log for origin and geography (including six months of backfill), Umami over a cookieless browser script for per-page behaviour. Defences at two layers: a Traefik rate limit at the edge, and an empty-body 404 in nginx for probe patterns that can never be a real route here.

**Tech Stack:** Traefik v3.7, nginx:1.29-alpine, GoAccess, Umami v2 + Postgres, DB-IP Lite City mmdb, Astro 7, Docker Compose, logrotate.

**Spec:** [docs/superpowers/specs/2026-12-14-traffic-visibility-design.md](../specs/2026-12-14-traffic-visibility-design.md) — read its **Decisions after review** section first; it records four choices Firas made and nine the builder check raised.

## Global Constraints

- **Never put a login in front of the public CV.** `deploy/docker-compose.yml` carries this as a comment; it stays true.
- **No visitor IP leaves the box.** GeoIP resolves against a local mmdb; analytics is self-hosted. Continues the self-hosted-fonts decision documented in `src/components/MainHead.astro`.
- **Probes get `return 404 "Not Found\n"`, never `return 444`.** A closed connection reads as a backend failure to Traefik, which logs 502 — inverting the dashboard's headline signal permanently.
- **Probe rules match patterns, never directory prefixes.** `/config`, `/app`, `/src`, `/api`, `/backend` are all measured probe prefixes *and* plausible future routes.
- **Rate limit: 30 req/s average, burst 60.** Measured: scanners peak at 570 requests/second from one IP; a real page load is ~10 assets.
- **Traefik's client IP is true only while records are grey-clouded.** If ever orange-clouded, the rate limit needs `ipStrategy.depth=1`.
- **Analytics loads on the VPS target only**, never on the Pages mirror. Umami cannot retroactively split one website's rows by hostname.
- **The dashboard shows raw IPs with reverse-DNS.** Firas's decision; it is gated behind Authentik and no address leaves the box.
- **Retention:** Traefik log rotated daily, 90 kept, compressed. The six-month archive ages out at 90 days as well. Umami rows pruned at 12 months.
- **House conventions** (`server-setup/selfhosted/`): per-app dir with `docker-compose.yml` + `README.md` + `setup.sh`; deployed to `/opt/apps/<app>`; data at `/srv/<app>`; external `web` network; `le` cert resolver; registered in `init.sh` and `manage.sh`.
- **`.env` files are never committed.** `.env.example` is. `setup.sh` refuses to overwrite an existing `.env`.
- **nginx `add_header` does not inherit** into a location that sets its own. Every location repeats the three security headers.
- **Claude applies the VPS changes over SSH** (`ssh hetzner1`). Every step that touches a deployed file copies it aside first and has a verified restore path.
- **There is no passwordless sudo on the box.** `/opt/apps` is owned by `master` and is writable from this session; `/srv` and `/etc/logrotate.d` are not. Steps needing root are Firas's to run, and are marked as such in the runbook.
- **Every executed command is recorded** in `docs/traffic-visibility-runbook.md` with the output it produced and its rollback, so any phase can be reproduced or undone by hand.
- **Each phase ends at a permission gate.** Do not start the next phase without Firas saying so.

## Review Focus

Five failure modes the spec implies that no obvious task would exercise. Each has a test attached to the task that owns the code.

1. **A probe rule swallowing a real route.** The site serves `/work/<slug>` for 18 slugs plus `/about`, `/timeline`. Task 3 tests every real route against the rules.
2. **Security headers lost in a new location block.** nginx discards inherited `add_header` in any location that sets one. Task 3 asserts all three headers on every served route, the empty 404 included.
3. **The rate limit counting Traefik instead of the client.** If the source criterion resolves to the proxy, one scanner throttles every visitor at once. Task 4 verifies the limit triggers per-IP.
4. **The analytics script reaching the Pages mirror.** Gating is by build-time target, so a mistake is invisible until mirror traffic appears in the numbers — unfixable afterwards. Task 7 asserts the script is **absent** from a `DEPLOY_TARGET=pages` build and present in a `vps` one.
5. **The GoAccess report reachable before its gate is attached.** It contains raw visitor IPs. Task 5 asserts an unauthenticated request is refused *before* a report is ever generated with real data.

---

## File Structure

**`dotfiles/server-setup/`**
- Modify: `infra/traefik/docker-compose.yml` — access-log filepath + fields, log volume
- Create: `infra/traefik/logrotate.conf` — rotation for the new log file
- Modify: `infra/README.md` — the field change, retention, and the documented drift
- Create: `selfhosted/goaccess/{docker-compose.yml,setup.sh,README.md}`
- Create: `selfhosted/umami/{docker-compose.yml,.env.example,setup.sh,README.md}`
- Modify: `selfhosted/{init.sh,manage.sh,README.md}` — register both apps

**`cv-astro/`**
- Modify: `nginx.conf` — real-IP resolution, access log, probe rules
- Modify: `deploy/docker-compose.yml` — rate-limit labels
- Modify: `src/components/MainHead.astro` — analytics script, VPS-target-gated
- Modify: `src/config/deploy.ts` — expose the target to the layout
- Create: `scripts/test-nginx.sh` — container-level test for nginx.conf
- Create: `docs/traffic-baseline.md` — the measured analysis, as reference
- Modify: `scripts/serve-dist.mjs` — comment correction
- Modify: `tests/behaviour.spec.ts` — analytics script assertions
- Modify: `README.md`, `deploy/README.md`

---

## Phase 1 — Preserve the history, then make the log complete and reachable

The only phase with an irreversible failure mode, on the one component whose breakage takes the whole box offline. Traefik is the single ingress for Authentik, the pads, the budget app and the portfolio.

### Task 1: Archive the log, move it to a real path, widen its fields

**Files:**
- Modify: `infra/traefik/docker-compose.yml`
- Create: `infra/traefik/logrotate.conf`
- Modify: `infra/README.md`

**Interfaces:**
- Produces: `/srv/goaccess/archive/traefik-access-2026-06-21-to-<today>.log.gz` — plain CLF, and `/srv/traefik/log/access.log` — plain CLF, live. Both consumed by Task 5.

- [ ] **Step 1: Archive before touching anything**

```bash
sudo mkdir -p /srv/goaccess/archive /srv/traefik/log
docker logs traefik 2>/dev/null > /srv/goaccess/archive/traefik-access-2026-06-21-to-$(date +%F).log
```

`docker logs` unwraps the JSON envelope, so the output is plain CLF ready for GoAccess.

- [ ] **Step 2: Verify the archive is complete before proceeding**

```bash
wc -l /srv/goaccess/archive/traefik-access-*.log
grep -c '"portfolio@docker"' /srv/goaccess/archive/traefik-access-*.log
```

Expected: at least 751,797 lines total and at least 26,378 portfolio lines. **If either is lower, stop** — do not restart Traefik. Then `gzip` the archive.

- [ ] **Step 3: Back up the deployed compose file**

```bash
sudo cp /opt/apps/traefik/docker-compose.yml /opt/apps/traefik/docker-compose.yml.bak-$(date +%F)
```

The deployed copy holds the LE email and the bcrypt dashboard hash that `infra/setup-traefik.sh` substituted in; the repo copy has placeholders. Re-running that script would re-prompt and regenerate the dashboard credentials, so **the change is hand-applied to the deployed file and mirrored into the repo**. This backup is the restore path.

- [ ] **Step 4: Edit the deployed file, then mirror into the repo**

Add to the `command:` list:

```
- "--accesslog.filepath=/var/log/traefik/access.log"
- "--accesslog.fields.headers.names.User-Agent=keep"
- "--accesslog.fields.headers.names.Referer=keep"
```

and bind-mount `/srv/traefik/log:/var/log/traefik` on the `traefik` service.

The filepath is what makes this project possible: on stdout the log lives at a path keyed by container ID, which changes on every recreate — a bind mount to it would go stale at this very step and the dashboard would stop updating silently. Mounting the containers directory instead would hand GoAccess every other container's logs, Authentik and both Postgres instances included.

- [ ] **Step 5: Validate the config without committing to it**

```bash
docker run --rm traefik:v3.7 --help 2>&1 | grep -c 'accesslog.fields.headers.names'
```

Expected: non-zero. The flag names come from Traefik's v3.3 CLI reference and were not verified against a v3.7 binary. If the grep is empty, find the accepted spelling from that `--help` output before touching the running service.

- [ ] **Step 6: Apply, and verify the service came back**

```bash
cd /opt/apps/traefik && docker compose up -d && sleep 5
docker logs traefik 2>&1 | tail -20
curl -s -o /dev/null -w '%{http_code}\n' https://firas-aen.portfolio.cyberonix.dev/
```

Expected: no `unknown flag` or decode error, and `200`. **On any failure, restore immediately** from the Step 3 backup and `docker compose up -d` before diagnosing — every app on the box is behind this container.

- [ ] **Step 7: Verify the new fields appear in the new file**

```bash
curl -sH 'User-Agent: plan-verification' https://firas-aen.portfolio.cyberonix.dev/ -o /dev/null
sudo tail -1 /srv/traefik/log/access.log
```

Expected: the line exists in the file (not just stdout) and contains `plan-verification` rather than the `"-" "-"` that all 26,378 previous lines carried.

- [ ] **Step 8: Add rotation**

`infra/traefik/logrotate.conf` for `/srv/traefik/log/access.log`: daily, `rotate 90`, `compress`, `missingok`, `notifempty`, `copytruncate`. Install to `/etc/logrotate.d/traefik` and dry-run with `logrotate -d`.

`copytruncate` because Traefik holds the file open and has no reopen signal. Ninety days is the retention policy, not a disk guard — access logs hold IP addresses.

- [ ] **Step 9: Document and commit**

In `infra/README.md`: the headers kept and why, the filepath change and why stdout does not work, the 90-day policy, the archive's location and that it is the only record of that period, and **the documented drift** between the deployed Traefik compose and the repo copy.

```bash
git add infra/traefik/docker-compose.yml infra/traefik/logrotate.conf infra/README.md
git commit -m "feat(traefik): log to a real path, keep user-agent and referer, rotate at 90 days"
```

**GATE — stop and report. Do not start Phase 2 without permission.**

---

## Phase 2 — nginx: real IPs, logging, and dropped probes

Independent of every other phase and testable locally against a real container. Highest immediate value.

### Task 2: A container-level test for nginx.conf

The Playwright suite runs against `scripts/serve-dist.mjs`, a node mirror of nginx's route resolution — it cannot exercise nginx directives at all. This task builds the harness Task 3 is verified by.

**Files:**
- Create: `scripts/test-nginx.sh`
- Create: `docs/traffic-baseline.md`
- Modify: `scripts/serve-dist.mjs` (header comment only)

**Interfaces:**
- Produces: `scripts/test-nginx.sh`, run with no arguments, exit 0 on pass and non-zero with a per-case diagnostic otherwise. Builds the image, runs it on port 8099, curls each case, removes the container on exit including on failure.

- [ ] **Step 1: Write the failing test**

Assert against the built image:

| Request | Expected |
|---|---|
| `/` | 200, all three security headers |
| `/work/keycloak` and `/work/keycloak/` | 200 — real routes must survive the rules |
| `/about`, `/timeline` | not 404 (Astro emits redirect pages, so 200 or 301) |
| `/no-such-page` | 404, body is the styled page, all three headers |
| an `/_astro/` asset from `dist/` | 200, `Cache-Control` contains `immutable`, all three headers |
| `/.env`, `/.env.production`, `/backend/.env`, `/api/.env` | 404 with body `Not Found`, **under 32 bytes** |
| `/.git/config`, `/.git/HEAD`, `/.aws/credentials` | same |
| `/phpinfo.php`, `/index.php`, `/wp-login.php` | same |
| `/wordpress/`, `/wp-admin/` | same |
| `/.well-known/acme-challenge/x` | 404 **with the styled page** — not dropped |
| `/robots.txt`, `/sitemap-index.xml` | 200 |

The size assertion is the real check: status alone cannot distinguish a dropped probe from a rendered 404. Use `curl -s -o /dev/null -w '%{http_code} %{size_download}'`.

- [ ] **Step 2: Run it against the unmodified image to watch it fail**

```bash
bash scripts/test-nginx.sh
```

Expected: status cases pass; every probe case FAILS on size — ~6.2 KB of styled 404 instead of under 32 bytes. This baseline proves the test detects the rules' absence.

- [ ] **Step 3: Save the measured analysis as reference**

`docs/traffic-baseline.md`: the figures this design rests on (26,378 requests, 985 IPs, 21,517 404s, ~203 real page loads, 152 CV fetches, the 570-request peak second), the top probe paths and prefix families, and the queries used. Reference only — the nginx rules derive from patterns, not from this list.

- [ ] **Step 4: Correct the `serve-dist.mjs` comment**

Its header claims it mirrors `nginx.conf`. After Task 3 that holds for route resolution only. Add a line saying probe-path handling is nginx-only and covered by `scripts/test-nginx.sh`.

- [ ] **Step 5: Commit**

```bash
git add scripts/test-nginx.sh scripts/serve-dist.mjs docs/traffic-baseline.md
git commit -m "test: add container-level nginx.conf test harness"
```

### Task 3: Real-IP resolution, access logging, and probe rules

**Files:**
- Modify: `nginx.conf`
- Test: `scripts/test-nginx.sh`

- [ ] **Step 1: Read the `web` network's subnet from the VPS**

```bash
ssh hetzner1 "docker network inspect web -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'"
```

Use the returned CIDR literally. Do not assume `172.16.0.0/12`.

- [ ] **Step 2: Add real-IP resolution and the access log**

At the top of the `server` block: `set_real_ip_from <subnet>;`, `real_ip_header X-Forwarded-For;`, `real_ip_recursive on;`. Replace `access_log off;` with a named format carrying `$remote_addr $request $status $body_bytes_sent $http_referer $http_user_agent`, to stdout.

Traefik is the only client that reaches this container and no host port is published, so the trusted-proxy set is exactly that subnet. Without these lines every logged address is Docker-internal.

**Nothing consumes this log.** GoAccess reads Traefik's. It exists for `docker logs portfolio`, and specifically to see the real path behind a request the dashboard can only show as a dropped probe. The container stays volume-less as its compose file intends, so the log dies with each deploy — accepted, not overlooked.

- [ ] **Step 3: Add the probe rules**

Three location blocks returning `404 "Not Found\n"`, placed **before** `location /`:

- `location ~ (?:^|/)\.(?!well-known)` — any dot-prefixed path segment at any depth. One rule covers `.env` and its ~40 variants including the nested forms, `.git/*`, `.aws/credentials`, `.config`, `.docker`, `.github`: over half of all probes measured.
- `location ~ \.php$` — the site has no PHP. Covers `phpinfo.php`, `info.php`, `wp-login.php`.
- `location ~ ^/(wp-|wordpress)` — the remaining WordPress sweeps.

`return 404 "<text>"` with a body argument bypasses `error_page`, which is what makes the response empty rather than the 6.2 KB styled page.

**Match patterns, never directory prefixes.** The sweeps also hit `/config`, `/app`, `/src`, `/api`, `/admin`, `/backend` — blocking those would work today and silently 404 the first future route using one. Real routes: `/`, `/404`, `/about`, `/timeline`, `/work/` and 18 `/work/<slug>`, plus `/_astro/`, `/cv/`, `robots.txt`, `sitemap*.xml`, the favicons.

Not `return 444`: a closed connection reads as a backend failure to Traefik, which answers and logs 502. Near-identical byte saving, at the cost of a permanent wall of 5xx against our own service on the dashboard.

- [ ] **Step 4: Check the headers survived**

A `return 404 "..."` location sends no `add_header`, which is fine — but nginx discards every inherited `add_header` in any location that sets one of its own, and the existing config repeats the three security headers per-location for exactly that reason. Confirm all three original locations still repeat them and that the Step 2 log directive displaced nothing.

- [ ] **Step 5: Run the test to verify it passes**

```bash
bash scripts/test-nginx.sh
```

Expected: every case passes — `/work/keycloak` 200, `/.well-known/acme-challenge/x` served the styled page, every probe under 32 bytes.

- [ ] **Step 6: Run the existing suite**

```bash
npm test
```

Expected: 24/24. These exercise `serve-dist.mjs`, so they prove the edits needed no source change — not that the rules work.

- [ ] **Step 7: Commit**

```bash
git add nginx.conf
git commit -m "feat(nginx): resolve real client IPs, log requests, drop probe sweeps"
```

### Task 4: Traefik rate limit on the portfolio router

**Files:**
- Modify: `deploy/docker-compose.yml`, `deploy/README.md`, `README.md`

- [ ] **Step 1: Add the middleware labels**

A `portfolio-ratelimit` rateLimit middleware — `average=30`, `burst=60`, `period=1s` — attached to the `portfolio` router. Keep the existing no-auth-middleware comment; add below it.

- [ ] **Step 2: Note the Cloudflare dependency in `deploy/README.md`**

The default source criterion uses the connecting IP, true only while the record is grey-clouded (required today for HTTP-01). Orange-clouding it without `ipStrategy.depth=1` would treat Cloudflare's edge as one client and throttle every visitor at once.

- [ ] **Step 3: Deploy and verify the limit triggers**

```bash
ssh hetzner1 "cd /opt/apps/portfolio && sudo deploy/deploy.sh"
for i in $(seq 1 100); do curl -s -o /dev/null -w '%{http_code} ' https://firas-aen.portfolio.cyberonix.dev/; done; echo
```

Expected: a run of `200` then `429` once the burst is spent.

- [ ] **Step 4: Verify a real page load is untouched**

Load the site in a browser and confirm every asset returns 200 — a page load is ~10 requests against a burst of 60.

- [ ] **Step 5: Document and commit**

Start the `README.md` section: what is logged now, what the probe rules drop and why they are patterns, and where the dashboards will live.

```bash
git add deploy/docker-compose.yml deploy/README.md README.md
git commit -m "feat(deploy): rate-limit the portfolio router at 30/s"
```

**GATE — stop and report. Do not start Phase 3 without permission.**

---

## Phase 3 — GoAccess origin dashboard

### Task 5: GoAccess app, GeoIP database, cron, and gate

**Files:**
- Create: `selfhosted/goaccess/{docker-compose.yml,setup.sh,README.md}`
- Modify: `selfhosted/{init.sh,manage.sh,README.md}`

**Interfaces:**
- Consumes: `/srv/traefik/log/access.log` and `/srv/goaccess/archive/*.log.gz` from Task 1.
- Produces: `traffic.cyberonix.dev` serving `/srv/goaccess/report/`.

- [ ] **Step 1: Confirm the image has GeoIP support before designing around it**

```bash
ssh hetzner1 "docker run --rm allinurl/goaccess:latest --version | grep -i maxmind"
```

Expected: a line mentioning `libmaxminddb`. **If absent**, replace the image with a short Dockerfile on `alpine` installing `goaccess` and `libmaxminddb`, and record that in the README. Do not assume.

- [ ] **Step 2: Confirm the log format parses**

GoAccess ships a predefined `TRAEFIKCLF` format. Verify against real lines:

```bash
ssh hetzner1 "zcat /srv/goaccess/archive/*.log.gz | head -1000 | docker run --rm -i allinurl/goaccess:latest - --log-format=TRAEFIKCLF -o /dev/null"
```

Expected: no parse errors. If it fails, write an explicit `--log-format` covering Traefik's trailing router/service/duration fields and record the string in the README.

- [ ] **Step 3: Fetch the GeoIP database**

DB-IP Lite City mmdb (CC-BY-4.0, no account) to `/srv/goaccess/geoip/dbip-city-lite.mmdb`. Chosen over MaxMind GeoLite2 because that needs an account and a license key that expires silently.

- [ ] **Step 4: Write the compose file**

Two services, following the `hedgedoc` shape:
- a GoAccess run reading `/srv/traefik/log/access.log` and the archive **read-only**, resolving against the mmdb, writing into `/srv/goaccess/report/`
- `nginx:alpine` serving `/srv/goaccess/report` read-only on port 80, routed at `traffic.cyberonix.dev`, on `web`

House Traefik labels (`websecure`, `tls`, `le`) plus `authentik@docker` as the router middleware — the gate `it-tools` and `excalidraw` use. The report holds raw visitor IPs and has no login of its own.

Two reports: box-wide, and portfolio-only from lines matching `"portfolio@docker"`. Traefik's CLF has no Host field, so GoAccess's per-virtual-host panel cannot separate the apps; filtering on router name can.

Raw IPs and reverse-DNS stay enabled — Firas's decision, recorded in the spec.

- [ ] **Step 5: Verify the gate refuses an unauthenticated request — before real data exists**

With the report directory holding only a placeholder:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://traffic.cyberonix.dev/
```

Expected: `302` to the Authentik flow, or `401`/`403`. **A `200` means the gate is not attached — fix it before generating a report containing real IPs.** If creating an Authentik Application is unwelcome, use `../gen-basicauth.sh` with a `basicauth` middleware and record that in the README.

- [ ] **Step 6: Backfill and read the report**

Run GoAccess over archive plus live log. Open `traffic.cyberonix.dev` and confirm the geography and ASN panels are populated and the portfolio report is separate.

- [ ] **Step 7: Schedule regeneration and the database refresh**

A cron every 15 minutes following the existing `infra/setup-*-cron.sh` pattern, plus a monthly mmdb refresh.

- [ ] **Step 8: Write `setup.sh` and register the app**

`setup.sh` copies compose to `/opt/apps/goaccess/`, creates `/srv/goaccess/{report,geoip,archive}`, idempotent. Add `goaccess` to `init.sh`'s `apps=(...)`, to `manage.sh`'s usage text, and to the `selfhosted/README.md` table.

- [ ] **Step 9: Write `README.md` and commit**

Cover: the log inputs and why they are read-only, the GeoIP database and refresh, both cron jobs, the Authentik gate and basic-auth fallback, the two reports and why filtering replaces the host panel, and that the archive is the only copy of pre-Phase-1 history.

```bash
git add selfhosted/goaccess selfhosted/init.sh selfhosted/manage.sh selfhosted/README.md
git commit -m "feat(goaccess): add origin dashboard over the Traefik access log"
```

**GATE — stop and report. Do not start Phase 4 without permission.**

---

## Phase 4 — Umami

### Task 6: Umami, Postgres, and a retention prune

**Files:**
- Create: `selfhosted/umami/{docker-compose.yml,.env.example,setup.sh,README.md}`
- Modify: `selfhosted/{init.sh,manage.sh,README.md}`

**Interfaces:**
- Produces: `analytics.cyberonix.dev`, and a website ID consumed by Task 7. **The ID exists only after the website is created in Umami's UI, so Task 7 cannot be built before this task is live.**

- [ ] **Step 1: Write the compose file, mirroring hedgedoc**

`ghcr.io/umami-software/umami:postgresql-latest` plus `postgres:17-alpine`. DB on an `internal` network only, never exposed to Traefik; app on both `web` and `internal`. Data at `/srv/umami/database`. App port 3000, routed at `analytics.cyberonix.dev`.

Umami has its own login, so leave `authentik@docker` as the commented opt-in double-gate — same shape and explanation as hedgedoc's.

- [ ] **Step 2: Write `.env.example` with `POSTGRES_PASSWORD` and `APP_SECRET`**

Referenced from compose with the `${VAR:?message}` form hedgedoc uses, so a missing secret fails at `up` rather than starting a broken container.

- [ ] **Step 3: Write `setup.sh`**

Copy compose + `.env.example` to `/opt/apps/umami/`, create `/srv/umami/database`, never overwrite an existing `.env`, print hedgedoc's ACTION REQUIRED banner when `.env` is absent.

- [ ] **Step 4: Add DNS and deploy**

`analytics.cyberonix.dev` → VPS IP, **grey cloud** (HTTP-01 cannot complete through the proxy). Then `sudo ./umami/setup.sh`, create `.env`, `./manage.sh umami up`.

- [ ] **Step 5: Verify, change the default credentials, create the website**

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://analytics.cyberonix.dev/
```

Expected: `200`. Umami ships a known default admin account — **change the password on first login before anything else**, then add `firas-aen.portfolio.cyberonix.dev` as a website and record its ID for Task 7. One website only; the Pages mirror is not instrumented.

- [ ] **Step 6: Add the retention prune**

A monthly cron deleting pageview rows older than 12 months. Umami ships no prune, so without this its Postgres grows forever and the retention policy would cover one log and not the other. Verify with a dry-run `SELECT count(*)` against the same predicate before the first `DELETE` runs.

- [ ] **Step 7: Write `README.md` and commit**

Cover: both secrets and how to generate them, the default-credential warning, the opt-in Authentik gate, the grey-cloud DNS requirement, the prune cron, and that the tracker is cookieless — the reason no consent banner is required, to be revisited if that changes.

```bash
git add selfhosted/umami selfhosted/init.sh selfhosted/manage.sh selfhosted/README.md
git commit -m "feat(umami): add self-hosted analytics with a 12-month prune"
```

**GATE — stop and report. Do not start Phase 5 without permission.**

---

## Phase 5 — Site instrumentation

### Task 7: The analytics script, VPS target only

**Files:**
- Modify: `src/components/MainHead.astro`, `src/config/deploy.ts`
- Modify: `tests/behaviour.spec.ts`, `README.md`

**Interfaces:**
- Consumes: the website ID from Task 6.

- [ ] **Step 1: Write the failing tests**

In `tests/behaviour.spec.ts`:
- a `vps` build contains exactly one script whose `src` is the absolute `analytics.cyberonix.dev` URL, carrying `defer` and the website ID
- a `DEPLOY_TARGET=pages` build contains **no** such script — the mirror must stay uninstrumented, and a mistake here is unfixable once mirror rows exist
- with the host blocked via `page.route()` returning `abort`, the page still renders its hero heading and logs no console error

The third matters most: a tracker that can break a CV page is worse than no tracker.

- [ ] **Step 2: Run them to verify they fail**

```bash
npx playwright test tests/behaviour.spec.ts -g analytics
```

Expected: FAIL — no such script tag.

- [ ] **Step 3: Expose the target from `src/config/deploy.ts`**

The file already derives per-target values from `DEPLOY_TARGET`. Add whatever the layout needs to ask "is this the VPS build?" in the same style, rather than reading the env var a second time in the component.

- [ ] **Step 4: Add the script tag to `MainHead.astro`**

Absolute URL — **not** `computeUrl`, which would base-prefix it — with `defer`, emitted only for the VPS target and only when `import.meta.env.PROD`, so local work does not pollute the numbers.

Add a comment in the file's existing voice: why a script on another origin is consistent with the self-hosted-fonts decision directly above it (the data goes to Firas's own box), and why the mirror is excluded (Umami cannot split one website's rows by hostname afterwards).

- [ ] **Step 5: Run the tests to verify they pass**

```bash
npx playwright test tests/behaviour.spec.ts -g analytics
```

Expected: PASS.

- [ ] **Step 6: Run the full suite**

```bash
npm test
```

Expected: all pass, including the existing assertion at `tests/behaviour.spec.ts:78` that no response returns >= 400.

- [ ] **Step 7: Deploy and confirm a real visit is recorded**

```bash
ssh hetzner1 "cd /opt/apps/portfolio && sudo deploy/deploy.sh"
```

Load the site, then confirm the visit appears in Umami. Then load the Pages mirror and confirm it does **not**.

- [ ] **Step 8: Document and commit**

Finish the `README.md` section from Task 4: both dashboard URLs, what each answers, why the mirror is uninstrumented, and what neither can tell him — per-visitor identity is out of scope by decision.

```bash
git add src/components/MainHead.astro src/config/deploy.ts tests/behaviour.spec.ts README.md
git commit -m "feat: record page views in self-hosted analytics on the VPS target"
```

**GATE — final. Report what shipped and what the first days of data show.**

---

## Not in this plan

Ruled out in the spec; recorded so they are not mistaken for oversights.

- Cloudflare's WAF and orange-clouding (needs DNS-01 across every hostname on the box)
- CrowdSec or fail2ban (revisit once the dashboard shows what the rate limit left)
- Making `infra/setup-traefik.sh` idempotent (added scope on the one component whose breakage takes the box offline; the drift is documented instead)
- Any per-visitor identification
- A consent banner (avoided by the cookieless choice, not ignored)

---

## Amendments during execution

**Host name.** Every reference to `traffic.cyberonix.dev` in Task 3 now means
`stats.portfolio.cyberonix.dev`. See the spec's amendments for why.

**The gate.** Task 3's `authentik@docker` middleware and its outpost router are
replaced by a `basicauth` middleware reading `GOACCESS_BASICAUTH` from `.env`.
Authentik has been stopped on the box since mid-2026. The verification step is
unchanged in intent but now expects `401` rather than `302`.

**Log paths.** The plan places the log at `/srv/traefik/log/access.log` and the
archive under `/srv/goaccess/archive/`. Phase 1 actually landed them at
`/opt/apps/traefik/log/access.log` and `/opt/apps/traefik/log/archive/`, beside
Traefik's certificates. `generate-report.sh` uses the real paths.

**Two GeoIP databases, not one.** DB-IP City Lite carries no ASN data, so the
ASN panel rendered empty. `refresh-geoip.sh` fetches city and ASN databases and
both are mounted; GoAccess accepts `--geoip-database` more than once.
