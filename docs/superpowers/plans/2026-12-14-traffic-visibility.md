# Traffic Visibility and Bot Defence — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the portfolio's real traffic legible to Firas alone, and stop serving a designed 404 page to vulnerability scanners.

**Architecture:** Two dashboards reading two different sources — GoAccess over Traefik's existing access log for origin and geography (including six months of backfill), Umami over a cookieless browser script for per-page behaviour. Defences sit at two layers: a Traefik rate limit at the edge and `return 444` in nginx for probe patterns that can never be a real route on this site.

**Tech Stack:** Traefik v3.7, nginx:1.29-alpine, GoAccess, Umami v2 + Postgres, DB-IP Lite City mmdb, Astro 7, Docker Compose.

**Spec:** [docs/superpowers/specs/2026-12-14-traffic-visibility-design.md](../specs/2026-12-14-traffic-visibility-design.md)

## Global Constraints

- **Never put a login in front of the public CV.** `deploy/docker-compose.yml` carries this as a comment; it stays true.
- **No visitor IP leaves the box.** GeoIP resolves against a local mmdb; analytics is self-hosted. This continues the decision documented in `src/components/MainHead.astro` about self-hosting fonts.
- **Rate limit: 30 req/s average, burst 60.** Measured: scanners peak at 570 requests/second from one IP; a real page load is ~10 assets.
- **Traefik's client IP is true only while records are grey-clouded.** If ever orange-clouded, the rate limit needs `ipStrategy.depth=1`.
- **House conventions** (`server-setup/selfhosted/`): per-app dir with `docker-compose.yml` + `README.md` + `setup.sh`; deployed to `/opt/apps/<app>`; data at `/srv/<app>`; external `web` network; `le` cert resolver; registered in `init.sh` and `manage.sh`.
- **`.env` files are never committed.** `.env.example` is. `setup.sh` must refuse to overwrite an existing `.env`.
- **nginx `add_header` does not inherit** into a location that sets its own. Every new location block repeats the three security headers.
- **Each phase ends at a permission gate.** Do not start the next phase without Firas saying so.

## Review Focus

Five failure modes the spec implies that no obvious task would otherwise exercise. Each has a test attached to the task that owns the code.

1. **A probe rule swallowing a real route.** The site serves `/work/<slug>` for 18 slugs plus `/about`, `/timeline`. A broad prefix block (`/config`, `/app`, `/src`) would be one future route away from a silent 404. Task 3 tests every real route against the rules.
2. **Security headers lost in a new location block.** nginx discards inherited `add_header` in any location that sets one. Task 3 asserts all three headers on every served route after the change.
3. **The rate limit counting Traefik instead of the client.** If the source criterion resolves to the proxy, one scanner throttles every visitor at once. Task 4 verifies the limit triggers per-IP.
4. **The analytics script breaking the page when its host is down.** A blocking or throwing tracker on a CV site is worse than no tracker. Task 6 asserts the page renders and no console error surfaces with the host unreachable.
5. **The GoAccess report reachable before its gate is attached.** It contains visitor IPs. Task 5 asserts an unauthenticated request is refused before the report is ever generated with real data.

---

## File Structure

**`dotfiles/server-setup/`**
- Modify: `infra/traefik/docker-compose.yml` — access-log fields, log size cap
- Modify: `infra/README.md` — the field change and retention policy
- Create: `selfhosted/goaccess/{docker-compose.yml,setup.sh,README.md}`
- Create: `selfhosted/umami/{docker-compose.yml,.env.example,setup.sh,README.md}`
- Modify: `selfhosted/init.sh` — add both to the `apps=(...)` array
- Modify: `selfhosted/manage.sh` — add both to the usage text
- Modify: `selfhosted/README.md` — add both to the app table

**`cv-astro/`**
- Modify: `nginx.conf` — real-IP resolution, access log, probe rules
- Modify: `deploy/docker-compose.yml` — rate-limit labels
- Modify: `src/components/MainHead.astro` — analytics script tag
- Create: `scripts/test-nginx.sh` — container-level test for nginx.conf
- Modify: `scripts/serve-dist.mjs` — comment correction (probe rules are nginx-only)
- Modify: `tests/behaviour.spec.ts` — analytics script assertions
- Modify: `README.md`, `deploy/README.md`

