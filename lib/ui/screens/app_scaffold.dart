import 'dart:async';
import 'package:flutter/material.dart';
import '../../models/connector_models.dart';
import '../../models/host_target.dart';
import '../../models/notification_settings.dart';
import '../../models/vitals_data.dart';
import '../../services/ssh_service.dart';
import '../../services/storage_service.dart';
import '../../services/terminal_session_controller.dart';
import '../../services/connector_service.dart';
import '../../services/notification_service.dart';
import '../../services/ota_update_service.dart';
import '../../services/app_logger.dart';
import 'home_tab.dart';
import 'devices_tab.dart';
import 'connector_tab.dart';
import 'live_camera_screen.dart';
import 'settings_tab.dart';

class AppScaffold extends StatefulWidget {
  final StorageService storage;
  final SshService sshService;
  final TerminalSessionController terminalController;
  final ConnectorService connectorService;
  final NotificationService notificationService;
  final OtaUpdateService otaUpdateService;

  AppScaffold({
    super.key,
    required this.storage,
    required this.sshService,
    required this.terminalController,
    ConnectorService? connectorService,
    NotificationService? notificationService,
    OtaUpdateService? otaUpdateService,
  }) : connectorService = connectorService ?? ConnectorService(),
       notificationService =
           notificationService ?? NotificationService(storage),
       otaUpdateService =
           otaUpdateService ??
           OtaUpdateService(
             storage: storage,
             notificationService:
                 notificationService ?? NotificationService(storage),
           );

  @override
  State<AppScaffold> createState() => _AppScaffoldState();
}

class _AppScaffoldState extends State<AppScaffold> with WidgetsBindingObserver {
  int _currentTabIndex = 0;
  ConnectorSubSection? _requestedConnectorSection;
  late List<HostTarget> _hosts;
  String? _selectedHostId;

  // Per-host cached telemetry keyed by stable host.id
  final Map<String, TelemetryBundle> _telemetryByHost = {};
  // Per-host live Connector /api/health (includes agent_activity)
  final Map<String, ConnectorHealthData> _connectorHealthByHost = {};

  QuotaUsageData? _quotaUsage;
  bool _isQuotaLoading = false;
  Timer? _liveActivityTimer;
  bool _isPollingHealth = false;
  bool _isForeground = true;

