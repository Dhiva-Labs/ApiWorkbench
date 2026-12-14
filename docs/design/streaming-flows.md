# Streaming flows: WebSocket, SSE and gRPC requests as tested runs

Issue #82. Status: implemented for 1.6.0.

Until 1.5.0 a WebSocket, Server-Sent Events or gRPC request was something you
connected by hand. The collection runner and `apiworkbench-cli run` dropped
these requests without saying so, and they had no scripts, tests or captures.
This change gives each of them a **flow**: an ordered list of steps that sends
messages, waits for matching ones, captures values and checks a gRPC status.
The runner, the CLI and a **Run flow** button in the request run the flow and
report a pass or fail for every step.

## Where a flow is kept

A flow lives in `RequestModel.protocolConfig['flow']`, next to the protocol's
own settings. `lib/services/flows/flow_model.dart` reads and writes it
(`FlowConfig.of(request)` and `config.saveTo(request)`). `models.dart` does
not change. Defaults are left out, so a request without a flow has no `flow`
key.

```json
"protocol": {
  "subprotocols": "",
  "flow": {
    "timeoutMs": 60000,
    "listenMs": 1000,
    "steps": [
      {"type": "send", "text": "{\"op\":\"login\",\"user\":\"{{user}}\"}", "as": "json"},
      {"type": "expect", "match": "jsonEquals", "path": "type", "value": "welcome",
       "timeoutMs": 5000, "captures": {"token": "body.token"}},
      {"type": "send", "text": "{\"op\":\"subscribe\",\"token\":\"{{token}}\"}"},
      {"type": "expect", "match": "regex", "value": "^tick \\d+$"},
      {"type": "wait", "ms": 200},
      {"type": "close"}
    ]
  }
}
```

The gRPC editor used to replace the whole `protocolConfig` map on every edit
(`GrpcConfig.saveTo`), which would have dropped the flow. It now keeps the
keys it does not own. The WebSocket and SSE editors already merged with
`addAll`.

## Steps

| Step | WebSocket | SSE | gRPC |
| --- | --- | --- | --- |
| `send` | One text frame. `as: json` checks the JSON first; `as: binary` decodes base64 and sends a binary frame. | Not offered. SSE cannot send, so the step fails if a file contains one. | One request message as JSON, checked against the method's input type. Unary and server-streaming calls take exactly one: it is sent and the request stream is half-closed. |
| `expect` | Waits for a received frame that matches. | The same, and it can also require an event name (`event`). | Waits for a received response message (as JSON). |
| `wait` | Pauses for `ms` milliseconds. | The same. | The same. |
| `close` | Closes the connection politely (code 1000). | Stops the stream. | Half-closes the request stream, so the server sees the end of the client's messages. The call goes on until the server sends its status. |
| `expectStatus` | Not offered. | Not offered. | Half-closes the request stream if it is still open, waits for the call to end and checks its status. The default is `OK`. The status can be written as a name (`NOT_FOUND`) or a number (`5`). |

`{{variables}}` are filled in when a step starts, not when the flow starts.
This applies to send text, expected values, JSON paths, regular expressions
and event names. A value captured by one `expect` can therefore be sent by
the next `send`.

### Matching

An `expect` step has a check (`match`):

| `match` | Passes when the received message... |
| --- | --- |
| `any` | arrives at all |
| `contains` | contains `value` |
| `equals` | is exactly `value`; when both sides are JSON they are compared as JSON, so spacing and key order do not matter |
| `regex` | matches the regular expression `value`. An invalid expression fails the step at once. |
| `jsonEquals` | is JSON, and the value at `path` equals `value`. A string is compared as it is; other values are compared as JSON, so `1`, `true`, `null` and `{"a":1}` all work. |
| `jsonExists` | is JSON and has a value at `path` |

JSON paths use the syntax of the HTTP assertions and captures: `data.items[0].id`.

**Cursor.** Matching walks everything received since the connection opened.
Each `expect` starts just after the message the previous `expect` matched,
and that includes messages that arrived before the step began. A reply that
comes back while the `send` step is still running is therefore not lost.
Messages that do not match are passed over, not counted as failures.

**Captures.** An `expect` can store values from the message it matched, with
the same `name = source` lines as HTTP captures: `token = body.token`, or a
bare path such as `data.id`. The message text is treated as the body. Captured
values go where HTTP captures go: the active environment, otherwise the
collection.

### Time limits

- `expect` and `expectStatus` steps have their own timeout. The default is 10 s.
- The whole flow has a limit (`timeoutMs`, default 60 s). It covers connecting
  and every step. When it runs out, the step that is running fails and the
  steps after it are reported as not run.
- When the connection closes, an `expect` that has nothing left to match fails
  at once ("The connection closed before a matching message arrived") instead
  of waiting out its timeout.
- Flow runs never reconnect automatically, even when the request's settings
  turn reconnecting on. A reconnect would replay SSE events and hide real
  failures.