---

## Phase 1 — Preserve the history, then make the log complete

The only step in this project with an irreversible failure mode. Restarting Traefik with new log config starts a fresh file; the six months the dashboard was chosen for exist only in the current one.

### Task 1: Archive the existing log and widen Traefik's fields

**Files:**
- Modify: `infra/traefik/docker-compose.yml`
- Modify: `infra/README.md`

**Interfaces:**
- Produces: `/srv/goaccess/archive/traefik-access-2026-06-21-to-<today>.log` — plain CLF lines, consumed by Task 5.

- [ ] **Step 1: Archive before touching anything**

On the VPS, as root. Write the archive to `/srv/goaccess/archive/` (create it), stripping the Docker JSON wrapper so GoAccess reads plain CLF:

```bash
sudo mkdir -p /srv/goaccess/archive
docker logs traefik 2>/dev/null > /srv/goaccess/archive/traefik-access-2026-06-21-to-$(date +%F).log
```

- [ ] **Step 2: Verify the archive is complete before proceeding**

```bash
wc -l /srv/goaccess/archive/traefik-access-*.log
grep -c '"portfolio@docker"' /srv/goaccess/archive/traefik-access-*.log
```

Expected: at least 751,797 lines total and at least 26,378 portfolio lines. **If either number is lower, stop** — do not restart Traefik.

- [ ] **Step 3: Add access-log fields and a size cap to the Traefik service**

In `infra/traefik/docker-compose.yml`, add to the `command:` list:

```
- "--accesslog.fields.headers.names.User-Agent=keep"
- "--accesslog.fields.headers.names.Referer=keep"
```

and add a `logging:` block to the `traefik` service: driver `json-file`, `max-size: 50m`, `max-file: "3"`.

The cap is the retention policy, not a disk guard. Current volume is ~230 bytes/line and roughly 750k lines per six months; adding user-agent and referrer will roughly double line length, so 150 MB is about three months of history. Access logs hold IP addresses, which are personal data — indefinite retention for a static CV site is not defensible.

Set this on the service, not in `/etc/docker/daemon.json`, so it cannot silently change logging for every other container on the box.

- [ ] **Step 4: Apply and verify the flags are accepted**

```bash
cd /opt/apps/traefik && docker compose up -d && sleep 5 && docker logs traefik 2>&1 | tail -20
```

Expected: no `unknown flag` or `failed to decode` error. Traefik's flag names were taken from the v3.3 CLI reference, not verified against a v3.7 binary — if rejected, check `docker run --rm traefik:v3.7 --help | grep accesslog` for the accepted spelling before improvising.

- [ ] **Step 5: Verify the new fields actually appear**

Request the site, then read the line back:

```bash
curl -sH 'User-Agent: plan-verification' https://firas-aen.portfolio.cyberonix.dev/ -o /dev/null
docker logs traefik 2>&1 | grep plan-verification | tail -1
```

Expected: the line contains `plan-verification` rather than the `"-" "-"` that every one of the previous 26,378 lines carried.

- [ ] **Step 6: Document and commit**

Record in `infra/README.md`: which headers are kept and why, the retention cap and the reasoning, and the archive's location and purpose.

```bash
git add infra/traefik/docker-compose.yml infra/README.md
git commit -m "feat(traefik): keep user-agent and referer in access logs, cap retention"
```

**GATE — stop here and report. Do not start Phase 2 without permission.**

---

## Phase 2 — nginx: real IPs, logging, and dropped probes

Independent of every other phase and fully testable locally against a real container. Highest immediate value.

### Task 2: A container-level test for nginx.conf

The Playwright suite runs against `scripts/serve-dist.mjs`, a node mirror of nginx's route resolution — it cannot exercise nginx directives at all. This task builds the harness the next two tasks are verified by.

**Files:**
- Create: `scripts/test-nginx.sh`
- Modify: `scripts/serve-dist.mjs` (header comment only)

**Interfaces:**
- Produces: `scripts/test-nginx.sh`, exit 0 on pass, non-zero with a per-case diagnostic on failure. Run with no arguments. Builds the image, runs it on port 8099, curls each case, removes the container on exit including on failure.

