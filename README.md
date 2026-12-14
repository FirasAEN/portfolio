# cv-astro

Personal portfolio and CV site for François Abed El Nabi — Tech Lead & Full-Stack
Engineer, Grenoble.

Built with [Astro](https://astro.build) as a static site. No UI framework, no CSS
framework: styling is hand-rolled CSS custom properties in `src/styles/global.css`.

## Local development

```sh
npm install
npm run dev      # http://localhost:4321
```

| Command | Does |
| --- | --- |
| `npm run dev` | Dev server with HMR |
| `npm run build` | Type-check (`astro check`) then build to `dist/` |
| `npm run preview` | Serve the production build locally |

Node 22+ (`.nvmrc`, and `engines` in `package.json`).

## Deployment

The same source builds for two hosts, selected by the `DEPLOY_TARGET` env var
(see `TARGETS` in `astro.config.mjs`):

| target | host | base |
| --- | --- | --- |
| `vps` (default) | https://firas-aen.portfolio.cyberonix.dev | `/` |
| `pages` | https://firasaen.github.io/portfolio | `/portfolio` |

**VPS — the primary host.** Docker: node builds, nginx serves, Traefik routes.
The full runbook, including DNS and troubleshooting, is in
[`deploy/README.md`](deploy/README.md). Deploys are:

```bash
cd ~/projects/portfolio && deploy/deploy.sh
```

Not `/opt/apps/portfolio`, and no `sudo` — the checkout lives in `master`'s
home and that user is already in the `docker` group. The other self-hosted
apps do live under `/opt/apps`; this one does not, because it is built from
source rather than pulled.

**GitHub Pages — a mirror.** Pushing to **`dev`** triggers
`.github/workflows/deploy.yml`, which sets `DEPLOY_TARGET=pages`. Without that
env var CI would build the VPS variant and every asset path would 404 under
`/portfolio`. Note `main` is not the deploy branch.

Both builds emit the **VPS** URL as canonical, so the mirror consolidates into
the primary host rather than competing with it in search. `canonicalOrigin` in
`src/config/deploy.ts` is the single place that decides this.

An unrecognised `DEPLOY_TARGET` throws rather than falling back — a typo would
otherwise bake the wrong host into every canonical, sitemap entry and share card
on the site.

### The base path

The Pages target serves from a `/portfolio` sub-path, so **every internal URL
must go through `computeUrl()`** (`src/utils/computeUrl.ts`) even though the VPS
target serves from the root. There is no `<base>` tag — it was removed because it
silently rewrites every relative URL and cannot affect external stylesheets.

Background images live in `src/assets/` rather than `public/` for the same reason:
CSS `url()` resolves relative to the *stylesheet*, so an extracted stylesheet at
`/_astro/…` would resolve `assets/…` to the wrong place. Importing them through
Vite (`src/styles/backgrounds.ts`) yields absolute, base-aware, hashed URLs.

## Traffic and bot defence

Four out of five requests this site receives are scanners looking for files it
has never had: 21,517 of 26,378 over six months, each previously handed 7.2 KB
of styled 404 page — 147 MB in total. The measurements are in
[`docs/traffic-baseline.md`](docs/traffic-baseline.md).

**`nginx.conf` answers those with a 10-byte body.** Four regex rules cover
dot-prefixed paths (`.env` and its ~40 spellings, `.git/*`, `.aws/`), `.php`,
WordPress sweeps, and file extensions `dist/` has never contained (`.json`,
`.yml`, `.sql`, …).

They match **patterns, never directory prefixes**. The sweeps also hammer
`/config`, `/app`, `/api` and `/backend`; blocking those would work today and
silently 404 the first future route that uses one of those words. For the same
reason `.js` is excluded from the extension rule — a service worker has to sit
at the root to claim root scope.

> Adding a `manifest.json`, an `/api/*.json`, or any file with one of those
> extensions at the root will 404 until the rule is amended. Add a case to
> `scripts/test-nginx.sh` in the same commit.

**`deploy/docker-compose.yml` rate-limits the router** at 30/s sustained,
burst 60. A real page load is ~10 requests; the worst observed scanner managed
570 in one second from a single IP. This keys on the connecting IP, so the DNS
record must stay grey-clouded — see [`deploy/README.md`](deploy/README.md).

**Testing.** `npm test` runs Playwright against `scripts/serve-dist.mjs`, which
mirrors nginx's *route resolution only* and knows nothing about these rules.
The rules are covered by a separate harness that builds the real image:

```bash
bash scripts/test-nginx.sh
```

**Dashboards.** Traefik's access log is the source of truth, kept at
`/opt/apps/traefik/log/` on the VPS with a 90-day retention. GoAccess reads it
for origin and geography; Umami covers real visitors, and is loaded on the VPS
target only. Both are pending — see
[`docs/traffic-visibility-runbook.md`](docs/traffic-visibility-runbook.md).

## Content

All CV data lives in content collections, defined in `src/content.config.ts`:

| Collection | Source | Holds |
| --- | --- | --- |
| `work` | `src/content/work/*.md` | Project entries |
| `experience` | `src/data/experience.yaml` | Career history — **also the company registry** |
| `education` | `src/data/education.yaml` | Degrees |
| `skills` | `src/data/skills.yaml` | Expert / Working / Familiar tiers |
| `languages` | `src/data/languages.yaml` | Spoken languages |

`work` entries reference a company by the `experience` entry's `id`. That single
link drives the work-page filters, the card labels and accent colours, and the
timeline groupings — so adding a company means adding it to `experience.yaml` only.

Set `featured: true` (and optionally `order:`) on a `work` entry to surface it on
the homepage.

Derived lookups live in `src/utils/cv.ts`; prefer them over re-querying collections
in a page.
