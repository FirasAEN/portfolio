# Traffic Baseline

The measurements the traffic-visibility design rests on. Re-derived from the
archived Traefik access log on 2026-12-14, so these are the figures as
confirmed, not as first estimated.

**Source:** `/opt/apps/traefik/log/archive/traefik-access-2026-06-21-to-2026-12-13.log.gz`
(8.4 MB gzipped, 96 MB raw, 751,826 lines across every app on the box).

Reference only. The nginx rules derive from *patterns*, never from this list of
paths — see [the design](superpowers/specs/2026-12-14-traffic-visibility-design.md).

## Portfolio traffic

| | |
|---|---|
| Requests | **26,378** |
| Unique client IPs | **985** |
| Window | 28 Aug 2026 17:15 UTC – 13 Dec 2026 21:51 UTC |
| Bytes served | **251.5 MB** |

Only 28 Aug, not 21 Jun: the portfolio router was added later than Traefik.

### Status codes

| Status | Count | |
|---|---|---|
| 404 | **21,517** | **82% of all portfolio traffic** |
| 200 | 4,477 | |
| 405 | 193 | method not allowed — POST/PUT probes |
| 206 | 95 | range requests, mostly the CV PDF |
| 304 | 87 | |
| 400 | 7 | |
| 413 | 2 | payload too large — upload attempts |

Four out of five requests to this site are for something that does not exist.

### What a real visit looks like

Every line in this archive predates the user-agent fix, so there is no UA to
filter on. A static site's only real-browser signal is whether the client came
back for the CSS and fonts — scanners do not.

| | |
|---|---|
| IPs that fetched an `/_astro/` asset | **254** |
| `/_astro/` fetches | 1,239 |
| 200s on an HTML route | 1,768 |
| CV PDF fetches | **152** |

> **Correction.** The design doc said "~203 real browser page loads". That
> figure is not reproducible from the log and has been corrected: 254 is the
> count of distinct IPs that fetched a stylesheet or font, which is the
> defensible proxy. The 1,768 HTML 200s include scanners hitting `/`
> repeatedly, so it overstates real visits.

### Peak scanner burst

| Requests in one second | IP | When |
|---|---|---|
| **570** | 34.78.77.104 | 10 Dec 04:45:21 |
| 570 | 104.155.39.213 | 04 Dec 08:57:07 |
| 527 | 34.34.175.237 | 01 Dec 14:05:42 |

A real page load is ~10 requests. **That two-orders-of-magnitude gap is what
sets the rate limit** at average 30/s, burst 60 — comfortably above any human
visit, far below any of these.

## What the probes ask for

Top 404 paths:

```
 168 /.env               84 /.env.backup       80 /phpinfo.php
 150 /.git/config        83 /.env.bak          80 /.env.prod
  90 /backend/.env       82 /api/.env          77 /info.php
  89 /.env.local         82 /.env.old          76 /app/.env
  87 /.env.production    81 /.env.save         75 /config/.env
                         81 /.env.dev          75 /.env.example
```

The `.env` family alone spans ~40 spellings. This is why the rule is a pattern
and not a list.

### Coverage of the three nginx rules

| Rule | 404s matched |
|---|---|
| `(?:^\|/)\.(?!well-known)` — any dot-segment | **11,508** |
| `\.php$` | 1,851 |
| `^/(wp-\|wordpress)` | 688 |
| **Union** (paths can match more than one) | **13,824 of 21,517 — 64%** |

Mean 404 response is **7,177 bytes** on the wire (gzipped). The three rules
would have cut **94.6 MB** of the 147.3 MB served to 404s.

### The 36% deliberately left alone

7,693 404s match none of the three rules. The top of that tail:

```
  70 /_profiler/phpinfo   48 /docker-compose.yml   44 /env
  67 /phpinfo             48 /config.js            44 /appsettings.Production.json
  65 /credentials.json    46 /config.yaml          43 /env.txt
  57 /config.json         45 /secrets.json         42 /env.js
  51 /appsettings.json    45 /database.sql         42 /config.env
```

Flat credential-file names with no dot-segment and no `.php`. Blocking them by
prefix — `/config`, `/app`, `/api`, `/backend` — is exactly the mistake the
design rules out: each is a plausible future route, and the failure would be
silent.

**But they share something the site does not:** their extensions. `dist/`
contains only `html, woff2, woff, png, xml, css, txt, svg, pdf, ico` — no
`.json`, `.yml`, `.yaml`, `.sql`, `.ini`, `.bak`. An extension rule is a
pattern, not a prefix, so it fits the design's own test. Noted here as a
candidate; not implemented, because the plan specifies three rules.

## Queries

Run against the portfolio-only extract:

```bash
A=/opt/apps/traefik/log/archive/traefik-access-2026-06-21-to-2026-12-13.log.gz
zcat $A | grep '"portfolio@docker"' > /tmp/pf.log

awk '{print $1}' /tmp/pf.log | sort -u | wc -l          # unique IPs
awk '{print $9}' /tmp/pf.log | sort | uniq -c | sort -rn # status codes
awk '$9==404 {print $7}' /tmp/pf.log | sort | uniq -c | sort -rn | head -25
awk '{print $1, $4}' /tmp/pf.log | sort | uniq -c | sort -rn | head  # peak second
awk '$9==404 {s+=$10} END {printf "%.1f MB\n", s/1048576}' /tmp/pf.log
awk '$7 ~ /^\/_astro\//{print $1}' /tmp/pf.log | sort -u | wc -l     # real-browser IPs

grep -cP '(^|/)\.(?!well-known)' paths.txt   # NB: -P, not -E — needs the lookahead
```

Field positions are Traefik's CLF: `$1` IP, `$4` timestamp, `$7` URI, `$9`
status, `$10` bytes. There is **no Host field** — `$12` is the router name,
which is what the `portfolio@docker` filter keys on.
