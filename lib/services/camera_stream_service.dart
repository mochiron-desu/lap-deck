import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:crypto/crypto.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/io.dart';

import 'storage_service.dart';

/// Normalized face/person bounding box and identity metadata attached to a live stream frame.
class StreamFaceBox {
  final int index;
  final double left;
  final double top;
  final double right;
  final double bottom;
  final String? frameId;
  final String? trackId;
  final String? profileId;
  final String? name;
  final String? category;
  final double similarity;
  final bool isBodyOnly;
  final bool canSaveTemplate;

  const StreamFaceBox({
    required this.index,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    this.frameId,
    this.trackId,
    this.profileId,
    this.name,
    this.category,
    this.similarity = -1,
    this.isBodyOnly = false,
    this.canSaveTemplate = false,
  });

  bool get isClassified => category != null && category!.isNotEmpty;

  bool get canCategorize =>
      !isBodyOnly &&
      (canSaveTemplate || (profileId != null && profileId!.isNotEmpty));

  String get displayName {
    final clean = name?.trim() ?? '';
    if (clean.isNotEmpty) return clean;
    if (category == 'owner') return 'Owner';
    if (category == 'trusted') return 'Trusted';
    if (isBodyOnly) return 'Person';
    return 'Unknown';
  }

  factory StreamFaceBox.fromJson(Map<dynamic, dynamic> json, int fallbackIndex) {
    final rawBox = json['b'];
    var l = 0.0;
    var t = 0.0;
    var r = 0.0;
    var b = 0.0;
    if (rawBox is List && rawBox.length >= 4) {
      l = (num.tryParse('${rawBox[0]}') ?? 0).toDouble().clamp(0.0, 1.0);
      t = (num.tryParse('${rawBox[1]}') ?? 0).toDouble().clamp(0.0, 1.0);
      r = (num.tryParse('${rawBox[2]}') ?? 0).toDouble().clamp(0.0, 1.0);
      b = (num.tryParse('${rawBox[3]}') ?? 0).toDouble().clamp(0.0, 1.0);
    }
    String? nonBlank(dynamic v) {
      final s = v?.toString().trim() ?? '';
      return s.isEmpty ? null : s;
    }

    return StreamFaceBox(
      index: int.tryParse('${json['i'] ?? fallbackIndex}') ?? fallbackIndex,
      left: math.min(l, r),
      top: math.min(t, b),
      right: math.max(l, r),
      bottom: math.max(t, b),
      frameId: nonBlank(json['fid']),
      trackId: nonBlank(json['tid']),
      profileId: nonBlank(json['pid']),
      name: nonBlank(json['n']),
      category: nonBlank(json['c']),
      similarity: (num.tryParse('${json['s'] ?? -1}') ?? -1).toDouble(),
      isBodyOnly: json['body'] == true,
      canSaveTemplate: json['cs'] == true,
    );
  }
}

/// One decoded JPEG frame from the watcher. Held in RAM only; never cached to disk.
class CameraFrame {
  final int seq;
  final int width;
  final int height;
  final Uint8List jpeg;
  final List<StreamFaceBox> faces;

  const CameraFrame({
    required this.seq,
    required this.width,
    required this.height,
    required this.jpeg,
    this.faces = const [],
  });
}

/// One saved person profile from the watcher phone's multi-person registry.
class FaceProfileItem {
  final String id;
  final String name;
  final String category;
  final int variantCount;
  final int seenCount;
  final int createdAtSec;
  final int lastSeenSec;
  final Uint8List? thumbBytes;

  const FaceProfileItem({
    required this.id,
    required this.name,
    required this.category,
    required this.variantCount,
    required this.seenCount,
    required this.createdAtSec,
    required this.lastSeenSec,
    this.thumbBytes,
  });

  bool get isOwner => category == 'owner' || id == 'owner';

  factory FaceProfileItem.fromJson(Map<dynamic, dynamic> json) {
    return FaceProfileItem(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? 'Unknown',
      category: (json['category']?.toString() ?? 'known').toLowerCase(),
      variantCount: int.tryParse('${json['variant_count'] ?? 1}') ?? 1,
      seenCount: int.tryParse('${json['seen_count'] ?? 0}') ?? 0,
      createdAtSec: int.tryParse('${json['created_at_ts'] ?? 0}') ?? 0,
      lastSeenSec: int.tryParse('${json['last_seen_ts'] ?? 0}') ?? 0,
      thumbBytes: _decodeBase64OrNull(json['thumb_b64']),
    );
  }
}

