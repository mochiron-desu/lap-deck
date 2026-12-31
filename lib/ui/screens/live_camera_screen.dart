import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:uuid/uuid.dart';

import '../../models/host_target.dart';
import '../../services/app_logger.dart';
import '../../services/camera_stream_service.dart';
import '../../services/connector_service.dart';
import '../../services/storage_service.dart';
import '../../theme/deck_theme.dart';

const _secureChannel = MethodChannel('com.mochirondesu.lap_deck/platform');

typedef _FaceActionSender = Future<FaceActionResult> Function({
  required String action,
  String? frameId,
  String? trackId,
  String? profileId,
  String? targetProfileId,
  String? category,
  String? name,
});

Color _categoryColor(String? category, {bool isBodyOnly = false}) {
  switch (category?.toLowerCase()) {
    case 'owner':
      return DeckColors.healthy;
    case 'trusted':
      return DeckColors.terminalText;
    case 'known':
      return DeckColors.informational;
    case 'watch':
      return DeckColors.error;
    default:
      return isBodyOnly ? DeckColors.primaryAccent : DeckColors.warning;
  }
}

String _categoryLabel(String? category, {bool isBodyOnly = false}) {
  switch (category?.toLowerCase()) {
    case 'owner':
      return 'OWNER';
    case 'trusted':
      return 'TRUSTED';
    case 'known':
      return 'KNOWN';
    case 'watch':
      return 'WATCH';
    default:
      return isBodyOnly ? 'PERSON' : 'NEW';
  }
}

IconData _categoryIcon(String? category) {
  switch (category?.toLowerCase()) {
    case 'owner':
      return Icons.verified_user_outlined;
    case 'trusted':
      return Icons.favorite_border_rounded;
    case 'known':
      return Icons.person_outline_rounded;
    case 'watch':
      return Icons.gpp_maybe_outlined;
    default:
      return Icons.help_outline_rounded;
  }
}

/// Live section tab: launches the live camera stream, displays recent face sightings
/// with timestamps and durations, and manages saved face categories.
class LiveTab extends StatefulWidget {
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
  State<LiveTab> createState() => _LiveTabState();
}

class _LiveTabState extends State<LiveTab> {
  final FaceDirectoryService _faceDir = FaceDirectoryService();
  StreamSubscription<FaceDirectorySnapshot>? _dirSub;
  StreamSubscription<String?>? _errSub;
  Timer? _clockTimer;

  FaceDirectorySnapshot _snapshot = const FaceDirectorySnapshot();
  bool _connectingDir = false;
  bool _isPaired = true;
  String? _dirError;
  String _categoryFilter = 'all';
  String _sortMode = 'recent';

