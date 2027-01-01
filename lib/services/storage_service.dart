import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/host_target.dart';
import '../models/notification_settings.dart';

class StorageService {
  static const String _keyHosts = 'lapdeck_saved_hosts_v2';
  static const String _keySeededPixel7a = 'lapdeck_seeded_pixel7a_v1';
  static const String _keyActiveHost = 'lapdeck_active_host_id';
  static const String _keyNotificationSettings = 'lapdeck_notification_settings_v1';
  static const String _keyInstalledCommitSha = 'lapdeck_installed_commit_sha';
  static const String _keyGithubToken = 'lapdeck_github_pat';
  static const String _secKeyPrefix = 'lapdeck_cred_';
  static const String _secConnectorTokenPrefix = 'lapdeck_connector_token_';
  static const String _secDeviceSecret = 'lapdeck_device_secret';
  static const String _keyConnectorHost = 'lapdeck_connector_host';
  static const String _keyThingHost = 'lapdeck_thing_host';
  static const String _keyDirectWatcherHost = 'lapdeck_direct_watcher_host';
  static const String _keyThingPort = 'lapdeck_thing_port';
  static const String _keyThingCertFp = 'lapdeck_thing_cert_fp';
  static const String _keyLiveBiometric = 'lapdeck_live_biometric';

  /// Fixed mesh identity for this device. The matching per-device HMAC secret is
  /// provisioned by telegram-antigravity-connector/scripts/pair_lapdeck.py and
  /// stored only in Android Keystore (flutter_secure_storage).
  static const String deviceId = 'lap-deck';

  /// Optional compile-time seeded SSH private key (`--dart-define=LAPDECK_DEFAULT_SSH_KEY=...`).
  /// Supports raw PEM or base64-encoded PEM (to avoid CLI argument splitting on newlines).
  /// Private keys are stored in Android Keystore via FlutterSecureStorage and never hardcoded in Git.
  static String get defaultPersonalKey {
    const raw = String.fromEnvironment(
      'LAPDECK_DEFAULT_SSH_KEY',
      defaultValue: '',
    );
    if (raw.trim().isEmpty) return '';
    final trimmed = raw.trim();
    if (trimmed.contains('BEGIN OPENSSH') || trimmed.contains('BEGIN RSA')) {
      return trimmed;
    }
    try {
      final decoded = utf8.decode(base64.decode(trimmed));
      if (decoded.contains('BEGIN OPENSSH') || decoded.contains('BEGIN RSA')) {
        return decoded.trim();
      }
    } catch (_) {}
    return trimmed;
  }

  final SharedPreferences _prefs;
  final FlutterSecureStorage _secureStorage;

  StorageService(this._prefs, this._secureStorage);

  static Future<StorageService> init() async {
    final prefs = await SharedPreferences.getInstance();
    const secureStorage = FlutterSecureStorage(
      aOptions: AndroidOptions(),
    );
    final service = StorageService(prefs, secureStorage);
    await service._seedDefaultCredentials();
    return service;
  }

  Future<void> _seedDefaultCredentials() async {
    if (defaultPersonalKey.trim().isNotEmpty) {
      final key = defaultPersonalKey.trim();
      for (final host in HostTarget.defaultHosts) {
        final cred = await _secureStorage.read(key: '$_secKeyPrefix${host.id}');
        if (cred == null || cred.trim().isEmpty) {
          await saveHostCredential(host.id, key);
        }
      }
    }
  }

  /// Loads all saved hosts. If none are stored, seeds default laptops.
  List<HostTarget> loadHosts() {
    final raw = _prefs.getString(_keyHosts);
    if (raw == null || raw.isEmpty) {
      final defaults = HostTarget.defaultHosts;
      saveHosts(defaults);
      return defaults;
    }

    try {
      final List<dynamic> list = json.decode(raw);
      final hosts = list
          .map((e) => HostTarget.fromMap(e as Map<String, dynamic>))
          .map((h) {
            // Auto-migrate legacy default Windows username if present
            if (h.id == 'host-mochirondesu' && h.username == 'suraj') {
              return h.copyWith(username: 'qwerk');
            }
            if (h.id == 'host-pixel7a' && h.os == HostOs.linux) {
              return h.copyWith(os: HostOs.android);
            }
            return h;
          })
          .toList();
      if (!(_prefs.getBool(_keySeededPixel7a) ?? false)) {
        _prefs.setBool(_keySeededPixel7a, true);
        if (!hosts.any((h) => h.id == 'host-pixel7a')) {
          final pixelDefault = HostTarget.defaultHosts.firstWhere(
            (h) => h.id == 'host-pixel7a',
          );
          hosts.add(pixelDefault);
          saveHosts(hosts);
        }
      }
      return hosts;
    } catch (_) {
      return HostTarget.defaultHosts;
    }
  }