- The gRPC call deadline (`deadlineMs`) still applies. The flow limit cancels
  a call that has no deadline.

### When a flow passes

A flow passes when the connection opens, every step passes in order within
its time limit, and every script test passes. For gRPC, the call must also
not end with a status other than OK unless an `expectStatus` step expected
that status.

gRPC details:

- When a flow has no `send` step, the message saved in the request's Message
  tab is sent once when the call starts. Old saved requests keep working this
  way.
- After the last step, a call that is still running has its request stream
  half-closed.
- If the flow has no `expectStatus` step, it gets an implicit one at the end,
  shown as "Status is OK (end of call)":
  - Unary and client-streaming calls are waited for, within the flow limit.
  - Server-streaming and bidirectional calls get the listen window (below).
    A stream still running after that is cancelled, and the implicit check
    notes this rather than failing.

### Requests without steps

Saved requests from before 1.6 have no steps. They still run. The runner
connects, listens for `listenMs` (default 1 s, configurable in the Flow tab),
records what arrives and closes. The request passes when the connection
opened. For gRPC the saved message is sent, and the call must end with OK
(see above).

## Scripts

- **Only the request's own scripts run** (its Scripts tab). Collection and
  folder scripts are for HTTP requests and do not run for WebSocket, SSE or
  gRPC requests. Postman does not run them for its WebSocket and gRPC
  requests either. Running them would break existing collections: a
  collection-level HTTP test such as `pm.response.to.have.status(200)`
  would start failing every streaming request in the runner and the CLI,
  where these requests were skipped before. `collectionScriptsApply`
  (`script_trust.dart`) decides this. `scriptChain` (`executor.dart`) and
  the consent question (`requestHasScripts`) both use it.
- The request's pre-request script runs before connecting. It can set
  variables and change the URL and headers, as for HTTP.
  `pm.execution.skipRequest()` skips the request.
- The request's test script runs after the flow, if the connection opened.
  It gets `pm.messages`: one entry for every message sent and received, in order,
  each `{direction: 'sent' | 'received', data, event, binary, time,
  json()}`. `event` is the SSE event name (undefined elsewhere). `binary`
  marks a binary WebSocket frame, whose `data` is base64. `time` is a
  `Date`. `json()` parses `data`. `pm.test` and `pm.expect` work as for HTTP.
- These requests have no single response. Reading `pm.response` throws
  "pm.response is not available for WebSocket requests: read pm.messages
  instead" (with the right kind). Inside `pm.test` this fails only that test.
  It is not a crash.
- Trust is unchanged. Scripts of an imported collection that were never
  allowed do not run until the user allows them, and that includes a
  streaming request's own scripts. The runner asks once per run and Run
  flow asks before it starts (`AppState.allowImportedScripts`). The executor
  also refuses blocked scripts on its own, as for HTTP. A streaming request
  without scripts of its own needs no consent, even in a collection that
  has collection scripts.

## Where flows run

All three entry points go through `RequestExecutor.execute`
(`lib/services/executor.dart`), which is pure Dart. For a WebSocket, SSE or
gRPC request it hands over to `lib/services/flows/` after the pre-request
scripts. The result travels on `ExecResult.flow`.

- **Request view.** WebSocket, SSE and gRPC requests get a **Flow** tab for
  adding, reordering and editing steps, with hover help on every field. The
  tab has a **Run flow** button that shows pass or fail per step, the script
  tests and the transcript. The views also get a **Scripts** tab, so the
  scripts that now run can be edited. The manual connection and its message
  log are unchanged. A flow run opens its own connection.
- **Collection runner.** The runner includes these requests and shows each
  step's result. Like HTTP rows, the rows show checks, not message bodies.
  Stop cancels a running flow.
- **CLI (`apiworkbench-cli run`).** The CLI runs these requests too. Every
  reporter shows the steps:
  - `cli` prints a line per step, and the transcript with `--verbose`.
  - `json` writes a `flow` object per execution with steps, the transcript and
    the gRPC status.
  - `junit` writes one testcase per step, plus the script tests, and the
    transcript as `system-out`.
  - `html` shows a step list and a collapsible transcript.

  The summary table has a "flow steps" row. Flows are left out of the response
  time averages, because a stream has no single response time.
- **CLI options apply as for HTTP.**
  - `--timeout-request` limits the whole request: connecting, every step and
    the end of the call. When it fires, the request fails with "The request
    timed out after N ms."
  - `--delay-request` waits after a flow as after an HTTP request.
  - `--bail` stops at the first failed flow.
  - Data files and `-n` iterations fill variables in flows as anywhere else.
  - `setNextRequest` from a flow's test script works.

### Transcripts in reports

A transcript is the sent, received and connection messages of one flow run.
In reports each line passes through `Redactor.text`
(`lib/services/redact.dart`), so secret variable values and credentials are
masked. Transcripts are also limited in size:

- Each message is cut to 2,000 characters.
- A report keeps at most 200 lines per execution and says how many were left
  out.
