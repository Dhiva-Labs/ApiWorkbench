import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// The secrets one sign-in attempt is built from (RFC 7636).
class Pkce {
  /// Creates a set from known values; [Pkce.generate] is the usual way.
  Pkce({required this.verifier, required this.state})
    : challenge = challengeFor(verifier);

  /// Makes a fresh verifier and state from [random], which must be a
  /// cryptographically secure source and is [Random.secure] by default.
  factory Pkce.generate([Random? random]) {
    final source = random ?? Random.secure();
    return Pkce(
      verifier: _randomToken(source, 48),
      state: _randomToken(source, 32),
    );
  }

  /// 64 characters from the unreserved set; the token endpoint is shown it
  /// to prove the code is being redeemed by whoever asked for it.
  final String verifier;

  /// The S256 challenge the authorization request carries instead.
  final String challenge;

  /// Ties the browser's return to this attempt.
  final String state;

  /// `BASE64URL(SHA256(ASCII(verifier)))` without padding.
  static String challengeFor(String verifier) =>
      _base64Url(sha256.convert(ascii.encode(verifier)).bytes);

  /// Whether [verifier] is 43 to 128 unreserved characters (RFC 7636 §4.1).
  static bool isValidVerifier(String verifier) =>
      RegExp(r'^[A-Za-z0-9\-._~]{43,128}$').hasMatch(verifier);
}

/// Compares two strings in time that depends on their lengths only, so the
/// time taken says nothing about where they first differ.
bool constantTimeEquals(String a, String b) {
  final x = utf8.encode(a);
  final y = utf8.encode(b);
  var diff = x.length ^ y.length;
  final longest = max(x.length, y.length);
  for (var i = 0; i < longest; i++) {
    diff |= (i < x.length ? x[i] : 0) ^ (i < y.length ? y[i] : 0);
  }
  return diff == 0;
}

String _randomToken(Random random, int byteCount) =>
    _base64Url(List<int>.generate(byteCount, (_) => random.nextInt(256)));

String _base64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');
