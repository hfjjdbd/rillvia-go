import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'tls_socket.dart';
import 'validation.dart';

abstract interface class ExtensionHttpClient {
  Future<List<int>> get(Uri uri, {required int maxBytes});
}

typedef ExtensionDnsResolver =
    Future<List<InternetAddress>> Function(String host);

/// 复用宿主的代理选择，但 CONNECT 只携带已验证 IP，避免代理再次解析目标。
abstract interface class ExtensionProxyPolicy {
  String extensionProxyFor(Uri uri);
}

final class DartExtensionHttpClient implements ExtensionHttpClient {
  final Duration timeout;
  final bool allowInsecureLoopbackForTest;
  final ExtensionDnsResolver resolver;
  const DartExtensionHttpClient({
    this.timeout = const Duration(seconds: 30),
    this.allowInsecureLoopbackForTest = false,
    this.resolver = InternetAddress.lookup,
  });

  Future<List<InternetAddress>> _resolve(Uri uri) async {
    final host = normalizedHost(uri);
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return [literal]; // webUrl 已校验
    final answers = List<InternetAddress>.unmodifiable(await resolver(host));
    final loopback = allowInsecureLoopbackForTest && testLoopback(host);
    check(
      answers.isNotEmpty &&
          answers.every(
            (ip) => loopback ? ip.isLoopback : publicAddress(ip, fromDns: true),
          ),
      'DNS 返回非公网地址',
    );
    return answers;
  }

