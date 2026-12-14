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
ApiWorkbench
```
12 characters, the same as `android:label` in the manifest.

---

## Short description
*(Play limit: 80 characters)*

```
API client for REST, GraphQL, gRPC and WebSocket, with scripts and tests
```
72 characters. No superlatives, no third-party names.

---

## Full description
*(Play limit: 4000 characters)*

```
ApiWorkbench is an API client for building, sending and testing requests on your phone or tablet. No account, no ads, no analytics: it sends a request only when you ask it to, and only to the address you enter. Passwords, tokens and secret variables are encrypted with a key held in the Android Keystore.

BUILD REQUESTS
• Every HTTP method, including the new QUERY method, over HTTP/1.1, HTTP/2 or HTTP/3
• Query and path parameters, headers, and JSON, text, XML, form-urlencoded, multipart, binary file and GraphQL bodies
• Auth: Bearer, Basic, API key, OAuth 2.0 (with PKCE and token refresh), OAuth 1.0, Digest, NTLM, AWS Signature v4, Hawk, Akamai EdgeGrid and JWT. Folders and collections can share their auth
• A cookie jar and cookie manager, per-request settings, a proxy, a custom CA and client certificates
• Request tabs: keep several requests open at once

BEYOND HTTP
• WebSocket, Socket.IO, MQTT and Server-Sent Events with a live message log
• gRPC with server reflection or .proto files, for all four call types
• GraphQL schema by introspection: browse it, insert fields and get suggestions while you type

SCRIPTS AND TESTS
• Pre-request and post-response JavaScript with the pm API you know from Postman: pm.test, pm.expect, pm.sendRequest, variables, cookies and pm.visualizer, with lodash, moment, crypto-js and ajv
• Tests without code: status, body text, JSON fields (data.items[0].id), headers and response time
• Captures: save a token or an id from a response into a variable for the next request
• Collection runner with iterations, delays and data files (CSV or JSON), plus a monitor mode that re-runs every few seconds
• Load testing with up to 1,000 parallel users and live p50/p95/p99 latency. Save the call log as an HTML, CSV or JSON report, with credentials masked

IMPORT, EXPORT AND SHARE
• Postman collections (v1, v2.0, v2.1), environments, globals and data exports, both ways
• OpenAPI 3.0 and 3.1, Swagger 2.0 and HAR import; export a collection as OpenAPI
• cURL import and export, and code for the request in 19 languages
• Workspace export to move to another device; passwords and tokens stay out unless you include them
• Documentation for a request or a whole collection as HTML or Markdown, secrets masked
• Imported collections ask before running their scripts the first time

ORGANISE
• Collections with folders, environments, globals and collection variables: write {{baseUrl}} once and switch environments in one tap
• Dynamic variables such as {{$guid}} and {{$timestamp}}
• History of your last 100 sends, version history for each collection, and saved examples

READ RESPONSES
• Status, latency and size at a glance, syntax-highlighted JSON, raw and preview views, headers, cookies and find in body
• A console with every request on the wire, redirects included

FITS YOUR SCREEN
• Phone layout with a navigation drawer and request and response tabs; wider screens get a side panel and a draggable splitter
• Help on every field, with an example: long-press to see it
• Teal light and dark themes, and Graphite
• Optional Chaos Mode: a sound for each kind of status and confetti on success

ApiWorkbench also runs on Windows and Linux, with a command-line runner for CI.
```
3224 characters. Android notes: picking a folder of .proto files is not available (single files are), and the command-line runner is desktop-only.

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