/// One recent face sighting with timestamps, duration in view, and classification readiness.
class RecentFaceSighting {
  final String trackId;
  final String? frameId;
  final String? profileId;
  final String? name;
  final String? category;
  final double similarity;
  final int firstSeenSec;
  final int lastSeenSec;
  final int durationSec;
  final bool canClassify;
  final Uint8List? thumbBytes;

  const RecentFaceSighting({
    required this.trackId,
    this.frameId,
    this.profileId,
    this.name,
    this.category,
    this.similarity = -1,
    required this.firstSeenSec,
    required this.lastSeenSec,
    required this.durationSec,
    required this.canClassify,
    this.thumbBytes,
  });

  bool get isClassified => category != null && category!.isNotEmpty;

  String get displayName {
    final clean = name?.trim() ?? '';
    if (clean.isNotEmpty) return clean;
    if (category == 'owner') return 'Owner';
    return 'Unknown face';
  }

  factory RecentFaceSighting.fromJson(Map<dynamic, dynamic> json) {
    String? nonBlank(dynamic v) {
      final s = v?.toString().trim() ?? '';
      return s.isEmpty ? null : s;
    }

    final firstTs = int.tryParse('${json['first_seen_ts'] ?? 0}') ?? 0;
    final lastTs = int.tryParse('${json['last_seen_ts'] ?? firstTs}') ?? firstTs;
    final dur = int.tryParse('${json['duration_sec'] ?? math.max(0, lastTs - firstTs)}') ?? 0;
    return RecentFaceSighting(
      trackId: json['track_id']?.toString() ?? '',
      frameId: nonBlank(json['frame_id']),
      profileId: nonBlank(json['profile_id']),
      name: nonBlank(json['name']),
      category: nonBlank(json['category'])?.toLowerCase(),
      similarity: (num.tryParse('${json['similarity'] ?? -1}') ?? -1).toDouble(),
      firstSeenSec: firstTs,
      lastSeenSec: lastTs,
      durationSec: math.max(0, dur),
      canClassify: json['can_classify'] == true,
      thumbBytes: _decodeBase64OrNull(json['thumb_b64']),
    );
  }
}

/// Snapshot of saved face profiles and recent sightings held in RAM.
class FaceDirectorySnapshot {
  final int updatedAtSec;
  final bool watcherOnline;
  final List<FaceProfileItem> profiles;
  final List<RecentFaceSighting> recent;

  const FaceDirectorySnapshot({
    this.updatedAtSec = 0,
    this.watcherOnline = false,
    this.profiles = const [],
    this.recent = const [],
  });

  factory FaceDirectorySnapshot.fromEnvelope(
    Map<dynamic, dynamic> envelope, {
    bool fallbackWatcherOnline = true,
  }) {
    final rawDir = envelope['directory'];
    final dir = rawDir is Map ? rawDir : envelope;
    final rawProfiles = dir['profiles'];
    final rawRecent = dir['recent'];
    return FaceDirectorySnapshot(
      updatedAtSec: int.tryParse('${dir['updated_at_ts'] ?? 0}') ?? 0,
      watcherOnline: envelope['watcher_online'] is bool
          ? envelope['watcher_online'] as bool
          : fallbackWatcherOnline,
      profiles: rawProfiles is List
          ? rawProfiles
              .whereType<Map>()
              .map(FaceProfileItem.fromJson)
              .where((p) => p.id.isNotEmpty)
              .toList()
          : const [],
      recent: rawRecent is List
          ? rawRecent
              .whereType<Map>()
              .map(RecentFaceSighting.fromJson)
              .where((r) => r.trackId.isNotEmpty)
              .toList()
          : const [],
    );
  }
}

class FaceActionResult {
  final bool ok;
  final String detail;
  final FaceDirectorySnapshot? directory;

  const FaceActionResult({
    required this.ok,
    required this.detail,
    this.directory,
  });
}