  @override
  Future<List<int>> get(Uri uri, {required int maxBytes}) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..userAgent = 'RillviaGo/1'
      ..findProxy = (_) => 'DIRECT';
    try {
      return await _get(client, uri, maxBytes).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<List<int>> _get(HttpClient client, Uri uri, int limit) async {
    for (var hops = 0; hops <= 5; hops++) {
      webUrl(
        uri.toString(),
        allowInsecureLoopbackForTest: allowInsecureLoopbackForTest,
      );
      final target = uri;
      final addresses = await _resolve(target);
      client.connectionFactory = (url, proxyHost, proxyPort) {
        check(
          url.origin == target.origin && proxyHost == null && proxyPort == null,
          '连接目标',
        );
        return _connectPinned(target, addresses);
      };
      final request = await client.getUrl(target);
      request.followRedirects = false;
      request.persistentConnection = false;
      final response = await request.close();
      if (response.isRedirect) {
        final next = target.resolve(
          text(response.headers.value(HttpHeaders.locationHeader), 'Location'),
        );
        check(target.scheme != 'https' || next.scheme == 'https', 'HTTPS 降级');
        await response.listen(null).cancel();
        uri = next;
        continue;
      }
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      check(response.contentLength <= limit, '响应大小');
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        check(bytes.length + chunk.length <= limit, '响应大小');
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    }
    throw const HttpException('重定向过多');
  }

  // 只在发出 HTTP 请求之前回退，使用同一次校验过的另一地址族。
  Future<ConnectionTask<Socket>> _connectPinned(
    Uri uri,
    List<InternetAddress> addresses,
  ) async {
    final first = addresses.first;
    final alternate = addresses
        .where((ip) => ip.type != first.type)
        .firstOrNull;
    if (alternate == null) return _connect(uri, first);

    ConnectionTask<Socket>? active;
    var cancelled = false;
    Future<Socket> attempt(InternetAddress ip, {bool retry = false}) async {
      final task = active = await _connect(uri, ip);
      if (cancelled) task.cancel();
      return retry ? task.socket : task.socket.timeout(timeout ~/ 2);
    }

    Future<Socket> connect() async {
      try {
        return await attempt(first);
      } catch (error) {
        if (cancelled ||
            (error is! IOException && error is! TimeoutException)) {
          rethrow;
        }
        active?.cancel();
        return attempt(alternate, retry: true);
      }
    }

    return ConnectionTask.fromSocket(connect(), () {
      cancelled = true;
      active?.cancel();
    });
  }

  Future<ConnectionTask<Socket>> _connect(
    Uri uri,
    InternetAddress address,
  ) async {
    final policy = HttpOverrides.current;
    final route = uri.scheme == 'http'
        ? 'DIRECT'
        : policy is ExtensionProxyPolicy
        ? (policy as ExtensionProxyPolicy).extensionProxyFor(uri)
        : HttpClient.findProxyFromEnvironment(uri);
    final proxy = _proxy(route);
    if (uri.scheme == 'http') return Socket.startConnect(address, uri.port);
    // SecureSocket.secure 会摘走普通 Socket 的句柄，握手期间须保留 RawSocket。
    final task = await RawSocket.startConnect(
      proxy?.host ?? address,
      proxy?.port ?? uri.port,
    );
    RawSocket? transport;
    ExtensionTlsSocket? connected;
    var cancelled = false;
    Future<Socket> secure() async {
      final socket = transport = await task.socket;
      try {
        if (cancelled) throw const SocketException.closed();
        final subscription = proxy == null
            ? null
            : await _tunnel(socket, proxy, address, uri.port);
        if (cancelled) {
          await subscription?.cancel();
          throw const SocketException.closed();
        }
        final tls = await RawSecureSocket.secure(
          socket,
          host: uri.host,
          subscription: subscription,
        );
        if (cancelled) {
          await tls.close();
          throw const SocketException.closed();
        }
        return connected = ExtensionTlsSocket(tls);
      } catch (_) {
        await socket.close();
        rethrow;
      }
    }

    return ConnectionTask.fromSocket(secure(), () {
      cancelled = true;
      if (transport == null) task.cancel();
      connected?.destroy();
      transport?.close();
    });
  }
}

Uri? _proxy(String route) {
  final first = route.split(';').first.trim();
  if (first == 'DIRECT') return null;
  check(first.startsWith('PROXY '), '代理类型');
  final proxy = Uri.parse('http://${first.substring(6)}');
  check(
    proxy.host.isNotEmpty &&
        proxy.path.isEmpty &&
        !proxy.hasQuery &&
        !proxy.hasFragment,
    '代理地址',
  );
  return proxy;
}

Future<StreamSubscription<RawSocketEvent>> _tunnel(
  RawSocket socket,
  Uri proxy,
  InternetAddress target,
  int port,
) async {
  final host = target.type == InternetAddressType.IPv6
      ? '[${target.address}]'
      : target.address;
  final authority = '$host:$port';
  final credentials = proxy.userInfo;
  final request = StringBuffer(
    'CONNECT $authority HTTP/1.1\r\nHost: $authority\r\n',
  );
  if (credentials.isNotEmpty) {
    final auth = base64.encode(utf8.encode(Uri.decodeComponent(credentials)));
    request.write('Proxy-Authorization: Basic $auth\r\n');
  }
  final bytes = ascii.encode('$request\r\n');
  var sent = 0;
  socket.writeEventsEnabled = true;
  final done = Completer<void>();
  var header = '';
  final subscription = socket.listen(
    (event) {
      if (done.isCompleted) return;
      if (event == RawSocketEvent.write) {
        try {
          sent += socket.write(bytes, sent);
          socket.writeEventsEnabled = sent < bytes.length;
        } catch (error, stack) {
          done.completeError(error, stack);
        }
        return;
      }
      if (event == RawSocketEvent.readClosed) {
        done.completeError(const HttpException('代理连接关闭'));
        return;
      }
      if (event != RawSocketEvent.read) return;
      final chunk = socket.read();
      if (chunk == null) return;
      header += latin1.decode(chunk);
      if (header.length > 16384 || header.contains('\r\n\r\n')) {
        socket.readEventsEnabled = false;
        if (sent == bytes.length &&
            header.length <= 16384 &&
            header.endsWith('\r\n\r\n') &&
            RegExp(r'^HTTP/1\.[01] 200(?: |\r)').hasMatch(header)) {
          done.complete();
        } else {
          done.completeError(const HttpException('代理隧道建立失败'));
        }
      }
    },
    onError: (Object error) {
      if (!done.isCompleted) done.completeError(error);
    },
    onDone: () {
      if (!done.isCompleted) done.completeError(const HttpException('代理连接关闭'));
    },
    cancelOnError: true,
  );
  // RawSecureSocket.secure 接管订阅时要求它未暂停。
  try {
    await done.future;
    return subscription;
  } catch (_) {
    await subscription.cancel();
    rethrow;
  }
}

String _repo(Uri uri) {
  final parts = uri.pathSegments;
  check(
    uri.scheme == 'https' &&
        uri.host == 'github.com' &&
        uri.port == 443 &&
        parts.length >= 2 &&
        !uri.hasFragment &&
        parts
            .take(2)
            .every(
              (s) => RegExp(r'^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$').hasMatch(s),
            ),
    'GitHub 仓库',
  );
  webUrl(uri.toString());
  return parts.take(2).join('/');
}

Uri _release(Uri uri, String repo) {
  final parts = uri.pathSegments;
  check(
    _repo(uri).toLowerCase() == repo.toLowerCase() &&
        parts.length == 6 &&
        parts[2] == 'releases' &&
        parts[3] == 'download' &&
        parts[4].isNotEmpty &&
        parts.last.toLowerCase().endsWith('.zip') &&
        parts.skip(4).every((s) => !s.contains('/') && !s.contains('\\')),
    'GitHub Release ZIP',
  );
  return uri;
}

Future<Uri> githubAsset(Uri uri, Future<Json> Function(Uri) fetch) async {
  final repo = _repo(uri);
  if (uri.path == '/$repo' || uri.path == '/$repo/') {
    final latest = await fetch(
      Uri.https('api.github.com', '/repos/$repo/releases/latest'),
    );
    for (final asset in array(latest['assets'], 'assets')) {
      final url = webUrl(object(asset)['browser_download_url']);
      if (url.path.toLowerCase().endsWith('.zip')) return _release(url, repo);
    }
    throw const FormatException('最新 Release 没有 ZIP 资产');
  }
  return _release(uri, repo);
}
