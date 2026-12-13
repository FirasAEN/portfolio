# Traffic Visibility and Bot Defence — Design

**Date:** 2026-12-14
**Status:** approved design, not yet planned
**Repos touched:** `cv-astro` (this one), `dotfiles/server-setup`

---

## Intent

Two questions, asked together:

1. **Who is visiting the portfolio, and can only I see that?**
2. **How do I guard it against bot sweeps?**

Both were answered from measurement rather than guesswork. The VPS already
holds six months of Traefik access logs, and reading them settled most of the
design: the portfolio takes **26,378 requests from 985 unique IPs** between
28 Aug and 13 Dec 2026, of which **21,517 (82%) are 404s** from vulnerability
scanners. Genuine browser traffic is roughly **203 page loads** across the
whole period, plus **152 CV PDF fetches**.

So the work is not "add analytics to a busy site". It is: make the small
amount of real traffic legible, and stop serving a designed 404 page to
scanners 21,517 times.

### Why now

The site is live on a hostname that recruiters are being sent to. Right now
there is no way to tell whether a given application was ever looked at, and no
visibility into the sweeps beyond raw log lines nobody reads.

---

## Goals

1. **Origin dashboard.** Country, city and network operator for requests,
   covering the six months of history already on disk, visible only to Firas.
2. **Per-page analytics going forward.** Which work entries get opened, where a
   visitor arrived from, on a dashboard that is his alone.
3. **Probes dropped, not served.** Known scanner paths get a closed connection
   instead of the full 404 page.
4. **Burst scanners rate-limited** at the proxy, before nginx is touched.
5. **Logs made useful and bounded** — user-agent and referrer captured, size
   capped.

## Non-goals

- **Identifying individuals.** Not technically available and not legally
  defensible. The most the dashboard will say is "a request from a Google Cloud
  range in Belgium". Per-visitor identity is out of scope by decision, not by
  omission.
- **Cloudflare's WAF / orange-clouding the record.** A bigger win than anything
  here, but it requires moving Traefik's ACME challenge from HTTP-01 to DNS-01,
  which affects every hostname on the box. Separate change, deliberately.
- **CrowdSec or fail2ban.** Worth revisiting once the dashboard shows whether
  the rate limit left anything worth banning.
- **Analytics on the GitHub Pages mirror's server side.** Pages gives no access
  logs; only the client-side script can cover it.
- **A consent banner.** Avoided by the design choices below, not by ignoring the
  question.

## Anti-goals

Things that would make this a failure even if they worked:

- **Any login in front of the public CV.** The portfolio's own compose file
  already carries a comment about this; it stays true.
- **Shipping visitor IPs to a third party.** `MainHead.astro` documents a
  deliberate decision to self-host fonts rather than send EU visitors' IPs to
  Google. Bolting on a hosted analytics service would contradict a stance the
  project has already taken and written down. Firas is based in France; GDPR is
  not hypothetical here.
- **A rate limit a real visitor could hit.** Measured headroom: scanners peak at
  **570 requests in a single second** from one IP; a genuine page load of this
  site pulls about **10 assets**. Any threshold between those is safe, so the
  limit is set near the human end of that gap, not near the scanner end.
- **Blocking legitimate crawlers.** Search and AI crawlers stay welcome; for a
  CV, being findable is the point.

---

## Constraints discovered

| Constraint | Consequence |
|---|---|
| Traefik is the only client that talks to the nginx container | `$remote_addr` is a Docker network address. Real client IPs need `set_real_ip_from` + `real_ip_header X-Forwarded-For`, or nginx logs are worthless. |
| Traefik's CLF access log drops request headers by default | All 26,378 portfolio lines end `"-" "-"`. No user-agent, no referrer, anywhere in six months. Needs explicit field config. |
| `json-file` log driver, no options, no `/etc/docker/daemon.json` | Six months of unbounded growth, 751,797 lines. Disk is fine (35G of 150G) but only moves one way. |
| DNS records are grey-clouded so HTTP-01 can reach Traefik | Traefik sees the true client IP, so the rate limit's default source criterion is correct **today**. If the record is ever orange-clouded it needs `ipStrategy.depth=1` or it will rate-limit Cloudflare itself. |
| Two deploy targets from one source | The analytics script URL must be absolute and host-independent, not base-aware like the rest of the asset URLs. |
| Box has 15.6 GB RAM, 13 GB available | The "memory is the tightest constraint" note in the Dockerfile is stale. Umami plus Postgres is immaterial. |
| House conventions in `server-setup/selfhosted/` | Per-app dir with `docker-compose.yml` + `README.md` + `setup.sh`; deployed copy at `/opt/apps/<app>`; data at `/srv/<app>`; external `web` network; `le` resolver; registered in `init.sh`'s app list and `manage.sh`'s usage text. |