/// Pure formatting and geometry helpers for live face overlays and recent timing cards.
class FaceTimings {
  static final DateFormat _hms = DateFormat('HH:mm:ss');
  static final DateFormat _dayHm = DateFormat('MMM d, HH:mm');

  static String formatClock(int unixSec, {DateTime? now}) {
    if (unixSec <= 0) return 'never';
    final dt = DateTime.fromMillisecondsSinceEpoch(unixSec * 1000);
    final ref = now ?? DateTime.now();
    final sameDay = dt.year == ref.year && dt.month == ref.month && dt.day == ref.day;
    return sameDay ? _hms.format(dt) : _dayHm.format(dt);
  }

  static String formatRelativeAge(int unixSec, {DateTime? now}) {
    if (unixSec <= 0) return 'never';
    final refSec = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    final diff = math.max(0, refSec - unixSec);
    if (diff < 5) return 'just now';
    if (diff < 60) return '${diff}s ago';
    if (diff < 3600) return '${diff ~/ 60}m ago';
    if (diff < 86400) {
      final h = diff ~/ 3600;
      final m = (diff % 3600) ~/ 60;
      return m > 0 ? '${h}h ${m}m ago' : '${h}h ago';
    }
    return '${diff ~/ 86400}d ago';
  }

  static String formatDuration(int durationSec) {
    if (durationSec <= 1) return 'brief glance';
    if (durationSec < 60) return '${durationSec}s in view';
    final m = durationSec ~/ 60;
    final s = durationSec % 60;
    return s > 0 ? '${m}m ${s}s in view' : '${m}m in view';
  }

  static String formatSightingLine(RecentFaceSighting item, {DateTime? now}) {
    final lastClock = formatClock(item.lastSeenSec, now: now);
    final age = formatRelativeAge(item.lastSeenSec, now: now);
    final dur = formatDuration(item.durationSec);
    if (item.durationSec >= 5 && item.firstSeenSec > 0) {
      final firstClock = formatClock(item.firstSeenSec, now: now);
      return '$firstClock - $lastClock · $dur · $age';
    }
    return '$lastClock · $age · $dur';
  }

  /// Computes the rendered destination rectangle of a BoxFit.contain video frame.
  static Rect computeContainViewport({
    required double maxWidth,
    required double maxHeight,
    required int frameWidth,
    required int frameHeight,
  }) {
    if (maxWidth <= 0 || maxHeight <= 0 || frameWidth <= 0 || frameHeight <= 0) {
      return Rect.zero;
    }
    final fw = frameWidth.toDouble();
    final fh = frameHeight.toDouble();
    final scale = math.min(maxWidth / fw, maxHeight / fh);
    final renderW = fw * scale;
    final renderH = fh * scale;
    final dx = (maxWidth - renderW) * 0.5;
    final dy = (maxHeight - renderH) * 0.5;
    return Rect.fromLTWH(dx, dy, renderW, renderH);
  }
}

Uint8List? _decodeBase64OrNull(dynamic raw) {
  final text = raw?.toString().trim() ?? '';
  if (text.isEmpty) return null;
  try {
    final bytes = base64Decode(text);
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  }
}

