import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:dio_http2_adapter/dio_http2_adapter.dart';

import '../models/models.dart';
import 'auth/auth.dart';
import 'console_events.dart';
import 'cookie_jar.dart';
import 'curl_engine.dart';
import 'net_config.dart';
import 'redirect_policy.dart';
import 'request_builder.dart';

export 'request_builder.dart' show substituteVars;

/// Builds the platform's own HTTP stack as a dio adapter (Cronet on
/// Android, URLSession on iOS and macOS), which negotiates HTTP/3.
/// [fallback] makes the HTTP/1.1 adapter, for when the platform stack is
/// unavailable.
typedef NativeAdapterFactory =
    HttpClientAdapter Function(HttpClientAdapter Function() fallback);

class HttpService {
  HttpService({this.nativeAdapter}) {
    configure(AppSettings());
  }

  /// The native adapter every service uses for HTTP/3 on Android, iOS and
  /// macOS unless one is passed to the constructor; read when the first
  /// request is sent. The app sets it at startup (`useNativeHttpAdapters`
  /// in native_adapter.dart). The command-line runner leaves it null: the
  /// adapter package depends on Flutter, so it must stay out of the
  /// runner's imports. Without it HTTP/3 on those platforms falls back to
  /// HTTP/1.1; Linux and Windows use curl for HTTP/3 either way.
  static NativeAdapterFactory? defaultNativeAdapter;

  /// Overrides [defaultNativeAdapter] for this service.
  final NativeAdapterFactory? nativeAdapter;

  AppSettings _settings = AppSettings();
  AppSettings get settings => _settings;

  /// Cookies are sent and stored when set (and the request allows it).
  CookieJar? cookieJar;

  final _exchanges = StreamController<ExchangeRecord>.broadcast();

  /// Every exchange on the wire (redirect hops and auth retries included)
  /// for sends with `record: true`.
  Stream<ExchangeRecord> get exchanges => _exchanges.stream;

  final Map<TransportKey, Dio> _dios = {};

  /// What connections were last built from (see [_transportOf]).
  String? _builtFrom;

  /// Applies [settings]. Open connections are closed, and requests in
  /// flight with them, only when a setting they were built from changed:
  /// TLS verification, HTTP version, timeouts, proxy or certificates. Any
  /// other change (the theme, a sound, redirects) is just kept, so saving
  /// it never aborts a request.
  void configure(AppSettings settings) {
    // Compared as text, not by object: callers also change the settings
    // they passed before in place and pass them again.
    final transport = _transportOf(settings);
    if (transport != _builtFrom) {
      for (final d in _dios.values) {
        d.close(force: true);
      }
      _dios.clear();
      _builtFrom = transport;
    }
    _settings = settings;
  }

  static String _transportOf(AppSettings s) => jsonEncode([
    s.verifySsl,
    s.httpVersion.name,
    s.connectTimeoutS,
    s.receiveTimeoutS,
    s.network.toJson(),
  ]);

  static final bool _platformHasNativeH3 =
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS;

  final CurlH3Engine _curl = CurlH3Engine();

  bool get _useCurlH3 =>
      _settings.httpVersion == HttpVersionPref.v3 && !_platformHasNativeH3;

