# Play Console listing — ApiWorkbench 1.5.0

Every claim below was checked against the code of 1.5.0 (tag `v1.5.0`). The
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
HTTP & REST API tester: GraphQL, cURL import, collections, tests, load testing
```
78 characters.

---

## Full description
*(Play limit: 4000 characters)*

```
ApiWorkbench is a REST API client, HTTP client and API tester for Android. Build and send HTTP requests, test REST and GraphQL APIs and read JSON responses on your phone or tablet.

Coming from Postman? Import your Postman collections, environments and globals in one step, or paste a cURL command. Folders, auth, variables and tests come with them.

Free and open source (MIT licence), with the code on GitHub. No account, no sign-in, no ads, no analytics. Your collections are stored on your device, and ApiWorkbench sends a request only when you ask it to, and only to the address you enter. Passwords and tokens are encrypted with a key held in the Android Keystore.

Made for backend and mobile developers, QA and test engineers, and students learning APIs: test a REST endpoint, try a public API, check a local dev server or run an API test suite on the go.

BUILD HTTP REQUESTS
• Every HTTP method: GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS and the new QUERY method
• Query params, headers, and JSON, text, XML, form-urlencoded, multipart form-data, binary file and GraphQL bodies, with a JSON beautifier
• Auth: Bearer, Basic, API key, OAuth 2.0 (PKCE, token refresh), OAuth 1.0, Digest, NTLM, AWS Signature v4, Hawk, EdgeGrid and JWT
• HTTP/1.1, HTTP/2 and HTTP/3 (QUIC)
• Accept self-signed certificates for local dev servers, and set your own timeouts
• Request tabs: keep several requests open at once

WEBSOCKET, GRPC AND GRAPHQL
• WebSocket, Socket.IO, MQTT and Server-Sent Events with a live message log and scripted test flows
• gRPC with server reflection or .proto files, all four call types
• GraphQL schema by introspection, with field suggestions

ORGANISE COLLECTIONS AND ENVIRONMENTS
• API collections with folders
• Environments and collection variables: write {{baseUrl}} once and switch between dev, staging and production in one tap
• Dynamic variables such as {{$guid}}, {{$timestamp}} and {{$randomEmail}}
• History of your last 100 sends

IMPORT FROM POSTMAN AND CURL
• Import Postman collections (v1, v2.0 and v2.1), environments, globals and full Postman data exports. Folders, auth, variables and every body type carry over, and common test checks become Tests
• Import OpenAPI 3.0/3.1, Swagger 2.0 and HAR; export collections to Postman or OpenAPI
• Import a request from a cURL command, or copy it as cURL or code in 19 languages
• Export your workspace to a file and import it on another device
• Docs for a request or a whole collection as HTML or Markdown, secrets masked

API TESTING AND AUTOMATION
• Pre-request and test scripts with the Postman pm API: pm.test, pm.expect, pm.sendRequest
• Assertions after every send: status code, body text, JSON fields (data.items[0].id), headers, response time
• Captures: save a token or an id from a response into a variable for the next request
• Collection runner: run a folder or a collection for up to 100 iterations, with a pass/fail list and latency stats
• Monitor mode re-runs requests every few seconds; data-driven runs take a CSV or JSON data file
• CI automation: the free apiworkbench-cli runs your collections in GitHub Actions, GitLab CI or Jenkins, with JUnit reports

LOAD TESTING
• Up to 1,000 parallel users, by iterations, duration or until stopped
• Live throughput and p50/p95/p99 latency
• Save the call log as an HTML, CSV or JSON report

READ RESPONSES
• Status, latency and size at a glance
• Syntax-highlighted JSON viewer, a raw view and a sortable headers table; copy any response

CHAOS MODE (OPTIONAL)
• A sound for each kind of status, confetti on success and a screen shake on errors, with your own clips if you like

FITS YOUR SCREEN
• Phone layout with a navigation drawer; tablets get a side panel and a draggable splitter
• Help for every field, with an example: long-press to see it
• Light and dark themes

ApiWorkbench also runs on Windows and Linux with the same collection format, so your API workspace moves between desktop and phone.
```
3960 characters. Updated 2026-12-16: says it is free and open source (MIT) and adds an API TESTING AND AUTOMATION section with the apiworkbench-cli for CI, because AI assistants comparing Android API clients listed its open-source status and automation as "not established". Trimmed elsewhere to stay under 4000. Search-tuned wording from the 2026-12-08 listing update, with the 1.5.0 features added. Android notes: picking a folder of .proto files is not available (single files are), and the command-line runner is desktop-only.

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