  bool _isRefreshing = false;
  bool _localTailscaleActive = false;
  DateTime? _lastNetworkCheckAt;
  OtaUpdateInfo? _otaUpdateInfo;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _hosts = widget.storage.loadHosts();
    final savedId = widget.storage.getActiveHostId();
    if (_hosts.isNotEmpty) {
      final match = _hosts.where((h) => h.id == savedId);
      _selectedHostId = match.isNotEmpty ? match.first.id : _hosts.first.id;
      widget.storage.setActiveHostId(_selectedHostId!);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshNetworkState();
      _pollConnectorHealth();
      _refreshQuotaUsage();
      _checkOtaUpdatesInBackground();
    });
  }

  Future<void> _checkOtaUpdatesInBackground() async {
    try {
      final info = await widget.otaUpdateService.checkForGitUpdates();
      if (mounted) {
        setState(() => _otaUpdateInfo = info);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _liveActivityTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isForeground = true;
      // Refresh reachability and live agent activity on resume
      _refreshNetworkState();
      _pollConnectorHealth();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _isForeground = false;
      _liveActivityTimer?.cancel();
    }
  }

  bool get _anyNodeWorking => _connectorHealthByHost.values
      .any((h) => h.agentActivity.isWorking);

  void _scheduleNextActivityPoll() {
    _liveActivityTimer?.cancel();
    if (!mounted || !_isForeground) return;
    final interval = _anyNodeWorking
        ? const Duration(seconds: 4)
        : const Duration(seconds: 15);
    _liveActivityTimer = Timer(interval, _pollConnectorHealth);
  }

  Future<void> _pollConnectorHealth() async {
    if (_isPollingHealth || !mounted) return;
    final connectorHosts =
        _hosts.where((h) => h.supportsConnectorAgent).toList();
    if (connectorHosts.isEmpty) {
      _scheduleNextActivityPoll();
      return;
    }

    _isPollingHealth = true;
    try {
      final results = await Future.wait(
        connectorHosts.map((host) async {
          final secret = await widget.storage.getConnectorToken(host.id);
          final health = await widget.connectorService.fetchHealth(
            host,
            secret: secret,
            timeout: const Duration(seconds: 4),
          );
          return (hostId: host.id, health: health);
        }),
      );

      if (mounted) {
        setState(() {
          for (final item in results) {
            if (item.health != null) {
              _connectorHealthByHost[item.hostId] = item.health!;
            }
          }
        });
      }
    } catch (_) {
      // Silent background poll
    } finally {
      _isPollingHealth = false;
      _scheduleNextActivityPoll();
    }
  }

  Future<void> _refreshQuotaUsage({bool forceRefresh = false}) async {
    if (_isQuotaLoading) return;
    final connectorHosts =
        _hosts.where((h) => h.supportsConnectorAgent).toList();
    if (connectorHosts.isEmpty) return;

    // Prefer active host if connector-capable, else first online connector host
    HostTarget? target =
        (_activeHost != null && _activeHost!.supportsConnectorAgent)
            ? _activeHost
            : null;
    target ??= connectorHosts.firstWhere(
      (h) => _connectorHealthByHost.containsKey(h.id) || h.isOnline,
      orElse: () => connectorHosts.first,
    );

    if (mounted) {
      setState(() => _isQuotaLoading = true);
    }
    try {
      final secret = await widget.storage.getConnectorToken(target.id);
      var usage = await widget.connectorService.fetchUsage(
        target,
        secret: secret,
        forceRefresh: forceRefresh,
      );
      // Fallback to another connector host if primary failed
      if (usage == null || !usage.ok) {
        for (final alt in connectorHosts) {
          if (alt.id == target.id) continue;
          final altSecret = await widget.storage.getConnectorToken(alt.id);
          final altUsage = await widget.connectorService.fetchUsage(
            alt,
            secret: altSecret,
            forceRefresh: forceRefresh,
          );
          if (altUsage != null && altUsage.ok) {
            usage = altUsage;
            break;
          }
        }
      }
      if (mounted && usage != null) {
        setState(() => _quotaUsage = usage);
      }
    } catch (_) {
      // Keep previous cached quota if fetch fails
    } finally {
      if (mounted) {
        setState(() => _isQuotaLoading = false);
      }
    }
  }

  HostTarget? get _activeHost {
    if (_hosts.isEmpty) return null;
    if (_selectedHostId != null) {
      for (final h in _hosts) {
        if (h.id == _selectedHostId) return h;
      }
    }
    return _hosts.first;
  }

  VitalsData get _activeVitals {
    final id = _activeHost?.id;
    if (id == null) return VitalsData.empty();
    return _telemetryByHost[id]?.vitals ?? VitalsData.empty();
  }

  LapdogStatus get _activeLapdogStatus {
    final id = _activeHost?.id;
    if (id == null) return const LapdogStatus();
    return _telemetryByHost[id]?.lapdog ?? const LapdogStatus();
  }

  Future<void> _refreshNetworkState({String? explicitTargetId}) async {
    if (_hosts.isEmpty) return;

    final snapshotHosts = List<HostTarget>.from(_hosts);

    if (mounted) {
      setState(() {
        _isRefreshing = true;
        _hosts = _hosts.map((h) {
          if (h.peerStatus == PeerStatus.unknown) {
            return h.copyWith(
              peerStatus: PeerStatus.connecting,
              sshStatus: ServiceStatus.connecting,
            );
          }
          return h;
        }).toList();
      });
    }

    try {
      AppLogger.info('AppScaffold', 'Probing network reachability across ${_hosts.length} peers...');
      // 1. Parallel live reachability test across all known peers
      final reachabilityResults = await Future.wait(
        snapshotHosts.map((h) => widget.sshService.checkReachability(h)),
      );

      bool anyTailscaleActive = false;
      final Map<String, HostReachability> reachById = {};
      for (int i = 0; i < snapshotHosts.length; i++) {
        final r = reachabilityResults[i];
        reachById[snapshotHosts[i].id] = r;
        AppLogger.debug(
          'AppScaffold',
          'Peer probe: ${snapshotHosts[i].name} -> online: ${r.isOnline}, ssh: ${r.sshPortStatus.name}, ping: ${r.latencyMs}ms',
        );
        if (r.localTailscaleActive || (r.isOnline && !r.isDirect)) {
          anyTailscaleActive = true;
        }
      }

      if (mounted) {
        setState(() {
          _localTailscaleActive = anyTailscaleActive;
          _lastNetworkCheckAt = DateTime.now();
          _hosts = _hosts.map((h) {
            final r = reachById[h.id];
            if (r == null) return h;
            return h.copyWith(
              isOnline: r.isOnline,
              peerStatus: r.peerStatus,
              sshStatus: r.sshPortStatus,
              pingMs: r.isOnline ? r.latencyMs : null,
              clearPing: !r.isOnline,
              isDirect: r.isDirect,
              lastChecked: r.checkedAt,
              lastError: r.errorDetail,
              clearError: r.errorDetail == null,
              agentStatus: r.sshPortStatus == ServiceStatus.available
                  ? h.agentStatus
                  : ServiceStatus.unavailable,
              lapdogDaemonStatus: r.sshPortStatus == ServiceStatus.available
                  ? h.lapdogDaemonStatus
                  : ServiceStatus.unavailable,
            );
          }).toList();
        });
      }

      // 2. Fetch telemetry bundles for online SSH-available hosts (all online peers on full refresh, or explicitTargetId)
      final hostsToFetchTelemetry = _hosts.where((h) {
        if (h.peerStatus != PeerStatus.online ||
            h.sshStatus != ServiceStatus.available) {
          return false;
        }
        if (explicitTargetId != null) {
          return h.id == explicitTargetId || !_telemetryByHost.containsKey(h.id);
        }
        return true;
      }).toList();

      if (hostsToFetchTelemetry.isNotEmpty) {
        final bundleResults = await Future.wait(
          hostsToFetchTelemetry.map((targetHost) async {
            final secret =
                await widget.storage.getHostCredential(targetHost.id);
            final bundle = await widget.sshService.fetchTelemetryBundle(
              targetHost,
              secret: secret,
            );
            return (host: targetHost, bundle: bundle);
          }),
        );

        if (mounted) {
          setState(() {
            for (final item in bundleResults) {
              final targetHost = item.host;
              final bundle = item.bundle;
              if (bundle != null) {
                _telemetryByHost[targetHost.id] = bundle;
                _hosts = _hosts.map((h) {
                  if (h.id != targetHost.id) return h;
                  return h.copyWith(
                    sshStatus: ServiceStatus.available,
                    agentStatus: ServiceStatus.available,
                    lapdogDaemonStatus: bundle.lapdog.isInstalled
                        ? ServiceStatus.available
                        : ServiceStatus.unavailable,
                    lastConnected: bundle.fetchedAt,
                    clearError: true,
                  );
                }).toList();
              } else {
                _hosts = _hosts.map((h) {
                  if (h.id != targetHost.id) return h;
                  return h.copyWith(
                    sshStatus: ServiceStatus.unavailable,
                    agentStatus: ServiceStatus.unavailable,
                    lapdogDaemonStatus: ServiceStatus.unknown,
                    lastError:
                        'Host ${targetHost.name} is reachable on the network, but SSH authentication or telemetry execution failed.',
                  );
                }).toList();
              }
            }
          });
        }
      }

      // 3. Evaluate state transitions for toggleable native Android notifications
      await widget.notificationService.processHostUpdates(
        _hosts,
        lapdogByHost: {
          for (final entry in _telemetryByHost.entries)
            entry.key: entry.value.lapdog,
        },
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _lastNetworkCheckAt = DateTime.now();
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isRefreshing = false);
      }
    }
  }

  void _handleSelectHost(HostTarget host) {
    if (!host.supportsConnectorAgent) return;
    final previousId = _selectedHostId;
    setState(() {
      _selectedHostId = host.id;
    });
    widget.storage.setActiveHostId(host.id);
    if (previousId != host.id || !_telemetryByHost.containsKey(host.id)) {
      _refreshNetworkState(explicitTargetId: host.id);
    }
  }

  void _reloadHosts() {
    final loaded = widget.storage.loadHosts();
    setState(() {
      // Preserve live runtime telemetry/reachability for existing hosts by id
      final existingById = {for (final h in _hosts) h.id: h};
      _hosts = loaded.map((newH) {
        final prev = existingById[newH.id];
        if (prev == null) return newH;
        return newH.copyWith(
          isOnline: prev.isOnline,
          peerStatus: prev.peerStatus,
          sshStatus: prev.sshStatus,
          agentStatus: prev.agentStatus,
          lapdogDaemonStatus: prev.lapdogDaemonStatus,
          pingMs: prev.pingMs,
          isDirect: prev.isDirect,
          lastChecked: prev.lastChecked,
          lastConnected: prev.lastConnected,
          lastError: prev.lastError,
        );
      }).toList();

      // Only fallback if the selected device was explicitly deleted by the user
      if (_selectedHostId != null &&
          !_hosts.any((h) => h.id == _selectedHostId)) {
        _selectedHostId = _hosts.isNotEmpty ? _hosts.first.id : null;
        if (_selectedHostId != null) {
          widget.storage.setActiveHostId(_selectedHostId!);
        }
      }
    });
    _refreshNetworkState();
  }

  void _handleUpdateHostTelemetry(String hostId, TelemetryBundle bundle) {
    if (!mounted) return;
    setState(() {
      _telemetryByHost[hostId] = bundle;
      _hosts = _hosts.map((h) {
        if (h.id != hostId) return h;
        return h.copyWith(
          isOnline: true,
          peerStatus: PeerStatus.online,
          sshStatus: ServiceStatus.available,
          agentStatus: ServiceStatus.available,
          lapdogDaemonStatus: bundle.lapdog.isInstalled
              ? ServiceStatus.available
              : ServiceStatus.unavailable,
          lastChecked: bundle.fetchedAt,
          lastConnected: bundle.fetchedAt,
          clearError: true,
        );
      }).toList();
    });
  }

  @override
  Widget build(BuildContext context) {
    final activeHost = _activeHost;

    return PopScope(
      canPop: _currentTabIndex == 0,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _currentTabIndex != 0) {
          setState(() => _currentTabIndex = 0);
        }
      },
      child: Scaffold(
        body: IndexedStack(
          index: _currentTabIndex,
          children: [
            // Tab 0: Home
            HomeTab(
              hosts: _hosts,
              activeHost: activeHost,
              vitals: _activeVitals,
              lapdogStatus: _activeLapdogStatus,
              isVitalsLoading: _isRefreshing,
              localTailscaleActive: _localTailscaleActive,
              lastNetworkCheckAt: _lastNetworkCheckAt,
              connectorHealthByHost: _connectorHealthByHost,
              quotaUsage: _quotaUsage,
              isQuotaLoading: _isQuotaLoading,
              storage: widget.storage,
              sshService: widget.sshService,
              terminalController: widget.terminalController,
              connectorService: widget.connectorService,
              notificationService: widget.notificationService,
              otaUpdateInfo: _otaUpdateInfo,
              onSelectHost: _handleSelectHost,
              onRefresh: () {
                _refreshNetworkState();
                _pollConnectorHealth();
                _refreshQuotaUsage();
                _checkOtaUpdatesInBackground();
              },
              onNavigateTab: (index, {connectorSection}) => setState(() {
                _currentTabIndex = index;
                if (connectorSection != null) {
                  _requestedConnectorSection = connectorSection;
                }
              }),
              onHostsUpdated: _reloadHosts,
              onTelemetryUpdated: _handleUpdateHostTelemetry,
            ),
            // Tab 1: Devices
            DevicesTab(
              hosts: _hosts,
              activeHost: activeHost,
              connectorHealthByHost: _connectorHealthByHost,
              storage: widget.storage,
              sshService: widget.sshService,
              terminalController: widget.terminalController,
              connectorService: widget.connectorService,
              notificationService: widget.notificationService,
              onSelectHost: _handleSelectHost,
              onHostsUpdated: _reloadHosts,
              onRefresh: () {
                _refreshNetworkState();
                _pollConnectorHealth();
              },
              onTelemetryUpdated: _handleUpdateHostTelemetry,
              isRefreshing: _isRefreshing,
            ),
            // Tab 2: Connector
            ConnectorTab(
              hosts: _hosts,
              activeHost: activeHost,
              storage: widget.storage,
              connectorService: widget.connectorService,
              sshService: widget.sshService,
              notificationService: widget.notificationService,
              onSelectHost: _handleSelectHost,
              requestedSubSection: _requestedConnectorSection,
              initialQuotaUsage: _quotaUsage,
              onQuotaUpdated: (u) {
                if (mounted) setState(() => _quotaUsage = u);
              },
            ),
            // Tab 3: Settings
            SettingsTab(
              storage: widget.storage,
              notificationService: widget.notificationService,
              otaUpdateService: widget.otaUpdateService,
              sshService: widget.sshService,
              hosts: _hosts,
            ),
            // Tab 4: Live camera
            LiveTab(
              hosts: _hosts,
              storage: widget.storage,
              connectorService: widget.connectorService,
            ),
          ],
        ),
        bottomNavigationBar: NavigationBar(
          selectedIndex: _currentTabIndex,
          onDestinationSelected: (index) =>
              setState(() => _currentTabIndex = index),
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.home_outlined),
              selectedIcon: Icon(Icons.home),
              label: 'Home',
            ),
            NavigationDestination(
              icon: Icon(Icons.devices_outlined),
              selectedIcon: Icon(Icons.devices),
              label: 'Devices',
            ),
            NavigationDestination(
              icon: Icon(Icons.cell_tower_outlined),
              selectedIcon: Icon(Icons.cell_tower),
              label: 'Connector',
            ),
            NavigationDestination(
              icon: Icon(Icons.settings_outlined),
              selectedIcon: Icon(Icons.settings),
              label: 'Settings',
            ),
            NavigationDestination(
              icon: Icon(Icons.videocam_outlined),
              selectedIcon: Icon(Icons.videocam),
              label: 'Live',
            ),
          ],
        ),
      ),
    );
  }
}
