# Changelog

All notable changes to ApiWorkbench are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Releases before 1.3.1 are described on the
[releases page](https://github.com/Dhiva-Labs/ApiWorkbench/releases).

## [1.7.0] - 2026-12-29

The mock server release, with a pass over the whole app for data safety,
cancelling, memory use and the command-line runner.

### Added

- **Mock server.** Serve a collection's saved response examples from a local
  address, to build an app before its API exists or while it is down. Open
  **Mock** in the icon rail, **Mock server…** in a collection's menu, or the
  app menu on a phone. Each request with an example is a route (`:id`
  segments match anything, a leading `{{baseUrl}}` is the server). It keeps
  running while you work in other screens, and an example you edit is served
  at once.
- Choosing an answer: the example saved with the same query parameters, else
  the first 2xx. `x-mock-response-code`, `x-mock-response-name` and
  `x-mock-delay` headers pick another example, any bare status or a delay.
- Placeholders in examples are filled in per request: `{{$path.id}}`,
  `{{$query.page}}`, `{{$header.x-trace}}`, `{{$body}}`, `{{$body.user.name}}`,
  collection and environment variables, and `{{$guid}}`-style dynamic ones.
- Cross-origin (CORS) answers for web apps, and an "Other devices" switch to
  reach the mock from the network; by default only this device can.
- `apiworkbench-cli mock <file>` serves a workspace export, a Postman
  collection or an OpenAPI/Swagger file. For OpenAPI every response answers
  with the spec's example, or a sample made from its schema.
- The mock server is built to stay small: about 17 MB as `apiworkbench-cli
  mock`, a few MB on top of the app when started inside it.
- `apiworkbench-cli run --no-scripts` runs a collection without its scripts.
- The home screen says when a data file was set aside at start, and shows a
  banner while saving fails.
- Load test: Run asks first when a request points at a server that is not
  this computer or a private network. The results say so when the computer
  running the test was the limit, because the times shown are then too high.
- Settings has an About section with the version and one link to rate the
  app in the store it came from (or to star it on GitHub). Nothing else in
  the app mentions it.

### Changed

- Closing a tab with unsaved changes (×, Ctrl+W, or Back on Android) asks
  whether to save first.
- A request that is not a GET no longer reconnects its event stream by
  itself. Switch on "Reconnect automatically" for it if you want that.
  Event streams wait at least one second before reconnecting.
- A workspace exported without secrets also leaves out secret variables'
  values, credential headers typed on a request and MQTT and Socket.IO
  passwords. Tick "Include secrets" for a full backup.
- `apiworkbench-cli run`: a collection with scripts does not run when the
  script engine cannot start (exit 2), an unexpected error exits 2 instead of
  255, and a `setNextRequest` loop that reaches the request limit fails the
  run.
- `run`, `docs` and `mock` read an OpenAPI document split across files.
- History keeps the first 64 KB of a request body. Version history is capped
  at 20 MiB per collection and removed with its collection. Message logs keep
  at most 32 MB.
- Deleting an environment asks first. Variables are saved shortly after you
  stop typing instead of on every key.
- On phones, Send shows the response. On macOS, Cmd works for the shortcuts.
- Load tests run on background threads (up to four) instead of the thread
  that draws the window, so the window stays smooth and the times are not
  held up by it. Against a local server answering in 20 ms on Linux x64:
  1,000 parallel users 8,000 to 20,800 requests a second, 100 users 2,700
  to 4,350 with the shown time 22 ms instead of 36. HTTP/3 on Android, iOS
  and macOS still runs on the main thread.
- "Show full body" indents JSON up to 32 MB (it was 8 MB), using far less
  memory, and shows values exactly as the server sent them: number formats
  and escapes are no longer rewritten.
- On Linux the app gives unused memory back to the system after a tab, the
  load test or the runner closes: 340 MB instead of 450 MB after closing a
  50 MB response and a busy WebSocket tab.

### Fixed

- A data file that cannot be read is kept as `<name>.damaged-<time>` instead
  of loading as empty and being overwritten. Failed saves are no longer
  silent.
- A POST event stream (a streaming completion, say) was sent again every few
  seconds after it ended, until Stop.
- The standalone `apiworkbench-cli` archives and container image could not
  start the script engine, so scripts and their tests were skipped and the
  run still passed. They now ship the script files.
- Cancel and Stop also stop requests sent by scripts and token fetches, and
  nothing is sent after cancelling during a pre-request script.
- Changing the theme or another setting that does not affect connections no
  longer aborts a request in flight.
- A load test whose requests fail at once no longer freezes the app.
- A load test's memory grew with every request while the request log was
  on, because lines waited in memory to be written. The log is now written
  in blocks and memory stays flat. Response times shown by a load test were
  too high (by 15 ms at 100 users).
- The collection runner survives a request that cannot be built, and Run
  works right after Stop.
- Closing a tab no longer makes a different tab active. After Sync from
  spec, a restored version or a re-import, open tabs show the new request
  instead of bringing the old one back.
- Fields keep the focus when the phone keyboard opens; no error when the
  keyboard and console leave little room on a tablet.
- Secret variables set during a CLI run are masked in its reports.
- Code samples quote unusual HTTP methods; "Save as Markdown doc" and
  collection docs escape content and mask credentials.
- OpenAPI contract checks no longer hang on self-referencing schemas or
  deeply nested responses; export treats `{{host}}/users` as server plus
  path.
- gRPC replies that cannot be decoded show as an error. A failed MQTT
  connection leaves nothing behind. A malformed GraphQL schema reply shows
  an error instead of loading for ever.
- Scripts that wait with `setTimeout(…, 0)` for `pm.sendRequest` no longer
  time out.
- "JSON field equals" works for objects and arrays. A URL without a scheme
  works when a query value contains `://`. cURL import reads browser-copied
  bodies and `-b` cookies.
- Large collections scroll and type faster; large workspaces start faster.

## [1.6.2] - 2026-12-28

### Changed

- Chaos Mode uses only sounds of our own, on every platform. The 22 third-party
  clips are gone; rules that used one now play our own sound for the same status
  code. Clips you imported yourself stay.
- The privacy policy describes how secrets are stored since 1.5.0, and that
  scripts of imported collections run only after you allow them.

## [1.6.1] - 2026-12-23

### Added

- Store listing text and images for F-Droid (`fastlane/`). The app is
  otherwise the same as 1.6.0.

## [1.6.0] - 2026-12-15

The automation release: WebSocket, Server-Sent Events and gRPC requests can be
tested and run in CI, the command-line runner ships on its own (archives,
container image and a GitHub Action), OpenAPI goes both ways in depth, and
collections become a searchable docs site.

### Added

- **Streaming flows.** WebSocket, Server-Sent Events and gRPC requests have a
  Flow tab with steps: send, expect, wait, close and (gRPC) expect status.
  Expect steps check received messages by text, exact or JSON equality,
  regular expression, JSON field or SSE event name, within a timeout, and can
  capture values into variables for later steps. Run flow shows which steps
  passed, with the full transcript.
- The collection runner and `apiworkbench-cli run` now run WebSocket, SSE and
  gRPC requests instead of leaving them out; Socket.IO and MQTT requests are
  reported as skipped with the reason. CLI reports show every flow step, with
  one JUnit test case per step and a masked, shortened transcript.
- Test scripts of streaming requests get `pm.messages`, and these requests get
  a Scripts tab. Only the request's own scripts run for them; collection and
  folder scripts stay with HTTP requests.
- **Standalone command-line runner.** Every release now carries
  `apiworkbench-cli` archives for Linux and Windows on x64 and arm64, with
  sha256 files and `SHA256SUMS`.
- Container image `ghcr.io/dhiva-labs/apiworkbench-cli` (amd64 and arm64),
  tagged with the version, `major.minor` and `latest`.
- GitHub Action `Dhiva-Labs/apiworkbench-action`: installs the CLI with a
  checksum check, runs a collection and writes a job summary.
- Ready-to-copy CI setups for GitHub Actions, GitLab CI, Jenkins, Azure
  Pipelines and CircleCI in `docs/ci/`.
- **OpenAPI.** Export collections as OpenAPI 3.1 as well as 3.0 (JSON or
  YAML). Import specs from a URL and specs split across several files, with
  strict limits on what can be read. Webhooks import as requests to your own
  receiver (`{{webhookUrl}}`).
- "Sync from spec" previews and applies changes from an updated OpenAPI
  document, keeping your edits and never deleting requests.
- **Docs site.** Generate a multi-page static docs site (folder or .zip) with a
  folder-tree sidebar, search and light/dark and print styles; it works from
  disk or any static host. The single-page HTML docs gain search.
- Code samples in docs: cURL, Python, JavaScript, Go, Java and C# by default,
  or any of the 19 languages, with variables kept as placeholders and
  credentials masked. Docs can be generated straight from an OpenAPI file.
- `apiworkbench-cli docs` writes a documentation site, zip, HTML page or
  Markdown file from a workspace export, a Postman collection or an
  OpenAPI/Swagger file, with selectable code-sample languages and secrets
  masked.
- `apiworkbench-cli run` accepts an OpenAPI or Swagger file directly and runs
  the spec's example requests; tags work with `--folder`.
- A `summary` reporter (`-r summary`, `--reporter-summary-export`) writes a
  Markdown job summary and appends to `GITHUB_STEP_SUMMARY` in GitHub Actions.
  `--help` lists the commands, and each command has its own help.
- **More test checks** in the Tests tab: body matches pattern, JSON field
  exists / does not exist / type is, array length equals / at least / at
  most, header exists / matches pattern, and matches JSON schema. Streaming
  flow steps can also expect a message that matches a JSON schema.
- **Matches the OpenAPI spec** checks status, content type, headers and body
  against the spec a collection was imported or synced from, or a spec file
  you choose. The collection runner can check every response, and without a
  spec the check is reported as skipped, never as passed.
- CLI: `--openapi <file>` and `--contract`. Reports show skipped checks and
  the first problems a schema or spec check found.
- **Script libraries**: shared code kept in a collection and loaded with
  `pm.require('name')`. Libraries are kept in workspace exports and version
  history, and run only when the collection's scripts are allowed.

### Changed

- WebSocket, SSE, Socket.IO, MQTT and gRPC requests are documented as what
  they are, with their flow steps, and docs list each request's tests.
- The Microsoft Store and Google Play listings describe scripts, OpenAPI,
  streaming protocols and the command-line runner.
- OpenAPI 3.0 export merges all array items and examples into its schemas.

### Fixed

- Editing a gRPC request no longer drops other settings saved with it.

### Upgrading

- Collections saved by 1.6.0 that use the new test checks show those checks
  as "Status equals" in 1.5.x and earlier, which don't know them. Flows and
  script libraries are ignored by earlier versions.
- WebSocket, SSE and gRPC requests now run in the collection runner and the
  CLI, so a run that used to skip them can now fail on them.

## [1.5.0] - 2026-11-20

The security release: credentials stay with the server they were meant for,
imported collections can't act on your machine before you've looked at them,
secrets live in the system keychain, and reports no longer carry them. Also a
leaner, edge-to-edge Android build and refreshed dependencies.

### Security

- **Redirects.** A redirect to another site no longer carries credentials:
  `Authorization`, cookies, proxy credentials, API key and AWS signature
  headers, and other headers that look like secrets are dropped, including on
  an https → http downgrade. Server-Sent Events follow redirects with the same
  rules.
- Digest and NTLM only answer authentication challenges from the server the
  request was sent to.
- Requests and redirects are limited to http and https. A redirect to any
  other kind of address is shown instead of followed.
- **Imported collections.** Imports no longer bring local file paths; choose
  upload files again. The import summary says how many were left out.
- Scripts in an imported collection run only after you allow them: the first
  Send or Runner start asks once (Allow scripts, Run without scripts,
  Cancel). Collections from earlier versions stay trusted.
- Importing globals no longer silently replaces existing values; you choose
  to keep yours or replace them.
- Postman collection and workspace exports leave out OAuth tokens, passwords,
  API keys and other auth secrets unless "Include current values and secrets"
  is on.
- `apiworkbench-cli` reads request files only inside `--working-dir` (default:
  the current folder); `--insecure-file-read` allows other locations.
- **Keychain.** Passwords, tokens, API keys, OAuth tokens, credential headers,
  secret variable values, the proxy password and client certificate
  passphrases are kept in the system keychain instead of the workspace files:
  the Secret Service (GNOME Keyring, KWallet) on Linux, Windows data
  protection, the Android Keystore and the macOS Keychain. Existing workspaces
  are moved over on first start.
- Without a keychain, secrets are kept in a file in the data folder that only
  your user can read, and Settings › Security says so. Snap users can run
  `sudo snap connect apiworkbench:password-manager-service` and restart the
  app to use the desktop keyring.
- Request history and collection version history no longer store
  credentials; existing history is cleaned on first start. A request reopened
  from history needs its auth chosen again.
- The data folder is readable only by your user (folder 0700, files 0600) on
  Linux and macOS.
- **Reports.** Load-test logs and reports (HTML, CSV, JSON) and command-line
  reports (console, JSON, HTML, JUnit) mask API keys, tokens, signatures,
  passwords and secret variable values, including URL-encoded forms.
  Command-line reports also mask `Authorization`, `Cookie` and `Set-Cookie`.
- Load-test logs, response previews and the HTTP/3 engine's temporary files
  are written to private, per-run folders instead of shared fixed ones.
- HTTP/3 on Linux and Windows keeps headers and passwords out of the process
  list and ignores `~/.curlrc`.
- OAuth browser sign-in ignores answers that don't match the sign-in in
  progress and warns when a fixed `state` value is configured.
- Android: workspace data is no longer included in cloud backups or
  device-to-device transfers.
- The script engine (QuickJS-ng) is updated to 0.18.0 for upstream
  memory-safety fixes.
- dio_http2_adapter 2.9.0 (GHSA-cr65-55v9-xhvv). ApiWorkbench follows
  redirects itself, so the adapter's redirect code was not used, but the
  dependency is updated.

### Changed

- Android draws edge to edge on every version, with the system bars handled
  consistently.
- Android: a leaner release build. The app's own Java/Kotlin code is about a
  third smaller and almost all of it is optimised.
- HTTP/3 on Android falls back to HTTP/1.1 on devices without a working
  Cronet provider, and plain `http://` requests use HTTP/1.1.
- File picking and saving use file_picker 13 on every platform; Android image
  picks no longer decode full-size images.
- dio 5.11.1 (response streams respect backpressure, so large responses no
  longer pile up in memory) and the HTTP/2 adapter offers HTTP/1.1 to servers
  that refuse h2-only negotiation.
- Linux packages depend on libsecret; the AppImage includes it.
- macOS: sandboxed builds can receive the OAuth sign-in redirect and open and
  save the files you pick.
- Dependencies refreshed, including cupertino_icons 2 and flutter_svg 2.4.

### Upgrading and downgrading

- Once 1.5.0 has moved them, ApiWorkbench 1.4.x shows empty passwords, tokens
  and secret variables, because they are in the keychain. Upgrading again
  brings them back. Export with current values before downgrading if you need
  them in 1.4.
- Cross-site redirects now drop custom headers that look like secrets (for
  example `X-Session-Id`). Same-site redirects are unchanged.

## [1.4.0] - 2026-10-31

The Postman gaps release: scripts, every Postman auth type, cookies, the
console, streaming protocols, gRPC and the formats Postman reads and writes.

### Added

- **Scripts.** Pre-request and post-response scripts run with Postman's
  `pm` API on an embedded QuickJS engine (built from source for every
  platform, including arm64). Scripts run at collection, folder and
  request level, in Postman's order.
  - Variables: `pm.environment`, `pm.collectionVariables`, `pm.globals`,
    `pm.variables` and `pm.iterationData`.
  - Requests: `pm.request` (pre-request scripts can change it),
    `pm.response`, `pm.sendRequest` and `pm.cookies`.
  - Tests: `pm.test`, `pm.expect` (chai) and the `pm.response.to.*`
    assertions.
  - Flow: `pm.execution.skipRequest` and `postman.setNextRequest` in the
    runner.
  - Libraries: lodash, crypto-js, moment, uuid, tv4 and ajv through
    `require()`.
  - `console.*` output goes to the Console.
  - `pm.visualizer` output appears in a new Visualize response tab.
  - Scripts get a timeout, a memory cap, and no file system access.
- **Auth.** OAuth 2.0 with every grant: authorization code with PKCE,
  implicit, password and client credentials. "Get new access token" signs in
  through the system browser and a local redirect listener. Tokens refresh
  automatically, and a saved-token list is kept per request.
  - Also: OAuth 1.0, Digest, NTLM, AWS Signature v4, Hawk, Akamai EdgeGrid
    and JWT Bearer.
  - Requests can inherit auth from their folder or collection.
- **Collection and folder settings**: auth, scripts and description for each
  collection and folder.
- **Cookies**:
  - An RFC 6265 cookie jar. It keeps cookies from every response (redirect
    hops included) and sends them back.
  - A cookie manager to browse, add, edit and delete cookies.
  - A Cookies response tab.
  - Settings to turn the jar off app-wide and per request.
- **Console.** Every request on the wire, redirects included, with headers
  and bodies, plus script output. It has filters and search, and secret
  values are masked.
- **Request settings**: a per-request Settings tab for following redirects,
  the redirect limit, keeping the method and Authorization on redirects,
  certificate checks, URL encoding, the cookie jar and the timeout.
- **Proxy and certificates**:
  - Proxy: none, system (environment variables) or custom, with a login and
    a bypass list.
  - An extra trusted CA certificate.
  - Client certificates (mutual TLS) per host, as PEM or PFX.
- **Variables**:
  - A Globals scope.
  - Separate initial and current values. Scripts and captures write current
    values; you can reset or persist them.
  - Secret variables, masked in editors, the Console, docs and reports.
- **New request types**:
  - WebSocket: composer, saved messages, ping and auto-reconnect.
  - Socket.IO: event listeners and emit with acknowledgements.
  - MQTT: subscriptions, publish, QoS, retain and last will.
  - Server-Sent Events, with reconnect and `Last-Event-ID`.
  - gRPC: services from server reflection or imported `.proto` files; all
    four call types, metadata, TLS and deadlines.
- **GraphQL**:
  - Fetch the schema by introspection.
  - Browse it in an explorer and click to insert fields with their
    variables.
  - Field suggestions while you type, and a prettifier.
- **Path variables**: `:id` segments get their own table under Params, and
  values are filled in on send.
- **Code snippets in 19 languages**: cURL, HTTPie, wget and PowerShell;
  Python, JavaScript and Node; Java, Kotlin, C# and Go; PHP, Ruby, Swift,
  Dart and Rust. Snippets use the resolved request, with auth, or with
  `{{variables}}` kept as written.
- **Bulk edit** for params, headers and form fields, as `key: value` lines.
- **Response tools**:
  - A Preview tab for HTML, images, SVG and PDF, and a hex view for binary
    bodies.
  - Save the response body to a file.
  - Find in body (Ctrl+F).
  - A full-body view beyond the 64 KB preview.
- **Saved response examples**: save a response as an example, then edit,
  duplicate or delete it from the collection tree.
- **Import and export**:
  - Postman: export collections (v2.1), environments and globals. Postman
    imports now keep scripts, examples, path variables, inherited auth,
    folder settings, globals and secret variables.
  - OpenAPI 3.0 and 3.1 and Swagger 2.0: import (JSON or YAML) and export
    (OpenAPI 3.0).
  - HAR: import, with static assets left out.
- **Runner and CLI**:
  - The collection runner takes CSV or JSON data files.
  - New `apiworkbench-cli` command, a Newman-style runner for CI. It runs a
    workspace export or a Postman collection with environment, globals and
    data files, and writes cli, JSON, JUnit and HTML reports. It ships in
    the .deb, the tarball, the snap (`apiworkbench.cli`) and the Windows
    zip.
- **Collection docs and history**:
  - Generate documentation for a whole collection, as one HTML page or as
    Markdown.
  - Local version history for collections, with a diff and restore.

### Changed

- Redirects are followed by the app, hop by hop, so cookies and the Console
  see each one. The Authorization header is dropped when a redirect leaves
  the original host.
- GET requests send their body when one is set, like Postman. HEAD never
  does.
- Saving a request keeps its place in the collection.
- On Android, iOS and macOS, HTTP/3 falls back to HTTP/1.1 when a proxy,
  CA, client certificate or "don't verify" is set, because the platform
  network stacks don't apply those settings.

## [1.3.1] - 2026-10-16 (not published; included in 1.4.0)

### Added

- Linux arm64 and Windows arm64 builds, next to the x64 ones. CI builds,
  tests and starts each package on a native runner of its architecture, and
  a published release carries `apiworkbench_<version>_arm64.deb` (with its
  `.sha256`), `ApiWorkbench-<version>-linux-arm64.tar.gz` and
  `ApiWorkbench-<version>-windows-arm64.zip`. The snap and the Microsoft
  Store package build for arm64 too.
- Windows x64 zip (`ApiWorkbench-<version>-windows-x64.zip`), Linux tarballs
  for x64 and arm64, and Microsoft Store packaging for Windows (`msix_config`
  in `pubspec.yaml`, `tool/build_store_msix.ps1`).
- A privacy policy (`PRIVACY.md`): requests are sent only when you send them,
  to the addresses you enter, and nothing is reported to Dhiva Labs.

### Changed

- The Microsoft Store package leaves out the Chaos Mode meme clips (third-party
  audio) and uses the synthesized sounds instead. Every other build keeps the
  clips.
- The Windows executable is labelled ApiWorkbench / Dhiva Labs in its version
  info, so the Windows data folder is `%APPDATA%\Dhiva Labs\ApiWorkbench`.
- Locked `jni` to 1.0.3, which compiles on Linux arm64.
- The load test's test teardown waits for the log file to be deleted, so the
  test suite passes on Windows.

### Fixed

- Windows: Chaos Mode played no sound because PowerShell did not load the
  media player assembly, and a user name with an apostrophe (for example
  `O'Neil`) broke the clip path.