  Dio _dioFor(TransportKey key) => _dios.putIfAbsent(key, () {
    final net = _settings.network;
    final cert = key.clientCertId == null
        ? null
        : net.clientCerts.where((c) => c.id == key.clientCertId).firstOrNull;
    final dio = Dio(
      BaseOptions(
        followRedirects: false,
        // We want every status code back, never an exception for 4xx/5xx.
        validateStatus: (_) => true,
        responseType: ResponseType.bytes,
        connectTimeout: Duration(seconds: _settings.connectTimeoutS),
        receiveTimeout: Duration(seconds: _settings.receiveTimeoutS),
      ),
    );
    HttpClientAdapter h1() => IOHttpClientAdapter(
      createHttpClient: () =>
          createIoClient(net, verifySsl: key.verifySsl, cert: cert),
    );
    switch (_settings.httpVersion) {
      case HttpVersionPref.v1:
        dio.httpClientAdapter = h1();
      case HttpVersionPref.v2:
        // HTTP/2 via ALPN for https; servers that only speak HTTP/1.1 fall
        // back through the adapter. Plain http:// is routed straight to
        // HTTP/1.1 (h2c prior-knowledge would break normal servers).
        final h2 = Http2Adapter(
          ConnectionManager(
            idleTimeout: const Duration(seconds: 15),
            // Offering http/1.1 as well lets servers that refuse an h2-only
            // ALPN list pick it, and the request goes to the fallback
            // adapter instead of failing the handshake.
            supportedProtocols: const ['h2', 'http/1.1'],
            onClientCreate: (uri, config) => configureH2Client(
              config,
              net,
              verifySsl: key.verifySsl,
              cert: cert,
              url: uri,
            ),
          ),
          fallbackAdapter: h1(),
        );
        dio.httpClientAdapter = SchemeRoutingAdapter(secure: h2, plain: h1());
      case HttpVersionPref.v3:
        // Cronet (Android) / NSURLSession (iOS, macOS) negotiate HTTP/3
        // themselves and fall back to h2/h1 per server support. Desktop
        // requests go to the curl engine; this adapter covers the rest.
        // The platform stacks ignore our proxy, CA, client certificates and
        // "don't verify", so those settings fall back to HTTP/1.1, and so
        // does plain http (see nativeH3Adapter).
        final custom =
            !key.verifySsl ||
            key.clientCertId != null ||
            net.proxyMode == ProxyMode.custom ||
            net.caCertPath.isNotEmpty;
        final native = nativeAdapter ?? defaultNativeAdapter;
        dio.httpClientAdapter =
            _platformHasNativeH3 && !custom && native != null
            ? nativeH3Adapter(native, h1)
            : h1();
    }
    return dio;
  });

  final Map<String, CancelToken> _inflight = {};

  /// Cancels the request in flight for [tabId], and the token request
  /// its auth may be making for it.
  void cancel(String tabId) {
    for (final id in [tabId, '$tabId-auth']) {
      _inflight.remove(id)?.cancel('Cancelled by user');
      _curl.cancel(id);
    }
  }

  void dispose() {
    for (final id in _inflight.keys.toList()) {
      cancel(id);
    }
    for (final d in _dios.values) {
      d.close(force: true);
    }
    _dios.clear();
    _exchanges.close();
  }

  /// Builds [r] with [vars], applies [auth] (default: the request's own) and
  /// sends it, following redirects and auth challenges.
  ///
  /// [isCancelled] is asked once the request is ready to go out: [cancel]
  /// only reaches what is in flight, and a request cancelled while its
  /// auth was still fetching a token must not be sent after all.
  Future<ResponseData> send(
    RequestModel r,
    Map<String, String> vars, {
    required String tabId,
    AuthConfig? auth,
    void Function()? onAuthUpdated,
    bool record = true,
    String source = 'editor',
    bool Function()? isCancelled,
  }) async {
    final sw = Stopwatch()..start();
    final PreparedRequest p;
    try {
      p = await buildRequest(r, vars, app: _settings);
    } on RequestBuildException catch (e) {
      return ResponseData(error: e.message);
    }
    final authConfig = auth ?? r.auth;
    final ctx = AuthContext(
      vars: vars,
      request: r,
      onUpdated: onAuthUpdated,
      sendRaw: (raw) => sendPrepared(
        raw,
        tabId: '$tabId-auth',
        record: record,
        source: 'auth',
      ),
    );
    final cancelled = isCancelled ?? () => false;
    try {
      await applyAuth(p, authConfig, ctx);
    } on AuthException catch (e) {
      return ResponseData(
        error: cancelled() ? 'Request cancelled.' : 'Auth: ${e.message}',
        durationMs: sw.elapsedMilliseconds,
      );
    }
    if (cancelled()) {
      return ResponseData(
        error: 'Request cancelled.',
        durationMs: sw.elapsedMilliseconds,
      );
    }
    return sendPrepared(
      p,
      tabId: tabId,
      auth: authConfig,
      authContext: ctx,
      record: record,
      source: source,
      stopwatch: sw,
    );
  }

