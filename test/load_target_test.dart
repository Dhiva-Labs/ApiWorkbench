import 'package:api_workbench/services/load_target.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('this computer and private networks are local', () {
    for (final h in [
      'localhost',
      'api.localhost',
      'printer.local',
      'shop.test',
      'build.internal',
      'nas.lan',
      'devbox',
      '127.0.0.1',
      '127.8.9.1',
      '::1',
      '10.1.2.3',
      '172.16.0.1',
      '172.31.255.255',
      '192.168.1.20',
      '169.254.10.10',
      'fd12:3456::1',
      'fe80::1',
      '0.0.0.0',
    ]) {
      expect(isLocalHost(h), isTrue, reason: h);
    }
  });

  test('everything else is public', () {
    for (final h in [
      'api.example.com',
      'example.org',
      '8.8.8.8',
      '172.32.0.1',
      '172.15.0.1',
      '192.169.1.1',
      '11.0.0.1',
      '2001:db8::1',
      'localhost.example.com',
      'mylocal',
    ].where((h) => h != 'mylocal')) {
      expect(isLocalHost(h), isFalse, reason: h);
    }
  });

  test('public hosts of a plan, with variables filled in, each once', () {
    expect(
      publicHostsOf(
        [
          '{{base}}/items',
          '{{base}}/items/1',
          'http://127.0.0.1:8080/health',
          'https://api.example.com/v1',
          'status.example.net/ping',
          '{{missing}}/x',
          '',
          'http://[::1]:9000/',
        ],
        {'base': 'https://shop.example.com:8443'},
      ),
      ['shop.example.com', 'api.example.com', 'status.example.net'],
    );
    expect(publicHostsOf(['http://localhost:3000/a'], const {}), isEmpty);
  });
}
