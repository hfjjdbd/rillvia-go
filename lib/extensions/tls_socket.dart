import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// HttpClient 需要 Socket，dart:io 没有从 RawSecureSocket 构造 SecureSocket 的公开工厂。
final class ExtensionTlsSocket extends Stream<Uint8List>
    implements SecureSocket {
  final RawSecureSocket _raw;
  final _input = StreamController<Uint8List>();
  late final _writer = _Writer(_raw);
  late final _output = IOSink(_writer);
  bool _destroyed = false;
  bool _outputClosing = false;
  int _boundCount = 0;

  ExtensionTlsSocket(this._raw) {
    _raw.readEventsEnabled = false;
    _raw.writeEventsEnabled = false;
    _input.onListen = () => _raw.readEventsEnabled = true;
    _input.onPause = () => _raw.readEventsEnabled = false;
    _input.onResume = () => _raw.readEventsEnabled = true;
    _input.onCancel = destroy;
    // destroy 关闭底层流，订阅随之结束。
    _raw.listen(
      (event) {
        if (_destroyed) return;
        if (event == RawSocketEvent.read) {
          final bytes = _raw.read();
          if (bytes != null) _input.add(bytes);
        } else if (event == RawSocketEvent.write) {
          _writer.wake();
        } else if (event == RawSocketEvent.readClosed) {
          _input.close();
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_input.isClosed) _input.addError(error, stack);
        destroy();
      },
      onDone: destroy,
    );
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _writer.stop();
    _raw.close();
    if (!_input.isClosed) {
      unawaited(_input.close().catchError((_) {}));
    }
    _tryCloseOutput();
  }

  void _tryCloseOutput() {
    if (_outputClosing || _boundCount > 0) return;
    try {
      _outputClosing = true;
      unawaited(_output.close().catchError((_) {}));
    } on StateError {
      _outputClosing = false;
      scheduleMicrotask(_tryCloseOutput);
    }
  }

  Future<T> _trackBind<T>(Future<T> Function() run) {
    _boundCount++;
    try {
      return run().whenComplete(() {
        _boundCount--;
        if (_destroyed) {
          scheduleMicrotask(_tryCloseOutput);
        }
      });
    } catch (_) {
      _boundCount--;
      rethrow;
    }
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _input.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  InternetAddress get address => _raw.address;
  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;
  @override
  int get port => _raw.port;
  @override
  int get remotePort => _raw.remotePort;
  @override
  X509Certificate? get peerCertificate => _raw.peerCertificate;
  @override
  String? get selectedProtocol => _raw.selectedProtocol;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);
  @override
  Encoding get encoding => _output.encoding;
  @override
  set encoding(Encoding value) => _output.encoding = value;
  @override
  void add(List<int> data) => _output.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _output.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      _trackBind(() => _output.addStream(stream));
  @override
  Future<void> flush() => _trackBind(_output.flush);
  @override
  Future<void> close() {
    _outputClosing = true;
    return _output.close();
  }

  @override
  Future<void> get done => _output.done;
  @override
  void write(Object? object) => _output.write(object);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _output.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _output.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _output.writeln(object);
  @override
  void renegotiate({
    bool useSessionCache = true,
    bool requestClientCertificate = false,
    bool requireClientCertificate = false,
  }) {}
}

// IOSink 串行提交数据，短写时等下一次可写事件再继续。
final class _Writer implements StreamConsumer<List<int>> {
  final RawSecureSocket raw;
  _Writer(this.raw);
  Completer<void>? _waiting;
  bool _stopped = false;

  void wake() {
    _waiting?.complete();
    _waiting = null;
  }

  void stop() {
    _stopped = true;
    wake();
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final bytes in stream) {
      var offset = 0;
      while (offset < bytes.length) {
        if (_stopped) throw const SocketException.closed();
        offset += raw.write(bytes, offset);
        if (offset < bytes.length) {
          final ready = _waiting = Completer<void>();
          raw.writeEventsEnabled = true;
          await ready.future;
        }
      }
    }
  }

  @override
  Future<void> close() async {
    if (!_stopped) raw.shutdown(SocketDirection.send);
  }
}
