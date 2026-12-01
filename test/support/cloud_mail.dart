import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// The log file of the Dhiva Cloud server under test, from
/// `DHIVA_CLOUD_TEST_MAIL_LOG`. Run with no mail server, the server writes
/// each mail there, and a new account must open its confirmation link
/// before it may sign an app in.
final File? cloudMailLog = () {
  final raw = Platform.environment['DHIVA_CLOUD_TEST_MAIL_LOG'];
  return (raw == null || raw.isEmpty) ? null : File(raw);
}();

/// Why the real-server tests are skipped, or null when they run.
String? cloudSkipReason(Uri? server) => server == null
    ? 'Set DHIVA_CLOUD_TEST_URL to run against a real server.'
    : cloudMailLog == null
    ? 'Set DHIVA_CLOUD_TEST_MAIL_LOG to the log file of the server under '
          'test, which must run with no mail server: new accounts confirm '
          'their address from the mailed link before they can sign an app in.'
    : null;

/// The session cookie in a `Set-Cookie` header, as the `name=value` pair a
/// browser sends back: `__Host-dc_session` over HTTPS, `dc_session` over
/// plain HTTP, each matched as a whole name.
String sessionCookie(String setCookie) {
  final found = RegExp(
    r'(?:^|,)\s*(__Host-dc_session|dc_session)=([^;,\s]+)',
  ).allMatches(setCookie).map((m) => '${m[1]}=${m[2]}').toSet();
  if (found.length != 1) {
    throw StateError('expected one session cookie: $setCookie');
  }
  return found.single;
}

/// Waits for the server to log the confirmation mail for [email] and
/// returns the token in its link.
Future<String> mailedConfirmation(String email) async {
  final log = cloudMailLog!;
  final recipient = RegExp(r'(?:^|\s)to=' + RegExp.escape(email) + r'(?:\s|$)');
  final link = RegExp(r'/verify-email\?token=(dc_mail_[A-Za-z0-9_-]+)');
  for (var i = 0; i < 100; i++) {
    final text = utf8
        .decode(await log.readAsBytes(), allowMalformed: true)
        .replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '');
    String? token;
    // Each log record starts with its timestamp at the start of a line.
    for (final record in text.split(RegExp(r'\n(?=\d{4}-\d\d-\d\dT)'))) {
      if (!recipient.hasMatch(record)) continue;
      token = link.firstMatch(record)?.group(1) ?? token;
    }
    if (token != null) return token;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError(
    'No confirmation mail for $email in ${log.path}. Point '
    'DHIVA_CLOUD_TEST_MAIL_LOG at the log of the server under test, and run '
    'that server without DCLOUD_SMTP_URL.',
  );
}