mixin _FaceSocketCommands {
  WebSocket? get _activeSocket;
  final Map<String, Completer<FaceActionResult>> _pendingActions = {};
  FaceDirectorySnapshot _latestDirectory = const FaceDirectorySnapshot();
  final StreamController<FaceDirectorySnapshot> _directoryController =
      StreamController<FaceDirectorySnapshot>.broadcast();

  FaceDirectorySnapshot get latestDirectory => _latestDirectory;
  Stream<FaceDirectorySnapshot> get directory => _directoryController.stream;

  void _handleFaceEnvelope(Map<dynamic, dynamic> msg) {
    final type = msg['type']?.toString() ?? '';
    if (type == 'face_directory') {
      final snap = FaceDirectorySnapshot.fromEnvelope(msg);
      _latestDirectory = snap;
      if (!_directoryController.isClosed) {
        _directoryController.add(snap);
      }
    } else if (type == 'face_action_ack') {
      FaceDirectorySnapshot? snap;
      if (msg['directory'] is Map) {
        snap = FaceDirectorySnapshot.fromEnvelope(
          msg,
          fallbackWatcherOnline: _latestDirectory.watcherOnline,
        );
        _latestDirectory = snap;
        if (!_directoryController.isClosed) {
          _directoryController.add(snap);
        }
      }
      final reqId = msg['req_id']?.toString() ?? '';
      final completer = _pendingActions.remove(reqId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(
          FaceActionResult(
            ok: msg['ok'] == true,
            detail: msg['detail']?.toString() ?? '',
            directory: snap,
          ),
        );
      }
    }
  }

  void requestFaces() {
    try {
      _activeSocket?.add(jsonEncode({'cmd': 'get_faces'}));
    } catch (_) {}
  }

  Future<FaceActionResult> sendFaceAction({
    required String action,
    String? frameId,
    String? trackId,
    String? profileId,
    String? targetProfileId,
    String? category,
    String? name,
  }) async {
    final ws = _activeSocket;
    if (ws == null) {
      return const FaceActionResult(
        ok: false,
        detail: 'Not connected to watcher daemon.',
      );
    }
    final reqId = 'fa-${const Uuid().v4().substring(0, 8)}';
    final completer = Completer<FaceActionResult>();
    _pendingActions[reqId] = completer;
    try {
      ws.add(
        jsonEncode({
          'cmd': 'face_action',
          'req_id': reqId,
          'action': action,
          if (frameId != null && frameId.isNotEmpty) 'frame_id': frameId,
          if (trackId != null && trackId.isNotEmpty) 'track_id': trackId,
          if (profileId != null && profileId.isNotEmpty) 'profile_id': profileId,
          if (targetProfileId != null && targetProfileId.isNotEmpty)
            'target_profile_id': targetProfileId,
          if (category != null && category.isNotEmpty) 'category': category,
          if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        }),
      );
      return await completer.future.timeout(
        const Duration(seconds: 7),
        onTimeout: () {
          _pendingActions.remove(reqId);
          return const FaceActionResult(
            ok: false,
            detail: 'Timed out waiting for watcher response.',
          );
        },
      );
    } catch (e) {
      _pendingActions.remove(reqId);
      return FaceActionResult(
        ok: false,
        detail: 'Could not send face command: ${e.runtimeType}',
      );
    }
  }

  void _failPendingActions(String reason) {
    for (final c in _pendingActions.values) {
      if (!c.isCompleted) {
        c.complete(FaceActionResult(ok: false, detail: reason));
      }
    }
    _pendingActions.clear();
  }

  void _disposeFaceCommands() {
    _failPendingActions('Connection closed');
    _directoryController.close();
  }
}

/// Pinned WSS viewer for the-thing's /stream endpoint.
///
/// TLS trust is an exact SHA-256 DER certificate fingerprint (constant-time
/// compare), provisioned during pairing. No system CA or user CA is used.
class CameraStreamService with _FaceSocketCommands {
  HttpClient? _httpClient;
  WebSocket? _socket;
  IOWebSocketChannel? _channel;
  StreamSubscription? _subscription;
  Timer? _pingTimer;
  String? _connectedHost;
  bool _isDirectConnection = false;

  final _frames = StreamController<CameraFrame>.broadcast();
  final _status = StreamController<String>.broadcast();

  Stream<CameraFrame> get frames => _frames.stream;

  /// Text status events from the watcher/daemon: started, stopped, error:<code>.
  Stream<String> get status => _status.stream;

  bool get isConnected => _socket != null;
  String? get connectedHost => _connectedHost;
  bool get isDirect => _isDirectConnection;

