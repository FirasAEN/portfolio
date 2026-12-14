#!/usr/bin/env bash
#
# Container-level test for nginx.conf.
#
# The Playwright suite runs against scripts/serve-dist.mjs, a node mirror of
# nginx's ROUTE RESOLUTION. It knows nothing about nginx directives, so it
# cannot see a probe rule, a header, or a cache policy. This builds the real
# image and asks the real nginx.
#
# Run:  bash scripts/test-nginx.sh
#       SKIP_BUILD=1 bash scripts/test-nginx.sh   # reuse the last built image
#
# Exit 0 if every case passes, 1 otherwise, with a per-case diagnostic.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="cv-astro-nginx-test"
NAME="cv-astro-nginx-test"
PORT="${PORT:-8099}"
BASE="http://127.0.0.1:${PORT}"

PASS=0
FAIL=0
FAILURES=()

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM

ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILURES+=("$1 -- $2"); printf '  \033[31mFAIL\033[0m  %s\n        %s\n' "$1" "$2"; }

# expect <desc> <path> <status-regex> [size-op size-value]
#   size-op is -lt or -gt, compared against %{size_download}
expect() {
  local desc="$1" path="$2" want="$3" op="${4:-}" bound="${5:-}"
  local out code size
  out=$(curl -s -o /dev/null -w '%{http_code} %{size_download}' "${BASE}${path}" 2>/dev/null)
  code="${out% *}"; size="${out#* }"
  if ! [[ "$code" =~ ^(${want})$ ]]; then
    bad "$desc" "GET $path -> status $code, wanted $want"
    return
  fi
  if [[ -n "$op" ]] && ! [ "$size" "$op" "$bound" ]; then
    bad "$desc" "GET $path -> $size bytes, wanted $op $bound (status $code was correct)"
    return
  fi
  ok "$desc${op:+ (${size}B)}"
}

# expect_headers <desc> <path> [extra-substring]
expect_headers() {
  local desc="$1" path="$2" extra="${3:-}"
  local hdrs missing=()
  hdrs=$(curl -s -D - -o /dev/null "${BASE}${path}" 2>/dev/null)
  for h in "Cache-Control" "X-Content-Type-Options" "Referrer-Policy"; do
    grep -qi "^${h}:" <<<"$hdrs" || missing+=("$h")
  done
  if (( ${#missing[@]} )); then
    bad "$desc" "GET $path missing header(s): ${missing[*]}"
    return
  fi
  if [[ -n "$extra" ]] && ! grep -qi "$extra" <<<"$hdrs"; then
    bad "$desc" "GET $path headers lack '$extra'"
    return
  fi
  ok "$desc"
}

# --- build -------------------------------------------------------------------
cd "$REPO_ROOT"
if [[ "${SKIP_BUILD:-}" != "1" ]]; then
  echo "Building $IMAGE (npm ci + astro build; this takes a few minutes)..."
  docker build -t "$IMAGE" . >/tmp/nginx-test-build.log 2>&1 || {
    echo "BUILD FAILED -- tail of /tmp/nginx-test-build.log:"; tail -25 /tmp/nginx-test-build.log; exit 1; }
fi

cleanup
docker run -d --name "$NAME" -p "127.0.0.1:${PORT}:80" "$IMAGE" >/dev/null || { echo "docker run failed"; exit 1; }

for _ in $(seq 1 40); do
  [[ "$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/" 2>/dev/null)" == "200" ]] && break
  sleep 0.25
done

# A content-hashed asset name changes every build, so discover one.
ASSET="$(basename "$(ls "$REPO_ROOT"/dist/_astro/*.css 2>/dev/null | head -1)" 2>/dev/null)"

echo
echo "Real routes must survive the rules"
expect         "home"                   /                        200
expect_headers "home has all 3 headers" /
expect         "work detail"            /work/keycloak           200
expect         "work detail, trailing"  /work/keycloak/          200
expect         "work index"             /work/                   200
expect         "about"                  /about                   "200|301"
expect         "timeline"               /timeline                "200|301"
expect         "robots.txt"             /robots.txt              200
expect         "sitemap index"          /sitemap-index.xml       200
expect         "CV pdf"                 /cv/firas-abed-el-nabi-cv.pdf 200
if [[ -n "$ASSET" ]]; then
  expect         "hashed asset"            "/_astro/$ASSET"      200
  expect_headers "hashed asset immutable"  "/_astro/$ASSET"      "immutable"
else
  bad "hashed asset" "no .css found in dist/_astro -- run npm run build"
fi

echo
echo "A genuine miss still renders the styled page"
expect         "unknown page is 404"    /no-such-page            404 -gt 1000
expect_headers "404 page has headers"   /no-such-page
expect         "ACME challenge not dropped" /.well-known/acme-challenge/x 404 -gt 1000

echo
echo "Probe sweeps are dropped (<32 bytes, not the 19KB page)"
for p in \
  /.env /.env.production /.env.local /backend/.env /api/.env /config/.env \
  /.git/config /.git/HEAD /.aws/credentials /.docker/config.json \
  /phpinfo.php /index.php /wp-login.php /admin.php \
  /wordpress/ /wp-admin/ /wp-includes/x.php
do
  expect "drop $p" "$p" 404 -lt 32
done

echo
echo "Credential-file extensions the site never serves are dropped"
for p in \
  /credentials.json /config.json /appsettings.json /secrets.json /auth.json \
  /docker-compose.yml /config.yaml /config/aws.yml /database.sql \
  /config.env /sendgrid.env /backup.tar.gz /server.pem /id_rsa.key
do
  expect "drop $p" "$p" 404 -lt 32
done

echo
echo "Deliberate exemptions from the extension rule"
# .js is excluded on purpose: a service worker must sit at the root to claim
# root scope, so /sw.js is a plausible future file. These must render, not drop.
expect "/config.js NOT dropped (.js excluded)" /config.js 404 -gt 1000
expect "/sw.js NOT dropped (.js excluded)"     /sw.js     404 -gt 1000
# ^~ on /_astro/ stops nginx evaluating regex locations under that prefix. If
# the modifier is lost, the extension rule wins here and this drops to ~10B.
expect "/_astro/ exempt from regex rules"      /_astro/nonexistent.json 404 -gt 1000

echo
echo "-------------------------------------------"
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
if (( FAIL )); then
  echo
  echo "Failures:"
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