  /// Sends a built request: adds cookies, follows redirects, and lets
  /// [auth] answer one 401 challenge.
  ///
  /// Credentials stay with the origin the request was built for. A 401 is
  /// answered only when it comes from that origin. When a redirect leaves
  /// the origin of the previous hop (an https to http downgrade included),
  /// the credentials are dropped for the rest of the chain, as
  /// [RedirectCredentialPolicy] describes: Authorization, Cookie,
  /// Proxy-Authorization, every header the auth helper set
  /// ([AuthContext.authHeaders]) and other credential-looking headers. The
  /// Cookie header typed on the request goes to its own origin only; jar
  /// cookies are picked per hop. A `Location` that is not http(s) or has
  /// no host is not followed: the 3xx is returned.
  Future<ResponseData> sendPrepared(
    PreparedRequest p, {
    required String tabId,
    AuthConfig? auth,
    AuthContext? authContext,
    bool record = true,
    String source = 'editor',
    Stopwatch? stopwatch,
  }) async {
    final sw = stopwatch ?? (Stopwatch()..start());
    if (!isWebUrl(p.url)) {
      return ResponseData(
        error: 'Only http:// and https:// URLs can be sent (got "${p.url}").',
        durationMs: sw.elapsedMilliseconds,
      );
    }
    final token = CancelToken();
    _inflight[tabId] = token;
    final userCookies = p.headers.values('cookie');
    var hop = p.copy();
    var hopIndex = 0;
    var redirects = 0;
    var challenged = false;
    try {
      while (true) {
        final ownOrigin = sameOrigin(hop.url, p.url);
        final jar = hop.settings.useCookies ? cookieJar : null;
        final cookie = [
          if (ownOrigin) ...userCookies,
          ?jar?.cookieHeaderFor(hop.url),
        ].join('; ');
        if (cookie.isEmpty) {
          hop.headers.remove('cookie');
        } else if (cookie != hop.headers.values('cookie').join('; ')) {
          hop.headers.set('Cookie', cookie);
        }

        final res = await _sendOnce(
          hop,
          tabId: tabId,
          token: token,
          hop: hopIndex++,
          record: record,
          source: source,
        );
        if (res.error != null) {
          return _withDuration(res, sw.elapsedMilliseconds);
        }
        final setCookie = _headerValues(res.headers, 'set-cookie');
        if (jar != null && setCookie.isNotEmpty) {
          jar.saveFromResponse(hop.url, setCookie);
        }

        // Challenge-response schemes answer for the configured server only;
        // a 401 from a site the request was redirected to is the answer.
        if (res.statusCode == 401 &&
            ownOrigin &&
            !challenged &&
            auth != null &&
            authContext != null) {
          challenged = true;
          final retry = await retryAfterChallenge(hop, res, auth, authContext);
          if (retry != null) {
            hop = retry;
            continue;
          }
        }

        final location = _headerValues(res.headers, 'location').firstOrNull;
        if (!hop.settings.followRedirects ||
            !redirectStatusCodes.contains(res.statusCode) ||
            location == null) {
          return _withDuration(res, sw.elapsedMilliseconds);
        }
        final target = redirectTarget(hop.url, location);
        if (target == null) {
          return _withDuration(res, sw.elapsedMilliseconds);
        }
        if (++redirects > hop.settings.maxRedirects) {
          return ResponseData(
            error:
                'Stopped after ${hop.settings.maxRedirects} redirects (the '
                'maximum). The server may be redirecting in a loop; raise the '
                'limit in the request\'s Settings tab if it is expected.',
            durationMs: sw.elapsedMilliseconds,
          );
        }
        hop = _redirect(
          hop,
          res.statusCode,
          target,
          authHeaders: authContext?.authHeaders ?? const {},
        );
      }
    } finally {
      if (identical(_inflight[tabId], token)) _inflight.remove(tabId);
    }
  }