- [ ] **Step 1: Write the failing test**

`scripts/test-nginx.sh` asserts, against the built image:

| Request | Expected |
|---|---|
| `/` | 200, and all three security headers present |
| `/work/keycloak` | 200 (real route, must survive the probe rules) |
| `/work/keycloak/` | 200 (trailing-slash form) |
| `/about`, `/timeline` | 301 or 200 — whichever the redirects produce; assert not 404 |
| `/no-such-page` | 404, body is the styled 404 page, all three headers present |
| `/_astro/` asset from `dist/` | 200 with `Cache-Control: ...immutable` and all three headers |
| `/.env` | connection closed — `curl` exit code 52 |
| `/backend/.env`, `/.env.production`, `/.git/config` | exit 52 |
| `/phpinfo.php`, `/index.php` | exit 52 |
| `/wp-login.php`, `/wordpress/` | exit 52 |
| `/.well-known/acme-challenge/x` | **404, not dropped** |
| `/robots.txt`, `/sitemap-index.xml` | 200 |

Use `curl -s -o /dev/null -w '%{http_code}'` for status cases and bare `curl -s`, capturing `$?`, for the drop cases.

- [ ] **Step 2: Run it against the unmodified image to watch it fail**

```bash
bash scripts/test-nginx.sh
```

Expected: the status cases pass, every `exit 52` case FAILS with 404 — the probe rules do not exist yet. This is the baseline that proves the test can detect their absence.

- [ ] **Step 3: Correct the `serve-dist.mjs` comment**

Its header claims it mirrors `nginx.conf`. After Task 3 that is only true of route resolution. Add one line saying probe-path dropping is nginx-only and covered by `scripts/test-nginx.sh`.

- [ ] **Step 4: Commit**

```bash
git add scripts/test-nginx.sh scripts/serve-dist.mjs
git commit -m "test: add container-level nginx.conf test harness"
```

### Task 3: Real-IP resolution, access logging, and probe rules

**Files:**
- Modify: `nginx.conf`
- Test: `scripts/test-nginx.sh` (from Task 2)

**Interfaces:**
- Consumes: `scripts/test-nginx.sh`.

- [ ] **Step 1: Read the `web` network's subnet from the VPS**

```bash
docker network inspect web -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'
```

Use the returned CIDR literally in the next step. Do not assume `172.16.0.0/12`.

- [ ] **Step 2: Add real-IP resolution and the access log**

At the top of the `server` block in `nginx.conf`:
- `set_real_ip_from <subnet from Step 1>;`
- `real_ip_header X-Forwarded-For;`
- `real_ip_recursive on;`
- Replace `access_log off;` with a log to `/var/log/nginx/access.log` in a format carrying `$remote_addr`, `$request`, `$status`, `$body_bytes_sent`, `$http_referer`, `$http_user_agent`.

Traefik is the only client that reaches this container and no host port is published, so the trusted-proxy set is exactly that subnet. Without these three lines every logged address is a Docker-internal one.

- [ ] **Step 3: Add the probe rules**

Two location blocks returning 444, placed **before** `location /`:

- Any path with a dot-prefixed segment, except `.well-known`: regex `(?:^|/)\.(?!well-known)`. This single rule covers `.env` and its ~40 variants at any depth (`/backend/.env`, `/api/.env`), plus `/.git/*`, `/.aws/credentials`, `/.config`, `/.docker`, `/.github` — well over half of all probes measured.
- Any `.php` request: regex `\.php$`. The site has no PHP; this covers `/phpinfo.php`, `/index.php`, `/wp-login.php`.

Plus a literal-prefix rule for `wp-` and `wordpress`.

**Match on patterns that can never be a real route here, never on directory prefixes.** The measured probes include `/config`, `/app`, `/src`, `/api`, `/admin`, `/backend` — blocking those prefixes would work today and silently 404 the first future route that used one. Real routes are `/`, `/404`, `/about`, `/timeline`, `/work/` and 18 `/work/<slug>` paths, plus `/_astro/`, `/cv/`, `robots.txt`, `sitemap*.xml`, and the favicons.

