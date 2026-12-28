# Play Console listing — ApiWorkbench 1.6

Every claim below was checked against the code of 1.6.1. The
Play build is made with `tool/build_play_aab.sh`, which leaves out the
third-party meme clips (`--dart-define=CHAOS_MEME_SOUNDS=false`), so the
listing does not mention them. Keyboard shortcuts and the desktop icon rail
are left out: they belong to the desktop listing.

---

## App name
*(Play limit: 30 characters)*

```
ApiWorkbench: REST API Client
```
29 characters. The launcher label (`android:label`) stays ApiWorkbench.

---

## Short description
*(Play limit: 80 characters)*

```
Test REST, GraphQL, gRPC and WebSocket APIs: scripts, OpenAPI, load testing
```
75 characters. No price or ranking words and no other company's name (Play's
metadata policy).

---

## Full description
*(Play limit: 4000 characters)*

```
Build, send and test API requests on your phone or tablet: REST, GraphQL, gRPC, WebSocket, Socket.IO, Server-Sent Events (SSE) and MQTT in one app.

ApiWorkbench is a REST API client, HTTP client and API tester. It is free and open source (MIT licence), with the code on GitHub. No account, no ads, no analytics. Your collections stay on your device, and ApiWorkbench sends a request only when you ask it to, and only to the address you enter. Passwords and tokens are encrypted with a key held in the Android Keystore.

Already have collections? Import them from Postman, OpenAPI, Swagger, HAR or a cURL command and carry on.

Use it to check an endpoint away from your desk, try a public API, test a local dev server, or run a whole API test suite.

SEND ANY REQUEST
• Every HTTP method, including the new QUERY method, over HTTP/1.1, HTTP/2 or HTTP/3
• JSON, text, XML, form, multipart, binary file and GraphQL bodies
• Auth: Bearer, Basic, API key, OAuth 2.0 (PKCE, token refresh), OAuth 1.0, Digest, NTLM, AWS Signature v4, Hawk, EdgeGrid and JWT
• Cookies, a proxy, client certificates and self-signed certificates for dev servers

GO BEYOND REST
• GraphQL: load the schema, browse it and get field suggestions
• gRPC: server reflection or .proto files, all four call types
• WebSocket, Socket.IO, SSE and MQTT with a live message log
• Test flows for WebSocket, SSE and gRPC: send, wait for a message, check it, save a value

IMPORT AND EXPORT
• Postman collections (v1, v2.0, v2.1), environments, globals and data exports, with folders, auth, variables and scripts
• OpenAPI 3.0 and 3.1, Swagger 2.0 and HAR files
• cURL: paste a command, or copy a request as cURL or as code in 19 languages
• Export to Postman or OpenAPI, or move your whole workspace to another device
• Make HTML or Markdown docs from a collection, with secrets masked

TEST YOUR API
• Checks without code: status, body, JSON fields, headers, response time and JSON schema
• OpenAPI contract checks: see if a response still matches its spec
• Pre-request and test scripts in JavaScript with the pm API used in Postman: pm.test, pm.expect, pm.sendRequest
• Captures: save a token or an id from one response for the next request

RUN COLLECTIONS
• Run a folder or a collection up to 100 times, with a pass/fail list and response times
• Use a CSV or JSON data file: one run per row
• Monitor mode repeats the run every few seconds

LOAD TEST
• Up to 1,000 parallel users, by iterations, by time or until you stop
• Live throughput and p50/p95/p99 latency
• Save an HTML, CSV or JSON report

MOCK SERVER
• Serve a collection's saved example responses from a local address, to build an app before the API exists or while it is down
• Pick an example or any status with a header, add a delay, and fill answers in from the request
• Light on memory, and it keeps running while you work in other screens

AUTOMATE IN CI
• Export your collection and run the same tests with apiworkbench-cli, a free command-line runner for Linux and Windows computers and CI
• Works in GitHub Actions, GitLab CI and Jenkins, with JUnit, JSON and HTML reports
• The command-line runner is a separate download from GitHub; it does not run on Android

STAY ORGANISED
• Folders, request tabs and the history of your last 100 sends
• Environments and variables: write {{baseUrl}} once and switch from dev to production in one tap
• Highlighted JSON, raw view, headers and search in the response
• Light and dark themes, a phone layout and a tablet layout
• Help on every field: long-press to see it
• Chaos Mode, if you want it: a sound for each kind of status and confetti on success

ApiWorkbench also runs on Windows and Linux, and your collections move between them.

ApiWorkbench is made by Dhiva Labs. It is not affiliated with Postman or the other products named here.
```
3823 characters. Updated 2026-12-28 (mock server added): opens with what the user can do and with
every protocol, and adds contract checks, JSON schema checks and test flows.

Android notes: test flows cover WebSocket, SSE and gRPC, not Socket.IO or MQTT.
Picking a folder of .proto files is not available (single files are). The
command-line runner does not run on Android, so the text says it is a separate
download for computers and CI. The full description and the short description
are the same in `fastlane/metadata/android/en-US/`; change both together.

---

## Release notes (closed testing, 1.3.0)
*(Play limit: 500 characters)*

```
<en-US>
First release on Google Play.
• Build and send requests with every HTTP method, body type and auth helper, over HTTP/1.1, HTTP/2 or HTTP/3
• Collections, folders, environments and variables; import from Postman or cURL
• Tests, captures, a collection runner and load testing with reports
• Help on every field (long-press), and Teal and Graphite themes
</en-US>
```

---

## Store settings

| Field | Value |
| --- | --- |
| App or game | App |
| Category | Tools |
| Tags | Developer tools (pick the closest Play offers) |
| Email | reachout@dhivalabs.com (the address in `PRIVACY.md`) |
| Website | https://github.com/Dhiva-Labs/ApiWorkbench |
| Phone | — (optional, left empty) |
| Privacy policy | https://github.com/Dhiva-Labs/ApiWorkbench/blob/main/PRIVACY.md |

---

## Graphics

| Asset | File | Spec |
| --- | --- | --- |
| App icon | `store/graphics/icon-512.png` | 512 × 512, opaque PNG |
| Feature graphic | `store/graphics/feature-graphic-1024x500.png` | 1024 × 500, opaque PNG |
| Phone screenshots | `store/graphics/screenshots/phone/*.png` | 1080 × 1920 (9:16) |

Both graphics are generated by `store/scripts/make_store_graphics.py`; the
screenshots by `integration_test/play_screenshots_test.dart`:

```sh
flutter test integration_test/play_screenshots_test.dart -d linux --dart-define=CHAOS_MEME_SOUNDS=false
```

The test writes RGBA PNGs; Play wants screenshots without alpha, so flatten
them before uploading:

```sh
python3 -I -c "from PIL import Image; import glob; [Image.open(f).convert('RGB').save(f) for f in glob.glob('store/graphics/screenshots/phone/*.png')]"
```
