import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../models/host_target.dart';
import '../../services/app_logger.dart';
import '../../services/camera_stream_service.dart';
import '../../services/connector_service.dart';
import '../../services/storage_service.dart';
import '../../theme/deck_theme.dart';

const _secureChannel = MethodChannel('com.mochirondesu.lap_deck/platform');

/// Lists hosts that can broker a live camera ticket (connector-capable laptops).
class LiveTab extends StatelessWidget {
  final List<HostTarget> hosts;
  final StorageService storage;
  final ConnectorService connectorService;

  const LiveTab({
    super.key,
    required this.hosts,
    required this.storage,
    required this.connectorService,
  });

  @override
  Widget build(BuildContext context) {
    final eligible = hosts.where((h) => h.supportsConnectorAgent).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Live Camera'),
        backgroundColor: DeckColors.background,
        elevation: 0,
      ),
      body: SafeArea(
        child: eligible.isEmpty
            ? const Center(
                child: Text(
                  'No connector host configured.',
                  style: TextStyle(color: DeckColors.secondaryText),
                ),
              )
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  const Text(
                    'Live camera is brokered by the connector. The watcher phone shows a LIVE banner and can stop at any time. Frames stay in RAM.',
                    style: TextStyle(color: DeckColors.secondaryText, fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  ...eligible.map(
                    (host) => Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: DeckColors.surfaceSecondary,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: DeckColors.borderSubtle),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.videocam_outlined, color: DeckColors.primaryAccent),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  host.name,
                                  style: const TextStyle(
                                    color: DeckColors.primaryText,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Watcher: the-thing',
                                  style: const TextStyle(color: DeckColors.mutedText, fontSize: 12),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  host.tailscaleIp,
                                  style: const TextStyle(color: DeckColors.mutedText, fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          FilledButton(
                            onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => LiveCameraScreen(
                                  host: host,
                                  storage: storage,
                                  connectorService: connectorService,
                                ),
                              ),
                            ),
                            child: const Text('Live'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class LiveCameraScreen extends StatefulWidget {
  final HostTarget host;
  final StorageService storage;
  final ConnectorService connectorService;

  const LiveCameraScreen({
    super.key,
    required this.host,
    required this.storage,
    required this.connectorService,
  });

  @override
  State<LiveCameraScreen> createState() => _LiveCameraScreenState();
}

class _LiveCameraScreenState extends State<LiveCameraScreen> with WidgetsBindingObserver {
  final CameraStreamService _stream = CameraStreamService();
  StreamSubscription<CameraFrame>? _frameSub;
  StreamSubscription<String>? _statusSub;
  Timer? _updatesTimer;

  CameraFrame? _frame;
  String? _error;
  String? _statusLine;
  bool _starting = true;
  bool _watcherOnline = false;
  double _cursor = 0;
  bool _ended = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _enterSecureMode();
    _start();
  }

  Future<void> _enterSecureMode() async {
    try {
      await _secureChannel.invokeMethod('setSecure', {'enabled': true});
    } catch (_) {}
  }

  Future<bool> _confirmDeviceCredential() async {
    try {
      final ok = await _secureChannel.invokeMethod<bool>('confirmDeviceCredential', {
        'title': 'Unlock live camera',
        'description': 'Confirm it is you to view the watcher camera',
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _start() async {
    setState(() {
      _starting = true;
      _error = null;
      _frame = null;
      _ended = false;
      _statusLine = null;
    });
    // Auto-stop / re-auth when the viewer app leaves the foreground.
    if (widget.storage.liveBiometric) {
      final ok = await _confirmDeviceCredential();
      if (!ok) {
        if (mounted) {
          setState(() {
            _starting = false;
            _error = 'Device confirmation was cancelled or failed.';
          });
        }
        return;
      }
    }
    final thingHost = widget.storage.thingHost.isNotEmpty
        ? widget.storage.thingHost
        : widget.host.tailscaleIp;
    final certFp = widget.storage.thingCertFp;
    if (thingHost.isEmpty || certFp.length != 64) {
      if (mounted) {
        setState(() {
          _starting = false;
          _error = 'LapDeck is not paired. Import the pairing payload in Settings first.';
        });
      }
      return;
    }
    final secret = await widget.storage.getConnectorToken(widget.host.id);
    if (secret.isEmpty) {
      if (mounted) {
        setState(() {
          _starting = false;
          _error = 'LapDeck has no device secret. Import the pairing payload in Settings.';
        });
      }
      return;
    }
    final sessionId = const Uuid().v4();
    final ticketRes = await widget.connectorService.requestStreamTicket(
      widget.host,
      sessionId: sessionId,
      secret: secret,
    );
    if (ticketRes['ok'] != true) {
      if (mounted) {
        setState(() {
          _starting = false;
          _error = 'Stream denied: ${ticketRes['error'] ?? 'connector unreachable'}';
        });
      }
      return;
    }
    final ticket = ticketRes['ticket']?.toString() ?? '';
    _frameSub = _stream.frames.listen((frame) {
      if (mounted) setState(() => _frame = frame);
    });
    _statusSub = _stream.status.listen((status) {
      if (!mounted) return;
      if (status.startsWith('error:')) {
        setState(() => _error = status.substring(6));
      } else if (status.startsWith('stopped:')) {
        setState(() {
          _ended = true;
          _statusLine = 'Stream stopped (${status.substring(8)})';
        });
      } else if (status == 'started') {
        setState(() {
          _starting = false;
          _statusLine = 'LIVE · encrypted, RAM-only frames';
        });
      } else if (status == 'closed' && !_ended) {
        setState(() {
          _ended = true;
          _statusLine = 'Viewer disconnected';
        });
      }
    });
    try {
      await _stream.connect(
        host: thingHost,
        port: widget.storage.thingPort,
        ticket: ticket,
        certFp: certFp,
      );
      _updatesTimer = Timer.periodic(const Duration(seconds: 4), (_) => _pollUpdates(secret));
      _pollUpdates(secret);
    } catch (e) {
      AppLogger.warning('LiveCamera', 'Stream connect failed: $e');
      if (mounted) {
        setState(() {
          _starting = false;
          _error = 'Could not open pinned WSS stream: ${e.runtimeType}';
        });
      }
    }
  }

  Future<void> _pollUpdates(String secret) async {
    if (!mounted || _ended) return;
    final res = await widget.connectorService.fetchUpdates(
      widget.host,
      since: _cursor,
      secret: secret,
    );
    if (!mounted) return;
    if (res['ok'] == true) {
      final cursor = res['cursor'];
      if (cursor is num) _cursor = cursor.toDouble();
      final watcher = res['watcher'];
      if (watcher is Map) {
        setState(() => _watcherOnline = watcher['online'] == true);
      }
    }
  }

  Future<void> _stop() async {
    if (_ended) return;
    _ended = true;
    await _stream.stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _updatesTimer?.cancel();
    _frameSub?.cancel();
    _statusSub?.cancel();
    _stream.stop();
    _stream.dispose();
    _secureChannel.invokeMethod('setSecure', {'enabled': false}).catchError((_) {});
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text('Live · ${widget.host.name}'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _watcherOnline ? Colors.greenAccent : Colors.orangeAccent,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  _watcherOnline ? 'Watcher online' : 'Watcher unknown',
                  style: const TextStyle(fontSize: 11, color: DeckColors.secondaryText),
                ),
              ],
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: _frame != null
                  ? Image.memory(
                      _frame!.jpeg,
                      gaplessPlayback: true,
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.low,
                    )
                  : _error != null
                      ? Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.redAccent),
                          ),
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(color: Colors.redAccent),
                            const SizedBox(height: 12),
                            Text(
                              _starting ? 'Requesting signed ticket...' : 'Waiting for frames...',
                              style: const TextStyle(color: DeckColors.secondaryText),
                            ),
                          ],
                        ),
            ),
            if (_frame != null || !_ended)
              Positioned(
                top: 12,
                left: 12,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: Colors.red.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    '● LIVE',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                  ),
                ),
              ),
            Positioned(
              left: 16,
              right: 16,
              bottom: 16,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _statusLine ?? 'Pinned WSS · RAM-only frames · auto-stop 180s',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: DeckColors.secondaryText, fontSize: 12),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.redAccent,
                          minimumSize: const Size(112, 44),
                        ),
                        onPressed: () async {
                          final navigator = Navigator.of(context);
                          await _stop();
                          if (mounted) navigator.pop();
                        },
                        child: const Text('Stop'),
                      ),
                      if (_error != null || _ended) ...[
                        const SizedBox(width: 16),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(112, 44),
                          ),
                          onPressed: _start,
                          child: const Text('Retry'),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