444 closes the connection without a response. Each of these currently receives the full styled 404 page — 6.2 KB gzipped, about 134 MB delivered to scanners over the measured period.

- [ ] **Step 4: Check the headers survived**

A 444 location needs no headers — it sends no response. The risk is the opposite one: nginx discards every inherited `add_header` in any location that sets one of its own, so the existing config repeats the three security headers per-location and carries a comment saying so. Confirm all three locations still repeat them, and that the access-log directive added in Step 2 did not displace any.

- [ ] **Step 5: Run the test to verify it passes**

```bash
bash scripts/test-nginx.sh
```

Expected: every case passes, including `/.well-known/acme-challenge/x` returning 404 rather than being dropped, and `/work/keycloak` returning 200.

- [ ] **Step 6: Run the existing suite to confirm nothing regressed**

```bash
npm test
```

Expected: 24/24 pass. These exercise `serve-dist.mjs`, so they prove the nginx edits did not require a source change, not that the rules work.

- [ ] **Step 7: Commit**

```bash
git add nginx.conf
git commit -m "feat(nginx): resolve real client IPs, log requests, drop probe sweeps"
```

### Task 4: Traefik rate limit on the portfolio router

**Files:**
- Modify: `deploy/docker-compose.yml`
- Modify: `deploy/README.md`

- [ ] **Step 1: Add the middleware labels**

On the `portfolio` service, a `portfolio-ratelimit` rateLimit middleware with `average=30`, `burst=60`, `period=1s`, attached to the `portfolio` router.

Keep the existing comment about no auth middleware intact — add below it, do not replace it.

- [ ] **Step 2: Note the Cloudflare dependency in `deploy/README.md`**

The default source criterion uses the connecting IP, which is the true client only while the record is grey-clouded (required today for HTTP-01). Orange-clouding it without adding `ipStrategy.depth=1` would rate-limit Cloudflare's edge as a single client and throttle every visitor at once.

- [ ] **Step 3: Deploy and verify the limit triggers**

```bash
cd /opt/apps/portfolio && sudo deploy/deploy.sh
for i in $(seq 1 100); do curl -s -o /dev/null -w '%{http_code} ' https://firas-aen.portfolio.cyberonix.dev/; done; echo
```

Expected: a run of `200` then `429` once the burst is spent.

- [ ] **Step 4: Verify a normal page load is untouched**

```bash
curl -s https://firas-aen.portfolio.cyberonix.dev/ -o /dev/null -w '%{http_code}\n'
```

Expected: `200`. Then load the site in a browser and confirm every asset returns 200 — a real page load is ~10 requests against a burst of 60.

- [ ] **Step 5: Document in `README.md` and commit**

Add a section covering what is logged now, what the 444 rules drop, and where the two dashboards live (name them; Phases 3 and 4 create them).

```bash
git add deploy/docker-compose.yml deploy/README.md README.md
git commit -m "feat(deploy): rate-limit the portfolio router at 30/s"
```

**GATE — stop here and report. Do not start Phase 3 without permission.**

---

## Phase 3 — GoAccess origin dashboard

### Task 5: GoAccess app, GeoIP database, cron, and gate

**Files:**
- Create: `selfhosted/goaccess/docker-compose.yml`
- Create: `selfhosted/goaccess/setup.sh`
- Create: `selfhosted/goaccess/README.md`
- Modify: `selfhosted/init.sh`, `selfhosted/manage.sh`, `selfhosted/README.md`

**Interfaces:**
- Consumes: `/srv/goaccess/archive/*.log` from Task 1.
- Produces: `traffic.cyberonix.dev` serving `/srv/goaccess/report/index.html`.

- [ ] **Step 1: Confirm the image has GeoIP support before designing around it**

```bash
docker run --rm allinurl/goaccess:latest --version | grep -i geoip
```

Expected: a line mentioning `libmaxminddb`. **If absent**, replace the image with a short Dockerfile on `alpine` installing `goaccess` and `libmaxminddb`, and say so in the README. Do not proceed on the assumption.

- [ ] **Step 2: Confirm the Traefik log format is recognised**

