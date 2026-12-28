import 'dart:io';

import 'request_builder.dart';

/// Whether [host] is this computer or a private network: the places a load
/// test is normally pointed at without a second thought.
bool isLocalHost(String host) {
  final h = host.toLowerCase();
  if (h.isEmpty) return true; // nothing to load
  if (h == 'localhost' ||
      h.endsWith('.localhost') ||
      h.endsWith('.local') ||
      h.endsWith('.test') ||
      h.endsWith('.internal') ||
      h.endsWith('.lan')) {
    return true;
  }
  final ip = InternetAddress.tryParse(h);
  if (ip == null) {
    // A bare name without a dot is a machine on the local network.
    return !h.contains('.');
  }
  if (ip.isLoopback || ip.isLinkLocal) return true;
  final b = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv4) {
    return b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 169 && b[1] == 254) ||
        b[0] == 0;
  }
  // fc00::/7, the private IPv6 range.
  return (b[0] & 0xfe) == 0xfc;
}

/// The public hosts among [urls] once [vars] are filled in, each once, in
/// the order met. A URL whose host cannot be read is left out: the request
/// itself will say what is wrong with it.
List<String> publicHostsOf(Iterable<String> urls, Map<String, String> vars) {
  final hosts = <String>[];
  for (final raw in urls) {
    var text = substituteVars(raw, vars).trim();
    if (text.isEmpty) continue;
    if (!text.contains('://')) text = 'http://$text';
    final host = Uri.tryParse(text)?.host ?? '';
    if (host.isEmpty || isLocalHost(host) || hosts.contains(host)) continue;
    hosts.add(host);
  }
  return hosts;
}
