# ApiWorkbench

[![ARM64 builds](https://github.com/Dhiva-Labs/ApiWorkbench/actions/workflows/desktop.yml/badge.svg?branch=main)](https://github.com/Dhiva-Labs/ApiWorkbench/actions/workflows/desktop.yml)
![Linux x64 | arm64](https://img.shields.io/badge/Linux-x64%20%7C%20arm64-informational?logo=linux&logoColor=white)
![Windows x64 | arm64](https://img.shields.io/badge/Windows-x64%20%7C%20arm64-informational?logo=windows&logoColor=white)
![Linux: deb | rpm | Arch | AppImage | Flatpak | Snap](https://img.shields.io/badge/Linux-deb%20%7C%20rpm%20%7C%20Arch%20%7C%20AppImage%20%7C%20Flatpak%20%7C%20Snap-informational?logo=linux&logoColor=white)
[![Get it on Google Play](https://img.shields.io/badge/Google_Play-Get_it_on-01875F?logo=googleplay&logoColor=white)](https://play.google.com/store/apps/details?id=com.dhivalabs.api_workbench)

A fast, keyboard-friendly API client in the spirit of Postman, for **Linux,
Windows and Android**: REST, GraphQL, gRPC, WebSocket, SSE and MQTT, with
OpenAPI and Postman import, tests, load testing and a CI command-line runner.
Free and open source (MIT), with no account needed.

![ApiWorkbench sending a GET request and showing the JSON response](docs/screenshots/request-response-light.png)

**Install on Linux:** `sudo snap install apiworkbench` (other packages: see [Install](#install)).

**Demo:** [watch the 90-second video](https://www.youtube.com/watch?v=DmcvMX-SLBQ).

<p>
<img src="docs/screenshots/request-response-dark.png" alt="The same request in the dark theme" width="49%">
<img src="docs/screenshots/settings.png" alt="The Settings dialog with theme, HTTP version and TLS options" width="49%">
</p>

*Left: the same request and response in the dark theme. Right: the Settings dialog with theme, mode, HTTP version, timeouts and TLS verification.*

**Documentation:** step-by-step guides at [learn.dhivalabs.com](https://learn.dhivalabs.com/apiworkbench/): [install](https://learn.dhivalabs.com/apiworkbench/install) · [beginner guide](https://learn.dhivalabs.com/apiworkbench/first-request) · [troubleshooting](https://learn.dhivalabs.com/apiworkbench/troubleshooting). New to the topic? Try the [APIs and testing](https://learn.dhivalabs.com/tracks/apis/) learning track.

## Features

- **Postman import and export** — collections (v1, v2.0, v2.1), single
  requests or folders, environments, globals and full "Export data" dumps,
  from files or pasted JSON, into a new collection or an existing collection
  or folder. Folders and their settings, inherited auth (every Postman auth
  type), scripts, saved examples, collection variables, path variables,
  secret variables, disabled rows, descriptions, request settings and every
  body type carry over; local file paths do not, so you choose upload files
  again. Export collections (v2.1), environments and globals back to
  Postman; passwords, keys and OAuth tokens in auth settings stay out of the
  file unless you include them.
- **OpenAPI, Swagger and HAR** — import OpenAPI 3.0/3.1 and Swagger 2.0
  (JSON or YAML) as a collection with folders by tag, parameters, example
  bodies, auth and response examples; export a collection as OpenAPI 3.0.
  Import HAR files from browser developer tools, without static assets.
- **Scripts** — pre-request and post-response JavaScript with Postman's `pm`
  API on an embedded QuickJS engine, at collection, folder and request level:
  variables in every scope, `pm.request` changes, `pm.response` and its
  `to.have.*` checks, `pm.test` and `pm.expect` (chai), `pm.sendRequest`,
  `pm.cookies`, `pm.visualizer`, `postman.setNextRequest`, `console.*`, and
  lodash, crypto-js, moment, uuid, tv4 and ajv through `require()`. Scripts
  have a timeout and no file system access. Scripts of an imported
  collection run only once you allow them: the first send or run that would
  run them asks first.
- **Script libraries** — code a collection's scripts share, kept in the
  collection (collection settings → Libraries) and loaded with
  `pm.require('name')` (or `'@scope/name'`): CommonJS `module.exports`,
  loaded once per script run, libraries may require each other. They are the
  collection's code, so they run only when its scripts may. Workspace exports
  and version history keep them; a Postman export leaves them out and says
  so.
- **Folders** — collections show a folder tree; run, load-test or import into
  any collection or folder from its menu.
- **Collection variables** — `{{variables}}` scoped to a collection; the
  active environment wins on a name clash. Postman dynamic variables such as
  `{{$guid}}`, `{{$timestamp}}` and `{{$randomEmail}}` are generated on send.
- **Captures** — save values from a response (`token = body.data.token`,
  `etag = header.ETag`, `code = status`) into variables for later requests,
  in the editor, the collection runner and the load tester.
- **Load testing** — hit one request or a collection with up to 1,000
  parallel users, for a number of iterations, a duration or until stopped,
  with live throughput and p50/p95/p99 latency; every call can be logged and
  saved as an HTML, CSV or JSON report.
- **Request tabs** — work on several requests at once; unsaved changes are
  marked with a dot.
- **Full request builder** — all HTTP methods including the new QUERY
  (safe method with body), query params, headers, JSON / text / XML /
  form-urlencoded / multipart form-data (text and file fields) / binary file /
  GraphQL bodies (query + variables) with a JSON beautifier.
- **Auth** — Bearer token, Basic auth, API key, OAuth 2.0 (authorization
  code with PKCE, implicit, password and client credentials; sign-in through
  the system browser, automatic refresh, saved tokens), OAuth 1.0, Digest,
  NTLM, AWS Signature v4, Hawk, Akamai EdgeGrid and JWT Bearer. Requests can
  inherit auth from their folder or collection, which also carry scripts and
  a description.
- **Cookies** — a cookie jar that keeps what servers set (redirect hops
  included) and sends it back, a cookie manager to edit it, and a Cookies
  response tab. Turn it off in Settings or per request.
- **Console** — every request on the wire, redirects included, with headers
  and bodies, and script output; filter, search and copy. Secret values are
  masked.
- **Request settings** — per request: follow redirects and their limit, keep
  the method or Authorization on redirects, certificate checks, URL
  encoding, cookies and a timeout.
- **Proxy and certificates** — no proxy, the system proxy (environment
  variables) or a custom one with login and bypass list; an extra trusted CA;
  client certificates (mutual TLS) per host, as PEM or PFX.
- **Environments and Globals** — define `{{variables}}` once, switch
  environments from the sidebar; Globals apply everywhere. Variables have an
  initial value (shared and exported) and a current value (written by scripts
  and captures), and can be secret. Substitution applies to URL, path
  variables, params, headers, body and auth.
- **Path variables** — `:id` segments in the URL get their own table under
  Params, with values and descriptions.
- **Bulk edit** — edit params, headers and form fields as `key: value` lines.
- **Collections** — save, rename, duplicate and organise requests; persisted
  as JSON in the platform app-support directory.
- **History** — the last 100 sends with status, latency and age; reopen any
  of them in a new tab.
- **Response viewer** — status/latency/size bar, syntax-highlighted pretty
  JSON, raw view, a Preview tab for HTML, images, SVG and PDF (and a hex
  view for other binary), header table, find in body (Ctrl+F), the full body
  beyond the 64 KB preview, save the body to a file, copy-to-clipboard.
- **Examples** — save a response as an example of its request; examples are
  listed under the request in the collection tree and can be edited.
- **Mock server** — serve a collection's saved examples from a local
  address, to build an app against an API before it exists or while it is
  down. Each request with an example is a route (`:id` segments match
  anything); headers pick another example or status, placeholders echo the
  request, and a delay imitates a slow network. Built on `dart:io` alone and
  made to stay small: about 17 MB as `apiworkbench-cli mock`, and a few
  MB on top of the app when started inside it (see
  [Mock server](#mock-server)).
- **Tests (assertions)** — per-request checks that run after every send,
  no code needed: status equals, body contains, body matches a pattern
  (regular expression, `/…/i` for flags), JSON field equals, exists, does not
  exist or is of a type (dot/bracket path like `data.items[0].id`), array
  length equals / at least / at most, header contains, exists or matches a
  pattern, response time below N ms, matches a JSON schema you paste in
  (2020-12), and matches the OpenAPI spec (status, content type, headers and
  body). Results show in the response panel's Tests tab, with the first
  problems a schema or spec check found.
- **OpenAPI contract checks** — "Matches the OpenAPI spec" checks a response
  against the spec the collection was imported or synced from (the app keeps
  a copy of it in its data folder), or a spec file you choose for the
  collection. The collection runner can check every response against it.
  Without a spec the check is skipped, never passed.
- **Collection runner** — run a whole collection (or a single request)
  sequentially for 1–100 iterations with an optional delay, live pass/fail
  list, and latency stats (avg / min / max).
- **Recurring runs** — monitor mode: re-run the set every N seconds until
  stopped, e.g. to watch an endpoint while you develop against it.
- **Data-driven runs** — load a CSV or JSON data file in the runner, or paste
  one; each iteration substitutes one row ({{var}}) over the environment.
  Scripts see it as `pm.iterationData`.
- **Command-line runner** — `apiworkbench-cli`, a Newman-style runner for CI
  (see below).
- **Workspace sharing** — export collections + environments to a JSON file
  and import them on another machine; same-id items are updated in place.
  Passwords, keys and tokens in auth settings stay out of the file unless
  you include them.
- **Docs export** — save any request + response as a Markdown document
  (headers, bodies, cURL), or a whole collection as one HTML page or
  Markdown file; auth tokens and secrets are masked automatically.
- **Version history** — earlier versions of each collection are kept
  locally, with a diff against the current one and restore.
- **SSL & timeouts** — optionally accept self-signed certificates for local
  dev servers; connect/response timeouts configurable in Settings.
- **HTTP/2 & HTTP/3** — pick the protocol in Settings. HTTP/2 negotiates
  h2 via ALPN with automatic HTTP/1.1 fallback. HTTP/3 (QUIC) uses the
  platform network stack on Android/iOS/macOS (Cronet / NSURLSession) and
  the system curl on Linux/Windows (needs a curl built with HTTP3); the
  response bar shows the negotiated version.
- **Code snippets** — the request as code in 19 languages: cURL, HTTPie,
  wget, PowerShell, Python (requests, http.client), JavaScript (fetch, axios,
  Node), Java (java.net.http, OkHttp), Kotlin, C#, Go, PHP, Ruby, Swift, Dart
  and Rust, with variables and auth filled in or kept as `{{variables}}`.
- **cURL interop** — copy any request as a cURL command, or import one.
- **WebSocket, Socket.IO, MQTT, Server-Sent Events and gRPC** — new request
  types from the tab bar's ▾ menu, with a live message log. gRPC loads
  services through server reflection or from `.proto` files and supports all
  four call types.
- **GraphQL schema** — fetch the schema by introspection, browse it, click to
  insert fields with their variables, get field suggestions while typing, and
  prettify the query.
- **Robust networking** — every status code is shown (no exceptions on 4xx/5xx),
  30 s connect / 60 s receive timeouts, redirects followed hop by hop (the
  Authorization header is dropped when one leaves the host), cancellable
  in-flight requests, readable messages for DNS/TLS/timeout failures. GET
  requests send their body when one is set.
- **Chaos Mode** 🎲 — optional (Settings): plays a sound per status class
  (success fanfare, sad trombone on 4xx, dramatic strings on 5xx, siren on
  network errors — original clips), confetti on 2xx, screen-shake on errors,
  and status emoji. Import your own clips from a local file or a
  myinstants.com URL and map them to status classes or exact codes.
- **Hover help** — every field, tab, button and badge explains itself with a
  short card (title, explanation and an example); long-press on touch screens.
  Turn it off in Settings once you know your way around.
- **Themes** — Teal (follows the system light/dark setting, or fixed light
  or dark) and Graphite and orange; switch from the rail or Settings.
- **Responsive UI** — desktop icon rail (collections, environments, history,
  import, export, settings) with a resizable side panel, request tabs,
  breadcrumbs and a draggable editor/response splitter; drawer + bottom
  request/response navigation on phones. Shortcuts: Ctrl+Enter send,
  Ctrl+S save, Ctrl+O import, Ctrl+T new tab, Ctrl+W close tab, Ctrl+F find
  in the response.

## Install

**Android:** [Google Play](https://play.google.com/store/apps/details?id=com.dhivalabs.api_workbench).

Or download from the [releases page](https://github.com/Dhiva-Labs/ApiWorkbench/releases):

| Platform | File |
|---|---|
| Linux x64 (Debian, Ubuntu) | `apiworkbench_<version>_amd64.deb` |
| Linux arm64 (Debian, Ubuntu) | `apiworkbench_<version>_arm64.deb` |
| Linux (Fedora, RHEL, openSUSE) | `apiworkbench-<version>-1.x86_64.rpm`, `apiworkbench-<version>-1.aarch64.rpm` |
| Linux (Arch, Manjaro, EndeavourOS) | `apiworkbench-<version>-1-x86_64.pkg.tar.zst`, `apiworkbench-<version>-1-aarch64.pkg.tar.zst` |
| Linux (any distribution) | `ApiWorkbench-<version>-x86_64.AppImage`, `ApiWorkbench-<version>-aarch64.AppImage` |
| Linux (Flatpak) | `apiworkbench-<version>-x86_64.flatpak`, `apiworkbench-<version>-aarch64.flatpak` |
| Linux x64 (other distributions) | `ApiWorkbench-<version>-linux-x64.tar.gz` |
| Linux arm64 (other distributions) | `ApiWorkbench-<version>-linux-arm64.tar.gz` |
| Windows x64 | `ApiWorkbench-<version>-windows-x64.zip` |
| Windows arm64 | `ApiWorkbench-<version>-windows-arm64.zip` |
| Android | `ApiWorkbench-<version>.apk` |

```sh
sudo apt install ./apiworkbench_<version>_arm64.deb       # or _amd64.deb
sha256sum -c apiworkbench_<version>_arm64.deb.sha256      # optional check
tar -xzf ApiWorkbench-<version>-linux-arm64.tar.gz && ./ApiWorkbench-<version>-linux-arm64/apiworkbench
```

The tarball needs GTK 3 (`libgtk-3-0`). On Windows, unzip and run
`apiworkbench.exe`. Snap: `sudo snap install apiworkbench` (amd64 and arm64).

### Fedora, RHEL, openSUSE, Arch, AppImage and Flatpak

These are attached to releases from the release after 1.4.0 on, for x86_64
and aarch64. They hold the same build as the .deb (the CI repackages it and
then installs and starts every package on Fedora, openSUSE Tumbleweed and
Arch Linux). The build machine is Ubuntu 24.04, so the .rpm, Arch package and
AppImage need glibc 2.38 or newer: Fedora 40+, RHEL/Rocky/Alma 10, openSUSE
Tumbleweed and Leap 16, current Arch. RHEL 9 and openSUSE Leap 15 are too old.

```sh
sudo dnf install ./apiworkbench-<version>-1.x86_64.rpm                          # Fedora, RHEL
sudo zypper install --allow-unsigned-rpm ./apiworkbench-<version>-1.x86_64.rpm  # openSUSE
sudo pacman -U ./apiworkbench-<version>-1-x86_64.pkg.tar.zst                    # Arch
chmod +x ApiWorkbench-<version>-x86_64.AppImage && ./ApiWorkbench-<version>-x86_64.AppImage
flatpak install --user ./apiworkbench-<version>-x86_64.flatpak                 # then: flatpak run com.dhivalabs.api_workbench
```

- The .rpm and Arch packages are not signed, hence zypper's
  `--allow-unsigned-rpm`. They install `apiworkbench` and `apiworkbench-cli`
  in `/usr/bin`, like the .deb.
- Arch: an AUR recipe for `apiworkbench-bin` (PKGBUILD and .SRCINFO) is
  attached to each release as `apiworkbench-bin-<version>-aur.tar.gz`.
- The AppImage uses the system's GTK 3, as the tarball does. It starts the
  app only; the command-line runner is in the other packages.
- The Flatpak needs the Flathub remote for the GNOME runtime it uses
  (`flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo`).
  In its sandbox the app has the network, reads files under your home folder
  (certificate and .proto paths) and saves through the system file dialog.
  See [packaging/flatpak/README.md](packaging/flatpak/README.md).

Every push to `main` builds, tests and packages ApiWorkbench for Linux and
Windows on x64 and arm64 (the **Desktop builds** workflow). Its run page has
the Microsoft Store packages (`.msix`) and the snaps for both architectures as
artifacts. The Linux and Windows packages above are attached to a release when
it is published; a file that was attached by hand is left as it is.

## Command-line runner

`apiworkbench-cli` runs a collection without the app, for CI. It reads an
ApiWorkbench workspace export or a Postman collection, runs scripts, tests
and captures like the app's runner, and exits with 1 when anything fails.
A collection with scripts is not run when the script engine cannot start
(exit code 2), so its tests are never skipped unnoticed; `--no-scripts` runs
it without them.

```sh
apiworkbench-cli run shop.postman_collection.json \
  -e staging.postman_environment.json -d users.csv -n 2 \
  -r cli,junit --reporter-junit-export results.xml
```

It also runs an OpenAPI 3 or Swagger 2 file (JSON or YAML) directly:
`apiworkbench-cli run petstore.yaml --env-var baseUrl=http://localhost:8080`.
The requests come from the spec's examples, and its tags are folders for
`--folder`.

Options follow Newman:
- Variables: `-e` (environment), `-g` (globals), `--env-var k=v` and
  `--global-var k=v`.
- Run control: `-d` (data file), `-n` (iterations), `--folder`,
  `--delay-request`, `--timeout-request`, `--bail` and `--insecure`.
- Reports: `-r` takes cli, json, junit, html and summary. Each reporter has an
  `--reporter-<name>-export` path. The summary reporter writes a Markdown job
  summary (totals, failed checks, duration); without a path it is appended to
  the file `GITHUB_STEP_SUMMARY` names, so `-r cli,summary` fills the run page
  in GitHub Actions.
- Files: file bodies and form-data files are read from `--working-dir`
  (default: the current folder), where relative paths start. Files outside
  it are refused unless you pass `--insecure-file-read`.
- OpenAPI contract: `--openapi spec.yaml` is the spec "Matches the OpenAPI
  spec" tests use (read from the working directory like body files; an
  OpenAPI file you run is its own spec), and `--contract` checks every
  response against it. Without a spec those checks are reported as skipped,
  with the reason, and a request then passes or fails by its other tests or
  its status.

```sh
apiworkbench-cli run shop.json -e staging.json --openapi openapi.yaml --contract
```

The runner runs the scripts of the collection you give it; only the app asks
before running scripts from an imported collection.

`apiworkbench-cli docs` writes documentation for a collection or an OpenAPI
file, the same as the app's docs export (secret values masked, environment
values never written):

```sh
apiworkbench-cli docs shop.json -o docs/                    # a static site
apiworkbench-cli docs petstore.yaml -f zip -o petstore.zip  # one .zip
apiworkbench-cli docs shop.json -f markdown --languages curl,go-nethttp
```

`-f` takes site, zip, html and markdown; `--languages` takes ids, `all` or
`none`; `-e` names an environment so its variable names are listed. Exit
codes: 0 written, 1 the input or output failed, 2 wrong arguments.

`apiworkbench-cli mock` serves a collection's saved examples as a local mock
server; see [Mock server](#mock-server).

Run `apiworkbench-cli --help`, `run --help`, `docs --help` or `mock --help`
for the full list. It ships in the .deb,
.rpm and Arch package (`/usr/bin/apiworkbench-cli`), the tarball, the Windows
zip, the snap (`apiworkbench.cli`; a confined snap reads files under your home
folder and removable media only) and the Flatpak
(`flatpak run --command=apiworkbench-cli com.dhivalabs.api_workbench`; it can
read your home folder but not write to it, so export reports to a path under
`~/.var/app/com.dhivalabs.api_workbench/`).

### Install the CLI alone

CI does not need the app. Three ways to get just `apiworkbench-cli`, all from
the same release:

- **Archive**: `apiworkbench-cli-<version>-linux-x64.tar.gz`, `-linux-arm64.tar.gz`,
  `-windows-x64.zip` or `-windows-arm64.zip` on the
  [releases page](https://github.com/Dhiva-Labs/ApiWorkbench/releases), with a
  `.sha256` file each and one `SHA256SUMS`. Unpack it anywhere and put `bin/`
  on your `PATH`; keep `bin/`, `lib/` and `assets/` together. There is no macOS build.
- **Docker**: `docker run --rm -v "$PWD:/work" ghcr.io/dhiva-labs/apiworkbench-cli:<version> run collection.json`
  (amd64 and arm64; tags `<version>`, `<major>.<minor>`, `latest`).
- **GitHub Action**: `uses: Dhiva-Labs/apiworkbench-action@v1` installs the
  right archive, checks its sha256 and writes a job summary from the JSON
  report ([repository](https://github.com/Dhiva-Labs/apiworkbench-action)).

Ready-to-copy pipelines for GitHub Actions, GitLab CI, Jenkins, Azure
Pipelines and CircleCI, with JUnit results, are in [docs/ci](docs/ci/README.md).

## Mock server

The mock server answers with the response examples saved on a collection's
requests. In the app, open **Mock** in the icon rail (or **Mock server…** in
a collection's menu, or the app menu on a phone), pick the collection and
press **Start**. From the command line:

```sh
apiworkbench-cli mock shop.postman_collection.json            # port 4010
apiworkbench-cli mock petstore.yaml --port 8080               # an OpenAPI file
apiworkbench-cli mock workspace.json --collection "Shop API" -e staging.json
docker run --rm -p 4010:4010 -v "$PWD:/work" \
  ghcr.io/dhiva-labs/apiworkbench-cli:<version> mock shop.json --lan
```

Then point `{{baseUrl}}` (or your app's API address) at
`http://localhost:4010`.

- **Routes.** A request with at least one example becomes a route: its
  method and the path of its URL. A leading `{{baseUrl}}`-style variable or
  `https://host` is dropped, `:id` segments and variables without a value
  match any one segment, and a literal path wins over one with parameters.
  Requests with the same method and path share a route. For an OpenAPI file
  the CLI answers with the spec's examples, or with a sample made from the
  response schema where there is none.
- **Which example.** The example saved from a request with the same query
  parameters, else the first 2xx example. A request can ask for another:
  `x-mock-response-code: 404` (a status with no example is answered bare, to
  test error handling), `x-mock-response-name: Empty list`, and
  `x-mock-delay: 800` to wait that many milliseconds first.
- **Placeholders** in example bodies and headers are filled in per request:
  `{{$path.id}}`, `{{$query.page}}`, `{{$header.x-trace}}`, `{{$body}}` and
  `{{$body.user.name}}` (a field of a JSON body), `{{variables}}` of the
  collection and environment, and the dynamic variables (`{{$guid}}`,
  `{{$timestamp}}`, `{{$randomInt}}`…).
- **Browsers.** Cross-origin (CORS) checks are answered, so a web app on
  another address can call the mock; `--no-cors` or the switch turns it off.
- **Who can reach it.** Only this device, unless you turn on "Other devices"
  (`--lan`): then anyone on the same network can read the examples.
- **Memory.** Nothing is allocated until the server starts. Routes point at
  the examples already in memory, request bodies are not kept unless an
  example asks for `{{$body}}` (then at most 256 KB), the request log is a
  fixed ring of the last 200 lines, and at most 64 requests are worked on at
  once. Measured on Linux x64 with the Petstore spec: 17.1 MB resident when
  idle and 24.4 MB after 96,000 requests over 64 connections (about 12,600
  requests a second), as `apiworkbench-cli mock`. Inside the app, starting
  it added 1 to 5 MB and 20,000 requests about 5 to 9 MB more.
- In the app, an example you add or edit is served at once, without a
  restart, and the server keeps running while you work in other screens. On
  Android it runs while the app is open.

## Run

```sh
flutter run -d linux      # or windows, macos
flutter run -d <device>   # android / ios
```

## Build

```sh
flutter build linux --release     # builds for the machine's architecture: x64 or arm64
tool/build_deb.sh                 # dist/apiworkbench_<version>_<amd64|arm64>.deb
tool/build_tarball.sh             # dist/ApiWorkbench-<version>-linux-<x64|arm64>.tar.gz
flutter build windows --release   # on Windows (x64 or arm64)
powershell -File tool\build_store_msix.ps1   # Microsoft Store .msix, on Windows
pwsh tool\package_windows.ps1     # dist\ApiWorkbench-<version>-windows-<arch>.zip + the .msix
flutter build macos --release     # on macOS
flutter build apk --release
flutter build ios --release       # on macOS
```

On an ARM64 Windows machine `tool/build_store_msix.ps1` produces
`ApiWorkbench-arm64.msix`.

## Tests

`flutter test integration_test/layout_sweep_test.dart -d linux` renders every
screen at phone, tablet and desktop sizes in each theme and fails on any
overflow; `integration_test/screenshots_test.dart` regenerates `screenshots/`.

```sh
flutter test                      # core unit tests
flutter test test/live_network_test.dart   # needs internet
```

## Layout

```
lib/
  models/models.dart        # request/collection/environment/history models
  services/http_service.dart# dio-based sender, {{var}} substitution
  services/storage.dart     # JSON persistence (path_provider)
  services/curl.dart        # cURL import/export
  services/assertions.dart  # response test evaluation + JSON path walker
  services/runner.dart      # iteration/recurring runner engine
  services/postman_import.dart # Postman/workspace import + script conversion
  services/captures.dart    # response value capture
  services/dynamic_vars.dart# {{$guid}}-style dynamic variables
  services/load_test.dart   # load tester (+ load_engine, load_log, load_report)
  services/mock/            # mock server: route table + dart:io server
  state/mock_controller.dart# the app's one mock server
  state/app_state.dart      # tabs, collections, envs, history (provider)
  ui/                       # home (rail + panel), sidebar tree, request
                            # editor, response view, import dialog, runner,
                            # load test, logo
theme.dart                  # runtime-switchable palettes
```

## Memory and mobile update

Response previews are capped at 64 KiB; copying and exporting still use the full
response. The runner retains the latest 200 summaries while keeping aggregate
statistics for the complete run. See [implementation notes and feature ideas](IMPROVEMENTS.md)
for behavior changes, remaining memory limits and the suggested roadmap.

## Privacy

No accounts, analytics or telemetry; the app only sends the requests you make.
See [PRIVACY.md](PRIVACY.md).

## Sponsors

Dhiva Labs is an independent, self-funded lab. [Sponsorships](https://github.com/sponsors/Dhiva-Labs) help bring this project and the rest of Dhiva Labs to every platform, iPhone and Mac included.

[![Sponsor Dhiva Labs](https://img.shields.io/badge/Sponsor-Dhiva%20Labs-ea4aaa?logo=githubsponsors&logoColor=white)](https://github.com/sponsors/Dhiva-Labs)

Monthly sponsors at $10 and up are listed here:

<!-- sponsors -->
*Be the first: [sponsor Dhiva Labs](https://github.com/sponsors/Dhiva-Labs).*
<!-- sponsors -->

## License

MIT. See [LICENSE](LICENSE).