GoAccess ships a predefined `TRAEFIKCLF` format. Verify it parses a real line from the archive:

```bash
head -1000 /srv/goaccess/archive/traefik-access-*.log | docker run --rm -i allinurl/goaccess:latest - --log-format=TRAEFIKCLF -o /dev/null
```

Expected: no "unable to parse" errors. If it fails, write an explicit `--log-format` for Traefik's trailing router/service/duration fields and record the string in the README.

- [ ] **Step 3: Fetch the GeoIP database**

DB-IP Lite City, mmdb, CC-BY-4.0, no account required, to `/srv/goaccess/geoip/dbip-city-lite.mmdb`. Chosen over MaxMind GeoLite2 specifically because MaxMind requires an account and a license key that expires silently.

- [ ] **Step 4: Write the compose file**

Two services, following the `hedgedoc` shape:
- a GoAccess run that reads the Traefik container's JSON log read-only plus the archive, resolves against the mmdb, and writes `/srv/goaccess/report/index.html`
- `nginx:alpine` serving `/srv/goaccess/report` read-only, port 80, routed at `traffic.cyberonix.dev`, on the `web` network

Traefik labels per house pattern (`websecure`, `tls`, `le`). Attach `authentik@docker` as the router's middleware — the same gate `it-tools` and `excalidraw` use. The report contains visitor IP addresses and has no login of its own.

- [ ] **Step 5: Verify the gate refuses an unauthenticated request — before real data exists**

With the report directory holding only a placeholder:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://traffic.cyberonix.dev/
```

Expected: `302` to the Authentik flow, or `401`/`403`. **A `200` means the gate is not attached — fix it before generating a report with real IPs in it.** If creating an Authentik Application is unwelcome, use `../gen-basicauth.sh` and a `basicauth` middleware instead, and record that choice in the README.

- [ ] **Step 6: Backfill the history and read the report**

Run GoAccess over the archive plus the live log. Open `traffic.cyberonix.dev` and confirm the geography and ASN panels are populated and the portfolio's traffic is visible.

- [ ] **Step 7: Schedule regeneration**

A cron entry every 15 minutes, following the existing `infra/setup-*-cron.sh` pattern. Also schedule a monthly mmdb refresh.

- [ ] **Step 8: Write `setup.sh` and register the app**

`setup.sh` copies the compose file to `/opt/apps/goaccess/`, creates `/srv/goaccess/{report,geoip,archive}`, and is idempotent. Add `goaccess` to `init.sh`'s `apps=(...)` array, to `manage.sh`'s usage text, and to the `selfhosted/README.md` table.

- [ ] **Step 9: Write `README.md` and commit**

Cover: the log input and why it is read-only, the GeoIP database and its refresh, the cron, the Authentik gate and the basic-auth fallback, and that the archive is the only copy of pre-Phase-1 history.

```bash
git add selfhosted/goaccess selfhosted/init.sh selfhosted/manage.sh selfhosted/README.md
git commit -m "feat(goaccess): add origin dashboard over the Traefik access log"
```

**GATE — stop here and report. Do not start Phase 4 without permission.**

---

## Phase 4 — Umami

### Task 6: Umami app and Postgres

**Files:**
- Create: `selfhosted/umami/{docker-compose.yml,.env.example,setup.sh,README.md}`
- Modify: `selfhosted/init.sh`, `selfhosted/manage.sh`, `selfhosted/README.md`

**Interfaces:**
- Produces: `analytics.cyberonix.dev`, and a website ID used by Task 7.

- [ ] **Step 1: Write the compose file, mirroring hedgedoc exactly**

`ghcr.io/umami-software/umami:postgresql-latest` plus `postgres:17-alpine`. DB on an `internal` network only and never exposed to Traefik; app on both `web` and `internal`. Data at `/srv/umami/database`. App port 3000, routed at `analytics.cyberonix.dev`.

Umami has its own login, so leave `authentik@docker` as the commented opt-in double-gate — copy hedgedoc's commented block and its explanation verbatim in shape.

- [ ] **Step 2: Write `.env.example` with `POSTGRES_PASSWORD` and `APP_SECRET`**

Both referenced from compose with the `${VAR:?message}` form hedgedoc uses, so a missing secret fails loudly at `up` rather than starting a broken container.

- [ ] **Step 3: Write `setup.sh`**

Copy compose + `.env.example` to `/opt/apps/umami/`, create `/srv/umami/database`, never overwrite an existing `.env`, and print hedgedoc's ACTION REQUIRED banner when `.env` is absent.

- [ ] **Step 4: Add the DNS A record and deploy**

`analytics.cyberonix.dev` → VPS IP, **grey cloud** (HTTP-01 cannot complete through the proxy). Then `sudo ./umami/setup.sh`, create `.env`, `./manage.sh umami up`.

- [ ] **Step 5: Verify it serves and change the default credentials**

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://analytics.cyberonix.dev/
```

