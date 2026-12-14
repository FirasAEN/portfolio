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

### 1.11 Age out the archive  ✅ done 2026-12-14

```bash
scp infra/traefik/{logrotate.conf,archive-prune.cron,README.md,docker-compose.yml} hetzner1:~/infra/traefik/
ssh hetzner1 "crontab -l | { cat; grep -v '^#' ~/infra/traefik/archive-prune.cron; } | crontab -"
```

`find -mtime +90 -delete`, weekly, in `master`'s own crontab — no root needed,
since `master` owns the files. Verified the predicate matches the archive and
deletes nothing today (the file is 0 days old; it goes around mid-March 2027).

**This was logrotate's job until a dry run proved otherwise.** The original
stanza used `rotate 0` with `maxage 90`, but logrotate decides *whether* to act
from its period (`monthly`) and `rotate 0` deletes on the spot — `maxage` never
gets a say. The dry run said "no old logs will be kept", meaning the first
monthly run would have deleted all six months about two weeks early. logrotate
is the wrong tool for a file nothing writes to; `find -mtime` tests the file's
own age, which is the actual intent.

### 1.12 Install log rotation  **[needs your sudo]**

The only step left in Phase 1. `/etc/logrotate.d` is root-owned.

First, make the log directory non-group-writable — **this is required**, and
needs no sudo since `master` owns it:

```bash
chmod g-w /opt/apps/traefik/log
```

Then install:

```bash
sudo cp ~/infra/traefik/logrotate.conf /etc/logrotate.d/traefik
```

```bash
sudo logrotate -d /etc/logrotate.d/traefik
```

Note the path — `~/infra/traefik/`, on the **box**. An earlier version of this
runbook gave `~/resources/config/dotfiles/server-setup/infra/traefik/`, which is
the laptop path; the VPS carries only copies of `infra/` and `selfhosted/`, not
the repo. The `scp` in 1.11 put the file there.

**What each does:**

1. A plain file copy. `logrotate` is a stock utility run daily by
   `logrotate.timer`; on each run it reads every file in `/etc/logrotate.d/` and
   applies the rules inside. Copying the file there is the whole of
   "installing" it. Sudo is needed only because the directory is root-owned.
2. `-d` is debug: it parses the config, prints what it *would* do, and changes
   nothing — no rotation, no deletion. It is the check that a typo'd path or a
   bad directive is caught before the daily timer acts for real. Drop the `-d`
   to apply.

Expected output: `Handling 1 logs`, then
`(90 rotations), old logs are removed`.

**A non-root dry run is not sufficient.** Running as `master` it passed; the
first real `sudo logrotate -d` failed:

```
error: skipping "/opt/apps/traefik/log/access.log" because parent directory
has insecure permissions (It's world writable or writable by group which is
not "root") Set "su" directive in config file to tell logrotate which
user/group should be used for rotation.
```

As root, logrotate refuses to rotate a log whose parent directory a non-root
group can write — a symlink-attack vector. That check does not run when
logrotate itself is non-root, so the unprivileged dry run passed on a config
that could never work. Hence the `chmod g-w` above.

**Do not take the error's advice about `su`.** Traefik writes `access.log` as
`root:root`, so `su master master` would let logrotate read the file but not
truncate it, and `copytruncate` would fail with permission denied.
`log/archive/` stays group-writable on purpose — the prune cron runs as
`master`.

**What the rule does once live:** each day, if `access.log` is non-empty, copy
its contents aside and truncate the original to zero; gzip the previous day's;
keep 90; delete the 91st. `copytruncate` rather than rename-and-create because
Traefik holds the file open for the life of the process and has no reopen signal
— renaming would leave it writing to an unlinked inode and the new file
permanently empty.

Until this lands, `access.log` grows without bound. Not urgent — six months was
96 MB against 110 GB free — but it is the only thing bounding retention now that
the json-file driver no longer sees these lines.

---

## Phase 2 — nginx rules and rate limit  ✅ done 2026-12-14

All local except the deploy. No privilege needed anywhere.

### 2.1 Test harness first, and watch it fail

```bash
bash scripts/test-nginx.sh      # SKIP_BUILD=1 to reuse the last image
```

Against the unmodified image: **15 pass, 17 fail**, every failure on size
(19,821 bytes where under 32 is wanted) with the status already 404. That is
the baseline — it proves the harness detects the rules' absence rather than
just asserting status, which status alone cannot do since a dropped probe and
a rendered 404 both return 404.

### 2.2 Read the docker network subnet — do not assume it

```bash
ssh hetzner1 "docker network inspect web -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'"
```

Returned **172.18.0.0/16**, not the 172.16.0.0/12 that looks right. This goes
into `set_real_ip_from`. Get it wrong and every logged address stays Traefik's,
identically, forever.

### 2.3 Edit `nginx.conf`, then re-run

Four probe rules, real-IP resolution, and an access log. After: **49/49**.
`npm test` stays 24/24 — those run against `serve-dist.mjs` and prove the edits
needed no source change, not that the rules work.

### 2.4 Deploy

```bash
ssh hetzner1 'cd ~/projects/portfolio && deploy/deploy.sh'
```

**Not `/opt/apps/portfolio`, and no `sudo`** — the docs said both and both were
wrong. The live checkout is in `master`'s home; `master` is in the `docker`
group. Following the old instructions would have cloned a second copy, as root,
into a directory `deploy.sh` does not use. Corrected in six places.

`deploy.sh` does `git reset --hard origin/dev`, so **push before deploying**.

### 2.5 Verify against the live site

```bash
for p in / /work/keycloak /.env /credentials.json /no-such-page /.well-known/acme-challenge/x /config.js; do
  printf '%-35s %s\n' "$p" "$(curl -s -o /dev/null -w '%{http_code} %{size_download}B' https://firas-aen.portfolio.cyberonix.dev$p)"
done
```

Measured: `/` 200, `/work/keycloak` 200, probes **404 10B**, a genuine miss
**404 19821B**, ACME and `/config.js` both 19821B (exempt by design).

Real IPs reaching nginx:

```bash
ssh hetzner1 'docker logs portfolio 2>&1 | tail -5'
```

Shows the client's public address, not `172.18.0.x`, with the user-agent.

### 2.6 Prove the rate limit engages and recovers

`-o /dev/null` applies only to curl's FIRST URL — pass many URLs to one curl
and the rest dump to stdout, which silently wrecks the counting pipeline. Use
separate processes:

```bash
ssh hetzner1 'H=https://firas-aen.portfolio.cyberonix.dev
seq 1 150 | xargs -P 50 -I{} curl -s -o /dev/null -w "%{http_code}\n" "$H/?x={}" | sort | uniq -c'
```

Measured: **91 × 200, 59 × 429**, and a normal request 3 seconds later returns
200 — the bucket refills at 30/s. A real page load is 7 requests against a
burst of 60, confirmed in a browser with every asset 200 and no console errors.

---

## Phases 3–5 — not yet run

Commands live in the plan, task by task. Each ends at a permission gate.

| Phase | Scope | Privilege |
|---|---|---|
| 3 | GoAccess dashboard at `stats.portfolio.cyberonix.dev` | **`sudo ./goaccess/setup.sh`** for `/srv/goaccess` |
| 4 | Umami at `analytics.cyberonix.dev` | **`sudo ./umami/setup.sh`** for `/srv/umami`, plus a DNS A record (grey cloud) |
| 5 | Analytics script on the VPS target only | None |

Phases 3 and 4 need a DNS **A record** each, pointing at the VPS,
**grey-clouded** — HTTP-01 cannot complete through Cloudflare's proxy.