---

## Approaches considered

The only genuinely open choice was the origin dashboard. The other four pieces
each had one sensible form, given the house conventions.

### A. GoAccess over the existing Traefik log — **chosen**

A container reads the log, resolves IPs against a local GeoIP database, and
writes a self-contained HTML report that Traefik serves behind the existing SSO
middleware. Regenerated on a cron.

- **For:** purpose-built for exactly this question. Backfills the six months
  already on disk — the only option that does. Geography resolved locally, so no
  IP leaves the box, consistent with the self-hosted-fonts decision. One
  container, no database.
- **Against:** needs a GeoIP database fetched and refreshed, and one log-format
  line to teach it Traefik's CLF dialect.

### B. Grafana + Loki + Promtail

- **For:** proper retention, arbitrary queries, alerting, every app on the box.
- **Against:** three containers and roughly 500 MB resident to answer a question
  about 26k requests a month. A telemetry platform where a report was asked for.
  Rejected as disproportionate, not as wrong.

### C. Bespoke report generator in the site's own typography

- **For:** would look like the portfolio.
- **Against:** reimplements GoAccess and becomes permanently ours to maintain.
  Rejected: the report is read by one person who does not need it to be pretty.

### Umami vs. the log dashboard

Kept both, because they answer different questions and neither substitutes for
the other:

- **GoAccess** reads server logs: every request including scanners, six months
  of history, origin network and geography. Blind to what a human did once the
  page loaded.
- **Umami** reads a browser script: which work entry was opened, referrer,
  session depth, for JS-enabled browsers only, starting the day it ships. Blind
  to everything that never executes JavaScript — which is 82% of this traffic.

---

## The design

Five workstreams. The first is a prerequisite for the second.

### 1. Make the Traefik log complete and bounded
**Repo:** `dotfiles/server-setup/infra/traefik/docker-compose.yml`

- Add access-log field configuration so `User-Agent` and `Referer` are kept.
  Without this the dashboard cannot separate a browser from a scanner except by
  path pattern, and can never attribute a visit to the link that produced it.
- Cap the log: `json-file` with explicit `max-size` and `max-file` on the
  Traefik service. Applied on the service rather than the daemon, so this change
  cannot alter logging behaviour for every other container on the box as a side
  effect.
- **Retention is a deliberate number, not a default.** Access logs holding IP
  addresses are personal data; keeping them indefinitely for a static CV site is
  not defensible. The cap doubles as the retention policy.

**Ordering note:** restarting Traefik with a new log config starts a fresh log
file. The existing six months must be copied aside **before** that restart, or
the history the dashboard was chosen for is gone. This is the one step in the
project with an irreversible failure mode.

### 2. GoAccess origin dashboard
**Repo:** `dotfiles/server-setup/selfhosted/goaccess/`

Standard app layout: `docker-compose.yml`, `README.md`, `setup.sh`; registered
in `init.sh` and `manage.sh`.

- **Input:** the Traefik container's JSON log, read-only, plus the archived
  history from step 1.
- **GeoIP:** DB-IP Lite City (mmdb, CC-BY-4.0) downloaded without an account,
  refreshed monthly. Chosen over MaxMind GeoLite2 specifically because MaxMind
  requires an account and a license key — one more secret to place by hand and
  one more thing to expire silently. MaxMind remains the fallback if DB-IP's
  resolution proves too coarse.
- **Output:** a static HTML report regenerated every 15 minutes by cron,
  following the existing `setup-*-cron.sh` pattern in `infra/`.
- **Serving:** nginx:alpine serving the report directory, routed at
  `traffic.cyberonix.dev`, gated by the `authentik@docker` middleware — the same
  gate `it-tools` and `excalidraw` use for stateless apps. Basic auth via the
  existing `gen-basicauth.sh` is the documented fallback if creating an
  Authentik Application is unwelcome.
- **Scope:** the report covers the whole box, with the portfolio readable as its
  own section. Restricting to one router would discard information already in
  the file for no gain.