Expected: `200`. Umami ships a known default admin account — **change the password on first login before adding the website**, then add `firas-aen.portfolio.cyberonix.dev` and note its website ID for Task 7.

- [ ] **Step 6: Write `README.md` and commit**

Cover: the two secrets and how to generate them, the default-credential warning, the opt-in Authentik gate, the DNS grey-cloud requirement, and that the tracker is cookieless — which is the reason no consent banner is required and must be revisited if that ever changes.

```bash
git add selfhosted/umami selfhosted/init.sh selfhosted/manage.sh selfhosted/README.md
git commit -m "feat(umami): add self-hosted analytics"
```

**GATE — stop here and report. Do not start Phase 5 without permission.**

---

## Phase 5 — Site instrumentation

### Task 7: The analytics script tag

**Files:**
- Modify: `src/components/MainHead.astro`
- Modify: `tests/behaviour.spec.ts`
- Modify: `README.md`

**Interfaces:**
- Consumes: the website ID from Task 6.

- [ ] **Step 1: Write the failing tests**

In `tests/behaviour.spec.ts`:
- the built page contains exactly one script whose `src` is the absolute `analytics.cyberonix.dev` URL, carrying `defer` and the website ID
- with that host blocked via `page.route()` returning `abort`, the page still renders its hero heading and reports no console error

The second is the one that matters: a tracker that can break a CV page is worse than no tracker.

- [ ] **Step 2: Run them to verify they fail**

```bash
npx playwright test tests/behaviour.spec.ts -g analytics
```

Expected: FAIL — no such script tag.

- [ ] **Step 3: Add the script tag to `MainHead.astro`**

Absolute URL (not `computeUrl` — it must not be base-prefixed), `defer`, guarded by `import.meta.env.PROD` so local work does not pollute the numbers. It loads on **both** deploy targets: the Pages mirror is a real surface and this is the only instrumentation it can have.

Add a comment in the file's existing voice explaining why this third-party-looking origin is consistent with the self-hosted-fonts decision directly above it — the data goes to Firas's own box.

- [ ] **Step 4: Run the tests to verify they pass**

```bash
npx playwright test tests/behaviour.spec.ts -g analytics
```

Expected: PASS.

- [ ] **Step 5: Run the full suite**

```bash
npm test
```

Expected: all pass, including the existing assertion at `tests/behaviour.spec.ts:78` that no response returns >= 400 — the new script must not 404 on either target.

- [ ] **Step 6: Deploy and confirm a real visit is recorded**

```bash
cd /opt/apps/portfolio && sudo deploy/deploy.sh
```

Load the site in a browser, then confirm the visit appears in Umami.

- [ ] **Step 7: Document and commit**

Finish the `README.md` section started in Task 4: both dashboard URLs, what each answers, and what neither can tell him — per-visitor identity is out of scope by decision.

```bash
git add src/components/MainHead.astro tests/behaviour.spec.ts README.md
git commit -m "feat: record page views in self-hosted analytics"
```

**GATE — final. Report what shipped, and what the first days of data show.**

---

## Not in this plan

Recorded so they are not mistaken for oversights — each was ruled out in the spec:

- Cloudflare's WAF and orange-clouding (needs DNS-01 across every hostname on the box)
- CrowdSec or fail2ban (revisit once the dashboard shows what the rate limit left)
- Any per-visitor identification
- A consent banner (avoided by the cookieless choice, not ignored)