  @override
  WebSocket? get _activeSocket => _socket;

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static HttpClient createPinnedClient(String certFpHex) {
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

  /// Connects directly to the watcher phone (Pixel 7a) on `wss://<phone>:27193/stream`
  /// using pinned TLS + HMAC device authentication, with Tailscale -> LAN failover
  /// and zero dependency on any laptop or connector ticket broker.
  Future<String> connectDirect({
    required List<String> candidateHosts,
    required int port,
    required String certFp,
    required String secret,
    Duration perCandidateTimeout = const Duration(seconds: 4),
  }) async {
    await close();
    final candidates = <String>[];
    for (final raw in candidateHosts) {
      final clean = raw.trim();
      if (clean.isNotEmpty && !candidates.contains(clean)) {
        candidates.add(clean);
      }
    }
    if (candidates.isEmpty) {
      throw StateError('No direct watcher phone address is configured');
    }

    Object? lastError;
    for (final host in candidates) {
      final client = createPinnedClient(certFp);
      try {
        final uri = Uri(scheme: 'wss', host: host, port: port, path: '/stream');
        final ws = await WebSocket.connect(uri.toString(), customClient: client)
            .timeout(perCandidateTimeout);
        ws.add(jsonEncode(FaceDirectoryService.buildAuthHandshake(secret: secret)));
        _httpClient = client;
        _socket = ws;
        _connectedHost = host;
        _isDirectConnection = true;
        final channel = IOWebSocketChannel(ws);
        _channel = channel;
        _subscription = channel.stream.listen(
          _onData,
          onDone: () {
            _failPendingActions('Stream disconnected');
            if (!_status.isClosed) _status.add('closed');
          },
          onError: (Object e) {
            if (!_status.isClosed) _status.add('error:${e.runtimeType}');
          },
          cancelOnError: false,
        );
        _pingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
          try {
            _socket?.add(jsonEncode({'cmd': 'ping'}));
          } catch (_) {}
        });
        return host;
      } catch (e) {
        lastError = e;
        client.close(force: true);
      }
    }
    throw lastError ?? const SocketException('Direct watcher unreachable');
  }

  Future<void> connect({
    required String host,
    required int port,
    required String ticket,
    required String certFp,
  }) async {
    await close();
    final client = createPinnedClient(certFp);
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
    _connectedHost = host;
    _isDirectConnection = false;
    final channel = IOWebSocketChannel(ws);
    _channel = channel;
    _subscription = channel.stream.listen(
      _onData,
      onDone: () {
        _failPendingActions('Stream disconnected');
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
      final frame = parseBinaryFrame(data);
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
          } else if (type == 'face_directory' || type == 'face_action_ack') {
            _handleFaceEnvelope(msg);
          }
        }
      } catch (_) {}
    }
  }

  static CameraFrame? parseBinaryFrame(List<int> raw) {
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
    var faces = const <StreamFaceBox>[];
    try {
      if (headerLen > 0) {
        final header = jsonDecode(utf8.decode(bytes.sublist(8, 8 + headerLen)));
        if (header is Map) {
          width = int.tryParse('${header['w'] ?? 640}') ?? 640;
          height = int.tryParse('${header['h'] ?? 480}') ?? 480;
          final rawFaces = header['faces'];
          if (rawFaces is List && rawFaces.isNotEmpty) {
            final parsed = <StreamFaceBox>[];
            for (var i = 0; i < rawFaces.length; i++) {
              final item = rawFaces[i];
              if (item is Map) {
                parsed.add(StreamFaceBox.fromJson(item, i + 1));
              }
            }
            faces = parsed;
          }
        }
      }
    } catch (_) {}
    final jpeg = Uint8List.sublistView(bytes, 8 + headerLen);
    if (jpeg.length < 2) return null;
    return CameraFrame(
      seq: seq,
      width: width,
      height: height,
      jpeg: jpeg,
      faces: faces,
    );
  }

  Future<void> stop() async {
    try {
      _socket?.add(jsonEncode({'cmd': 'stop'}));
    } catch (_) {}
    await close();
  }

  Future<void> close() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    _connectedHost = null;
    _isDirectConnection = false;
    _failPendingActions('Stream closed');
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
    _disposeFaceCommands();
    _frames.close();
    _status.close();
  }
}

/// Pinned-TLS subscriber to `wss://<host>:<port>/faces` for LapDeck's Live tab,
/// keeping recent face sightings, timings, thumbnails, and saved profiles synced
/// even when the live video stream is not active.
class FaceDirectoryService with _FaceSocketCommands {
  HttpClient? _httpClient;
  WebSocket? _socket;
  IOWebSocketChannel? _channel;
  StreamSubscription? _subscription;
  Timer? _pingTimer;
  String? _connectedHost;
  bool _isDirectConnection = false;