  @override
  void initState() {
    super.initState();
    _dirSub = _faceDir.directory.listen((snap) {
      if (mounted) {
        setState(() {
          _snapshot = snap;
          _dirError = null;
        });
      }
    });
    _errSub = _faceDir.errors.listen((err) {
      if (mounted && err != null) {
        setState(() => _dirError = err);
      }
    });
    // Refresh relative "Xs ago" labels smoothly while viewing the Live tab.
    _clockTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && (_snapshot.recent.isNotEmpty || _snapshot.profiles.isNotEmpty)) {
        setState(() {});
      }
    });
    _connectDirectory();
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _dirSub?.cancel();
    _errSub?.cancel();
    _faceDir.dispose();
    super.dispose();
  }

  HostTarget? get _primaryHost {
    for (final h in widget.hosts) {
      if (h.supportsConnectorAgent) return h;
    }
    return null;
  }

  Future<void> _connectDirectory({bool forceReconnect = false}) async {
    final host = _primaryHost;
    if (host == null) return;
    if (!forceReconnect && _faceDir.isConnected) {
      _faceDir.requestFaces();
      return;
    }
    final thingHost = widget.storage.thingHost.isNotEmpty
        ? widget.storage.thingHost
        : host.tailscaleIp;
    final certFp = widget.storage.thingCertFp;
    final secret = await widget.storage.getConnectorToken(host.id);
    if (!mounted) return;
    if (thingHost.isEmpty || certFp.length != 64 || secret.isEmpty) {
      setState(() {
        _isPaired = false;
        _connectingDir = false;
      });
      return;
    }
    setState(() {
      _isPaired = true;
      _connectingDir = true;
      _dirError = null;
    });
    try {
      await _faceDir.connect(
        host: thingHost,
        port: widget.storage.thingPort,
        certFp: certFp,
        secret: secret,
      );
    } catch (e) {
      AppLogger.warning('LiveTab', 'Face directory connect failed: $e');
      if (mounted) {
        setState(() => _dirError = 'Watcher daemon unreachable (${e.runtimeType})');
      }
    } finally {
      if (mounted) setState(() => _connectingDir = false);
    }
  }

  Future<FaceActionResult> _dispatchAction({
    required String action,
    String? frameId,
    String? trackId,
    String? profileId,
    String? targetProfileId,
    String? category,
    String? name,
  }) async {
    if (!_faceDir.isConnected) {
      await _connectDirectory(forceReconnect: true);
    }
    return _faceDir.sendFaceAction(
      action: action,
      frameId: frameId,
      trackId: trackId,
      profileId: profileId,
      targetProfileId: targetProfileId,
      category: category,
      name: name,
    );
  }

  Future<void> _openLiveStream(HostTarget host) async {
    HapticFeedback.lightImpact();
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => LiveCameraScreen(
          host: host,
          storage: widget.storage,
          connectorService: widget.connectorService,
        ),
      ),
    );
    if (mounted) {
      _connectDirectory();
    }
  }

  List<FaceProfileItem> _filteredProfiles() {
    final list = _snapshot.profiles.where((p) {
      if (_categoryFilter == 'all') return true;
      return p.category == _categoryFilter;
    }).toList();

    switch (_sortMode) {
      case 'frequent':
        list.sort((a, b) {
          final c = b.seenCount.compareTo(a.seenCount);
          return c != 0 ? c : b.lastSeenSec.compareTo(a.lastSeenSec);
        });
        break;
      case 'name':
        list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        break;
      default:
        list.sort((a, b) => b.lastSeenSec.compareTo(a.lastSeenSec));
        break;
    }
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final eligible = widget.hosts.where((h) => h.supportsConnectorAgent).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Live & Faces'),
        backgroundColor: DeckColors.background,
        elevation: 0,
        actions: [
          if (eligible.isNotEmpty)
            IconButton(
              tooltip: 'Refresh face sightings',
              onPressed: _connectingDir
                  ? null
                  : () {
                      HapticFeedback.lightImpact();
                      _connectDirectory(forceReconnect: !_faceDir.isConnected);
                    },
              icon: _connectingDir
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: DeckColors.primaryAccent,
                      ),
                    )
                  : const Icon(Icons.refresh_rounded, color: DeckColors.secondaryText),
            ),
        ],
      ),
      body: SafeArea(
        child: eligible.isEmpty
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'No connector-capable workstation host is configured yet.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: DeckColors.secondaryText),
                  ),
                ),
              )
            : RefreshIndicator(
                color: DeckColors.primaryAccent,
                backgroundColor: DeckColors.surfaceElevated,
                onRefresh: () => _connectDirectory(forceReconnect: !_faceDir.isConnected),
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                  children: [
                    ...eligible.map(_buildHostStreamCard),
                    const SizedBox(height: 16),
                    if (!_isPaired)
                      _buildInfoBanner(
                        icon: Icons.link_off_rounded,
                        accent: DeckColors.warning,
                        title: 'Pair LapDeck to sync live face sightings',
                        subtitle:
                            'Import the pairing payload in Settings to view recent face timings and categorize visitors remotely.',
                      )
                    else ...[
                      if (_dirError != null) ...[
                        _buildInfoBanner(
                          icon: Icons.cloud_off_rounded,
                          accent: DeckColors.warning,
                          title: 'Face directory offline',
                          subtitle: '$_dirError · Pull down to reconnect.',
                        ),
                        const SizedBox(height: 16),
                      ],
                      _buildRecentSightingsSection(),
                      const SizedBox(height: 20),
                      _buildSavedFacesSection(),
                    ],
                  ],
                ),
              ),
      ),
    );
  }

  Widget _buildHostStreamCard(HostTarget host) {
    final watcherUp = _snapshot.watcherOnline;
    final statusColor = _faceDir.isConnected
        ? (watcherUp ? DeckColors.healthy : DeckColors.warning)
        : DeckColors.mutedText;
    final statusText = !_faceDir.isConnected
        ? (_connectingDir ? 'Connecting...' : 'Standby')
        : (watcherUp ? 'Watcher online' : 'Watcher phone offline');

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: DeckColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: DeckColors.borderSubtle),
                ),
                child: const Icon(
                  Icons.videocam_outlined,
                  color: DeckColors.primaryAccent,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      host.name,
                      style: const TextStyle(
                        color: DeckColors.primaryText,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: statusColor,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '$statusText · ${host.tailscaleIp}',
                            overflow: TextOverflow.ellipsis,
                            style: GoogleFonts.jetBrainsMono(
                              fontSize: 11,
                              color: DeckColors.secondaryText,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: DeckColors.primaryAccent,
                  foregroundColor: DeckColors.background,
                  minimumSize: const Size(116, 48),
                ),
                onPressed: () => _openLiveStream(host),
                icon: const Icon(Icons.play_arrow_rounded, size: 20),
                label: const Text(
                  'Start Live',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Text(
            'Encrypted pinned-TLS stream · RAM-only frames · tap any face in Live view to categorize on the fly.',
            style: TextStyle(color: DeckColors.secondaryText, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoBanner({
    required IconData icon,
    required Color accent,
    required String title,
    required String subtitle,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: accent, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: DeckColors.primaryText,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: const TextStyle(color: DeckColors.secondaryText, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRecentSightingsSection() {
    final recent = _snapshot.recent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'RECENT FACES & TIMINGS',
                style: TextStyle(
                  color: DeckColors.secondaryText,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.6,
                ),
              ),
            ),
            Text(
              '${recent.length} in memory',
              style: GoogleFonts.jetBrainsMono(
                fontSize: 11,
                color: DeckColors.secondaryText,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (recent.isEmpty)
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: DeckColors.surfaceSecondary,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: DeckColors.borderSubtle),
            ),
            child: const Row(
              children: [
                Icon(Icons.schedule_rounded, color: DeckColors.secondaryText, size: 20),
                SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'No recent face sightings in memory yet. Faces spotted by Away Guard or Live Stream appear here with timestamps and durations.',
                    style: TextStyle(color: DeckColors.secondaryText, fontSize: 13),
                  ),
                ),
              ],
            ),
          )
        else
          ...recent.map(
            (item) => _RecentSightingCard(
              sighting: item,
              onCategorize: () => _showCategorizeSheet(
                context: context,
                profiles: _snapshot.profiles,
                onSendAction: _dispatchAction,
                frameId: item.frameId,
                trackId: item.trackId,
                profileId: item.profileId,
                currentName: item.name,
                currentCategory: item.category,
                similarity: item.similarity,
                thumbBytes: item.thumbBytes,
                timingSubtitle: FaceTimings.formatSightingLine(item),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSavedFacesSection() {
    final profiles = _filteredProfiles();
    final filters = const <MapEntry<String, String>>[
      MapEntry('all', 'All'),
      MapEntry('trusted', 'Trusted'),
      MapEntry('known', 'Known'),
      MapEntry('watch', 'Watch'),
      MapEntry('owner', 'Owner'),
    ];
    final sorts = const <MapEntry<String, String>>[
      MapEntry('recent', 'Recent'),
      MapEntry('frequent', 'Most seen'),
      MapEntry('name', 'A-Z'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'SAVED FACES (${_snapshot.profiles.length})',
                style: const TextStyle(
                  color: DeckColors.secondaryText,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.6,
                ),
              ),
            ),
            PopupMenuButton<String>(
              tooltip: 'Sort saved faces',
              color: DeckColors.surfaceElevated,
              onSelected: (v) {
                HapticFeedback.lightImpact();
                setState(() => _sortMode = v);
              },
              itemBuilder: (_) => sorts
                  .map(
                    (s) => PopupMenuItem<String>(
                      value: s.key,
                      child: Row(
                        children: [
                          Icon(
                            _sortMode == s.key ? Icons.check_rounded : Icons.sort_rounded,
                            size: 16,
                            color: _sortMode == s.key
                                ? DeckColors.primaryAccent
                                : DeckColors.secondaryText,
                          ),
                          const SizedBox(width: 8),
                          Text(s.value),
                        ],
                      ),
                    ),
                  )
                  .toList(),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 40),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.swap_vert_rounded,
                        size: 16,
                        color: DeckColors.secondaryText,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        sorts.firstWhere((e) => e.key == _sortMode).value,
                        style: const TextStyle(
                          color: DeckColors.secondaryText,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: filters.map((entry) {
              final selected = _categoryFilter == entry.key;
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: ChoiceChip(
                    label: Text(entry.value),
                    selected: selected,
                    backgroundColor: DeckColors.surfaceSecondary,
                    selectedColor: DeckColors.surfaceHighlight,
                    side: BorderSide(
                      color: selected ? DeckColors.primaryAccent : DeckColors.borderSubtle,
                    ),
                    labelStyle: TextStyle(
                      color: selected ? DeckColors.primaryAccent : DeckColors.secondaryText,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      fontSize: 12,
                    ),
                    onSelected: (_) {
                      HapticFeedback.lightImpact();
                      setState(() => _categoryFilter = entry.key);
                    },
                  ),
                ),
              );
            }).toList(),
          ),
        ),
        const SizedBox(height: 10),
        if (profiles.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: DeckColors.surfaceSecondary,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: DeckColors.borderSubtle),
            ),
            child: const Text(
              'No saved faces match this filter yet.',
              style: TextStyle(color: DeckColors.secondaryText, fontSize: 13),
            ),
          )
        else
          ...profiles.map(
            (profile) => _SavedProfileCard(
              profile: profile,
              onTap: () => _showProfileManageSheet(
                context: context,
                profile: profile,
                onSendAction: _dispatchAction,
              ),
            ),
          ),
      ],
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
  StreamSubscription<FaceDirectorySnapshot>? _dirSub;
  Timer? _updatesTimer;

  CameraFrame? _frame;
  FaceDirectorySnapshot _directory = const FaceDirectorySnapshot();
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
    _dirSub = _stream.directory.listen((snap) {
      if (mounted) {
        setState(() {
          _directory = snap;
          if (snap.watcherOnline) _watcherOnline = true;
        });
      }
    });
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
    await _frameSub?.cancel();
    await _statusSub?.cancel();
    _updatesTimer?.cancel();
    setState(() {
      _starting = true;
      _error = null;
      _frame = null;
      _ended = false;
      _statusLine = null;
    });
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
        _stream.requestFaces();
        setState(() {
          _starting = false;
          _watcherOnline = true;
          _statusLine = 'LIVE · tap any #face box or pill below to categorize';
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
    _dirSub?.cancel();
    _stream.stop();
    _stream.dispose();
    _secureChannel.invokeMethod('setSecure', {'enabled': false}).catchError((_) {});
    super.dispose();
  }

  Uint8List? _thumbForLiveFace(StreamFaceBox box) {
    if (box.trackId != null) {
      for (final r in _directory.recent) {
        if (r.trackId == box.trackId && r.thumbBytes != null) return r.thumbBytes;
      }
    }
    if (box.profileId != null) {
      for (final p in _directory.profiles) {
        if (p.id == box.profileId && p.thumbBytes != null) return p.thumbBytes;
      }
    }
    return null;
  }

  RecentFaceSighting? _sightingForLiveFace(StreamFaceBox box) {
    if (box.trackId == null) return null;
    for (final r in _directory.recent) {
      if (r.trackId == box.trackId) return r;
    }
    return null;
  }

  void _onTapLiveFace(StreamFaceBox box) {
    HapticFeedback.lightImpact();
    if (box.isBodyOnly && !box.canCategorize) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Face is not clearly visible yet. Wait for the person to turn toward camera.'),
        ),
      );
      return;
    }
    final sighting = _sightingForLiveFace(box);
    _showCategorizeSheet(
      context: context,
      profiles: _directory.profiles,
      onSendAction: _stream.sendFaceAction,
      faceIndex: box.index,
      frameId: box.frameId ?? sighting?.frameId,
      trackId: box.trackId,
      profileId: box.profileId ?? sighting?.profileId,
      currentName: box.name ?? sighting?.name,
      currentCategory: box.category ?? sighting?.category,
      similarity: box.similarity,
      thumbBytes: _thumbForLiveFace(box),
      timingSubtitle: sighting != null
          ? FaceTimings.formatSightingLine(sighting)
          : 'In live frame now',
    );
  }

  void _openLiveFacesDrawer() {
    HapticFeedback.lightImpact();
    _stream.requestFaces();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DeckColors.surfaceSecondary,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        side: BorderSide(color: DeckColors.borderSubtle),
      ),
      builder: (sheetCtx) {
        return StreamBuilder<FaceDirectorySnapshot>(
          stream: _stream.directory,
          initialData: _directory,
          builder: (ctx, snap) {
            final dir = snap.data ?? _directory;
            final liveFaces = _frame?.faces ?? const <StreamFaceBox>[];
            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.68,
              minChildSize: 0.42,
              maxChildSize: 0.92,
              builder: (_, scrollController) {
                return ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: DeckColors.borderMedium,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Live Faces & Recent Timings',
                            style: TextStyle(
                              color: DeckColors.primaryText,
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Refresh',
                          onPressed: () {
                            HapticFeedback.lightImpact();
                            _stream.requestFaces();
                          },
                          icon: const Icon(Icons.refresh_rounded, color: DeckColors.secondaryText),
                        ),
                      ],
                    ),
                    if (liveFaces.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      const Text(
                        'IN FRAME NOW',
                        style: TextStyle(
                          color: DeckColors.secondaryText,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.6,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: liveFaces.map((box) {
                          final accent = _categoryColor(box.category, isBodyOnly: box.isBodyOnly);
                          return _LiveFacePill(
                            box: box,
                            accent: accent,
                            onTap: () {
                              Navigator.of(sheetCtx).pop();
                              _onTapLiveFace(box);
                            },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 18),
                    ],
                    Text(
                      'RECENT SIGHTINGS & TIMINGS (${dir.recent.length})',
                      style: const TextStyle(
                        color: DeckColors.secondaryText,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (dir.recent.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          'No recent face sightings recorded in this session yet.',
                          style: TextStyle(color: DeckColors.secondaryText, fontSize: 13),
                        ),
                      )
                    else
                      ...dir.recent.map(
                        (item) => _RecentSightingCard(
                          sighting: item,
                          onCategorize: () {
                            Navigator.of(sheetCtx).pop();
                            _showCategorizeSheet(
                              context: context,
                              profiles: dir.profiles,
                              onSendAction: _stream.sendFaceAction,
                              frameId: item.frameId,
                              trackId: item.trackId,
                              profileId: item.profileId,
                              currentName: item.name,
                              currentCategory: item.category,
                              similarity: item.similarity,
                              thumbBytes: item.thumbBytes,
                              timingSubtitle: FaceTimings.formatSightingLine(item),
                            );
                          },
                        ),
                      ),
                  ],
                );
              },
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final liveFaces = _frame?.faces ?? const <StreamFaceBox>[];
    return Scaffold(
      backgroundColor: DeckColors.background,
      appBar: AppBar(
        backgroundColor: DeckColors.background,
        elevation: 0,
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
                    color: _watcherOnline ? DeckColors.healthy : DeckColors.warning,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  _watcherOnline ? 'Watcher online' : 'Watcher standby',
                  style: const TextStyle(fontSize: 11, color: DeckColors.secondaryText),
                ),
              ],
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _buildVideoStage(),
                  if (_frame != null || !_ended)
                    Positioned(
                      top: 12,
                      left: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: DeckColors.error,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          liveFaces.isEmpty
                              ? '● LIVE'
                              : '● LIVE · ${liveFaces.length} ${liveFaces.length == 1 ? 'FACE' : 'FACES'}',
                          style: GoogleFonts.jetBrainsMono(
                            color: DeckColors.primaryText,
                            fontWeight: FontWeight.w700,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              decoration: const BoxDecoration(
                color: DeckColors.surfaceSecondary,
                border: Border(top: BorderSide(color: DeckColors.borderSubtle)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (liveFaces.isNotEmpty) ...[
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: liveFaces.map((box) {
                          final accent = _categoryColor(box.category, isBodyOnly: box.isBodyOnly);
                          return Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: _LiveFacePill(
                              box: box,
                              accent: accent,
                              onTap: () => _onTapLiveFace(box),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  Text(
                    _statusLine ?? 'Pinned WSS · RAM-only frames · auto-stop 180s',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: DeckColors.secondaryText, fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: DeckColors.primaryText,
                          side: const BorderSide(color: DeckColors.borderMedium),
                          minimumSize: const Size(132, 48),
                        ),
                        onPressed: _ended ? null : _openLiveFacesDrawer,
                        icon: const Icon(Icons.face_retouching_natural_rounded, size: 18),
                        label: Text(
                          _directory.recent.isEmpty
                              ? 'Faces & Timings'
                              : 'Faces (${_directory.recent.length})',
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: DeckColors.error,
                          foregroundColor: DeckColors.primaryText,
                          minimumSize: const Size(116, 48),
                        ),
                        onPressed: () async {
                          final navigator = Navigator.of(context);
                          await _stop();
                          if (mounted) navigator.pop();
                        },
                        icon: const Icon(Icons.stop_rounded, size: 20),
                        label: const Text('Stop'),
                      ),
                      if (_error != null || _ended) ...[
                        const SizedBox(width: 12),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: DeckColors.primaryAccent,
                            side: const BorderSide(color: DeckColors.primaryAccent),
                            minimumSize: const Size(96, 48),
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

  Widget _buildVideoStage() {
    if (_frame == null) {
      if (_error != null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              _error!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: DeckColors.error, fontSize: 14),
            ),
          ),
        );
      }
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(color: DeckColors.primaryAccent),
            const SizedBox(height: 12),
            Text(
              _starting ? 'Requesting signed ticket...' : 'Waiting for frames...',
              style: const TextStyle(color: DeckColors.secondaryText),
            ),
          ],
        ),
      );
    }

    final frame = _frame!;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = FaceTimings.computeContainViewport(
          maxWidth: constraints.maxWidth,
          maxHeight: constraints.maxHeight,
          frameWidth: frame.width,
          frameHeight: frame.height,
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: Image.memory(
                frame.jpeg,
                gaplessPlayback: true,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.low,
              ),
            ),
            // Interactive tap targets aligned with each numbered face box on the video.
            for (final box in frame.faces)
              _buildFaceHitTarget(box, viewport, constraints.biggest),
          ],
        );
      },
    );
  }

  Widget _buildFaceHitTarget(StreamFaceBox box, Rect viewport, Size stageSize) {
    if (viewport.isEmpty) return const SizedBox.shrink();
    final rawLeft = viewport.left + box.left * viewport.width;
    final rawTop = viewport.top + box.top * viewport.height;
    final rawW = (box.right - box.left) * viewport.width;
    final rawH = (box.bottom - box.top) * viewport.height;
    final targetW = math.max(48.0, rawW);
    final targetH = math.max(48.0, rawH + 22.0);
    final left = (rawLeft - (targetW - rawW) * 0.5)
        .clamp(0.0, math.max(0.0, stageSize.width - targetW))
        .toDouble();
    final top = (rawTop - 18.0)
        .clamp(0.0, math.max(0.0, stageSize.height - targetH))
        .toDouble();

    return Positioned(
      left: left,
      top: top,
      width: targetW,
      height: targetH,
      child: Semantics(
        button: true,
        label: 'Categorize Face #${box.index} (${box.displayName})',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _onTapLiveFace(box),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

class _LiveFacePill extends StatelessWidget {
  final StreamFaceBox box;
  final Color accent;
  final VoidCallback onTap;

  const _LiveFacePill({
    required this.box,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final actionHint = box.isClassified ? _categoryLabel(box.category) : 'Categorize';
    return Material(
      color: DeckColors.surfaceElevated,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: accent.withValues(alpha: 0.75)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '#${box.index}',
                  style: GoogleFonts.jetBrainsMono(
                    color: accent,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  box.displayName,
                  style: const TextStyle(
                    color: DeckColors.primaryText,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    actionHint,
                    style: GoogleFonts.jetBrainsMono(
                      color: accent,
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RecentSightingCard extends StatelessWidget {
  final RecentFaceSighting sighting;
  final VoidCallback onCategorize;

  const _RecentSightingCard({
    required this.sighting,
    required this.onCategorize,
  });

  @override
  Widget build(BuildContext context) {
    final accent = _categoryColor(sighting.category);
    final pct = (sighting.similarity > 0 && sighting.isClassified)
        ? ' · ${(sighting.similarity * 100).round().clamp(1, 100)}%'
        : '';

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Row(
        children: [
          _FaceThumbnail(
            bytes: sighting.thumbBytes,
            accent: accent,
            category: sighting.category,
            size: 54,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        sighting.displayName,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: DeckColors.primaryText,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _CategoryBadge(category: sighting.category, suffix: pct),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  FaceTimings.formatSightingLine(sighting),
                  style: GoogleFonts.jetBrainsMono(
                    color: DeckColors.secondaryText,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (!sighting.isClassified)
            FilledButton.tonal(
              style: FilledButton.styleFrom(
                backgroundColor: DeckColors.surfaceHighlight,
                foregroundColor: DeckColors.primaryAccent,
                side: const BorderSide(color: DeckColors.primaryAccent),
                minimumSize: const Size(96, 44),
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              onPressed: () {
                HapticFeedback.lightImpact();
                onCategorize();
              },
              child: const Text(
                'Categorize',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            )
          else
            IconButton(
              tooltip: 'Edit face classification',
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              onPressed: () {
                HapticFeedback.lightImpact();
                onCategorize();
              },
              icon: const Icon(
                Icons.tune_rounded,
                color: DeckColors.secondaryText,
                size: 20,
              ),
            ),
        ],
      ),
    );
  }
}

class _SavedProfileCard extends StatelessWidget {
  final FaceProfileItem profile;
  final VoidCallback onTap;

  const _SavedProfileCard({
    required this.profile,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final accent = _categoryColor(profile.category);
    final lastSeen = profile.lastSeenSec > 0
        ? '${FaceTimings.formatClock(profile.lastSeenSec)} (${FaceTimings.formatRelativeAge(profile.lastSeenSec)})'
        : 'never';

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () {
            HapticFeedback.lightImpact();
            onTap();
          },
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: DeckColors.borderSubtle),
            ),
            child: Row(
              children: [
                _FaceThumbnail(
                  bytes: profile.thumbBytes,
                  accent: accent,
                  category: profile.category,
                  size: 48,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              profile.name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: DeckColors.primaryText,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          _CategoryBadge(category: profile.category),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        'Seen ${profile.seenCount}x · ${profile.variantCount} ${profile.variantCount == 1 ? 'sample' : 'samples'} · Last $lastSeen',
                        style: GoogleFonts.jetBrainsMono(
                          color: DeckColors.secondaryText,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                const Icon(
                  Icons.chevron_right_rounded,
                  color: DeckColors.secondaryText,
                  size: 20,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FaceThumbnail extends StatelessWidget {
  final Uint8List? bytes;
  final Color accent;
  final String? category;
  final double size;

  const _FaceThumbnail({
    required this.bytes,
    required this.accent,
    required this.category,
    this.size = 52,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: DeckColors.surfaceElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: accent.withValues(alpha: 0.7), width: 1.2),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8.8),
        child: bytes != null && bytes!.isNotEmpty
            ? Image.memory(
                bytes!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
              )
            : Icon(
                _categoryIcon(category),
                color: accent,
                size: size * 0.44,
              ),
      ),
    );
  }
}

class _CategoryBadge extends StatelessWidget {
  final String? category;
  final String suffix;

  const _CategoryBadge({
    required this.category,
    this.suffix = '',
  });

  @override
  Widget build(BuildContext context) {
    final accent = _categoryColor(category);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Text(
        '${_categoryLabel(category)}$suffix',
        style: GoogleFonts.jetBrainsMono(
          color: accent,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

Future<void> _showCategorizeSheet({
  required BuildContext context,
  required List<FaceProfileItem> profiles,
  required _FaceActionSender onSendAction,
  int? faceIndex,
  String? frameId,
  String? trackId,
  String? profileId,
  String? currentName,
  String? currentCategory,
  double similarity = -1,
  Uint8List? thumbBytes,
  String? timingSubtitle,
}) async {
  final nonOwnerProfiles = profiles.where((p) => !p.isOwner).toList();
  final nameController = TextEditingController(
    text: (currentName != null && currentCategory != 'owner') ? currentName : '',
  );
  var busy = false;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: DeckColors.surfaceSecondary,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      side: BorderSide(color: DeckColors.borderSubtle),
    ),
    builder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          Future<void> runAction({
            required String action,
            String? targetProfileId,
            String? category,
            String? explicitName,
          }) async {
            if (busy) return;
            HapticFeedback.lightImpact();
            setSheetState(() => busy = true);
            final messenger = ScaffoldMessenger.of(context);
            final nav = Navigator.of(sheetCtx);
            final typedName = (explicitName ?? nameController.text).trim();

            FaceActionResult res;
            if ((frameId == null || frameId.isEmpty) &&
                profileId != null &&
                profileId.isNotEmpty &&
                (action == 'trusted' || action == 'known' || action == 'watch')) {
              // No pending frame in memory, update the existing profile's category & optional name.
              res = await onSendAction(
                action: 'reclassify',
                profileId: profileId,
                category: action,
              );
              if (res.ok && typedName.isNotEmpty && typedName != currentName) {
                res = await onSendAction(
                  action: 'rename',
                  profileId: profileId,
                  name: typedName,
                );
              }
            } else {
              res = await onSendAction(
                action: action,
                frameId: frameId,
                trackId: trackId,
                profileId: profileId,
                targetProfileId: targetProfileId,
                category: category,
                name: typedName.isEmpty ? null : typedName,
              );
            }
            if (nav.mounted) nav.pop();
            messenger.showSnackBar(
              SnackBar(
                content: Text(
                  res.detail.isNotEmpty
                      ? res.detail
                      : (res.ok ? 'Face updated.' : 'Could not update face.'),
                ),
              ),
            );
          }

          final titlePrefix = faceIndex != null ? 'Face #$faceIndex · ' : '';
          final titleName = (currentName != null && currentName.isNotEmpty)
              ? currentName
              : (currentCategory == 'owner' ? 'Owner' : 'Categorize Face');
          final accent = _categoryColor(currentCategory);

          return Padding(
            padding: EdgeInsets.only(
              left: 16,
              right: 16,
              top: 12,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: DeckColors.borderMedium,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      _FaceThumbnail(
                        bytes: thumbBytes,
                        accent: accent,
                        category: currentCategory,
                        size: 60,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '$titlePrefix$titleName',
                              style: const TextStyle(
                                color: DeckColors.primaryText,
                                fontSize: 17,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (timingSubtitle != null) ...[
                              const SizedBox(height: 4),
                              Text(
                                timingSubtitle,
                                style: GoogleFonts.jetBrainsMono(
                                  color: DeckColors.secondaryText,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                            if (similarity > 0 && currentCategory != null) ...[
                              const SizedBox(height: 4),
                              Text(
                                'Match confidence: ${(similarity * 100).round()}%',
                                style: GoogleFonts.jetBrainsMono(
                                  color: accent,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: nameController,
                    enabled: !busy,
                    textCapitalization: TextCapitalization.words,
                    decoration: const InputDecoration(
                      labelText: 'Person name (optional, e.g. Siya, Anuj)',
                      prefixIcon: Icon(Icons.badge_outlined, size: 18),
                    ),
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'CHOOSE CATEGORY',
                    style: TextStyle(
                      color: DeckColors.secondaryText,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.6,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _CategoryOptionButton(
                          label: 'Trusted',
                          subtitle: 'Mute away alerts',
                          accent: DeckColors.terminalText,
                          icon: Icons.favorite_border_rounded,
                          selected: currentCategory == 'trusted',
                          enabled: !busy,
                          onTap: () => runAction(action: 'trusted'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _CategoryOptionButton(
                          label: 'Known',
                          subtitle: 'Labeled notice',
                          accent: DeckColors.informational,
                          icon: Icons.person_outline_rounded,
                          selected: currentCategory == 'known',
                          enabled: !busy,
                          onTap: () => runAction(action: 'known'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _CategoryOptionButton(
                          label: 'Watch',
                          subtitle: 'Immediate alert',
                          accent: DeckColors.error,
                          icon: Icons.gpp_maybe_outlined,
                          selected: currentCategory == 'watch',
                          enabled: !busy,
                          onTap: () => runAction(action: 'watch'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _CategoryOptionButton(
                          label: "It's Me",
                          subtitle: 'Desk owner',
                          accent: DeckColors.healthy,
                          icon: Icons.verified_user_outlined,
                          selected: currentCategory == 'owner',
                          enabled: !busy,
                          onTap: () => runAction(action: 'approve'),
                        ),
                      ),
                    ],
                  ),
                  if (nonOwnerProfiles.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const Text(
                      'ADD SAMPLE TO EXISTING PERSON',
                      style: TextStyle(
                        color: DeckColors.secondaryText,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: nonOwnerProfiles.take(8).map((p) {
                        final pAccent = _categoryColor(p.category);
                        return ActionChip(
                          backgroundColor: DeckColors.surfaceElevated,
                          side: BorderSide(color: pAccent.withValues(alpha: 0.5)),
                          avatar: Icon(_categoryIcon(p.category), size: 15, color: pAccent),
                          label: Text(
                            p.name,
                            style: const TextStyle(
                              color: DeckColors.primaryText,
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          onPressed: busy
                              ? null
                              : () => runAction(
                                    action: 'assign',
                                    targetProfileId: p.id,
                                    explicitName: '',
                                  ),
                        );
                      }).toList(),
                    ),
                  ],
                  if (trackId != null || frameId != null) ...[
                    const SizedBox(height: 12),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: DeckColors.secondaryText,
                        minimumSize: const Size.fromHeight(44),
                      ),
                      onPressed: busy ? null : () => runAction(action: 'dismiss', explicitName: ''),
                      icon: const Icon(Icons.visibility_off_outlined, size: 18),
                      label: const Text('Ignore / False Alert'),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      );
    },
  );
  nameController.dispose();
}

Future<void> _showProfileManageSheet({
  required BuildContext context,
  required FaceProfileItem profile,
  required _FaceActionSender onSendAction,
}) async {
  final nameController = TextEditingController(text: profile.name);
  var busy = false;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: DeckColors.surfaceSecondary,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      side: BorderSide(color: DeckColors.borderSubtle),
    ),
    builder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          Future<void> runProfileOp({
            required String action,
            String? category,
            String? targetProfileId,
            String? name,
          }) async {
            if (busy) return;
            setSheetState(() => busy = true);
            final messenger = ScaffoldMessenger.of(context);
            final nav = Navigator.of(sheetCtx);
            final res = await onSendAction(
              action: action,
              profileId: profile.id,
              targetProfileId: targetProfileId,
              category: category,
              name: name,
            );
            if (nav.mounted) nav.pop();
            messenger.showSnackBar(
              SnackBar(
                content: Text(
                  res.detail.isNotEmpty
                      ? res.detail
                      : (res.ok ? 'Profile updated.' : 'Could not update profile.'),
                ),
              ),
            );
          }

          Future<void> confirmDelete() async {
            HapticFeedback.mediumImpact();
            final confirmed = await showDialog<bool>(
              context: ctx,
              builder: (dlgCtx) => AlertDialog(
                backgroundColor: DeckColors.surfaceElevated,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: const BorderSide(color: DeckColors.borderMedium),
                ),
                title: Text('Delete ${profile.name}?'),
                content: Text(
                  'This removes ${profile.name} (${profile.variantCount} saved ${profile.variantCount == 1 ? 'sample' : 'samples'}) from the watcher phone.',
                  style: const TextStyle(color: DeckColors.secondaryText),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(dlgCtx).pop(false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: DeckColors.error,
                      foregroundColor: DeckColors.primaryText,
                    ),
                    onPressed: () => Navigator.of(dlgCtx).pop(true),
                    child: const Text('Delete Face'),
                  ),
                ],
              ),
            );
            if (confirmed == true) {
              await runProfileOp(action: 'delete');
            }
          }

          final accent = _categoryColor(profile.category);
          final lastSeen = profile.lastSeenSec > 0
              ? '${FaceTimings.formatClock(profile.lastSeenSec)} · ${FaceTimings.formatRelativeAge(profile.lastSeenSec)}'
              : 'never';

          return Padding(
            padding: EdgeInsets.only(
              left: 16,
              right: 16,
              top: 12,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: DeckColors.borderMedium,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      _FaceThumbnail(
                        bytes: profile.thumbBytes,
                        accent: accent,
                        category: profile.category,
                        size: 60,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    profile.name,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: DeckColors.primaryText,
                                      fontSize: 17,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                _CategoryBadge(category: profile.category),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Seen ${profile.seenCount}x · ${profile.variantCount} ${profile.variantCount == 1 ? 'sample' : 'samples'} · Last $lastSeen',
                              style: GoogleFonts.jetBrainsMono(
                                color: DeckColors.secondaryText,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: nameController,
                          enabled: !busy,
                          textCapitalization: TextCapitalization.words,
                          decoration: const InputDecoration(labelText: 'Name'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: DeckColors.primaryAccent,
                          foregroundColor: DeckColors.background,
                          minimumSize: const Size(88, 48),
                        ),
                        onPressed: busy
                            ? null
                            : () {
                                final clean = nameController.text.trim();
                                if (clean.isNotEmpty) {
                                  HapticFeedback.lightImpact();
                                  runProfileOp(action: 'rename', name: clean);
                                }
                              },
                        child: const Text('Save'),
                      ),
                    ],
                  ),
                  if (!profile.isOwner) ...[
                    const SizedBox(height: 16),
                    const Text(
                      'CHANGE CATEGORY',
                      style: TextStyle(
                        color: DeckColors.secondaryText,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _CategoryOptionButton(
                            label: 'Trusted',
                            subtitle: 'Mute alerts',
                            accent: DeckColors.terminalText,
                            icon: Icons.favorite_border_rounded,
                            selected: profile.category == 'trusted',
                            enabled: !busy,
                            onTap: () => runProfileOp(action: 'reclassify', category: 'trusted'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _CategoryOptionButton(
                            label: 'Known',
                            subtitle: 'Visit notice',
                            accent: DeckColors.informational,
                            icon: Icons.person_outline_rounded,
                            selected: profile.category == 'known',
                            enabled: !busy,
                            onTap: () => runProfileOp(action: 'reclassify', category: 'known'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _CategoryOptionButton(
                            label: 'Watch',
                            subtitle: 'Alert fast',
                            accent: DeckColors.error,
                            icon: Icons.gpp_maybe_outlined,
                            selected: profile.category == 'watch',
                            enabled: !busy,
                            onTap: () => runProfileOp(action: 'reclassify', category: 'watch'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: DeckColors.healthy,
                        side: const BorderSide(color: DeckColors.borderMedium),
                        minimumSize: const Size.fromHeight(44),
                      ),
                      onPressed: busy
                          ? null
                          : () => runProfileOp(action: 'merge', targetProfileId: 'owner'),
                      icon: const Icon(Icons.merge_type_rounded, size: 18),
                      label: const Text('Merge Samples into Owner (Me)'),
                    ),
                  ],
                  if (profile.variantCount > 1) ...[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: DeckColors.secondaryText,
                        side: const BorderSide(color: DeckColors.borderSubtle),
                        minimumSize: const Size.fromHeight(44),
                      ),
                      onPressed: busy ? null : () => runProfileOp(action: 'trim'),
                      icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                      label: Text('Keep Only Latest Sample (1 of ${profile.variantCount})'),
                    ),
                  ],
                  const SizedBox(height: 8),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: DeckColors.error,
                      minimumSize: const Size.fromHeight(44),
                    ),
                    onPressed: busy ? null : confirmDelete,
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    label: Text('Delete ${profile.name}'),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
  nameController.dispose();
}

class _CategoryOptionButton extends StatelessWidget {
  final String label;
  final String subtitle;
  final Color accent;
  final IconData icon;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  const _CategoryOptionButton({
    required this.label,
    required this.subtitle,
    required this.accent,
    required this.icon,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? DeckColors.surfaceHighlight : DeckColors.surfaceElevated,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: enabled ? onTap : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 54),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected ? accent : DeckColors.borderSubtle,
                width: selected ? 1.4 : 1.0,
              ),
            ),
            child: Row(
              children: [
                Icon(icon, color: accent, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        label,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: DeckColors.primaryText,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        subtitle,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: DeckColors.secondaryText,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