**To verify during implementation:** whether the stock `allinurl/goaccess` image
is built against `libmaxminddb`. If not, a short Dockerfile on alpine with
`goaccess` and `libmaxminddb` replaces it. The plan should not assume this.

### 3. Umami
**Repo:** `dotfiles/server-setup/selfhosted/umami/`

- Umami plus its own Postgres, matching hedgedoc's shape exactly: DB on an
  `internal` network and never exposed to Traefik, app on both `web` and
  `internal`, data at `/srv/umami/database`.
- `POSTGRES_PASSWORD` and `APP_SECRET` in a deployed `.env`, never committed;
  `.env.example` committed. `setup.sh` refuses to overwrite an existing `.env`,
  and prints the ACTION REQUIRED banner hedgedoc's does.
- Routed at `analytics.cyberonix.dev`. Umami has its own login, so Authentik is
  left as the commented opt-in double-gate, exactly as hedgedoc documents it.
- **Default credentials must be changed on first login.** The README says so
  explicitly; Umami ships a known admin account.

### 4. Site instrumentation
**Repo:** `cv-astro` — `src/components/MainHead.astro`

- One script tag, absolute URL to `analytics.cyberonix.dev`, guarded so it does
  not load in dev. Local work must not pollute the numbers.
- It loads on **both** deploy targets. The Pages mirror is a real surface and
  the data goes to Firas's own box either way; this is the only instrumentation
  the mirror can have.
- The site currently sends no CSP header, so no CSP work is required. Worth
  recording that adding one later must account for this origin.
- **Umami's tracker is cookieless and stores no personal data**, which is what
  keeps a consent banner out of scope. That property is the reason for the
  choice and should not be traded away later without revisiting the banner
  question.

### 5. Bot defences
**Repo:** `cv-astro` — `nginx.conf` and `deploy/docker-compose.yml`

- **`return 444` on probe families**, drawn from what the logs actually show
  rather than a generic list: `.env` and its ~40 variants, `.git/`, `wp-*` and
  `wordpress`, `phpinfo`/`info.php`, `.aws/credentials`, `.config`, `.docker`,
  `actuator`, `credentials.json`. Each currently receives the full styled 404
  page — 6.2 KB gzipped, roughly **134 MB** of designed-404 delivered to
  scanners over the period.
- **Honest limitation:** 444 is an nginx-level response. The request still
  reaches Traefik to be routed, so these probes stay in the Traefik log and stay
  visible on the dashboard. That is desirable — seeing what is being attempted
  is useful — but it means 444 reduces bytes served, not log noise.
- **Access logging back on** in nginx, with `set_real_ip_from` for the Docker
  network and `real_ip_header X-Forwarded-For`, so the logged address is the
  visitor's and not Traefik's. Scoped to a bounded size the same way as step 1.
- **`add_header` trap:** nginx discards every inherited `add_header` in any
  location block that sets one of its own. The existing config repeats the
  security headers per location for this reason and carries a comment saying so.
  New location blocks must repeat them too.
- **Rate limit** as Traefik labels on the portfolio service: 30 requests/second
  average, burst 60. Derived from the measured gap between a 10-asset page load
  and a 570-request scanner second.

---

## Documentation

Required, not optional, and part of the definition of done:

- `cv-astro/README.md` — a section covering what is now logged, where the
  dashboards live, and what the 444 rules do.
- `cv-astro/deploy/README.md` — the rate-limit labels and the real-IP
  dependency on Traefik.
- `selfhosted/umami/README.md` — secrets to set before first start, the
  default-credential warning, the opt-in Authentik gate.
- `selfhosted/goaccess/README.md` — the GeoIP database and its refresh, the log
  input, the cron, the Authentik gate and the basic-auth fallback.
- `selfhosted/README.md` — both apps added to the table.
- `infra/README.md` — the Traefik access-log field change and the retention cap.

---

## Left to the builder

- Exact GoAccess log-format string for Traefik's CLF dialect, including the
  trailing router/service/duration fields.
- Whether the GoAccess image needs replacing with a local build for GeoIP.
- Cron interval tuning if 15 minutes proves noisy.
- The precise nginx `location` form for the probe families — a small number of
  regex blocks versus a long literal list. Prefer whichever keeps the log
  readable and the config legible; do not sacrifice the per-location header
  repetition to compact it.
- Whether the archived six-month history is fed to GoAccess as a one-off
  backfill into a persisted database or concatenated on each run.