  /// The next hop of a redirect to [to], following browsers and Postman:
  /// 303 (and 301/302 for non-GET unless told otherwise) become a bodiless
  /// GET. Leaving the origin drops credentials (see [sendPrepared]); the
  /// "Keep Authorization on redirects to other hosts" setting keeps the
  /// Authorization header alone, except on a downgrade to plain http.
  PreparedRequest _redirect(
    PreparedRequest from,
    int status,
    Uri to, {
    required Set<String> authHeaders,
  }) {
    final next = from.copy()..url = to;
    final m = redirectMethod(
      from.method,
      status,
      keepMethod: from.settings.followOriginalMethod,
    );
    if (!m.keepBody) {
      next
        ..method = m.method
        ..body = null;
      next.headers
        ..remove('content-type')
        ..remove('content-length');
    }
    final policy = RedirectCredentialPolicy(
      authHeaders: authHeaders,
      keepAuthorization: from.settings.followAuthorizationHeader,
    );
    for (final name in policy.namesToDrop(
      next.headers,
      from: from.url,
      to: to,
    )) {
      next.headers.remove(name);
    }
    next.headers.remove('host');
    if (from.settings.removeRefererOnRedirect) {
      next.headers.remove('referer');
    }
    return next;
  }

  Future<ResponseData> _sendOnce(
    PreparedRequest p, {
    required String tabId,
    required CancelToken token,
    required int hop,
    required bool record,
    required String source,
  }) async {
    final at = DateTime.now();
    final res = await _transport(p, tabId: tabId, token: token);
    if (record && _exchanges.hasListener) {
      const limit = ExchangeRecord.bodyLimit;
      final req = p.body;
      final body = res.bodyBytes;
      _exchanges.add(
        ExchangeRecord(
          id: newId(),
          at: at,
          source: source,
          tabId: tabId,
          hop: hop,
          method: p.method,
          url: p.url,
          requestHeaders: p.headers.toList(),
          requestBody: req == null
              ? null
              : (req.length > limit ? req.sublist(0, limit) : req),
          requestBodyTruncated: (req?.length ?? 0) > limit,
          status: res.statusCode,
          statusMessage: res.statusMessage,
          responseHeaders: res.headers,
          responseBody: body.length > limit ? body.sublist(0, limit) : body,
          responseBodyTruncated: body.length > limit,
          responseSize: body.length,
          durationMs: res.durationMs,
          error: res.error,
          protocol: res.protocol,
        ),
      );
    }
    return res;
  }

