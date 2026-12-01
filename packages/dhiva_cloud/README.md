# dhiva_cloud

Sign-in, account API and document sync for Dhiva Developer Cloud, in pure
Dart. ApiWorkbench, Mock Studio and BranchPilot use it to let a person who
chooses to connect an account sync the documents they pick. It has no
Flutter dependency and no opinion on state management or HTTP client; it
depends only on `http` and `crypto`, and runs on Linux, Windows, macOS,
Android and iOS (and in the apps' command-line tools).

## The privacy rule

The apps work fully with no account and no network, and their privacy
policies say nothing is sent to Dhiva Labs. This package keeps that true:

- **Until a person signs in, it makes no network request of any kind**: no
  version check, reachability ping, telemetry or DNS lookup. Creating a
  `DhivaCloud` does no I/O. Every method that needs a session throws
  `NotSignedInException` before anything is built or sent.
  `test/privacy_test.dart` proves it by calling every public method with an
  HTTP client, socket connector and WebSocket connector that fail the test
  if touched.
- **Nothing is uploaded that the app did not hand over.** The sync engine
  sees the app's documents only through the app's `LocalDocStore`, and
  uploads only what it returns. Signing in alone syncs nothing.
- **Signing out** revokes the session on the server, forgets the tokens and
  all sync state, and leaves local files untouched, whether or not the
  server could be reached.

## Quick start

```dart
import 'dart:io';

import 'package:dhiva_cloud/dhiva_cloud.dart';

final cloud = DhivaCloud(DhivaCloudConfig(
  baseUrl: Uri.parse('https://cloud.dhivalabs.com'), // or a self-hosted one
  clientId: 'mockstudio',                    // apiworkbench | mockstudio | branchpilot
  deviceName: Platform.localHostname,        // shown under "Connected apps"
  tokenStore: KeychainTokenStore(),          // yours; see docs/clients/dart.md
  syncStateStore: FileSyncStateStore(File('$dataDir/cloud-sync.json')),
));

await cloud.auth.restore();                  // reads the token store; no request

// In the app's "Dhiva Cloud" panel, when the person clicks Sign in:
final user = await cloud.auth.signIn(
  openBrowser: (url) => launchUrl(url),      // url_launcher, or print it
);

final workspaces = await cloud.api.workspaces();
final engine = cloud.syncEngine(
  workspaceId: workspaces.first.id,
  store: MyDocStore(),                       // yours: the documents picked for sync
  kinds: {DocKinds.msProject},
  duplicate: (doc, newId) => LocalDoc(       // the copy kept when both sides changed
    kind: doc.kind, id: newId, title: '${doc.title} (conflict copy)',
    content: {...doc.content, 'id': newId},
  ),
);
final report = await engine.sync();          // pull, then push
await engine.start();                        // follow changes from now on
engine.localChanged();                       // call after saving a synced document

await cloud.auth.signOut();                  // revoke, forget tokens and sync state
```

`docs/clients/dart.md` in the repository is the integration guide: what
the app implements, how conflicts work, a worked example for Mock Studio,
and how to test an app with networking to the cloud blocked.

## What is in it

| Part | Public API |
|---|---|
| Entry point | `DhivaCloud`, `DhivaCloudConfig` |
| Sign-in | `Auth` (`signIn`, `cancelSignIn`, `signOut`, `restore`, `state`, `states`), `AuthState` (`SignedOut`, `SigningIn`, `SignedIn`, `SessionExpired`) |
| Tokens | `TokenStore`, `MemoryTokenStore`, `FileTokenStore` (owner-only file, **not a keychain**), `StoredSession` |
| Account API | `CloudApi` (`me`, `workspaces`, `projects`, `createProject`) |
| Sync | `SyncEngine` (`sync`, `start`, `stop`, `localChanged`, `reports`), `LocalDocStore`, `LocalDoc`, `DocKey`, `DocKinds`, `SyncReport` |
| Sync state | `SyncStateStore`, `MemorySyncStateStore`, `FileSyncStateStore`, `DocSyncRecord` |
| Conflicts | `ConflictResolver`, `SyncConflict`, `ConflictReason`, `ConflictResolution`, `DuplicateDoc`, `keepBothResolver` |
| Hashing | `canonicalJson`, `contentHash` |
| Errors | `DhivaCloudException` and its subtypes in `lib/src/errors.dart` |

Sign-in is OAuth 2.0 authorization code with PKCE and a loopback redirect
(RFC 6749, 7636, 8252): the person signs in on the cloud's own page in
their browser, and the app never sees a password. Access tokens are
refreshed shortly before they expire and on `401`, one refresh at a time;
refresh tokens rotate on every use and both tokens are replaced together.

Sync follows `docs/api/sync.md` ("How a client syncs"): pull from the saved
cursor, then push each changed document with its last synced revision as
`base_rev`. `content_hash` is the SHA-256 (hex) of the content's canonical
JSON: keys sorted at every depth, no whitespace, values as `jsonEncode`
writes them.

## Tests

```sh
dart pub get
dart analyze
dart format --set-exit-if-changed .
dart test                       # unit tests: fake server in test/support/
```

The unit tests run against an in-process fake server that follows the sync
contract and the token endpoint (rotation, the one-retry grace, reuse
revocation, expiry from an injected clock), with injected faults: dropped
answers after a write is applied, `500`, `503 busy`, `429`, delays and
crashes at any step. `test/sync_random_test.dart` runs 400 seeded random
sequences on two devices and checks both converge with the server
(`DHIVA_SYNC_SEED=<n>` explores another seed).

Integration tests (tag `integration`) run against a real server and skip
unless `DHIVA_CLOUD_TEST_URL` (the server's public URL) and
`DHIVA_CLOUD_TEST_MAIL_LOG` (its log file, where a server without a mail
server writes the confirmation link each new account must open) are set:

```sh
# from the repository root, with a database of its own
cargo build -p dcloud-server
DCLOUD_DATABASE_URL=postgres://dcloud:dcloud@127.0.0.1:54329/dcloud_dart_it \
DCLOUD_BIND=127.0.0.1:8793 DCLOUD_PUBLIC_URL=http://localhost:8793 \
DCLOUD_MASTER_KEY="$(openssl rand -base64 32)" \
  target/debug/dhiva-cloud > /tmp/dhiva-cloud-it.log 2>&1 &

cd clients/dart/dhiva_cloud
DHIVA_CLOUD_TEST_URL=http://localhost:8793 \
DHIVA_CLOUD_TEST_MAIL_LOG=/tmp/dhiva-cloud-it.log \
DHIVA_CLOUD_TEST_SYNC=1 dart test -t integration
```

Each test file signs up a fresh account with a unique email.
`docs/clients/dart.md` ("Running the package's integration tests") has the
whole procedure, including creating and dropping the database.
