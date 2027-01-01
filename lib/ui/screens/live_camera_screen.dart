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

  HostTarget _resolveWatcherPhoneHost() {
    for (final h in widget.hosts) {
      if (h.os == HostOs.android) return h;
    }
    return HostTarget.defaultHosts.firstWhere((h) => h.os == HostOs.android);
  }

  HostTarget? _resolveFallbackRelayLaptop() {
    for (final h in widget.hosts) {
      if (h.supportsConnectorAgent) return h;
    }
    return null;
  }

  Future<void> _connectDirectory({bool forceReconnect = false}) async {
    if (!forceReconnect && _faceDir.isConnected) {
      _faceDir.requestFaces();
      return;
    }
    final watcherHost = _resolveWatcherPhoneHost();
    final directCandidates = widget.storage.resolveDirectWatcherCandidates(widget.hosts);
    final relayFallback = widget.storage.thingHost;
    final certFp = widget.storage.thingCertFp;
    var secret = await widget.storage.getConnectorToken(watcherHost.id);
    if (secret.isEmpty) {
      secret = await widget.storage.getConnectorToken();
    }
    if (!mounted) return;
    if ((directCandidates.isEmpty && relayFallback.isEmpty) ||
        certFp.length != 64 ||
        secret.isEmpty) {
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
      await _faceDir.connectWithFailover(
        directHosts: directCandidates,
        fallbackRelayHost: relayFallback,
        port: widget.storage.thingPort,
        certFp: certFp,
        secret: secret,
      );
    } catch (e) {
      AppLogger.warning('LiveTab', 'Direct face directory connect failed: $e');
      if (mounted) {
        final shownTargets = directCandidates.take(2).join(' / ');
        setState(
          () => _dirError =
              'Could not reach ${watcherHost.name} directly ($shownTargets:${widget.storage.thingPort})',
        );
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

  Future<void> _openLiveStream(HostTarget watcherPhone) async {
    HapticFeedback.lightImpact();
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => LiveCameraScreen(
          host: watcherPhone,
          allHosts: widget.hosts,
          fallbackRelayHost: _resolveFallbackRelayLaptop(),
          storage: widget.storage,
          connectorService: widget.connectorService,
        ),
      ),
    );
    if (mounted) {
      _connectDirectory();
    }
  }

  Future<void> _editDirectWatcherAddressDialog(HostTarget watcherPhone) async {
    HapticFeedback.lightImpact();
    final controller = TextEditingController(text: widget.storage.directWatcherHost);
    final defaults = [
      if (watcherPhone.tailscaleIp.isNotEmpty) watcherPhone.tailscaleIp,
      if ((watcherPhone.directIp ?? '').isNotEmpty) watcherPhone.directIp!,
    ].join(' / ');
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DeckColors.surfaceElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: DeckColors.borderMedium),
        ),
        title: const Text('Direct Pixel 7a Address'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Leave blank to connect automatically to ${watcherPhone.name} ($defaults) on port ${widget.storage.thingPort} with no laptop required.',
              style: const TextStyle(color: DeckColors.secondaryText, fontSize: 12),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              decoration: InputDecoration(
                labelText: 'Optional override IP (e.g. ${watcherPhone.tailscaleIp})',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DeckColors.primaryAccent,
              foregroundColor: DeckColors.background,
            ),
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (saved != null) {
      await widget.storage.setDirectWatcherHost(saved);
      if (mounted) {
        await _connectDirectory(forceReconnect: true);
      }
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
    final watcherPhone = _resolveWatcherPhoneHost();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Live & Faces'),
        backgroundColor: DeckColors.background,
        elevation: 0,
        actions: [
          IconButton(
            tooltip: 'Direct watcher address',
            onPressed: () => _editDirectWatcherAddressDialog(watcherPhone),
            icon: const Icon(Icons.settings_ethernet_rounded, color: DeckColors.secondaryText),
          ),
          IconButton(
            tooltip: 'Refresh face sightings',
            onPressed: _connectingDir
                ? null
                : () {
                    HapticFeedback.lightImpact();
                    _connectDirectory(forceReconnect: true);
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
        child: RefreshIndicator(
          color: DeckColors.primaryAccent,
          backgroundColor: DeckColors.surfaceElevated,
          onRefresh: () => _connectDirectory(forceReconnect: true),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
            children: [
              _buildDirectWatcherCard(watcherPhone),
              const SizedBox(height: 16),
              if (!_isPaired)
                _buildInfoBanner(
                  icon: Icons.link_off_rounded,
                  accent: DeckColors.warning,
                  title: 'Pair LapDeck to connect directly to ${watcherPhone.name}',
                  subtitle:
                      'Import the pairing payload in Settings once to authenticate direct pinned-TLS live video and face categorization.',
                )
              else ...[
                if (_dirError != null) ...[
                  _buildInfoBanner(
                    icon: Icons.portable_wifi_off_rounded,
                    accent: DeckColors.warning,
                    title: 'Direct watcher unreachable',
                    subtitle: '$_dirError · Ensure The Thing is open on ${watcherPhone.name}.',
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

  Widget _buildDirectWatcherCard(HostTarget watcherPhone) {
    final activeEndpoint = _faceDir.connectedHost;
    final isDirect = _faceDir.isDirect;
    final watcherUp = _faceDir.isConnected && (_snapshot.watcherOnline || isDirect);
    final statusColor = _faceDir.isConnected
        ? (isDirect ? DeckColors.healthy : DeckColors.informational)
        : (_connectingDir ? DeckColors.warning : DeckColors.mutedText);

    final candidateSummary = widget.storage
        .resolveDirectWatcherCandidates(widget.hosts)
        .take(2)
        .join(' · ');
    final statusText = _faceDir.isConnected
        ? (isDirect
            ? 'Direct · ${activeEndpoint ?? watcherPhone.tailscaleIp}'
            : 'Relay · ${activeEndpoint ?? ''}')
        : (_connectingDir
            ? 'Connecting to ${watcherPhone.name}...'
            : (watcherUp ? 'Ready' : candidateSummary));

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
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: DeckColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: DeckColors.borderSubtle),
                ),
                child: const Icon(
                  Icons.smartphone_rounded,
                  color: DeckColors.primaryAccent,
                  size: 22,
                ),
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
                            watcherPhone.name,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: DeckColors.primaryText,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: DeckColors.healthy.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: DeckColors.healthy.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Text(
                            'DIRECT',
                            style: GoogleFonts.jetBrainsMono(
                              color: DeckColors.healthy,
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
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
                            statusText,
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
                  minimumSize: const Size(118, 48),
                ),
                onPressed: () => _openLiveStream(watcherPhone),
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
            'Streams directly from Pixel 7a over pinned TLS (Tailscale + Wi-Fi failover) with zero laptop dependency. Tap any face in Live view to categorize.',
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
                canSaveSample: item.canClassify,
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
  final List<HostTarget> allHosts;
  final HostTarget? fallbackRelayHost;
  final StorageService storage;
  final ConnectorService connectorService;

  const LiveCameraScreen({
    super.key,
    required this.host,
    this.allHosts = const [],
    this.fallbackRelayHost,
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
  String? _connectedEndpoint;
  bool _isDirectMode = true;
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
    final certFp = widget.storage.thingCertFp;
    if (certFp.length != 64) {
      if (mounted) {
        setState(() {
          _starting = false;
          _error = 'LapDeck is not paired. Import the pairing payload in Settings first.';
        });
      }
      return;
    }
    var secret = await widget.storage.getConnectorToken(widget.host.id);
    if (secret.isEmpty) {
      secret = await widget.storage.getConnectorToken();
    }
    if (secret.isEmpty) {
      if (mounted) {
        setState(() {
          _starting = false;
          _error = 'LapDeck has no device secret. Import the pairing payload in Settings.';
        });
      }
      return;
    }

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
        final modeTag = _isDirectMode
            ? 'Direct ${_connectedEndpoint ?? widget.host.tailscaleIp}'
            : 'Relay ${_connectedEndpoint ?? ''}';
        setState(() {
          _starting = false;
          _watcherOnline = true;
          _statusLine = '$modeTag · tap any #face box or pill below to categorize';
        });
      } else if (status == 'closed' && !_ended) {
        setState(() {
          _ended = true;
          _statusLine = 'Viewer disconnected';
        });
      }
    });

    // 1. Primary path: Direct pinned-TLS WebSocket to Pixel 7a (no laptop required).
    final hostsPool = widget.allHosts.isNotEmpty ? widget.allHosts : [widget.host];
    final directCandidates = widget.storage.resolveDirectWatcherCandidates(hostsPool);
    if (directCandidates.isNotEmpty) {
      try {
        final endpoint = await _stream.connectDirect(
          candidateHosts: directCandidates,
          port: widget.storage.thingPort,
          certFp: certFp,
          secret: secret,
        );
        if (mounted) {
          setState(() {
            _connectedEndpoint = endpoint;
            _isDirectMode = true;
            _watcherOnline = true;
            _statusLine = 'Connected directly to $endpoint · awaiting camera frames...';
          });
        }
        return;
      } catch (directErr) {
        AppLogger.warning('LiveCamera', 'Direct phone stream connect failed: $directErr');
      }
    }

    // 2. Optional fallback: Connector-brokered relay ONLY if a separate laptop relay exists and is online.
    final relayHostModel = widget.fallbackRelayHost ??
        (widget.host.supportsConnectorAgent ? widget.host : null);
    final relayIp = widget.storage.thingHost.isNotEmpty
        ? widget.storage.thingHost
        : (relayHostModel?.tailscaleIp ?? '');
    if (relayHostModel != null &&
        relayIp.isNotEmpty &&
        !directCandidates.contains(relayIp)) {
      final sessionId = const Uuid().v4();
      final ticketRes = await widget.connectorService.requestStreamTicket(
        relayHostModel,
        sessionId: sessionId,
        secret: secret,
      );
      if (ticketRes['ok'] == true) {
        final ticket = ticketRes['ticket']?.toString() ?? '';
        try {
          await _stream.connect(
            host: relayIp,
            port: widget.storage.thingPort,
            ticket: ticket,
            certFp: certFp,
          );
          if (mounted) {
            setState(() {
              _connectedEndpoint = relayIp;
              _isDirectMode = false;
            });
          }
          _updatesTimer = Timer.periodic(
            const Duration(seconds: 4),
            (_) => _pollUpdates(relayHostModel, secret),
          );
          _pollUpdates(relayHostModel, secret);
          return;
        } catch (e) {
          AppLogger.warning('LiveCamera', 'Relay stream connect failed: $e');
        }
      }
    }

    if (mounted) {
      final targetsText = directCandidates.isEmpty
          ? widget.host.tailscaleIp
          : directCandidates.join(' or ');
      setState(() {
        _starting = false;
        _error =
            'Could not reach ${widget.host.name} directly at $targetsText (port ${widget.storage.thingPort}). Ensure The Thing is open on ${widget.host.name} and Tailscale or Wi-Fi is active.';
      });
    }
  }

  Future<void> _pollUpdates(HostTarget relayHost, String secret) async {
    if (!mounted || _ended) return;
    final res = await widget.connectorService.fetchUpdates(
      relayHost,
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
    if (!box.canCategorize) return;
    HapticFeedback.lightImpact();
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
      canSaveSample: box.canSaveTemplate || (sighting?.canClassify ?? false),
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
                            onTap: box.canCategorize
                                ? () {
                                    Navigator.of(sheetCtx).pop();
                                    _onTapLiveFace(box);
                                  }
                                : null,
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
                              canSaveSample: item.canClassify,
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
                  _buildWatcherModeBadge(liveFaces),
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
                              onTap: box.canCategorize ? () => _onTapLiveFace(box) : null,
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

  Widget _buildWatcherModeBadge(List<StreamFaceBox> liveFaces) {
    if (_frame == null && _ended) return const SizedBox.shrink();
    final modeTag = _isDirectMode ? 'DIRECT' : 'RELAY';
    final facesTag = liveFaces.isEmpty
        ? ''
        : ' · ${liveFaces.length} ${liveFaces.length == 1 ? 'FACE' : 'FACES'}';
    return Positioned(
      top: 12,
      left: 12,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: DeckColors.error,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          '● LIVE · $modeTag$facesTag',
          style: GoogleFonts.jetBrainsMono(
            color: DeckColors.primaryText,
            fontWeight: FontWeight.w700,
            fontSize: 11,
          ),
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
              _starting
                  ? 'Connecting directly to ${widget.host.name}...'
                  : 'Waiting for camera frames...',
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
            // Interactive tap targets only on faces with enough landmark detail (or matched profiles).
            for (final box in frame.faces.where((b) => b.canCategorize))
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
  final VoidCallback? onTap;

  const _LiveFacePill({
    required this.box,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final actionable = box.canCategorize && onTap != null;
    final effectiveAccent = actionable ? accent : DeckColors.mutedText;
    final actionHint = box.isClassified
        ? _categoryLabel(box.category)
        : (box.canSaveTemplate
            ? 'Categorize'
            : (box.isBodyOnly ? 'PERSON' : 'LOW DETAIL'));
    return Material(
      color: DeckColors.surfaceElevated,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: actionable ? onTap : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: actionable
                    ? effectiveAccent.withValues(alpha: 0.75)
                    : DeckColors.borderSubtle,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '#${box.index}',
                  style: GoogleFonts.jetBrainsMono(
                    color: effectiveAccent,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  box.displayName,
                  style: TextStyle(
                    color: actionable ? DeckColors.primaryText : DeckColors.secondaryText,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: effectiveAccent.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    actionHint,
                    style: GoogleFonts.jetBrainsMono(
                      color: effectiveAccent,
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
          if (!sighting.isClassified && sighting.canClassify)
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
          else if (!sighting.isClassified)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: DeckColors.surfaceElevated,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: DeckColors.borderSubtle),
              ),
              child: Text(
                'Low detail',
                style: GoogleFonts.jetBrainsMono(
                  color: DeckColors.mutedText,
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                ),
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
  bool canSaveSample = true,
  Uint8List? thumbBytes,
  String? timingSubtitle,
}) async {
  final hasExistingProfile = profileId != null && profileId.isNotEmpty;
  if (!canSaveSample && !hasExistingProfile) {
    return;
  }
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
            final updateProfileOnly =
                (!canSaveSample || frameId == null || frameId.isEmpty) && hasExistingProfile;
            if (updateProfileOnly &&
                (action == 'trusted' || action == 'known' || action == 'watch')) {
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
            } else if (updateProfileOnly && action == 'approve' && profileId != 'owner') {
              res = await onSendAction(
                action: 'merge',
                profileId: profileId,
                targetProfileId: 'owner',
              );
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
                  if (canSaveSample && nonOwnerProfiles.isNotEmpty) ...[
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