  /// Persists the list of hosts.
  Future<void> saveHosts(List<HostTarget> hosts) async {
    final raw = json.encode(hosts.map((h) => h.toMap()).toList());
    await _prefs.setString(_keyHosts, raw);
  }

  /// Get active selected host ID.
  String? getActiveHostId() {
    return _prefs.getString(_keyActiveHost);
  }

  /// Set active selected host ID.
  Future<void> setActiveHostId(String id) async {
    await _prefs.setString(_keyActiveHost, id);
  }

  /// Securely saves password or private key for a given host.
  Future<void> saveHostCredential(String hostId, String secret) async {
    await _secureStorage.write(key: '$_secKeyPrefix$hostId', value: secret);
  }

  /// Retrieves securely saved credential.
  Future<String?> getHostCredential(String hostId) async {
    final cred = await _secureStorage.read(key: '$_secKeyPrefix$hostId');
    if (cred != null && cred.trim().isNotEmpty) return cred.trim();
    // Default fallback to compile-time personal ed25519 key if none stored
    if (defaultPersonalKey.trim().isNotEmpty) {
      return defaultPersonalKey.trim();
    }
    return null;
  }

  /// Saves this device's HMAC secret (kept for legacy call sites).
  Future<void> saveConnectorToken(String token, [String? hostId]) async {
    await _secureStorage.write(key: _secDeviceSecret, value: token.trim());
  }

  /// Returns this device's HMAC secret. Empty when not paired.
  Future<String> getConnectorToken([String? hostId]) async {
    if (hostId != null && hostId.isNotEmpty) {
      final hostToken = await _secureStorage.read(key: '$_secConnectorTokenPrefix$hostId');
      if (hostToken != null && hostToken.isNotEmpty) return hostToken;
    }
    final secret = await _secureStorage.read(key: _secDeviceSecret);
    return secret ?? '';
  }

  Future<bool> get isPaired async => (await getConnectorToken()).isNotEmpty;

  /// Imports the JSON payload produced by scripts/pair_lapdeck.py.
  /// Returns the parsed payload on success, or null when invalid.
  Future<Map<String, dynamic>?> importPairingPayload(String rawJson) async {
    try {
      final decoded = json.decode(rawJson.trim());
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      if ((map['device_id']?.toString() ?? '') != deviceId) return null;
      final secret = map['device_secret']?.toString().trim() ?? '';
      if (secret.isEmpty) return null;
      await _secureStorage.write(key: _secDeviceSecret, value: secret);
      final connectorHost = map['connector_host']?.toString().trim() ?? '';
      final thingHost = (map['thing_host']?.toString().trim().isNotEmpty ?? false)
          ? map['thing_host'].toString().trim()
          : connectorHost;
      final thingPort = int.tryParse('${map['thing_port'] ?? 27193}') ?? 27193;
      final fp = (map['thing_cert_fp']?.toString() ?? '')
          .toUpperCase()
          .replaceAll(RegExp('[^0-9A-F]'), '');
      await _prefs.setString(_keyConnectorHost, connectorHost);
      await _prefs.setString(_keyThingHost, thingHost);
      final watcherHost = map['watcher_host']?.toString().trim() ?? '';
      if (watcherHost.isNotEmpty) {
        await _prefs.setString(_keyDirectWatcherHost, watcherHost);
      }
      await _prefs.setInt(_keyThingPort, thingPort);
      await _prefs.setString(_keyThingCertFp, fp);
      return map;
    } catch (_) {
      return null;
    }
  }

