import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/extensions/http_client.dart';
import 'package:fl_clash/extensions/validation.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

class _Proxy extends HttpOverrides implements ExtensionProxyPolicy {
  final int port;
  _Proxy(this.port);
  @override
  String extensionProxyFor(Uri uri) => 'PROXY 127.0.0.1:$port';
}

// 只替换网络响应，真实客户端仍须逐跳解析、校验并关闭自动跳转。
class _FakeClient implements HttpClient {
  final String location;
  final calls = <Uri>[];
  _FakeClient(this.location);
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    calls.add(url);
    if (calls.length > 1) fail('不应请求重定向目标');
    return _Request(location);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Request implements HttpClientRequest {
  final String location;
  _Request(this.location);
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async {
    expect(followRedirects, isFalse);
    return _Redirect(location);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Redirect extends Stream<List<int>> implements HttpClientResponse {
  _Redirect(String location) : headers = _Headers(location);
  @override
  final HttpHeaders headers;
  @override
  bool get isRedirect => true;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<List<int>>.empty().listen(onData);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  final String location;
  _Headers(this.location);
  @override
  String? value(String name) => location;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final url = Uri.parse(source);
  const blocked = [
    'localhost',
    'X.LocalHost.',
    '127.0.0.1',
    '127.88.4.5',
    '127.1',
    '2130706433',
    '0x7f000001',
    '0.1.2.3',
    '10.0.0.1',
    '172.16.0.1',
    '172.31.255.255',
    '192.168.2.1',
    '169.254.169.254',
    '100.64.0.0',
    '100.127.255.255',
    '198.18.0.1',
    '198.19.255.255',
    '224.1.1.1',
    '240.0.0.1',
    '255.255.255.255',
    '[::1]',
    '[::]',
    '[fe80::1]',
    '[febf::42]',
    '[fc00::1]',
    '[2001:2::ab]',
    '[fdff::2]',
    '[ff02::1]',
    '[::ffff:127.0.0.1]',
    '[::ffff:c0a8:101]',
    '[::ffff:8.8.8.8]',
  ];
  test('URL 拒绝非公网目标和 Fake-IP 字面量，只允许显式测试回环', () {
    for (final host in blocked) {
      expect(
        () => webUrl('https://$host/'),
        throwsFormatException,
        reason: host,
      );
    }
    for (final host in [
      '8.8.8.8',
      '172.32.0.1',
      '100.128.0.1',
      '[2606:4700:4700::1111]',
      'github.com',
    ]) {
      expect(webUrl('https://$host/').scheme, 'https');
    }
    webUrl('http://localhost', allowInsecureLoopbackForTest: true);
    expect(
      () => webUrl('http://example.org', allowInsecureLoopbackForTest: true),
      throwsFormatException,
    );
  });

  test('Fake-IP 只允许来自 DNS', () {
    for (final host in [
      '198.18.0.173',
      '2001:2::ab',
      'fc00::1',
      'fc00:1::1',
      'fc00:3fff::1',
      '2001:2:0:ffff::1',
      'fc00:3fff:ffff:ffff:ffff:ffff:ffff:ffff',
    ]) {
      final ip = InternetAddress(host);
      expect(publicAddress(ip, fromDns: true), isTrue, reason: host);
      expect(publicAddress(ip), isFalse, reason: host);
    }
  });

  test('初次访问拒绝空解析、私网、映射地址和混合 DNS 响应', () async {
    final fake = _FakeClient('/next');
    await HttpOverrides.runZoned(() async {
      for (final answer in [
        <String>[],
        ['127.0.0.1'],
        ['192.168.1.1'],
        ['::ffff:10.0.0.1'],
        ['::1'],
        ['fe80::1'],
        ['fd00::1'],
        ['fc00:4000::1'],
        ['2001:2:1::1'],
        ['2001:db8::1'],
        ['::ffff:127.0.0.1'],
        ['172.16.0.1'],
        ['198.18.0.173', '2001:2::ab', 'fd00::1'],
        ['169.254.1.2'],
        ['100.64.1.2'],
        ['8.8.8.8', '10.0.0.1'],
      ]) {
        final client = DartExtensionHttpClient(
          resolver: (_) async => answer.map(InternetAddress.new).toList(),
        );
        await expectLater(client.get(url, maxBytes: 32), throwsFormatException);
      }
      expect(fake.calls, isEmpty);
    }, createHttpClient: (_) => fake);
  });

  for (final location in [
    'https://127.0.0.1/',
    '//[::ffff:192.168.1.1]/',
    'https://a.localhost/',
    'http://example.org/',
    'https://example.net/',
    '/next',
  ]) {
    test('重定向拒绝私网、降级或 DNS 重绑定 $location', () async {
      final fake = _FakeClient(location);
      final hosts = <String>[];
      final client = DartExtensionHttpClient(
        resolver: (host) async {
          hosts.add(host);
          return [
            InternetAddress(hosts.length == 1 ? '198.18.0.6' : '192.168.1.1'),
          ];
        },
      );
      await HttpOverrides.runZoned(() async {
        await expectLater(client.get(url, maxBytes: 32), throwsFormatException);
      }, createHttpClient: (_) => fake);
      expect(fake.calls, [url]);
      if (location == '/next') expect(hosts, ['example.org', 'example.org']);
      if (location == 'https://example.net/') {
        expect(hosts, ['example.org', 'example.net']);
      }
    });
  }

  test('CONNECT 后 TLS 停滞，回退到 IPv4 时代理及时收到首条连接的 EOF', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final peers = StreamIterator(server);
    addTearDown(peers.cancel);
    final client = DartExtensionHttpClient(
      timeout: const Duration(seconds: 4),
      resolver: (_) async => [
        InternetAddress('2001:2::ab'),
        InternetAddress('198.18.0.173'),
      ],
    );
    await HttpOverrides.runWithHttpOverrides(() async {
      final result = expectLater(
        client.get(url, maxBytes: 32),
        throwsA(isA<HttpException>()),
      );
      expect(await peers.moveNext(), isTrue);
      final first = peers.current;
      addTearDown(first.destroy);
      final closed = () async {
        var data = '';
        var accepted = false;
        await for (final chunk in first) {
          data += latin1.decode(chunk);
          if (!accepted && data.contains('\r\n\r\n')) {
            expect(data, startsWith('CONNECT [2001:2::ab]:443 HTTP/1.1'));
            first.write('HTTP/1.1 200 OK\r\n\r\n');
            await first.flush();
            accepted = true;
            data = '';
          }
        }
        expect(accepted, isTrue);
        expect(data, contains(url.host));
      }();
      expect(
        await peers.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      final second = peers.current;
      addTearDown(second.destroy);
      final lines = StreamIterator(
        second
            .cast<List<int>>()
            .transform(ascii.decoder)
            .transform(const LineSplitter()),
      );
      addTearDown(lines.cancel);
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, 'CONNECT 198.18.0.173:443 HTTP/1.1');
      // 保持第二条连接打开，排除请求结束后统一清理造成的假阳性。
      await closed.timeout(const Duration(milliseconds: 800));
      second.write('HTTP/1.1 502 Bad Gateway\r\n\r\n');
      await second.flush();
      await result;
    }, _Proxy(server.port));
  });

  for (final ipv6 in ['2001:2::ab', 'fc00::1']) {
    test('代理拒绝 $ipv6 后回退到同批 IPv4，TLS ClientHello 仍携带原域名', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      var calls = 0;
      final client = DartExtensionHttpClient(
        timeout: const Duration(seconds: 4),
        resolver: (_) async {
          calls++;
          return [InternetAddress(ipv6), InternetAddress('198.18.0.173')];
        },
      );
      final probe = () async {
        final peers = StreamIterator(server);
        addTearDown(peers.cancel);
        expect(await peers.moveNext(), isTrue);
        final rejected = peers.current;
        try {
          final line = await rejected
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first;
          expect(line, 'CONNECT [$ipv6]:443 HTTP/1.1');
          rejected.write('HTTP/1.1 502 Bad Gateway\r\n\r\n');
          await rejected.flush();
        } finally {
          rejected.destroy();
        }
        expect(await peers.moveNext(), isTrue);
        final peer = peers.current;
        try {
          var received = '';
          var connected = false;
          await for (final chunk in peer) {
            received += latin1.decode(chunk);
            if (!connected && received.contains('\r\n\r\n')) {
              expect(
                received,
                startsWith('CONNECT 198.18.0.173:443 HTTP/1.1\r\n'),
              );
              expect(received, isNot(contains(url.host)));
              connected = true;
              received = '';
              peer.write('HTTP/1.1 200 Connection established\r\n\r\n');
              await peer.flush();
            } else if (connected && received.contains(url.host)) {
              return;
            }
          }
          fail('未收到域名');
        } finally {
          peer.destroy();
        }
      }();
      await HttpOverrides.runWithHttpOverrides(() async {
        // 模拟代理在 ClientHello 后断开，不能把不完整握手当成成功下载。
        await expectLater(
          client.get(url, maxBytes: 32),
          throwsA(anyOf(isA<HandshakeException>(), isA<SocketException>())),
        );
      }, _Proxy(server.port));
      await probe.timeout(const Duration(seconds: 5));
      expect(calls, 1);
    });
  }
}
