import 'package:shared_preferences/shared_preferences.dart';

import '../../models/diagnostic_mode.dart';
import '../../models/speed_test_size.dart';

const _kAutoMonitor = 'wd_auto_monitor';
const _kInterval = 'wd_refresh_interval_sec';
const _kSound = 'wd_sound_enabled';
const _kServerId = 'wd_server_id';
const _kLang = 'wd_lang';
const _kMode = 'wd_diag_mode';
const _kAutoOnResume = 'wd_auto_on_resume';
const _kSimpleMode = 'wd_simple_mode';
const _kSmartServer = 'wd_smart_server';
const _kSpeedSize = 'wd_speed_size';
const _kWifiOnly = 'wd_wifi_only';

class AppSettings {
  const AppSettings({
    required this.autoMonitorEnabled,
    required this.refreshIntervalSeconds,
    required this.soundEnabled,
    required this.serverId,
    required this.languageCode,
    required this.mode,
    required this.autoCheckOnResume,
    required this.simpleMode,
    required this.smartAutoServer,
    required this.speedTestSize,
    required this.wifiOnlyMode,
  });

  final bool autoMonitorEnabled;
  final int refreshIntervalSeconds;
  final bool soundEnabled;
  final String serverId;
  final String languageCode; // 'en' | 'ar'
  final DiagnosticMode mode;
  final bool autoCheckOnResume;
  final bool? simpleMode; // hide numbers; simple wording
  final bool? smartAutoServer; // auto switch server on bad ping
  final SpeedTestSize speedTestSize;
  final bool wifiOnlyMode;

  static const AppSettings defaults = AppSettings(
    autoMonitorEnabled: false,
    refreshIntervalSeconds: 30,
    soundEnabled: true,
    serverId: 'cloudflare',
    languageCode: 'en',
    mode: DiagnosticMode.quick,
    autoCheckOnResume: false,
    simpleMode: false,
    smartAutoServer: true,
    speedTestSize: SpeedTestSize.small,
    wifiOnlyMode: false,
  );

  static Future<AppSettings> load(SharedPreferences prefs) async {
    return AppSettings(
      autoMonitorEnabled:
          prefs.getBool(_kAutoMonitor) ?? defaults.autoMonitorEnabled,
      refreshIntervalSeconds:
          prefs.getInt(_kInterval) ?? defaults.refreshIntervalSeconds,
      soundEnabled: prefs.getBool(_kSound) ?? defaults.soundEnabled,
      serverId: prefs.getString(_kServerId) ?? defaults.serverId,
      languageCode: prefs.getString(_kLang) ?? defaults.languageCode,
      mode: DiagnosticMode.values.firstWhere(
        (e) => e.name == (prefs.getString(_kMode) ?? ''),
        orElse: () => defaults.mode,
      ),
      autoCheckOnResume:
          prefs.getBool(_kAutoOnResume) ?? defaults.autoCheckOnResume,
      simpleMode: prefs.getBool(_kSimpleMode) ?? defaults.simpleMode,
      smartAutoServer: prefs.getBool(_kSmartServer) ?? defaults.smartAutoServer,
      speedTestSize: SpeedTestSize.values.firstWhere(
        (e) => e.name == (prefs.getString(_kSpeedSize) ?? ''),
        orElse: () => defaults.speedTestSize,
      ),
      wifiOnlyMode: prefs.getBool(_kWifiOnly) ?? defaults.wifiOnlyMode,
    );
  }

  Future<void> save(SharedPreferences prefs) async {
    await prefs.setBool(_kAutoMonitor, autoMonitorEnabled);
    await prefs.setInt(_kInterval, refreshIntervalSeconds);
    await prefs.setBool(_kSound, soundEnabled);
    await prefs.setString(_kServerId, serverId);
    await prefs.setString(_kLang, languageCode);
    await prefs.setString(_kMode, mode.name);
    await prefs.setBool(_kAutoOnResume, autoCheckOnResume);
    await prefs.setBool(_kSimpleMode, simpleMode ?? defaults.simpleMode ?? false);
    await prefs.setBool(
        _kSmartServer, smartAutoServer ?? defaults.smartAutoServer ?? true);
    await prefs.setString(_kSpeedSize, speedTestSize.name);
    await prefs.setBool(_kWifiOnly, wifiOnlyMode);
  }

  AppSettings copyWith({
    bool? autoMonitorEnabled,
    int? refreshIntervalSeconds,
    bool? soundEnabled,
    String? serverId,
    String? languageCode,
    DiagnosticMode? mode,
    bool? autoCheckOnResume,
    bool? simpleMode,
    bool? smartAutoServer,
    SpeedTestSize? speedTestSize,
    bool? wifiOnlyMode,
  }) {
    return AppSettings(
      autoMonitorEnabled: autoMonitorEnabled ?? this.autoMonitorEnabled,
      refreshIntervalSeconds:
          refreshIntervalSeconds ?? this.refreshIntervalSeconds,
      soundEnabled: soundEnabled ?? this.soundEnabled,
      serverId: serverId ?? this.serverId,
      languageCode: languageCode ?? this.languageCode,
      mode: mode ?? this.mode,
      autoCheckOnResume: autoCheckOnResume ?? this.autoCheckOnResume,
      simpleMode: simpleMode ?? this.simpleMode ?? defaults.simpleMode,
      smartAutoServer:
          smartAutoServer ?? this.smartAutoServer ?? defaults.smartAutoServer,
      speedTestSize: speedTestSize ?? this.speedTestSize,
      wifiOnlyMode: wifiOnlyMode ?? this.wifiOnlyMode,
    );
  }
}