  final _errors = StreamController<String?>.broadcast();
  Stream<String?> get errors => _errors.stream;

  bool get isConnected => _socket != null;
  String? get connectedHost => _connectedHost;
  bool get isDirect => _isDirectConnection;

  @override
  WebSocket? get _activeSocket => _socket;

  static Map<String, dynamic> buildAuthHandshake({
    required String secret,
    String deviceId = StorageService.deviceId,
    int? timestampSec,
    String? nonce,
  }) {
    final ts = timestampSec ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
    final usedNonce = nonce ?? const Uuid().v4();
    final digest = sha256.convert(utf8.encode(usedNonce)).toString();
    final message = '$deviceId\n$ts\n$digest';
    final sig = Hmac(sha256, utf8.encode(secret))
        .convert(utf8.encode(message))
        .toString();
    return {
      'cmd': 'auth_device',
      'device_id': deviceId,
      'ts': ts,
      'nonce': usedNonce,
      'sig': sig,
    };
  }

  /// Connects directly to Pixel 7a's `/faces` endpoint (Tailscale first, LAN second),
  /// falling back to `fallbackRelayHost` only when all direct phone endpoints fail.
  Future<String> connectWithFailover({
    required List<String> directHosts,
    String? fallbackRelayHost,
    required int port,
    required String certFp,
    required String secret,
  }) async {
    final ordered = <MapEntry<String, bool>>[];
    final seen = <String>{};
    for (final h in directHosts) {
      final clean = h.trim();
      if (clean.isNotEmpty && seen.add(clean)) {
        ordered.add(MapEntry(clean, true));
      }
    }
    final relay = (fallbackRelayHost ?? '').trim();
    if (relay.isNotEmpty && seen.add(relay)) {
      ordered.add(MapEntry(relay, false));
    }
    if (ordered.isEmpty) {
      throw StateError('No watcher endpoint configured');
    }

    Object? lastError;
    for (final candidate in ordered) {
      try {
        await connect(
          host: candidate.key,
          port: port,
          certFp: certFp,
          secret: secret,
          direct: candidate.value,
          timeout: Duration(milliseconds: candidate.value ? 3500 : 5000),
        );
        return candidate.key;
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? const SocketException('Watcher face directory unreachable');
  }

  Future<void> connect({
    required String host,
    required int port,
    required String certFp,
    required String secret,
    bool direct = true,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    await close();
    final client = CameraStreamService.createPinnedClient(certFp);
    try {
      final uri = Uri(scheme: 'wss', host: host, port: port, path: '/faces');
      final ws = await WebSocket.connect(uri.toString(), customClient: client)
          .timeout(timeout);
      _httpClient = client;
      _socket = ws;
      _connectedHost = host;
      _isDirectConnection = direct;
      final channel = IOWebSocketChannel(ws);
      _channel = channel;
      ws.add(jsonEncode(buildAuthHandshake(secret: secret)));
      if (!_errors.isClosed) _errors.add(null);
      _subscription = channel.stream.listen(
        (dynamic data) {
          if (data is! String) return;
          try {
            final msg = jsonDecode(data);
            if (msg is! Map) return;
            final type = msg['type']?.toString() ?? '';
            if (type == 'face_directory' || type == 'face_action_ack') {
              _handleFaceEnvelope(msg);
            } else if (type == 'error') {
              if (!_errors.isClosed) {
                _errors.add(msg['error']?.toString() ?? 'Authorization failed');
              }
            }
          } catch (_) {}
        },
        onDone: () {
          _socket = null;
          _pingTimer?.cancel();
          _failPendingActions('Face directory disconnected');
        },
        onError: (Object e) {
          _socket = null;
          _pingTimer?.cancel();
          if (!_errors.isClosed) _errors.add('${e.runtimeType}');
        },
        cancelOnError: false,
      );
      _pingTimer = Timer.periodic(const Duration(seconds: 18), (_) {
        try {
          _socket?.add(jsonEncode({'cmd': 'ping'}));
        } catch (_) {}
      });
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
  }

  Future<void> close() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    _connectedHost = null;
    _isDirectConnection = false;
    _failPendingActions('Face directory closed');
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
    _disposeFaceCommands();
    _errors.close();
  }
}
