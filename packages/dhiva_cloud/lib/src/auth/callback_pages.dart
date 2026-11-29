import 'dart:convert';

/// The page shown in the browser when sign-in worked.
String signedInPage({String? appName}) => _page(
  title: 'Signed in',
  heading: "You're signed in",
  body:
      'You can close this tab and return to ${_app(appName)}. '
      'Nothing syncs until you choose what to share.',
  ok: true,
);

/// The page shown when the person declined on the consent screen.
String deniedPage({String? appName}) => _page(
  title: 'Not signed in',
  heading: 'Sign-in was declined',
  body:
      '${_app(appName, capital: true)} was not connected to your account '
      'and keeps working on this computer as before. You can close this tab.',
  ok: false,
);

/// The page shown when sign-in could not be completed.
String failedPage({String? appName}) => _page(
  title: 'Not signed in',
  heading: "Sign-in didn't finish",
  body:
      'Something went wrong on the way back to ${_app(appName)}. '
      'Close this tab and try signing in again from the app.',
  ok: false,
);

/// The page for any request that is not the callback being waited for.
String notFoundPage() => _page(
  title: 'Nothing here',
  heading: 'Nothing here',
  body: 'This address only answers the sign-in the app is waiting for.',
  ok: false,
);

String _app(String? name, {bool capital = false}) {
  if (name == null || name.trim().isEmpty) {
    return capital ? 'The app' : 'the app';
  }
  return const HtmlEscape().convert(name.trim());
}

/// One self-contained document: no scripts, no fonts, no images, nothing
/// fetched from anywhere, and nothing from the request echoed back.
String _page({
  required String title,
  required String heading,
  required String body,
  required bool ok,
}) {
  final mark = ok ? '&#10003;' : '&#33;';
  final tone = ok ? 'ok' : 'warn';
  return '''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>$title</title>
<style>
:root { color-scheme: light dark; --bg: #F5F4F0; --card: #FFFFFF; --text: #141619;
  --muted: #525760; --line: #DDDAD2; --ok: #2F6B4F; --warn: #B4491B; }
@media (prefers-color-scheme: dark) {
  :root { --bg: #0D1014; --card: #13171D; --text: #EAE7E0; --muted: #9CA3AF;
    --line: #2A313C; --ok: #6FBF97; --warn: #F08A5D; }
}
* { box-sizing: border-box; }
body { margin: 0; min-height: 100vh; display: grid; place-items: center;
  background: var(--bg); color: var(--text);
  font: 16px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
main { width: min(28rem, calc(100vw - 2rem)); padding: 2rem;
  background: var(--card); border: 1px solid var(--line); border-radius: 6px; }
.mark { width: 2.5rem; height: 2.5rem; display: grid; place-items: center;
  border: 2px solid currentColor; border-radius: 50%; font-weight: 700; }
.ok { color: var(--ok); } .warn { color: var(--warn); }
h1 { margin: 1rem 0 .5rem; font-size: 1.25rem; }
p { margin: 0; color: var(--muted); }
</style>
</head>
<body>
<main>
<div class="mark $tone" aria-hidden="true">$mark</div>
<h1>$heading</h1>
<p>$body</p>
</main>
</body>
</html>
''';
}
