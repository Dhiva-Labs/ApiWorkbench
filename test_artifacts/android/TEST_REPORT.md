# Android verification — 2026-09-26

Test environment: Pixel 10 Pro emulator, Android 17 / API 37, x86_64, 16 KiB page-size system image. Flutter 3.44.6 / Dart 3.12.2. Tests use the actual Android networking, storage, clipboard and native plugin implementations.

## Issues found and repaired

1. **Cold-launch crash:** the mobile response badge evaluated a null response even when the badge was hidden. The label is now null-safe. Host tests now start without a prepopulated response, and the Android test launches the actual app.
2. **Landscape layout:** a wide phone in landscape selected the desktop layout. Desktop layout now requires sufficient width and height.
3. **Landscape keyboard:** native keyboard obscured the URL controls. While typing on a short display, app header/tab strip are hidden; keyboard-open navigation is hidden; short editors can scroll. Sending dismisses focus/keyboard.
4. **Build profile switching:** a `--no-pub` release build after integration testing retained a generated test plugin registration. Rebuilding with the standard `flutter build apk --release` regenerates the production plugin registry correctly.

## Automated Android scenarios

Command: `flutter test integration_test/mobile_workflows_test.dart -d emulator-5554`

- Cold launch, new request and phone navigation.
- Real loopback HTTP GET with query parameters.
- Pretty/raw/header response tabs and native clipboard copy.
- Save a request to a collection, open collections/history drawer, open/save settings.
- POST JSON and Bearer authentication via actual network transport; assertion result display.
- HTTP 422 response display; cancel an in-flight request and display cancellation.
- 2 MiB response rendering with bounded preview; repeated request/response navigation.
- Fresh AppState reload from Android app-support storage verifies saved collections/history.
- 240 real sequential HTTP requests: all 240 pass, 200 summaries retained, no result body retention.
- Public HTTPS calls through HTTP/1, HTTP/2 and native HTTP/3-preference adapters. This checks successful transport/fallback, not that QUIC was negotiated.
- Receive timeout, connection refused, bundled sound extraction and native audio method invocation. Audible playback was not evaluated.

Local fixture service inside the Android test makes the primary network scenarios deterministic. HTTPS adapter checks use postman-echo.com.

## Host regression suite

Command: `flutter test` — includes memory retention, lifecycle, cold-start mobile layouts, settings, landscape, keyboard insets and existing application tests.

Command: `flutter analyze` — static analysis.

## Release smoke checks

The production APK is installed separately from the integration-test APK. UI interactions use Android input/UI Automator; screenshots are captured from the device screen.

For reproduction, start `python3 tool/mobile_fixture.py`, run `adb reverse tcp:8765 tcp:8765`, and use `http://127.0.0.1:8765/echo?name=release`. The fixture also exposes `/slow`, `/status`, and `/large`.

Final results and APK checksum are recorded below after the release checks complete.

## Scope

These checks establish behavior on this Android emulator. They do not certify physical devices, other Android versions, iOS, or store signing. The repository uses debug signing for the release build, suitable for local installation. Full responses in active tabs and request history bodies are still retained; no percentage RAM reduction is claimed.
