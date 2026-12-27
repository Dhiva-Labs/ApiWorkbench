# Privacy Policy: ApiWorkbench

Last updated: 28 December 2026

ApiWorkbench is an API client made by Dhiva Labs. This policy covers the app
on every platform it ships on (Windows, including the Microsoft Store build,
Linux, macOS, Android and iOS).

## Summary

ApiWorkbench has no accounts, analytics, telemetry, advertising or crash
reporting. It sends network requests only when you ask it to, only to the
addresses you enter, and nothing is sent to Dhiva Labs.

## Data stored on your device

Everything except the secrets described below is kept as JSON files in the
app's private data folder (on Windows,
`%APPDATA%\Dhiva Labs\ApiWorkbench\apiworkbench`, or the app's private package
storage when installed from the Microsoft Store):

- **Collections and requests** you create or import, including URLs, headers,
  bodies, auth settings, tests and captures.
- **Environments, globals and variables.** Mark a variable as secret if it
  holds a token or password: its value is then kept with the secrets below. The
  value of any other variable is saved as plain text.
- **Cookies** that servers set, in `cookies.json`, until they expire or you
  delete them in the cookie manager (or turn the cookie jar off).
- **Collection history**: earlier versions of each collection, up to 50 per
  collection, in `history-*.json` files, without the secrets.
- **History**: the last 100 requests you sent (the request, status code,
  duration and time), without auth details, credential headers and secret
  variable values. Response bodies are not kept in history.
- **Settings**, including Chaos Mode sound rules.
- **Sound clips** you import for Chaos Mode, in a `sounds` folder.

These files are not encrypted; they are protected by your operating system
account like your other files, and on Linux and macOS only your user can read
them. Removing the app (or that folder) deletes them.

### Secrets

Passwords, tokens and API keys in auth settings (also the tokens that OAuth 2.0
sign-ins return), credential headers such as `Authorization`, the values of
variables marked secret, the proxy password, and client certificate passphrases
are not written to those files. They are kept in your system's own protected
storage: the Secret Service (GNOME Keyring, KWallet) on Linux, Windows data
protection, the Android Keystore, or the Keychain on macOS and iOS.

When that storage cannot be reached, for example on a Linux system without a
keyring, they are kept in `secrets.json` in the data folder instead. That file is
**not encrypted**; on Linux and macOS only your user can read it. Settings,
Security shows which of the two is in use.

Secrets you type anywhere else, such as in a URL, a body or a variable that is
not marked secret, are saved as plain text with the rest of the request.
Cookies are kept in `cookies.json`, not in the protected storage. Removing the
app may leave its entry in the Linux keyring or the macOS Keychain; you can
delete it there.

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
  send a request or run a collection. Scripts in a collection you import do not
  run until you allow them: the first time you send from it, the app asks
  whether to allow its scripts, run without them, or cancel. Once allowed, they
  run without asking again, so read them first. Collections that were already in
  the app before version 1.5.0 count as allowed.
- **OAuth 2.0 sign-in** opens the provider's page in your browser and listens
  briefly on 127.0.0.1 (your own computer only) for the redirect back, then
  stops listening.
- **WebSocket, Socket.IO, MQTT, Server-Sent Events and gRPC** connections go
  to the addresses you enter and stay open until you disconnect.
- **Importing a Chaos Mode clip from a URL** downloads that page and the
  audio file from the address you give (for example myinstants.com).

The app makes no other connections: no update checks, no usage reporting.

## Children

ApiWorkbench does not collect personal information from anyone, including
children.

## Changes

If this policy changes, the new version will be published in this file in the
app's public repository: <https://github.com/Dhiva-Labs/ApiWorkbench>.

## Contact

Questions about this policy: reachout@dhivalabs.com
