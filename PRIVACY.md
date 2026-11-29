# Privacy Policy: ApiWorkbench

Last updated: 30 November 2026

ApiWorkbench is an API client made by Dhiva Labs. This policy covers the app
on every platform it ships on (Windows, including the Microsoft Store build,
Linux, macOS, Android and iOS).

## Summary

ApiWorkbench needs no account and has no analytics, telemetry, advertising
or crash reporting. It sends network requests only when you ask it to, only
to the addresses you enter. Nothing is sent to Dhiva Labs unless you choose
to sign in to the optional Dhiva Cloud service and turn on sync for an item;
"Optional: Dhiva Cloud" below says exactly what is sent then.

## Data stored on your device

Kept as JSON files in the app's private data folder (on Windows,
`%APPDATA%\Dhiva Labs\ApiWorkbench\apiworkbench`, or the app's private package
storage when installed from the Microsoft Store):

- **Collections and requests** you create or import, including URLs, headers,
  bodies, auth settings, tests and captures.
- **Environments, globals and variables**, which can hold secrets such as
  tokens and passwords if you put them there. Variables marked secret are
  only masked on screen and in exports, not encrypted.
- **Auth tokens** that OAuth 2.0 sign-ins return, stored with the request,
  folder or collection that uses them.
- **Cookies** that servers set, in `cookies.json`, until they expire or you
  delete them in the cookie manager (or turn the cookie jar off).
- **Collection history**: earlier versions of each collection, up to 50 per
  collection, in `history-*.json` files.
- **History**: the last 100 requests you sent (the request, status code,
  duration and time). Response bodies are not kept in history.
- **Settings**, including Chaos Mode sound rules.
- **Sound clips** you import for Chaos Mode, in a `sounds` folder.

These files are not encrypted; they are protected by your operating system
account like your other files. Removing the app (or that folder) deletes them.

When a load test records its call log, the log (and response bodies, if you
ask for them) is written to a folder of its own in your temporary folder (named
`apiworkbench-load-` plus random characters, readable only by you) and deleted
when the next run starts or the load tester closes.

Files you export (workspace exports, Markdown docs, load test reports in HTML,
CSV or JSON) are written only where you choose to save them. Markdown docs
mask auth tokens. Load test reports and command-line reports mask secret
variable values and credential query parameters (such as `api_key` and
`access_token`); command-line reports also mask the Authorization, Cookie and
Set-Cookie headers.

## Network use

All network traffic is started by you:

- **Requests, collection runs and load tests** go to the URLs you enter, with
  the headers, bodies and credentials you configure. What those servers do
  with the data is governed by their own policies.
- **HTTP/3 requests** on Windows and Linux are made by your system's `curl`
  program, with the same request data, using temporary files that are
  deleted afterwards.
- **Scripts** (pre-request and test scripts) can send requests with
  `pm.sendRequest`, to the addresses the script names. They run only when you
  send a request or run a collection. Scripts in collections you import from
  others run the same way, so read them before you send.
- **OAuth 2.0 sign-in** opens the provider's page in your browser and listens
  briefly on 127.0.0.1 (your own computer only) for the redirect back, then
  stops listening.
- **WebSocket, Socket.IO, MQTT, Server-Sent Events and gRPC** connections go
  to the addresses you enter and stay open until you disconnect.
- **Importing a Chaos Mode clip from a URL** downloads that page and the
  audio file from the address you give (for example myinstants.com).

The app makes no other connections: no update checks, no usage reporting.

## Optional: Dhiva Cloud

ApiWorkbench works fully without an account. Dhiva Cloud, a service made by
Dhiva Labs, can sync items you choose between your devices. It is off until
you sign in under Settings > Dhiva Cloud. Until then the app sends nothing to
Dhiva Cloud or anywhere else at Dhiva Labs, and does not check whether it is
there.

If you sign in:

- **Signing in** opens the Dhiva Cloud sign-in page in your browser; the app
  never sees your password. It listens briefly on 127.0.0.1 for the browser to
  come back, then keeps the session it receives in your system keychain, never
  in the data folder. The name of your computer is sent once, so you can tell
  this install apart under "Connected apps".
- **Signing in alone uploads nothing.** Each collection and environment, and
  the globals, sync only once you turn them on; every switch starts off.
  "From other devices" brings in the items your other devices sync, only if
  you turn it on.
- **What is uploaded**, for each item you turn on: the collection (its name,
  folders, variables, and requests with their URLs, parameters, headers,
  bodies, scripts, tests and saved examples), the environment (its name and
  variables) or the globals. Before anything leaves your device the app
  removes the passwords, tokens, keys and secrets in auth settings, the values
  of credential headers (such as Authorization and Cookie, and the Set-Cookie
  headers of saved examples), protocol passwords, the values of variables
  marked secret, and the current values of all variables. A field that only
  names a variable, such as `{{token}}`, is kept. A password or key typed
  straight into a URL, a parameter or a body, rather than into an auth
  setting or a secret variable, is uploaded as typed: keep such values in
  secret variables if an item will be synced.
- **Never uploaded:** cookies, request history, collection history, settings,
  Chaos Mode sounds, load test logs, and any item you did not turn on.
- **Where it goes:** to the Dhiva Cloud server you sign in to, which is
  `https://cloud.dhivalabs.com` unless you enter the address of a self-hosted
  one. It is stored in the workspace you pick, where that workspace's members
  can see it, and changes made on your other devices come back to this one.
  Scripts that arrive this way, new or changed, run only after you allow them,
  as with imports.
- **While signed in** with something turned on, the app keeps a connection to
  that server to hear about changes, and syncs after you edit a synced item.
- **Signing out** revokes the session on the server, removes it from the
  keychain, turns every item's sync off and ends all contact with Dhiva Cloud.
  Your collections, environments and globals stay on this device exactly as
  they were. Copies already uploaded stay in the workspace until they are
  deleted there.

For this, the data folder also holds `cloud.json` (the server address, the
workspace and which items sync) and, while signed in, `cloud-sync.json`
(revision numbers and checksums of synced items, no content).

## Children

The app itself collects no personal information from anyone, including
children. If you sign in to Dhiva Cloud, the account you sign in with is
held by that service under its own privacy policy.

## Changes

If this policy changes, the new version will be published in this file in the
app's public repository: <https://github.com/Dhiva-Labs/ApiWorkbench>.

## Contact

Questions about this policy: reachout@dhivalabs.com