  /// One request on the wire, no redirects.
  Future<ResponseData> _transport(
    PreparedRequest p, {
    required String tabId,
    required CancelToken token,
  }) async {
    final sw = Stopwatch()..start();
    final net = _settings.network;
    final cert = clientCertFor(net, p.url);
    final receive =
        p.settings.timeout ?? Duration(seconds: _settings.receiveTimeoutS);
    if (_useCurlH3) {
      final res = await _curl.send(
        uri: p.url,
        method: p.method,
        headers: p.headers.toList(),
        body: p.body,
        verifySsl: p.settings.verifySsl,
        connectTimeoutS: _settings.connectTimeoutS,
        receiveTimeoutS: (receive.inMilliseconds / 1000).ceil(),
        tabId: tabId,
        network: curlNetworkOptions(net, p.url, cert: cert),
      );
      return _withDuration(res, sw.elapsedMilliseconds);
    }
    final dio = _dioFor(
      TransportKey(verifySsl: p.settings.verifySsl, clientCertId: cert?.id),
    );
    try {
      final resp = await dio.requestUri<List<int>>(
        p.url,
        data: p.body == null ? null : Stream.value(p.body!),
        options: Options(
          method: p.method,
          headers: {
            ...p.headers.toMap(),
            if (p.body != null) Headers.contentLengthHeader: p.body!.length,
          },
          followRedirects: false,
          receiveTimeout: receive,
          // Without this dio adds a JSON Content-Type to bodies sent
          // without one.
          contentType: p.headers.value('content-type'),
        ),
        cancelToken: token,
      );
      final respHeaders = <String, List<String>>{};
      resp.headers.forEach((k, v) => respHeaders[k] = v);
      return ResponseData(
        statusCode: resp.statusCode ?? 0,
        statusMessage: resp.statusMessage ?? '',
        headers: respHeaders,
        bodyBytes: resp.data ?? const [],
        durationMs: sw.elapsedMilliseconds,
        finalUrl: p.url.toString(),
      );
    } on DioException catch (e) {
      final timeoutS = receive.inMilliseconds % 1000 == 0
          ? '${receive.inSeconds}'
          : (receive.inMilliseconds / 1000).toStringAsFixed(1);
      final msg =
          describeNetworkError(e.error) ??
          switch (e.type) {
            DioExceptionType.connectionTimeout =>
              'Connection timed out (${_settings.connectTimeoutS} s). Check the host and your network.',
            DioExceptionType.receiveTimeout =>
              'The server took too long to respond ($timeoutS s).',
            DioExceptionType.cancel => 'Request cancelled.',
            DioExceptionType.badCertificate =>
              'TLS certificate could not be verified: ${e.message}\n'
                  'For a local dev server with a self-signed certificate, disable '
                  '"Verify TLS certificates" in Settings.',
            DioExceptionType.connectionError =>
              'Connection failed: ${e.message ?? 'host unreachable'}',
            _ => e.message ?? e.toString(),
          };
      return ResponseData(error: msg, durationMs: sw.elapsedMilliseconds);
    } catch (e) {
      return ResponseData(
        error: e.toString(),
        durationMs: sw.elapsedMilliseconds,
      );
    }
  }
}

List<String> _headerValues(Map<String, List<String>> headers, String name) {
  final out = <String>[];
  for (final e in headers.entries) {
    if (e.key.toLowerCase() == name) out.addAll(e.value);
  }
  return out;
}

ResponseData _withDuration(ResponseData r, int ms) => ResponseData(
  statusCode: r.statusCode,
  statusMessage: r.statusMessage,
  headers: r.headers,
  bodyBytes: r.bodyBytes,
  durationMs: ms,
  error: r.error,
  finalUrl: r.finalUrl,
  protocol: r.protocol,
);

/// The adapter for the HTTP/3 preference where the platform has its own
/// stack: https goes to [native], plain http to HTTP/1.1. HTTP/3 needs TLS
/// anyway, and Android's Cronet refuses cleartext requests under the
/// platform's default network security policy.
HttpClientAdapter nativeH3Adapter(
  NativeAdapterFactory native,
  HttpClientAdapter Function() h1,
) => SchemeRoutingAdapter(secure: native(h1), plain: h1());

/// Routes https to [secure] and everything else to [plain]. Used for HTTP/2
/// (whose adapter itself falls back to HTTP/1.1 when the server doesn't
/// negotiate h2) and for the native HTTP/3 stacks.
class SchemeRoutingAdapter implements HttpClientAdapter {
  SchemeRoutingAdapter({required this.secure, required this.plain});

  final HttpClientAdapter secure;
  final HttpClientAdapter plain;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    final adapter = options.uri.scheme.toLowerCase() == 'https'
        ? secure
        : plain;
    return adapter.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) {
    secure.close(force: force);
    plain.close(force: force);
  }
}
