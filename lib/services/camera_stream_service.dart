import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:web_socket_channel/io.dart';

/// One decoded JPEG frame from the watcher. Held in RAM only; never cached to disk.
class CameraFrame {
  final int seq;
  final int width;
  final int height;
  final Uint8List jpeg;

  const CameraFrame({
    required this.seq,
    required this.width,
    required this.height,
    required this.jpeg,
  });
}

/// Pinned WSS viewer for the-thing's /stream endpoint.
///
/// TLS trust is an exact SHA-256 DER certificate fingerprint (constant-time
/// compare), provisioned during pairing. No system CA or user CA is used.
class CameraStreamService {
  HttpClient? _httpClient;
  WebSocket? _socket;
  IOWebSocketChannel? _channel;
  StreamSubscription? _subscription;

  final _frames = StreamController<CameraFrame>.broadcast();
  final _status = StreamController<String>.broadcast();

  Stream<CameraFrame> get frames => _frames.stream;

  /// Text status events from the watcher/daemon: started, stopped, error:<code>.
  Stream<String> get status => _status.stream;

  bool get isConnected => _socket != null;

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static HttpClient _pinnedClient(String certFpHex) {
    final clean = certFpHex.toUpperCase().replaceAll(RegExp('[^0-9A-F]'), '');
    if (clean.length != 64) {
      throw StateError('Watcher certificate fingerprint is missing or invalid');
    }
    final expected = <int>[
      for (var i = 0; i < clean.length; i += 2)
        int.parse(clean.substring(i, i + 2), radix: 16),
    ];
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    client.badCertificateCallback = (cert, host, port) {
      final digest = sha256.convert(cert.der).bytes;
      return _constantTimeEquals(digest, expected);
    };
    return client;
  }

  Future<void> connect({
    required String host,
    required int port,
    required String ticket,
    required String certFp,
  }) async {
    await close();
    final client = _pinnedClient(certFp);
    _httpClient = client;
    final uri = Uri(
      scheme: 'wss',
      host: host,
      port: port,
      path: '/stream',
      queryParameters: {'ticket': ticket},
    );
    final ws = await WebSocket.connect(uri.toString(), customClient: client)
        .timeout(const Duration(seconds: 10));
    _socket = ws;
    final channel = IOWebSocketChannel(ws);
    _channel = channel;
    _subscription = channel.stream.listen(
      _onData,
      onDone: () {
        if (!_status.isClosed) _status.add('closed');
      },
      onError: (Object e) {
        if (!_status.isClosed) _status.add('error:${e.runtimeType}');
      },
      cancelOnError: false,
    );
  }

  void _onData(dynamic data) {
    if (data is List<int>) {
      final frame = _parseFrame(data);
      if (frame != null && !_frames.isClosed) _frames.add(frame);
      return;
    }
    if (data is String) {
      try {
        final msg = jsonDecode(data);
        if (msg is Map) {
          final type = msg['type']?.toString() ?? '';
          if (type == 'stream_error') {
            _status.add('error:${msg['error'] ?? 'stream_error'}');
          } else if (type == 'stream_stopped') {
            _status.add('stopped:${msg['reason'] ?? ''}');
          } else if (type == 'stream_started') {
            _status.add('started');
          }
        }
      } catch (_) {}
    }
  }

  CameraFrame? _parseFrame(List<int> raw) {
    if (raw.length < 10) return null;
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    final view = ByteData.sublistView(bytes);
    final version = view.getUint8(0);
    if (version != 1) return null;
    final headerLen = view.getUint16(2);
    final seq = view.getUint32(4);
    if (bytes.length < 8 + headerLen) return null;
    var width = 640;
    var height = 480;
    try {
      if (headerLen > 0) {
        final header = jsonDecode(utf8.decode(bytes.sublist(8, 8 + headerLen)));
        if (header is Map) {
          width = int.tryParse('${header['w'] ?? 640}') ?? 640;
          height = int.tryParse('${header['h'] ?? 480}') ?? 480;
        }
      }
    } catch (_) {}
    final jpeg = Uint8List.sublistView(bytes, 8 + headerLen);
    if (jpeg.length < 2) return null;
    return CameraFrame(seq: seq, width: width, height: height, jpeg: jpeg);
  }

  Future<void> stop() async {
    try {
      _socket?.add(utf8.encode(jsonEncode({'cmd': 'stop'})));
    } catch (_) {}
    await close();
  }

  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    try {
      await _socket?.close();
    } catch (_) {}
    _socket = null;
    _httpClient?.close(force: true);
    _httpClient = null;
  }

  void dispose() {
    close();
    _frames.close();
    _status.close();
  }
}
