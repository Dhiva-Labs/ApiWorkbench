#!/usr/bin/env bash
# Smoke test for the apiworkbench-cli container image.
# Usage: docker/cli/smoke.sh <image> [expected-version]
#
# Starts a throwaway HTTP server on 127.0.0.1 (python3) that serves
# docker/cli/smoke/, then runs the image against it with --network host: the
# version, a passing run with junit and json reports and a test script, a
# failing run (exit 1) and a wrong option (exit 2). Needs docker (`sg docker -c` where the user is
# not in the docker group yet) and python3. Linux only (--network host).
set -euo pipefail

IMAGE="${1:?usage: smoke.sh <image> [expected-version]}"
WANT_VERSION="${2:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
DOCKER="${DOCKER:-docker}"

WORK="$(mktemp -d)"
cp "$HERE"/smoke/* "$WORK/"
chmod -R a+rwX "$WORK"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
(cd "$WORK" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 > "$WORK/server.log" 2>&1) &
SERVER=$!
trap 'kill "$SERVER" 2> /dev/null || true; rm -rf "$WORK"' EXIT
for _ in $(seq 1 50); do
  python3 -c "import urllib.request,sys; urllib.request.urlopen('http://127.0.0.1:$PORT/health.json')" 2> /dev/null && break
  sleep 0.2
done

run() { $DOCKER run --rm --network host --user "$(id -u):$(id -g)" -v "$WORK:/work" "$IMAGE" "$@"; }
fail() { echo "FAIL $*" >&2; exit 1; }

version="$($DOCKER run --rm "$IMAGE" --version)"
echo "ok   --version prints $version"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || fail "--version: '$version'"
[ -z "$WANT_VERSION" ] || [ "$version" = "$WANT_VERSION" ] || fail "version $version, expected $WANT_VERSION"

run run collection.json --env-var "base=http://127.0.0.1:$PORT" --no-color \
  -r cli,json,junit --reporter-json-export out/report.json --reporter-junit-export out/report.xml
grep -q 'failures="0"' "$WORK/out/report.xml" || fail "junit report has failures"
grep -q '"passed": true' "$WORK/out/report.json" || fail "json report is not passed"
echo "ok   a passing run exits 0 and writes both reports"
# The collection has a test script: the image must hold the script engine's
# files (assets/js next to bin and lib), or the run above exits 2.
grep -q 'name="the script engine runs"' "$WORK/out/report.xml" || fail "the test script did not run"
echo "ok   the test script ran"

set +e
run run collection.json --env-var "base=http://127.0.0.1:1" --no-color > /dev/null 2>&1
code=$?
[ "$code" = 1 ] || fail "a run against a closed port exited $code, expected 1"
echo "ok   a failing run exits 1"
run run collection.json --bogus > /dev/null 2>&1
code=$?
[ "$code" = 2 ] || fail "a wrong option exited $code, expected 2"
echo "ok   a wrong option exits 2"
set -e

# The image runs as a non-root user with CA certificates installed.
# shellcheck disable=SC2016  # the script is for the shell inside the container
$DOCKER run --rm --entrypoint sh "$IMAGE" -c \
  'test "$(id -u)" != 0 && test -s /etc/ssl/certs/ca-certificates.crt && test "$(pwd)" = /work' ||
  fail "user, certificates or working directory"
echo "ok   non-root user, CA certificates, WORKDIR /work"
echo "image smoke test passed"