- The engine keeps at most 5,000 messages per run (each up to 1 MB) for
  matching and for `pm.messages`.
- The app runner keeps no transcript at all, only step results.

## Socket.IO and MQTT

These kinds do not fit the step engine cheaply. Socket.IO sends named events
with argument lists and acknowledgements. MQTT needs subscriptions and
publishing to topics. Both are **reported as skipped, with a reason**, never
dropped:

> Socket.IO requests are not run as flows yet. Open the request to use it by
> hand.

A skip counts as passed, as a skip by a pre-request script does. Every
reporter and the runner show the reason. JUnit shows it as `<skipped
message=...>`.

## Security (the 1.5.0 rules still hold)

- **Schemes.** Schemes are limited as before: `ws`/`wss` for WebSocket,
  `http`/`https` for SSE, and `grpc`/`grpcs`/`http`/`https`/`host:port` for
  gRPC. URLs are built by the same `WebSocketConfig.fromRequest`,
  `SseConfig.fromRequest` and `GrpcTarget.parse`.
- **Redirects.** SSE follows redirects in its own code with
  `RedirectCredentialPolicy`. The flow reuses `SseConnection`, so a hop to
  another origin drops credentials, as in the app.
- **Proxy and TLS.** WebSocket and SSE flows use `createIoClient` with the
  app's network settings, so the proxy and CA settings apply. In the CLI,
  `--insecure` turns verification off. gRPC verifies certificates unless
  something turns verification off: the request's own gRPC "Verify
  certificate" switch, its TLS setting, the global setting, or `--insecure`
  in the CLI.
- **`.proto` files.** In the CLI they are read through
  `FileReadPolicy.current`, so the working-directory rule and
  `--insecure-file-read` apply.
- **Reports.** Step messages, transcripts, gRPC status messages and captured
  previews pass through the run's `Redactor`. Credential values in gRPC
  response headers and trailers (`set-cookie`, `authorization`, API key
  headers) are masked when they enter the transcript, as HTTP reports mask
  them. Credential query parameters in `ws://` and `wss://` URLs inside
  transcript lines are masked too.
- **Robustness.** A request whose saved settings cannot be read fails on
  its own, with a message. The runner and the CLI go on with the next
  request.
- **Untrusted scripts.** See Scripts above.

## Persistence

- Workspace export and import, and version history (`collection_diff.dart`
  diffs `protocolConfig`), carry the `flow` key untouched. Tests cover the
  round trip.
- Postman export already leaves out every non-HTTP request and lists it in the
  export summary. The summary line now says when the request had a flow.
- An OpenAPI export has no such requests either.

## Choices that differ from the issue

- `close` on gRPC half-closes, as for client streaming, rather than cancelling.
  A cancelled call ends CANCELLED, which would fail an `expectStatus OK`.
  There is no "cancel" step. A server stream that never ends is cancelled
  after the flow, as described above.
- `equals` compares JSON structurally when both sides parse. The issue only
  asked for "equals". Byte-exact comparison of JSON would break on spacing.
- Flow runs force auto-reconnect off (see Time limits).
- A gRPC request without steps whose server or bidirectional stream is
  still running after the listen window passes, and the call is cancelled.
  The issue asked for "status OK", but a stream that never ends has no
  status to wait for. A unary or client-streaming call is always waited for
  and must end with OK.
- The protocol views get a Scripts tab. The issue did not ask for it, but
  without it the request scripts that now run could not be edited in the
  app.
- Collection and folder scripts do not run for these requests (see
  Scripts). The issue did not say either way.

## Extension points

- **A new check type for `expect`.** Add a value to `FlowMatch`
  (`flow_model.dart`), with its label and whether it uses `path` or `value`.
  Then add a case to `matchMessage` (`flow_match.dart`) and to the label in
  `flowStepLabel` (the compiler points at both, because the switches are
  exhaustive). The Flow tab builds its dropdown from `FlowMatch.values` and
  shows the path and value fields from the same flags. Its value field's
  label and help (`_StepCard._fields` in `lib/ui/protocols/flow_tab.dart`)
  can get a case too. `jsonValueEquals` in `flow_match.dart` is the JSON
  comparison to reuse.
- **A new HTTP assertion.** Add a value to `AssertKind` (`models.dart`) and a
  case to the switch in `_one` (`assertions.dart`). The two share
  `jsonAtPath`.
- **New CLI subcommands.**
  - `_parser()` in `lib/cli/options.dart` registers each command with
    `addCommand`.
  - `parseCommandLine` assumes today that the only command is `run`. It must
    branch on `top.command!.name` before it reads the run options.
  - Each command is a subclass of the sealed `Command`, and `runCli`
    (`lib/cli/cli.dart`) switches on them (`ShowHelp`, `ShowVersion`, `Run`).
    A new command is a new subclass and a new case.

  Flows run through `CliRunner` and `RequestExecutor` like any request.