  String get connectorHost => _prefs.getString(_keyConnectorHost) ?? '';
  String get thingHost =>
      _prefs.getString(_keyThingHost) ?? _prefs.getString(_keyConnectorHost) ?? '';
  String get directWatcherHost => _prefs.getString(_keyDirectWatcherHost) ?? '';
  Future<void> setDirectWatcherHost(String host) async {
    final clean = host.trim();
    if (clean.isEmpty) {
      await _prefs.remove(_keyDirectWatcherHost);
    } else {
      await _prefs.setString(_keyDirectWatcherHost, clean);
    }
  }

  /// Resolves ordered direct watcher phone addresses (Tailscale first, LAN second)
  /// so LapDeck communicates directly with Pixel 7a without needing the laptop online.
  List<String> resolveDirectWatcherCandidates(List<HostTarget> hosts) {
    final out = <String>[];
    void addCandidate(String? ip) {
      final clean = (ip ?? '').trim();
      if (clean.isNotEmpty && !out.contains(clean)) {
        out.add(clean);
      }
    }

    addCandidate(directWatcherHost);
    final androidHosts = hosts.where((h) => h.os == HostOs.android).toList();
    final sourceHosts = androidHosts.isNotEmpty
        ? androidHosts
        : HostTarget.defaultHosts.where((h) => h.os == HostOs.android);
    for (final h in sourceHosts) {
      addCandidate(h.tailscaleIp);
      addCandidate(h.directIp);
    }
    return out;
  }

  int get thingPort => _prefs.getInt(_keyThingPort) ?? 27193;
  String get thingCertFp => _prefs.getString(_keyThingCertFp) ?? '';
  bool get liveBiometric => _prefs.getBool(_keyLiveBiometric) ?? false;
  Future<void> setLiveBiometric(bool enabled) =>
      _prefs.setBool(_keyLiveBiometric, enabled);

  Future<void> clearDeviceSecret() async {
    await _secureStorage.delete(key: _secDeviceSecret);
  }

  /// Deletes credential on host removal.
  Future<void> deleteHostCredential(String hostId) async {
    await _secureStorage.delete(key: '$_secKeyPrefix$hostId');
    await _secureStorage.delete(key: '$_secConnectorTokenPrefix$hostId');
  }

  /// Loads user notification toggle preferences.
  NotificationSettings loadNotificationSettings() {
    final raw = _prefs.getString(_keyNotificationSettings);
    if (raw == null || raw.isEmpty) {
      return const NotificationSettings();
    }
    try {
      final map = json.decode(raw) as Map<String, dynamic>;
      return NotificationSettings.fromMap(map);
    } catch (_) {
      return const NotificationSettings();
    }
  }

  /// Persists user notification toggle preferences.
  Future<void> saveNotificationSettings(NotificationSettings settings) async {
    await _prefs.setString(
      _keyNotificationSettings,
      json.encode(settings.toMap()),
    );
  }

  /// Returns the currently recorded installed Git commit SHA (from compile-time or OTA record).
  String getInstalledCommitSha() {
    final compiled = AppVersionInfo.compiledCommitSha;
    if (compiled.isNotEmpty && compiled != 'local-HEAD') {
      return compiled;
    }
    final stored = _prefs.getString(_keyInstalledCommitSha);
    if (stored != null && stored.isNotEmpty) {
      return stored;
    }
    return compiled;
  }

  /// Records the Git commit SHA of an OTA hotfix that was just downloaded and triggered for install.
  Future<void> setInstalledCommitSha(String sha) async {
    await _prefs.setString(_keyInstalledCommitSha, sha.trim());
  }

  /// Saves an optional GitHub Personal Access Token (PAT) in Android Keystore for private repo OTA checks.
  Future<void> saveGithubToken(String token) async {
    if (token.trim().isEmpty) {
      await _secureStorage.delete(key: _keyGithubToken);
    } else {
      await _secureStorage.write(key: _keyGithubToken, value: token.trim());
    }
  }

  /// Reads the optional GitHub PAT from Android Keystore.
  Future<String?> getGithubToken() async {
    return await _secureStorage.read(key: _keyGithubToken);
  }
}
