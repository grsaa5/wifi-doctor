import 'dart:async';
import 'dart:math' show min, sin, pi;
import 'dart:ui';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:app_settings/app_settings.dart' as sys_settings;
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:image_gallery_saver_plus/image_gallery_saver_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:quick_actions/quick_actions.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models/check_report.dart';
import 'models/connection_quality.dart';
import 'models/connection_trend.dart';
import 'models/connection_ui_phase.dart';
import 'models/diagnostic_mode.dart';
import 'models/speed_test_size.dart';
import 'services/network_diagnostics_service.dart';
import 'services/test_servers.dart';
import 'services/persistence/app_settings.dart';
import 'services/persistence/check_history_store.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  AnimationController? _shimmerController;
  AnimationController? _ringController;

  final NetworkDiagnosticsService _diagnostics =
      const NetworkDiagnosticsService();

  late final Future<void> _ready;
  SharedPreferences? _prefs;
  CheckHistoryStore? _history;

  AppSettings _settings = AppSettings.defaults;
  ConnectionUiPhase _phase = ConnectionUiPhase.idle;
  CheckReport? _report;
  String _selectedServerId = TestServers.defaultId;
  bool _isArabic = false;
  final FlutterLocalNotificationsPlugin _notifs =
      FlutterLocalNotificationsPlugin();

  StreamSubscription<List<ConnectivityResult>>? _connSub;
  Timer? _autoTimer;
  bool _checkInFlight = false;
  DateTime? _lastCheckLocal;
  final QuickActions _quickActions = const QuickActions();
  int _consecutiveFails = 0;
  int _badPingStreak = 0;
  final GlobalKey _statusCardKey = GlobalKey();
  int _stabilityScore10 = 10;

  String _shortTime(DateTime utc) {
    final local = utc.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  String _pdfStreamingLabel(CheckReport r) {
    final down = r.downloadKbps ?? 0;
    final ping = r.pingMs ?? 9999;
    final jitter = r.jitterMs ?? 9999;
    final loss = r.packetLossPct ?? 100;
    final ok = down >= 2500 && ping <= 180 && jitter <= 120 && loss <= 5;
    final mid = down >= 900 && ping <= 320 && jitter <= 220 && loss <= 12;
    if (ok) return _isArabic ? 'ممتاز' : 'Ready';
    if (mid) return _isArabic ? 'مقبول' : 'Maybe';
    return _isArabic ? 'غير مناسب' : 'Not ready';
  }

  String _pdfGamingLabel(CheckReport r) {
    final ping = (r.pingMs ?? 9999).clamp(0, 9999);
    final jitter = (r.jitterMs ?? 9999).clamp(0, 9999);
    final loss = (r.packetLossPct ?? 100).clamp(0, 100);
    var score = 100;
    score -= (ping / 4).round();
    score -= (jitter / 3).round();
    score -= (loss * 3);
    if (score < 0) score = 0;
    if (score > 100) score = 100;
    final score10 = (score / 10).round().clamp(0, 10);
    if (_isArabic) {
      if (score10 >= 8) return 'ممتاز $score10/10';
      if (score10 >= 6) return 'جيد $score10/10';
      return 'ضعيف $score10/10';
    }
    if (score10 >= 8) return 'Great $score10/10';
    if (score10 >= 6) return 'OK $score10/10';
    return 'Poor $score10/10';
  }


  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ready = _bootstrap();
  }

  Future<void> _bootstrap() async {
    final prefs = await SharedPreferences.getInstance();
    _prefs = prefs;
    _history = CheckHistoryStore(prefs);
    _settings = await AppSettings.load(prefs);
    _selectedServerId = _settings.serverId;
    _isArabic = _settings.languageCode == 'ar';

    final last = await _history!.loadLastReport();
    if (!mounted) return;

    final connectivity = await Connectivity().checkConnectivity();
    final hasLink = _hasPhysicalLink(connectivity);

    setState(() {
      _report = last;
      if (last == null) {
        _phase = ConnectionUiPhase.idle;
      } else if (!hasLink) {
        _phase = ConnectionUiPhase.noInternet;
      } else {
        _phase = NetworkDiagnosticsService.phaseFrom(last);
      }
    });

    _listenConnectivity();
    _restartAutoTimer();

    await _initNotifications();
    await _initQuickActions();
  }

  Future<void> _initQuickActions() async {
    await _quickActions.initialize((type) async {
      if (!mounted) return;
      switch (type) {
        case 'check_now':
          await _runCheck(showChecking: true, playFeedback: true);
          break;
        case 'history':
          await _openHistory();
          break;
      }
    });
    await _quickActions.setShortcutItems(
      <ShortcutItem>[
        ShortcutItem(
          type: 'check_now',
          localizedTitle: _isArabic ? 'فحص الآن' : 'Check now',
          icon: 'launcher_icon',
        ),
        ShortcutItem(
          type: 'history',
          localizedTitle: _isArabic ? 'السجل' : 'History',
          icon: 'launcher_icon',
        ),
      ],
    );
  }

  Future<void> _initNotifications() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings();
    const init = InitializationSettings(android: androidInit, iOS: iosInit);
    await _notifs.initialize(settings: init);
    await _notifs
        .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin>()
        ?.requestPermissions(alert: true, badge: false, sound: true);
  }

  bool _hasPhysicalLink(List<ConnectivityResult> r) {
    if (r.isEmpty) return false;
    return !r.every((e) => e == ConnectivityResult.none);
  }

  void _listenConnectivity() {
    _connSub?.cancel();
    _connSub = Connectivity().onConnectivityChanged.listen((_) {
      if (!mounted || _checkInFlight) return;
      unawaited(
        _runCheck(showChecking: false, playFeedback: true),
      );
    });
  }

  void _restartAutoTimer() {
    _autoTimer?.cancel();
    if (!_settings.autoMonitorEnabled || _prefs == null) return;
    final sec = _settings.refreshIntervalSeconds.clamp(15, 300);
    _autoTimer = Timer.periodic(Duration(seconds: sec), (_) {
      if (!mounted || _checkInFlight) return;
      unawaited(_runCheck(showChecking: false, playFeedback: false));
    });
  }

  void _ensureAnimationControllers() {
    _shimmerController ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3400),
    )..repeat();

    _ringController ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2800),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connSub?.cancel();
    _autoTimer?.cancel();
    _shimmerController?.dispose();
    _ringController?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!_settings.autoCheckOnResume) return;
    if (_checkInFlight) return;
    final now = DateTime.now();
    final last = _lastCheckLocal;
    if (last != null && now.difference(last) < const Duration(seconds: 12)) {
      return;
    }
    unawaited(_runCheck(showChecking: false, playFeedback: false));
  }

  Future<void> _runCheck({
    required bool showChecking,
    required bool playFeedback,
  }) async {
    if (_checkInFlight) return;
    _checkInFlight = true;
    await _ready;
    if (!mounted) {
      _checkInFlight = false;
      return;
    }

    try {
      if (_settings.wifiOnlyMode) {
        final c = await Connectivity().checkConnectivity();
        final onWifi = c.contains(ConnectivityResult.wifi);
        if (!onWifi) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  _isArabic
                      ? 'هذا الوضع يتطلب Wi‑Fi. بدّل إلى Wi‑Fi ثم جرّب.'
                      : 'Wi‑Fi only mode is on. Switch to Wi‑Fi then retry.',
                ),
                duration: const Duration(seconds: 2),
              ),
            );
          }
          return;
        }
      }

      if (showChecking) {
        if (playFeedback) {
          await HapticFeedback.lightImpact();
        }
        setState(() => _phase = ConnectionUiPhase.checking);
        _ensureAnimationControllers();
        _ringController!.repeat();
      }

      final prevPhase = _phase;
      final report = await _diagnostics.runDiagnostic(
        previous: _report,
        server: TestServers.byId(_selectedServerId),
        mode: _settings.mode,
        speedSize: _settings.speedTestSize,
      );
      if (_history != null) {
        await _history!.append(report);
      }
      int? newStability;
      if (_history != null) {
        final recent = await _history!.loadHistory();
        final jitterHint = NetworkDiagnosticsService.stabilityJitterHint(recent);
        // Map "jitter in ms between checks" to a friendly 0-10.
        var s = 10 - (jitterHint / 18).round();
        if (s < 0) s = 0;
        if (s > 10) s = 10;
        newStability = s;
      }

      if (!mounted) return;

      if (showChecking) {
        _ringController!.stop();
        _ringController!.reset();
      }

      setState(() {
        _report = report;
        _phase = NetworkDiagnosticsService.phaseFrom(report);
        _lastCheckLocal = DateTime.now();
        if (newStability != null) _stabilityScore10 = newStability;
      });

      final isFail = !(report.internetReachable && report.hasLocalNetwork);
      if (isFail) {
        _consecutiveFails++;
      } else {
        _consecutiveFails = 0;
      }

      final ping = report.pingMs ?? 9999;
      final badPing = report.internetReachable && ping >= 280;
      if (badPing) {
        _badPingStreak++;
      } else {
        _badPingStreak = 0;
      }

      if ((_settings.smartAutoServer ?? true) &&
          _badPingStreak >= 3 &&
          _phase != ConnectionUiPhase.checking &&
          _prefs != null) {
        _badPingStreak = 0;
        await _autoChooseBestServer();
      }

      if (_settings.autoMonitorEnabled && !showChecking) {
        await _maybeNotify(prevPhase, _phase, report);
      }

      if (playFeedback) {
        await _feedbackForResult(report);
      }
    } finally {
      _checkInFlight = false;
    }
  }

  Future<void> _maybeNotify(
    ConnectionUiPhase from,
    ConnectionUiPhase to,
    CheckReport report,
  ) async {
    if (from == to) return;
    if (to == ConnectionUiPhase.connected) {
      if (from == ConnectionUiPhase.noInternet ||
          from == ConnectionUiPhase.weakConnection) {
        final title = _isArabic ? 'رجع الإنترنت ✅' : 'Internet is back ✅';
        final body = _isArabic
            ? 'الاتصال رجع للعمل.'
            : 'Your connection is working again.';

        const android = AndroidNotificationDetails(
          'wifi_doctor',
          'WiFi Doctor',
          channelDescription: 'Connection alerts',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
        );
        const ios = DarwinNotificationDetails();
        const details = NotificationDetails(android: android, iOS: ios);

        await _notifs.show(
          id: 2,
          title: title,
          body: body,
          notificationDetails: details,
        );
      }
      return;
    }

    final title = to == ConnectionUiPhase.noInternet
        ? (_isArabic ? 'انقطاع الإنترنت' : 'Internet lost')
        : (_isArabic ? 'اتصال ضعيف' : 'Weak connection');
    final body = _isArabic
        ? 'افتح التطبيق لمعرفة السبب والحلول.'
        : 'Open WiFi Doctor for details and fixes.';

    const android = AndroidNotificationDetails(
      'wifi_doctor',
      'WiFi Doctor',
      channelDescription: 'Connection alerts',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
    );
    const ios = DarwinNotificationDetails();
    const details = NotificationDetails(android: android, iOS: ios);

    await _notifs.show(
      id: 1,
      title: title,
      body: body,
      notificationDetails: details,
    );
  }

  Future<void> _autoChooseBestServer() async {
    await _ready;
    if (!mounted || _prefs == null) return;
    setState(() => _phase = ConnectionUiPhase.checking);
    _ensureAnimationControllers();
    _ringController!.repeat();

    final mode = DiagnosticMode.quick;
    int best = 1 << 30;
    String bestId = _selectedServerId;
    for (final s in TestServers.all) {
      final ms = await _diagnostics.pingOnly(s, mode: mode);
      if (ms != null && ms < best) {
        best = ms;
        bestId = s.id;
      }
    }

    if (!mounted) return;
    _ringController!.stop();
    _ringController!.reset();
    setState(() {
      _selectedServerId = bestId;
      _settings = _settings.copyWith(serverId: bestId);
      _phase = _report == null
          ? ConnectionUiPhase.idle
          : NetworkDiagnosticsService.phaseFrom(_report!);
    });
    await _settings.save(_prefs!);
  }

  Future<void> _feedbackForResult(CheckReport report) async {
    final weak = report.quality == ConnectionQuality.weak;
    final ok = report.internetReachable && !weak;

    if (ok) {
      await HapticFeedback.mediumImpact();
      if (_settings.soundEnabled) {
        SystemSound.play(SystemSoundType.click);
      }
    } else {
      await HapticFeedback.heavyImpact();
      if (_settings.soundEnabled) {
        SystemSound.play(SystemSoundType.alert);
      }
    }
  }

  Future<void> _onCheckPressed() async {
    if (_phase == ConnectionUiPhase.checking) return;
    await _runCheck(showChecking: true, playFeedback: true);
  }

  Future<void> _chooseServer() async {
    await _ready;
    if (!mounted || _prefs == null) return;

    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: false,
      builder: (context) {
        var region = 'All';
        final regions = <String>{
          'All',
          ...TestServers.all.map((e) => e.region),
        }.toList();

        return StatefulBuilder(
          builder: (context, setLocal) {
            final list = region == 'All'
                ? TestServers.all
                : TestServers.all.where((s) => s.region == region).toList();
            final maxHeight = MediaQuery.sizeOf(context).height * 0.6;

            return ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F1F72).withOpacity(0.78),
                    borderRadius:
                        const BorderRadius.vertical(top: Radius.circular(22)),
                    border: Border.all(color: Colors.white.withOpacity(0.15)),
                  ),
                  child: SafeArea(
                    top: false,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: maxHeight),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(height: 10),
                          Container(
                            width: 44,
                            height: 5,
                            decoration: BoxDecoration(
                              color: Colors.white.withOpacity(0.28),
                              borderRadius: BorderRadius.circular(999),
                            ),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            _isArabic ? 'اختر السيرفر' : 'Choose server',
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                              fontSize: 16,
                            ),
                          ),
                          const SizedBox(height: 8),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            padding:
                                const EdgeInsets.symmetric(horizontal: 14),
                            child: Row(
                              children: regions.map((r) {
                                final selected = r == region;
                                return Padding(
                                  padding: const EdgeInsets.only(right: 8),
                                  child: ChoiceChip(
                                    selected: selected,
                                    label: Text(r),
                                    onSelected: (_) =>
                                        setLocal(() => region = r),
                                  ),
                                );
                              }).toList(),
                            ),
                          ),
                          ListTile(
                            title: Text(
                              _isArabic
                                  ? 'اختيار تلقائي (أفضل Ping)'
                                  : 'Auto choose (best Ping)',
                              style: const TextStyle(color: Colors.white),
                            ),
                            subtitle: Text(
                              _isArabic
                                  ? 'يختار أسرع سيرفر تلقائيًا'
                                  : 'Picks the fastest server automatically',
                              style: TextStyle(
                                color: Colors.white.withOpacity(0.6),
                                fontSize: 12,
                              ),
                            ),
                            trailing: const Icon(Icons.auto_awesome,
                                color: Colors.white),
                            onTap: () async {
                              Navigator.pop(context);
                              await _autoChooseBestServer();
                            },
                          ),
                          const SizedBox(height: 4),
                          Expanded(
                            child: ListView.builder(
                              padding:
                                  const EdgeInsets.only(left: 0, right: 0),
                              itemCount: list.length,
                              itemBuilder: (context, index) {
                                final s = list[index];
                                final selected = s.id == _selectedServerId;
                                return ListTile(
                                  title: Text(
                                    s.name,
                                    style:
                                        const TextStyle(color: Colors.white),
                                  ),
                                  subtitle: Text(
                                    s.probeUrl.replaceAll('https://', ''),
                                    style: TextStyle(
                                      color: Colors.white.withOpacity(0.6),
                                      fontSize: 12,
                                    ),
                                  ),
                                  trailing: selected
                                      ? const Icon(Icons.check,
                                          color: Colors.white)
                                      : null,
                                  onTap: () =>
                                      Navigator.pop(context, s.id),
                                );
                              },
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );

    if (chosen == null || !mounted) return;
    setState(() {
      _selectedServerId = chosen;
      _settings = _settings.copyWith(serverId: chosen);
    });
    await _settings.save(_prefs!);
  }

  Widget _buildServerButton() {
    final name = TestServers.byId(_selectedServerId).name;
    return TextButton.icon(
      onPressed: _phase == ConnectionUiPhase.checking ? null : _chooseServer,
      style: TextButton.styleFrom(
        foregroundColor: Colors.white.withOpacity(0.86),
        backgroundColor: Colors.white.withOpacity(0.06),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(Icons.dns_rounded, size: 16, color: Colors.white.withOpacity(0.8)),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_isArabic ? 'السيرفر: $name' : 'Server: $name'),
          const SizedBox(width: 6),
          Icon(Icons.keyboard_arrow_down_rounded,
              size: 18, color: Colors.white.withOpacity(0.7)),
        ],
      ),
    );
  }

  Widget _metricChip({required IconData icon, required String text}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.06),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withOpacity(0.12)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white.withOpacity(0.8)),
          const SizedBox(width: 6),
          Text(
            text,
            style: TextStyle(color: Colors.white.withOpacity(0.9), fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildMetricsRow() {
    final r = _report;
    if (r == null) return const SizedBox.shrink();

    final ping = r.pingMs == null ? '—' : '${r.pingMs} ms';
    final jitter = r.jitterMs == null ? null : '${r.jitterMs} ms';
    final loss = r.packetLossPct == null ? null : '${r.packetLossPct}%';
    final down = r.downloadKbps == null ? '—' : _fmtMbps(r.downloadKbps!);
    final up = r.uploadKbps == null ? '—' : _fmtMbps(r.uploadKbps!);
    // NOTE: After hot-reload across model shape changes, old instances loaded
    // in memory can throw when reading new non-nullable fields. Be defensive.
    String server;
    try {
      final name = r.serverName;
      server = name.isEmpty ? '—' : name;
    } catch (_) {
      server = TestServers.byId(_selectedServerId).name;
    }

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          _metricChip(
              icon: Icons.speed_rounded,
              text: 'Ping $ping'),
          if (jitter != null)
            _metricChip(
              icon: Icons.timeline_rounded,
              text: _isArabic ? 'Jitter $jitter' : 'Jitter $jitter',
            ),
          if (loss != null)
            _metricChip(
              icon: Icons.wifi_tethering_error_rounded,
              text: _isArabic ? 'Loss $loss' : 'Loss $loss',
            ),
          _metricChip(
              icon: Icons.download_rounded,
              text: _isArabic ? 'تحميل $down' : 'Down $down'),
          _metricChip(
              icon: Icons.upload_rounded,
              text: _isArabic ? 'رفع $up' : 'Up $up'),
          _metricChip(icon: Icons.dns_rounded, text: server),
        ],
      ),
    );
  }

  static String _fmtMbps(double kbps) {
    final mbps = kbps / 1000.0;
    if (mbps >= 10) return '${mbps.toStringAsFixed(0)} Mbps';
    return '${mbps.toStringAsFixed(1)} Mbps';
  }

  TextStyle _headlineStyleForPhase() {
    const base = TextStyle(
      fontSize: 20,
      height: 1.25,
      fontWeight: FontWeight.w600,
    );
    switch (_phase) {
      case ConnectionUiPhase.connected:
        return base.copyWith(
          color: const Color(0xFF7CFF9A),
          shadows: [
            Shadow(
              color: const Color(0xFF22C55E).withOpacity(0.85),
              blurRadius: 16,
            ),
            Shadow(
              color: const Color(0xFF22C55E).withOpacity(0.45),
              blurRadius: 28,
            ),
          ],
        );
      case ConnectionUiPhase.noInternet:
        return base.copyWith(
          color: const Color(0xFFFF8A8A),
          shadows: [
            Shadow(
              color: const Color(0xFFEF4444).withOpacity(0.85),
              blurRadius: 16,
            ),
            Shadow(
              color: const Color(0xFFEF4444).withOpacity(0.45),
              blurRadius: 28,
            ),
          ],
        );
      case ConnectionUiPhase.weakConnection:
        return base.copyWith(
          color: const Color(0xFFFFD080),
          shadows: [
            Shadow(
              color: const Color(0xFFF59E0B).withOpacity(0.85),
              blurRadius: 16,
            ),
            Shadow(
              color: const Color(0xFFF59E0B).withOpacity(0.45),
              blurRadius: 28,
            ),
          ],
        );
      default:
        return base.copyWith(color: Colors.white, fontWeight: FontWeight.w500);
    }
  }

  Widget _buildStatusGlassCard(BuildContext context) {
    final lines = _StatusComposer(
      phase: _phase,
      report: _report,
      isArabic: _isArabic,
    ).buildLines();
    final extraRouterTip = (_consecutiveFails >= 3 && _phase == ConnectionUiPhase.noInternet)
        ? (_isArabic
            ? 'ملاحظة: تكرر الفشل 3 مرات—جرّب إعادة تشغيل الراوتر.'
            : 'Note: failed 3 times — try restarting your router.')
        : null;

    const detailStyle = TextStyle(
      fontSize: 15,
      height: 1.5,
      color: Color(0xFFE8ECFF),
      fontWeight: FontWeight.w400,
    );
    const tipStyle = TextStyle(
      fontSize: 13,
      height: 1.45,
      color: Color(0xFFD8DEF5),
      fontWeight: FontWeight.w400,
    );

    final maxW = min(390.0, MediaQuery.sizeOf(context).width - 40);

    return GestureDetector(
      onLongPress: _openShareSheet,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Align(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxW),
            child: RepaintBoundary(
              key: _statusCardKey,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.1),
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: Colors.white.withOpacity(0.22),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          lines.headline,
                          textAlign: TextAlign.center,
                          style: _headlineStyleForPhase(),
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.center,
                          child: TextButton.icon(
                            onPressed: _openWhy,
                            icon: Icon(
                              Icons.help_outline_rounded,
                              size: 18,
                              color: Colors.white.withOpacity(0.85),
                            ),
                            label: Text(
                              _isArabic ? 'ليش؟' : 'Why?',
                              style: TextStyle(
                                color: Colors.white.withOpacity(0.9),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              foregroundColor: Colors.white,
                            ),
                          ),
                        ),
                        if (lines.detail != null && lines.detail!.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          Container(
                            height: 1,
                            margin: const EdgeInsets.symmetric(horizontal: 4),
                            color: Colors.white.withOpacity(0.14),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            lines.detail!,
                            textAlign: TextAlign.center,
                            style: detailStyle,
                          ),
                        ],
                        if (!(_settings.simpleMode ?? false) &&
                            _report != null &&
                            _phase != ConnectionUiPhase.checking) ...[
                          const SizedBox(height: 10),
                          Text(
                            _isArabic
                                ? 'ثبات الاتصال: $_stabilityScore10/10'
                                : 'Stability: $_stabilityScore10/10',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.white.withOpacity(0.75),
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.2,
                            ),
                          ),
                        ],
                        if (!(_settings.simpleMode ?? false)) _buildMetricsRow(),
                        if ((lines.tip != null && lines.tip!.isNotEmpty) ||
                            (extraRouterTip != null &&
                                extraRouterTip.isNotEmpty)) ...[
                          const SizedBox(height: 16),
                          Container(
                            padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                            decoration: BoxDecoration(
                              color: Colors.white.withOpacity(0.06),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: Colors.white.withOpacity(0.12),
                              ),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 1, right: 10),
                                  child: Icon(
                                    Icons.tips_and_updates_rounded,
                                    size: 20,
                                    color: Colors.white.withOpacity(0.75),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    [
                                      if (lines.tip != null &&
                                          lines.tip!.isNotEmpty)
                                        lines.tip!,
                                      if (extraRouterTip != null &&
                                          extraRouterTip.isNotEmpty)
                                        extraRouterTip,
                                    ].join('\n'),
                                    style: tipStyle,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openWhy() async {
    await _ready;
    if (!mounted) return;
    final r = _report;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return _GlassSheet(
          title: _isArabic ? 'ليش هذا التقييم؟' : 'Why this result?',
          child: _WhyView(
            isArabic: _isArabic,
            phase: _phase,
            report: r,
            stability10: _stabilityScore10,
            onTestSite: (name) async {
              final res = await _diagnostics.checkSites(names: [name]);
              final ok = res[name] == true;
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    _isArabic
                        ? (ok ? 'الموقع يفتح: $name' : 'الموقع لا يفتح: $name')
                        : (ok ? 'Site OK: $name' : 'Site blocked: $name'),
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _openShareSheet() async {
    await _ready;
    if (!mounted) return;
    final r = _report;
    if (r == null) return;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return _GlassSheet(
          title: _isArabic ? 'مشاركة/حفظ' : 'Share / Save',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ListTile(
                leading: const Icon(Icons.share_rounded, color: Colors.white),
                title: Text(_isArabic ? 'مشاركة مختصرة' : 'Share short'),
                subtitle: Text(
                  _isArabic ? 'سطرين مختصرين' : '2-line summary',
                  style: TextStyle(color: Colors.white.withOpacity(0.65)),
                ),
                onTap: () async {
                  Navigator.pop(context);
                  await SharePlus.instance.share(
                    ShareParams(text: _formatShareText(r, short: true)),
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.article_rounded, color: Colors.white),
                title: Text(_isArabic ? 'مشاركة مفصلة' : 'Share detailed'),
                subtitle: Text(
                  _isArabic ? 'تقرير كامل' : 'Full report',
                  style: TextStyle(color: Colors.white.withOpacity(0.65)),
                ),
                onTap: () async {
                  Navigator.pop(context);
                  await SharePlus.instance.share(
                    ShareParams(text: _formatShareText(r, short: false)),
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.image_rounded, color: Colors.white),
                title: Text(_isArabic ? 'حفظ كصورة' : 'Save as image'),
                subtitle: Text(
                  _isArabic ? 'يحفظ البطاقة في الألبوم' : 'Saves the card to Photos',
                  style: TextStyle(color: Colors.white.withOpacity(0.65)),
                ),
                onTap: () async {
                  Navigator.pop(context);
                  await _saveStatusCardImage();
                },
              ),
              ListTile(
                leading: const Icon(Icons.picture_as_pdf_rounded,
                    color: Colors.white),
                title: Text(_isArabic ? 'تصدير كـ PDF' : 'Export as PDF'),
                subtitle: Text(
                  _isArabic
                      ? 'تقرير بتصميم منسّق (صفحة واحدة)'
                      : 'One-page styled report',
                  style: TextStyle(color: Colors.white.withOpacity(0.65)),
                ),
                onTap: () async {
                  Navigator.pop(context);
                  await _exportPdfReport(r);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  String _formatShareText(CheckReport r, {required bool short}) {
    final ping = r.pingMs == null ? '—' : '${r.pingMs} ms';
    final jitter = r.jitterMs == null ? '—' : '${r.jitterMs} ms';
    final loss = r.packetLossPct == null ? '—' : '${r.packetLossPct}%';
    final down = r.downloadKbps == null ? '—' : _fmtMbps(r.downloadKbps!);
    final up = r.uploadKbps == null ? '—' : _fmtMbps(r.uploadKbps!);
    if (short) {
      return [
        'WiFi Doctor • ${r.connectionLabel} • ${r.serverName}',
        'Ping $ping • Jitter $jitter • Loss $loss • Down $down',
      ].join('\n');
    }
    final timeLine = _shortTime(r.at);
    if (_isArabic) {
      return [
        'تقرير اتصال — WiFi Doctor',
        'التاريخ/الوقت: $timeLine',
        '',
        'الشبكة: ${r.connectionLabel}',
        'السيرفر المختبر: ${r.serverName}',
        '',
        'الزمن (Ping): $ping',
        'الاهتزاز (Jitter): $jitter',
        'فقدان الحزم (Loss): $loss',
        'التحميل (Down): $down',
        'الرفع (Up): $up',
        '',
        'حالة الإنترنت: ${r.internetReachable ? 'يعمل' : 'لا يعمل'}',
        if (!r.dnsOk)
          'ملاحظة DNS: قد تكون هناك مشكلة في مزود الـ DNS أو حظره.',
        if (r.captivePortalSuspected)
          'ملاحظة: الشبكة تبدو كشبكة عامة تحتاج تسجيل دخول (Captive Portal).',
        if (r.vpnActive)
          'ملاحظة VPN: يوجد VPN فعّال وقد يؤثر على الاتصال.',
      ].join('\n');
    }

    return [
      'Connection Report — WiFi Doctor',
      'Date/Time: $timeLine',
      '',
      'Network: ${r.connectionLabel}',
      'Test server: ${r.serverName}',
      '',
      'Ping: $ping',
      'Jitter: $jitter',
      'Loss: $loss',
      'Download: $down',
      'Upload: $up',
      '',
      'Internet: ${r.internetReachable ? 'OK' : 'Not reachable'}',
      if (!r.dnsOk)
        'DNS note: resolver appears blocked or failing.',
      if (r.captivePortalSuspected)
        'Note: this looks like a captive-portal / sign-in Wi‑Fi.',
      if (r.vpnActive)
        'VPN note: an active VPN may be affecting connectivity.',
    ].join('\n');
  }

  Future<void> _saveStatusCardImage() async {
    try {
      final boundary =
          _statusCardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;
      final img = await boundary.toImage(pixelRatio: 3.0);
      final bytes = await img.toByteData(format: ImageByteFormat.png);
      final png = bytes?.buffer.asUint8List();
      if (png == null) return;

      final perm = await Permission.photos.request();
      if (!perm.isGranted) {
        if (!mounted) return;
        final msg = _isArabic
            ? 'لا يمكن الحفظ بدون إذن الوصول للصور. فعّل الإذن من الإعدادات.'
            : 'Cannot save without Photos permission. Enable it in Settings.';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
        if (perm.isPermanentlyDenied) {
          // افتح إعدادات التطبيق مباشرة ليسهل على المستخدم
          unawaited(
            sys_settings.AppSettings.openAppSettings(
              type: sys_settings.AppSettingsType.settings,
            ),
          );
        }
        return;
      }

      final res = await ImageGallerySaverPlus.saveImage(
        png,
        quality: 100,
        name: 'wifi_doctor_${DateTime.now().millisecondsSinceEpoch}',
      );

      final ok = (res['isSuccess'] == true) || (res['success'] == true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? (_isArabic ? 'تم حفظ الصورة ✅' : 'Saved to Photos ✅')
                : (_isArabic ? 'فشل حفظ الصورة' : 'Failed to save image'),
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _isArabic ? 'تعذّر حفظ الصورة.' : 'Couldn’t save image.',
          ),
        ),
      );
    }
  }

  Future<void> _exportPdfReport(CheckReport r) async {
    try {
      final doc = pw.Document();
      final isAr = _isArabic;
      final timeLine = _shortTime(r.at);
      final ping = r.pingMs == null ? '—' : '${r.pingMs} ms';
      final jitter = r.jitterMs == null ? '—' : '${r.jitterMs} ms';
      final loss = r.packetLossPct == null ? '—' : '${r.packetLossPct}%';
      final down =
          r.downloadKbps == null ? '—' : _fmtMbps(r.downloadKbps!).split(' ').first;
      final up =
          r.uploadKbps == null ? '—' : _fmtMbps(r.uploadKbps!).split(' ').first;
      final streaming = _pdfStreamingLabel(r);
      final gaming = _pdfGamingLabel(r);
      final stability = _stabilityScore10;

      pw.Widget chip(String label, String value) {
        return pw.Container(
          padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: pw.BoxDecoration(
            color: const PdfColor.fromInt(0x14FFFFFF),
            borderRadius: pw.BorderRadius.circular(12),
            border: pw.Border.all(color: const PdfColor.fromInt(0x40FFFFFF)),
          ),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text(
                label,
                style: pw.TextStyle(
                  fontSize: 8,
                  color: PdfColors.grey500,
                ),
              ),
              pw.SizedBox(height: 2),
              pw.Text(
                value,
                style: pw.TextStyle(
                  fontSize: 11,
                  fontWeight: pw.FontWeight.bold,
                  color: PdfColors.white,
                ),
              ),
            ],
          ),
        );
      }

      final latinFont = pw.Font.ttf(
        await rootBundle.load('assets/fonts/NotoSans-Regular.ttf'),
      );
      final arabicFont = pw.Font.ttf(
        await rootBundle.load('assets/fonts/NotoSansArabic-Regular.ttf'),
      );

      doc.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.a4,
          theme: pw.ThemeData.withFont(
            base: latinFont,
            bold: latinFont,
            italic: latinFont,
            boldItalic: latinFont,
            fontFallback: [arabicFont],
          ),
          build: (context) {
            final page = pw.Container(
              decoration: const pw.BoxDecoration(
                gradient: pw.LinearGradient(
                  colors: [
                    PdfColor.fromInt(0xFF0F1F72),
                    PdfColor.fromInt(0xFF3B4CF6),
                  ],
                  begin: pw.Alignment.topCenter,
                  end: pw.Alignment.bottomCenter,
                ),
              ),
              padding: const pw.EdgeInsets.all(24),
              child: pw.Stack(
                children: [
                  // Fixed title at the very top (in the empty area)
                  pw.Positioned(
                    top: 6,
                    left: 0,
                    right: 0,
                    child: pw.Column(
                      crossAxisAlignment: pw.CrossAxisAlignment.center,
                      children: [
                        pw.Text(
                          'WIFI DOCTOR',
                          style: pw.TextStyle(
                            fontSize: 26,
                            fontWeight: pw.FontWeight.bold,
                            color: PdfColors.blue900,
                            letterSpacing: 2,
                          ),
                        ),
                        pw.SizedBox(height: 2),
                        pw.Text(
                          isAr ? 'تقرير اتصال' : 'Connection report',
                          style: pw.TextStyle(
                            fontSize: 10,
                            color: PdfColors.grey300,
                          ),
                        ),
                        pw.SizedBox(height: 2),
                        pw.Text(
                          timeLine,
                          style: pw.TextStyle(
                            fontSize: 9,
                            color: PdfColors.grey200,
                          ),
                        ),
                      ],
                    ),
                  ),

                  // Main content (pushed down to keep spacing)
                  pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.stretch,
                    children: [
                      pw.SizedBox(height: 78),

                      // Summary card
                      pw.Container(
                        padding: const pw.EdgeInsets.all(14),
                        decoration: pw.BoxDecoration(
                          color: PdfColors.white,
                          borderRadius: pw.BorderRadius.circular(18),
                          border: pw.Border.all(
                            color: const PdfColor.fromInt(0x22000000),
                          ),
                        ),
                        child: pw.Column(
                          crossAxisAlignment: pw.CrossAxisAlignment.start,
                          children: [
                            pw.Text(
                              isAr ? 'الملخص' : 'Summary',
                              style: pw.TextStyle(
                                fontSize: 12,
                                fontWeight: pw.FontWeight.bold,
                                color: PdfColors.blue900,
                              ),
                            ),
                            pw.SizedBox(height: 6),
                            pw.Text(
                              (isAr ? 'الشبكة: ' : 'Network: ') +
                                  r.connectionLabel,
                              style: pw.TextStyle(
                                fontSize: 10,
                                color: PdfColors.blueGrey800,
                              ),
                            ),
                            pw.Text(
                              (isAr ? 'السيرفر: ' : 'Server: ') + r.serverName,
                              style: pw.TextStyle(
                                fontSize: 10,
                                color: PdfColors.blueGrey800,
                              ),
                            ),
                            pw.SizedBox(height: 4),
                            pw.Container(
                              padding: const pw.EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: pw.BoxDecoration(
                                color: r.internetReachable
                                    ? const PdfColor.fromInt(0xFFE6F9EE)
                                    : const PdfColor.fromInt(0xFFFDE4E4),
                                borderRadius: pw.BorderRadius.circular(999),
                              ),
                              child: pw.Text(
                                (isAr ? 'حالة الإنترنت: ' : 'Internet: ') +
                                    (r.internetReachable
                                        ? (isAr ? 'يعمل' : 'OK')
                                        : (isAr ? 'لا يعمل' : 'Not reachable')),
                                style: pw.TextStyle(
                                  fontSize: 10,
                                  fontWeight: pw.FontWeight.bold,
                                  color: r.internetReachable
                                      ? PdfColors.green900
                                      : PdfColors.red900,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),

                      pw.SizedBox(height: 16),

                      // Metrics row
                      pw.Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          chip(isAr ? 'Ping' : 'Ping', ping),
                          chip('Jitter', jitter),
                          chip('Loss', loss),
                          chip(isAr ? 'تحمـيل (Mbps)' : 'Down (Mbps)', down),
                          chip(isAr ? 'رفع (Mbps)' : 'Up (Mbps)', up),
                        ],
                      ),

                      pw.SizedBox(height: 18),

                      // Quality section
                      pw.Container(
                        padding: const pw.EdgeInsets.all(12),
                        decoration: pw.BoxDecoration(
                          color: PdfColors.white,
                          borderRadius: pw.BorderRadius.circular(14),
                          border: pw.Border.all(
                            color: const PdfColor.fromInt(0x22000000),
                          ),
                        ),
                        child: pw.Column(
                          crossAxisAlignment: pw.CrossAxisAlignment.start,
                          children: [
                            pw.Text(
                              isAr ? 'جودة الاتصال' : 'Quality',
                              style: pw.TextStyle(
                                fontSize: 11,
                                fontWeight: pw.FontWeight.bold,
                                color: PdfColors.blue900,
                              ),
                            ),
                            pw.SizedBox(height: 4),
                            pw.Text(
                              (isAr ? 'البث: ' : 'Streaming: ') + streaming,
                              style: pw.TextStyle(
                                fontSize: 10,
                                color: PdfColors.blueGrey800,
                              ),
                            ),
                            pw.Text(
                              (isAr ? 'الألعاب: ' : 'Gaming: ') + gaming,
                              style: pw.TextStyle(
                                fontSize: 10,
                                color: PdfColors.blueGrey800,
                              ),
                            ),
                            pw.Text(
                              '${isAr ? 'الثبات: ' : 'Stability: '}$stability/10',
                              style: pw.TextStyle(
                                fontSize: 10,
                                color: PdfColors.blueGrey800,
                              ),
                            ),
                          ],
                        ),
                      ),

                      pw.SizedBox(height: 18),

                      // Notes
                      pw.Text(
                        isAr ? 'ملاحظات' : 'Notes',
                        style: pw.TextStyle(
                          fontSize: 12,
                          fontWeight: pw.FontWeight.bold,
                          color: PdfColors.white,
                        ),
                      ),
                      pw.SizedBox(height: 6),
                      pw.Bullet(
                        text: isAr
                            ? 'تم إنشاء هذا التقرير باستخدام تطبيق WiFi Doctor لقياس جودة الاتصال.'
                            : 'This report was generated by the WiFi Doctor app.',
                        style: pw.TextStyle(
                          fontSize: 10,
                          color: PdfColors.blueGrey100,
                        ),
                      ),
                      if (!r.dnsOk)
                        pw.Bullet(
                          text: isAr
                              ? 'يبدو أن هناك مشكلة في DNS — قد لا تفتح بعض المواقع.'
                              : 'DNS appears to be failing or blocked — some sites may not load.',
                          style: pw.TextStyle(
                            fontSize: 10,
                            color: PdfColors.blueGrey100,
                          ),
                        ),
                      if (r.captivePortalSuspected)
                        pw.Bullet(
                          text: isAr
                              ? 'الشبكة تبدو كشبكة عامة تحتاج تسجيل دخول (Captive Portal).'
                              : 'This looks like a captive-portal Wi‑Fi that requires sign‑in.',
                          style: pw.TextStyle(
                            fontSize: 10,
                            color: PdfColors.blueGrey100,
                          ),
                        ),
                      if (r.vpnActive)
                        pw.Bullet(
                          text: isAr
                              ? 'يوجد VPN فعّال وقد يؤثر على النتائج.'
                              : 'A VPN is active and may affect results.',
                          style: pw.TextStyle(
                            fontSize: 10,
                            color: PdfColors.blueGrey100,
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            );

            return isAr
                ? pw.Directionality(
                    textDirection: pw.TextDirection.rtl,
                    child: page,
                  )
                : page;
          },
        ),
      );

      final bytes = await doc.save();
      await Printing.sharePdf(
        bytes: bytes,
        filename: 'wifi_doctor_report.pdf',
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_isArabic
              ? 'تعذّر إنشاء ملف PDF.'
              : 'Couldn’t generate PDF file.'),
        ),
      );
    }
  }

  Future<void> _openSettings() async {
    await _ready;
    if (_prefs == null || !mounted) return;

    var draft = _settings;
    final intervals = [15, 30, 60, 120];

    await showDialog<void>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            return AlertDialog(
              title: Text(_isArabic ? 'WiFi Doctor — الإعدادات' : 'WiFi Doctor — options'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SwitchListTile(
                      title: Text(_isArabic ? 'تحديث تلقائي' : 'Auto refresh'),
                      value: draft.autoMonitorEnabled,
                      onChanged: (v) => setLocal(() {
                        draft = draft.copyWith(autoMonitorEnabled: v);
                      }),
                    ),
                    SwitchListTile(
                      title: Text(
                        _isArabic ? 'فحص تلقائي عند فتح التطبيق' : 'Auto check on open',
                      ),
                      value: draft.autoCheckOnResume,
                      onChanged: (v) => setLocal(() {
                        draft = draft.copyWith(autoCheckOnResume: v);
                      }),
                    ),
                    SwitchListTile(
                      title: Text(_isArabic ? 'وضع بسيط (إخفاء الأرقام)' : 'Simple mode (hide numbers)'),
                      value: draft.simpleMode ?? false,
                      onChanged: (v) => setLocal(() {
                        draft = draft.copyWith(simpleMode: v);
                      }),
                    ),
                    SwitchListTile(
                      title: Text(_isArabic ? 'Smart Auto‑Server' : 'Smart Auto‑Server'),
                      subtitle: Text(
                        _isArabic
                            ? 'يبدّل السيرفر تلقائياً إذا الـPing سيء'
                            : 'Auto switches server when ping is bad',
                      ),
                      value: draft.smartAutoServer ?? true,
                      onChanged: (v) => setLocal(() {
                        draft = draft.copyWith(smartAutoServer: v);
                      }),
                    ),
                    ListTile(
                      title: Text(_isArabic ? 'مدة التحديث' : 'Refresh interval'),
                      subtitle: Text('${draft.refreshIntervalSeconds}s'),
                      trailing: DropdownButton<int>(
                        value: intervals.contains(draft.refreshIntervalSeconds)
                            ? draft.refreshIntervalSeconds
                            : 30,
                        items: intervals
                            .map(
                              (e) => DropdownMenuItem(
                                value: e,
                                child: Text('${e}s'),
                              ),
                            )
                            .toList(),
                        onChanged: (v) {
                          if (v == null) return;
                          setLocal(() {
                            draft = draft.copyWith(refreshIntervalSeconds: v);
                          });
                        },
                      ),
                    ),
                    SwitchListTile(
                      title: Text(_isArabic ? 'الأصوات' : 'Sounds'),
                      value: draft.soundEnabled,
                      onChanged: (v) => setLocal(() {
                        draft = draft.copyWith(soundEnabled: v);
                      }),
                    ),
                    ListTile(
                      title: Text(_isArabic ? 'وضع الاختبار' : 'Test mode'),
                      subtitle: Text(
                        draft.mode == DiagnosticMode.detailed
                            ? (_isArabic ? 'دقيق' : 'Detailed')
                            : (_isArabic ? 'سريع' : 'Quick'),
                      ),
                      trailing: DropdownButton<DiagnosticMode>(
                        value: draft.mode,
                        items: const [
                          DropdownMenuItem(
                            value: DiagnosticMode.quick,
                            child: Text('Quick'),
                          ),
                          DropdownMenuItem(
                            value: DiagnosticMode.detailed,
                            child: Text('Detailed'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v == null) return;
                          setLocal(() {
                            draft = draft.copyWith(mode: v);
                          });
                        },
                      ),
                    ),
                    ListTile(
                      title: Text(_isArabic ? 'حجم اختبار السرعة' : 'Speed test size'),
                      subtitle: Text(
                        draft.speedTestSize == SpeedTestSize.medium
                            ? (_isArabic ? 'متوسط' : 'Medium')
                            : (_isArabic ? 'صغير' : 'Small'),
                      ),
                      trailing: DropdownButton<SpeedTestSize>(
                        value: draft.speedTestSize,
                        items: const [
                          DropdownMenuItem(
                            value: SpeedTestSize.small,
                            child: Text('Small'),
                          ),
                          DropdownMenuItem(
                            value: SpeedTestSize.medium,
                            child: Text('Medium'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v == null) return;
                          setLocal(() {
                            draft = draft.copyWith(speedTestSize: v);
                          });
                        },
                      ),
                    ),
                    SwitchListTile(
                      title: Text(_isArabic ? 'Wi‑Fi فقط' : 'Wi‑Fi only'),
                      subtitle: Text(
                        _isArabic
                            ? 'إذا كنت على الجوال بيطلب منك Wi‑Fi'
                            : 'Requires Wi‑Fi; blocks checks on mobile',
                      ),
                      value: draft.wifiOnlyMode,
                      onChanged: (v) => setLocal(() {
                        draft = draft.copyWith(wifiOnlyMode: v);
                      }),
                    ),
                    const SizedBox(height: 6),
                    const Divider(),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 6, bottom: 6),
                        child: Text(
                          _isArabic ? 'أدوات' : 'Tools',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.start,
                      children: [
                        ActionChip(
                          label: Text(_isArabic ? 'السجل' : 'History'),
                          onPressed: () async {
                            Navigator.pop(context);
                            await _openHistory();
                          },
                        ),
                        ActionChip(
                          label: Text(_isArabic ? 'مباشر' : 'Live'),
                          onPressed: () async {
                            Navigator.pop(context);
                            await _openLiveTest();
                          },
                        ),
                        ActionChip(
                          label: Text(_isArabic ? 'DNS' : 'DNS'),
                          onPressed: () async {
                            Navigator.pop(context);
                            await _openDnsCompare();
                          },
                        ),
                        ActionChip(
                          label: Text(_isArabic ? 'سيرفرات' : 'Servers'),
                          onPressed: () async {
                            Navigator.pop(context);
                            await _openServerMap();
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ListTile(
                      leading: const Icon(Icons.history_rounded),
                      title: Text(_isArabic ? 'السجل والتحليل' : 'History & analytics'),
                      onTap: () async {
                        Navigator.pop(context);
                        await _openHistory();
                      },
                    ),
                    ListTile(
                      leading: const Icon(Icons.map_rounded),
                      title: Text(_isArabic ? 'خريطة السيرفرات (Ping)' : 'Server map (Ping)'),
                      onTap: () async {
                        Navigator.pop(context);
                        await _openServerMap();
                      },
                    ),
                    ListTile(
                      leading: const Icon(Icons.dns_rounded),
                      title: Text(_isArabic ? 'مقارنة DNS' : 'DNS comparison'),
                      onTap: () async {
                        Navigator.pop(context);
                        await _openDnsCompare();
                      },
                    ),
                    ListTile(
                      leading: const Icon(Icons.monitor_heart_rounded),
                      title: Text(_isArabic ? 'اختبار مباشر (Loss/Jitter)' : 'Live test (Loss/Jitter)'),
                      onTap: () async {
                        Navigator.pop(context);
                        await _openLiveTest();
                      },
                    ),
                    ListTile(
                      leading: const Icon(Icons.medical_information_rounded),
                      title: Text(_isArabic ? 'مساعد الحلول' : 'Fix-it wizard'),
                      onTap: () async {
                        Navigator.pop(context);
                        await _openFixWizard();
                      },
                    ),
                    ListTile(
                      leading: const Icon(Icons.router_rounded),
                      title: Text(_isArabic ? 'اختبار المسافة عن الراوتر' : 'Router distance test'),
                      onTap: () async {
                        Navigator.pop(context);
                        await _openDistanceTest();
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(_isArabic ? 'إلغاء' : 'Cancel'),
                ),
                FilledButton(
                  onPressed: () async {
                    await draft.save(_prefs!);
                    if (!context.mounted) return;
                    Navigator.pop(context);
                    setState(() => _settings = draft);
                    _restartAutoTimer();
                  },
                  child: Text(_isArabic ? 'حفظ' : 'Save'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _openHistory() async {
    await _ready;
    if (!mounted || _history == null) return;
    final items = await _history!.loadHistory();
    if (!mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return _GlassSheet(
          title: _isArabic ? 'السجل والتحليل' : 'History & analytics',
          child: _HistoryAnalyticsView(
            isArabic: _isArabic,
            items: items,
          ),
        );
      },
    );
  }

  Future<void> _openServerMap() async {
    await _ready;
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            var loading = true;
            Map<String, int?>? pings;
            var region = 'All';
            final regions = <String>{
              'All',
              ...TestServers.all.map((e) => e.region),
            }.toList();

            Future<void> run() async {
              final out = <String, int?>{};
              for (final s in TestServers.all) {
                out[s.id] = await _diagnostics.pingOnly(
                  s,
                  mode: DiagnosticMode.quick,
                );
              }
              pings = out;
              loading = false;
              if (context.mounted) setLocal(() {});
            }

            if (pings == null) {
              unawaited(run());
            }

            return _GlassSheet(
              title: _isArabic ? 'خريطة السيرفرات' : 'Server map',
              child: loading
                  ? const Padding(
                      padding: EdgeInsets.all(22),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: regions.map((r) {
                              final selected = r == region;
                              return Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: ChoiceChip(
                                  selected: selected,
                                  label: Text(r),
                                  onSelected: (_) => setLocal(() => region = r),
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _isArabic
                              ? 'اختر أسرع سيرفر حسب Ping'
                              : 'Pick the lowest Ping server',
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.8),
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 14),
                        ...((region == 'All'
                                    ? TestServers.all
                                    : TestServers.all
                                        .where((s) => s.region == region)
                                        .toList()))
                                .map((s) {
                          final ms = pings![s.id];
                          final label = ms == null ? '—' : '$ms ms';
                          final isSelected = s.id == _selectedServerId;
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              s.name,
                              style: const TextStyle(color: Colors.white),
                            ),
                            subtitle: Text(
                              label,
                              style: TextStyle(
                                color: Colors.white.withOpacity(0.65),
                              ),
                            ),
                            trailing: isSelected
                                ? const Icon(Icons.check, color: Colors.white)
                                : const Icon(Icons.chevron_right,
                                    color: Colors.white),
                            onTap: () async {
                              if (_prefs == null) return;
                              setState(() {
                                _selectedServerId = s.id;
                                _settings = _settings.copyWith(serverId: s.id);
                              });
                              await _settings.save(_prefs!);
                              if (context.mounted) Navigator.pop(context);
                            },
                          );
                        }),
                      ],
                    ),
            );
          },
        );
      },
    );
  }

  Future<void> _openDnsCompare() async {
    await _ready;
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return FutureBuilder<Map<String, DnsResult>>(
          future: _diagnostics.dnsCompare(),
          builder: (context, snap) {
            final data = snap.data;
            final loading = !snap.hasData;
            return _GlassSheet(
              title: _isArabic ? 'مقارنة DNS' : 'DNS comparison',
              child: loading
                  ? const Padding(
                      padding: EdgeInsets.all(22),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          _isArabic
                              ? 'إذا DNS يفشل غالبًا بعض المواقع ما تفتح.'
                              : 'If DNS fails, many sites won’t load.',
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.75),
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 14),
                        ...data!.entries.map((e) {
                          final v = e.value;
                          final ms = v.ms == null ? '—' : '${v.ms} ms';
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              e.key,
                              style: const TextStyle(color: Colors.white),
                            ),
                            subtitle: Text(
                              ms,
                              style: TextStyle(
                                color: Colors.white.withOpacity(0.65),
                              ),
                            ),
                            trailing: Icon(
                              v.ok ? Icons.check_circle : Icons.cancel,
                              color: v.ok
                                  ? const Color(0xFF7CFF9A)
                                  : const Color(0xFFFF8A8A),
                            ),
                          );
                        }),
                      ],
                    ),
            );
          },
        );
      },
    );
  }

  Future<void> _openLiveTest() async {
    await _ready;
    if (!mounted) return;
    final server = TestServers.byId(_selectedServerId);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            var running = false;
            final samples = <int?>[];

            Future<void> start() async {
              if (running) return;
              running = true;
              samples.clear();
              setLocal(() {});
              for (var i = 0; i < 18; i++) {
                final ms = await _diagnostics.pingOnly(
                  server,
                  mode: DiagnosticMode.quick,
                );
                samples.add(ms);
                if (context.mounted) setLocal(() {});
                await Future<void>.delayed(const Duration(milliseconds: 550));
              }
              running = false;
              if (context.mounted) setLocal(() {});
            }

            final ok = samples.whereType<int>().toList();
            final lossPct =
                samples.isEmpty ? 0 : (((samples.length - ok.length) * 100) / samples.length).round();
            final jitter = ok.length < 2
                ? 0
                : (ok.reduce((a, b) => a > b ? a : b) -
                    ok.reduce((a, b) => a < b ? a : b));

            return _GlassSheet(
              title: _isArabic ? 'اختبار مباشر' : 'Live test',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _isArabic
                        ? 'اختبار 10 ثواني لقياس Loss وJitter'
                        : '10s test for Loss & Jitter',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.75),
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _MiniLineChart(values: ok),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      _metricChip(
                        icon: Icons.timeline_rounded,
                        text: 'Jitter ${jitter} ms',
                      ),
                      _metricChip(
                        icon: Icons.wifi_tethering_error_rounded,
                        text: 'Loss $lossPct%',
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  FilledButton(
                    onPressed: running ? null : start,
                    child: Text(_isArabic ? 'ابدأ الاختبار' : 'Start test'),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _openFixWizard() async {
    await _ready;
    if (!mounted) return;
    final r = _report;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return _GlassSheet(
          title: _isArabic ? 'مساعد الحلول' : 'Fix-it wizard',
          child: _FixWizardView(isArabic: _isArabic, report: r),
        );
      },
    );
  }

  Future<void> _openDistanceTest() async {
    await _ready;
    if (!mounted) return;
    final server = TestServers.byId(_selectedServerId);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setLocal) {
            int? nearPing;
            int? farPing;
            int? nearJitter;
            int? farJitter;
            int? nearLoss;
            int? farLoss;
            bool running = false;

            Future<void> measureNear() async {
              if (running) return;
              running = true;
              setLocal(() {});
              final samples = await _diagnostics.livePingSamples(
                server,
                duration: const Duration(seconds: 7),
                interval: const Duration(milliseconds: 520),
              );
              final ok = samples.where((e) => e.ok).map((e) => e.ms).whereType<int>().toList();
              final lossPct = samples.isEmpty
                  ? 0
                  : (((samples.length - ok.length) * 100) / samples.length).round();
              final jitter = ok.length < 2
                  ? 0
                  : (ok.reduce((a, b) => a > b ? a : b) -
                      ok.reduce((a, b) => a < b ? a : b));
              nearPing = ok.isEmpty ? null : (ok.reduce((a, b) => a + b) / ok.length).round();
              nearJitter = jitter;
              nearLoss = lossPct;
              running = false;
              if (context.mounted) setLocal(() {});
            }

            Future<void> measureFar() async {
              if (running) return;
              running = true;
              setLocal(() {});
              final samples = await _diagnostics.livePingSamples(
                server,
                duration: const Duration(seconds: 7),
                interval: const Duration(milliseconds: 520),
              );
              final ok = samples.where((e) => e.ok).map((e) => e.ms).whereType<int>().toList();
              final lossPct = samples.isEmpty
                  ? 0
                  : (((samples.length - ok.length) * 100) / samples.length).round();
              final jitter = ok.length < 2
                  ? 0
                  : (ok.reduce((a, b) => a > b ? a : b) -
                      ok.reduce((a, b) => a < b ? a : b));
              farPing = ok.isEmpty ? null : (ok.reduce((a, b) => a + b) / ok.length).round();
              farJitter = jitter;
              farLoss = lossPct;
              running = false;
              if (context.mounted) setLocal(() {});
            }

            String verdict() {
              if (nearPing == null || farPing == null) return '';
              final dp = (farPing! - nearPing!).abs();
              final dj = ((farJitter ?? 0) - (nearJitter ?? 0)).abs();
              final dl = ((farLoss ?? 0) - (nearLoss ?? 0)).abs();
              final coverageLikely = dp >= 80 || dj >= 60 || dl >= 8;
              if (_isArabic) {
                return coverageLikely
                    ? 'النتائج أسوأ بعيداً—غالباً المشكلة تغطية/إشارة.'
                    : 'قريب وبعيد تقريباً نفس الشيء—غالباً ازدحام أو من المزود.';
              }
              return coverageLikely
                  ? 'Far is worse — likely Wi‑Fi coverage/signal.'
                  : 'Near and far are similar — likely congestion/ISP.';
            }

            Widget row(String label, int? ping, int? jit, int? loss) {
              final p = ping == null ? '—' : '$ping ms';
              final j = jit == null ? '—' : '$jit ms';
              final l = loss == null ? '—' : '$loss%';
              return Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.06),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.white.withOpacity(0.12)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(label,
                        style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w800)),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        _metricChip(icon: Icons.speed_rounded, text: 'Ping $p'),
                        _metricChip(icon: Icons.timeline_rounded, text: 'Jitter $j'),
                        _metricChip(
                            icon: Icons.wifi_tethering_error_rounded,
                            text: 'Loss $l'),
                      ],
                    ),
                  ],
                ),
              );
            }

            return _GlassSheet(
              title: _isArabic ? 'اختبار المسافة' : 'Distance test',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _isArabic
                        ? 'قِس وأنت قريب من الراوتر ثم وأنت بعيد (نفس السيرفر).'
                        : 'Measure near the router, then far away (same server).',
                    style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 13),
                  ),
                  const SizedBox(height: 14),
                  row(_isArabic ? 'قريب' : 'Near', nearPing, nearJitter, nearLoss),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: running ? null : measureNear,
                    child: Text(_isArabic ? 'قياس قريب' : 'Measure near'),
                  ),
                  const SizedBox(height: 16),
                  row(_isArabic ? 'بعيد' : 'Far', farPing, farJitter, farLoss),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: running ? null : measureFar,
                    child: Text(_isArabic ? 'قياس بعيد' : 'Measure far'),
                  ),
                  const SizedBox(height: 14),
                  if (verdict().isNotEmpty)
                    Text(
                      verdict(),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.9),
                        fontWeight: FontWeight.w700,
                        height: 1.35,
                      ),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _toggleLanguage() async {
    await _ready;
    if (!mounted || _prefs == null) return;
    setState(() {
      _isArabic = !_isArabic;
      _settings = _settings.copyWith(languageCode: _isArabic ? 'ar' : 'en');
    });
    await _settings.save(_prefs!);
    await _initQuickActions();
  }

  Widget _buildLanguageToggle() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: InkWell(
          onTap: _toggleLanguage,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.08),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: Colors.white.withOpacity(0.18)),
            ),
            child: Text(
              _isArabic ? 'EN' : 'AR',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w700,
                letterSpacing: 1,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCheckButton() {
    final button = GlassButton(
      shimmerController: _shimmerController!,
      enabled: _phase != ConnectionUiPhase.checking,
      onPressed: _onCheckPressed,
      label: _isArabic ? 'فحص الاتصال' : 'Check Connection',
    );

    if (_phase != ConnectionUiPhase.checking) return button;

    return AnimatedBuilder(
      animation: _ringController!,
      builder: (context, child) {
        return CustomPaint(
          painter: PerimeterScanPainter(
            progress: _ringController!.value,
            color: Colors.white,
          ),
          child: child,
        );
      },
      child: button,
    );
  }

  @override
  Widget build(BuildContext context) {
    _ensureAnimationControllers();

    return Scaffold(
      body: Stack(
        children: [
          // 🎨 الخلفية
          Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                colors: [Color(0xFF0F1F72), Color(0xFF3B4CF6)],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
          ),

          const _BackgroundDecor(),

          // 📦 المحتوى
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding:
                      const EdgeInsets.fromLTRB(20, 12, 20, 0),
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox(
                          width: min(
                            390,
                            MediaQuery.sizeOf(context).width - 40,
                          ),
                          height: 130,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(28),
                            child: BackdropFilter(
                              filter: ImageFilter.blur(
                                sigmaX: 20,
                                sigmaY: 20,
                              ),
                              child: GestureDetector(
                                onLongPress: _openSettings,
                                child: Container(
                                  width: double.infinity,
                                  height: double.infinity,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: Colors.white.withOpacity(0.1),
                                    borderRadius: BorderRadius.circular(28),
                                    border: Border.all(
                                      color: Colors.white.withOpacity(0.2),
                                    ),
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Text(
                                        "WIFI DOCTOR",
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 36,
                                          letterSpacing: 3,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        _report == null
                                            ? (_isArabic
                                                ? 'لم يتم الفحص بعد'
                                                : 'No checks yet')
                                            : (_isArabic
                                                ? 'آخر فحص: ${_shortTime(_report!.at)}'
                                                : 'Last check: ${_shortTime(_report!.at)}'),
                                        style: TextStyle(
                                          color: Colors.white.withOpacity(0.72),
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          right: 12,
                          top: 12,
                          child: _buildLanguageToggle(),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      return SingleChildScrollView(
                        physics: const BouncingScrollPhysics(),
                        child: ConstrainedBox(
                          constraints:
                              BoxConstraints(minHeight: constraints.maxHeight),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // Wi‑Fi + stethoscope mark
                                const _WifiDoctorMark(),

                                const SizedBox(height: 22),

                                _buildStatusGlassCard(context),

                                const SizedBox(height: 18),

                                _buildCheckButton(),
                                const SizedBox(height: 10),
                                Center(child: _buildServerButton()),
                                const SizedBox(height: 10),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// نصوص مبسّطة للمستخدم العام (عنوان + تفاصيل قصيرة + نصيحة واحدة أحيانًا).
class StatusLines {
  const StatusLines({
    required this.headline,
    this.detail,
    this.tip,
  });

  final String headline;
  final String? detail;
  final String? tip;
}

class _BackgroundDecor extends StatelessWidget {
  const _BackgroundDecor();

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Stack(
        children: [
          // Soft glows
          Positioned(
            left: -90,
            top: 120,
            child: _GlowBlob(
              size: 260,
              color: const Color(0xFF7C83FF).withOpacity(0.28),
            ),
          ),
          Positioned(
            right: -120,
            top: 260,
            child: _GlowBlob(
              size: 320,
              color: const Color(0xFF22D3EE).withOpacity(0.18),
            ),
          ),
          Positioned(
            left: -80,
            bottom: -120,
            child: _GlowBlob(
              size: 360,
              color: const Color(0xFF3B82F6).withOpacity(0.16),
            ),
          ),

          // Subtle wave lines
          Positioned.fill(
            child: CustomPaint(
              painter: _WaveLinesPainter(),
            ),
          ),
        ],
      ),
    );
  }
}

class _GlowBlob extends StatelessWidget {
  const _GlowBlob({required this.size, required this.color});
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return ClipOval(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 45, sigmaY: 45),
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: color,
          ),
        ),
      ),
    );
  }
}

class _WaveLinesPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..color = Colors.white.withOpacity(0.06);

    final paint2 = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = Colors.white.withOpacity(0.04);

    // Three gentle sine-like curves
    _drawWave(canvas, size, paint, y: size.height * 0.22, amp: 14, freq: 1.15);
    _drawWave(canvas, size, paint2,
        y: size.height * 0.34, amp: 10, freq: 1.35);
    _drawWave(canvas, size, paint2,
        y: size.height * 0.70, amp: 16, freq: 0.95);
  }

  void _drawWave(
    Canvas canvas,
    Size size,
    Paint paint, {
    required double y,
    required double amp,
    required double freq,
  }) {
    final path = Path();
    const steps = 80;
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = t * size.width;
      final dy = amp * sin((t * freq + 0.08) * 2 * pi);
      final yy = y + dy;
      if (i == 0) {
        path.moveTo(x, yy);
      } else {
        path.lineTo(x, yy);
      }
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _WaveLinesPainter oldDelegate) => false;
}

class _WifiDoctorMark extends StatelessWidget {
  const _WifiDoctorMark();

  @override
  Widget build(BuildContext context) {
    // Keep roughly the same visual weight as the old emoji.
    return SizedBox(
      width: 180,
      height: 160,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Soft glow behind the icon
          Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: Container(
                  width: 140,
                  height: 140,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        Colors.white.withOpacity(0.12),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          Icon(
            Icons.wifi_rounded,
            size: 118,
            color: Colors.white.withOpacity(0.92),
          ),

          // First-aid badge (matches the app name)
          Positioned(
            right: 28,
            bottom: 20,
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.10),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: Colors.white.withOpacity(0.22),
                ),
              ),
              child: Icon(
                Icons.medical_services_rounded,
                size: 26,
                color: Colors.white.withOpacity(0.92),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GlassSheet extends StatelessWidget {
  const _GlassSheet({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final padBottom = MediaQuery.viewInsetsOf(context).bottom;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(14, 14, 14, 14 + padBottom),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(28),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.10),
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: Colors.white.withOpacity(0.18)),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close_rounded),
                          color: Colors.white,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: SingleChildScrollView(child: child),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniLineChart extends StatelessWidget {
  const _MiniLineChart({required this.values});

  final List<int> values;

  @override
  Widget build(BuildContext context) {
    if (values.isEmpty) {
      return Container(
        height: 140,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.06),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white.withOpacity(0.12)),
        ),
        child: Text(
          '—',
          style: TextStyle(color: Colors.white.withOpacity(0.7), fontSize: 22),
        ),
      );
    }
    final spots = <FlSpot>[];
    for (var i = 0; i < values.length; i++) {
      spots.add(FlSpot(i.toDouble(), values[i].toDouble()));
    }
    return Container(
      height: 160,
      padding: const EdgeInsets.fromLTRB(10, 12, 14, 10),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.06),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white.withOpacity(0.12)),
      ),
      child: LineChart(
        LineChartData(
          gridData: const FlGridData(show: false),
          titlesData: const FlTitlesData(show: false),
          borderData: FlBorderData(show: false),
          lineBarsData: [
            LineChartBarData(
              spots: spots,
              isCurved: true,
              barWidth: 3,
              dotData: const FlDotData(show: false),
              color: Colors.white.withOpacity(0.92),
              belowBarData: BarAreaData(
                show: true,
                color: Colors.white.withOpacity(0.08),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HistoryAnalyticsView extends StatelessWidget {
  const _HistoryAnalyticsView({required this.isArabic, required this.items});

  final bool isArabic;
  final List<CheckReport> items;

  @override
  Widget build(BuildContext context) {
    return StatefulBuilder(
      builder: (context, setLocal) {
        var showWifi = true;
        var showMobile = true;
        var onlyFailures = false;
        var series = _Series.ping;

        List<CheckReport> filtered() {
          var list = items;
          if (!showWifi) {
            list = list.where((e) => !e.connectionLabel.contains('Wi')).toList();
          }
          if (!showMobile) {
            list =
                list.where((e) => !e.connectionLabel.contains('Mobile')).toList();
          }
          if (onlyFailures) {
            list = list
                .where((e) => !(e.internetReachable && e.hasLocalNetwork))
                .toList();
          }
          return list;
        }

        final view = filtered();
        final pings = view
            .map((e) => e.pingMs)
            .whereType<int>()
            .toList()
            .reversed
            .toList();

        final lossSeries = view
            .map((e) => e.packetLossPct)
            .whereType<int>()
            .toList()
            .reversed
            .toList();

        final jitterSeries = view
            .map((e) => e.jitterMs)
            .whereType<int>()
            .toList()
            .reversed
            .toList();

        final wifi =
            view.where((e) => e.connectionLabel.contains('Wi')).toList();
        final mobile =
            view.where((e) => e.connectionLabel.contains('Mobile')).toList();

    double avgDown(List<CheckReport> l) {
      final d = l.map((e) => e.downloadKbps).whereType<double>().toList();
      if (d.isEmpty) return 0;
      return d.reduce((a, b) => a + b) / d.length;
    }

    double avgPing(List<CheckReport> l) {
      final d = l.map((e) => e.pingMs).whereType<int>().toList();
      if (d.isEmpty) return 0;
      return d.reduce((a, b) => a + b) / d.length;
    }

        final now = DateTime.now();
        final today = view.where((e) {
          final t = e.at.toLocal();
          return t.year == now.year && t.month == now.month && t.day == now.day;
        }).toList();

        final worst5 = List<CheckReport>.from(view)
          ..sort((a, b) {
            final ap = a.pingMs ?? 99999;
            final bp = b.pingMs ?? 99999;
            return bp.compareTo(ap);
          });

        List<int> chartValues() {
          switch (series) {
            case _Series.loss:
              return lossSeries;
            case _Series.jitter:
              return jitterSeries;
            case _Series.ping:
              return pings;
          }
        }

        String chartTitle() {
          switch (series) {
            case _Series.loss:
              return isArabic ? 'Loss (آخر الفحوصات)' : 'Loss (recent checks)';
            case _Series.jitter:
              return isArabic ? 'Jitter (آخر الفحوصات)' : 'Jitter (recent checks)';
            case _Series.ping:
              return isArabic ? 'Ping (آخر الفحوصات)' : 'Ping (recent checks)';
          }
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilterChip(
                  label: Text(isArabic ? 'Wi‑Fi' : 'Wi‑Fi'),
                  selected: showWifi,
                  onSelected: (v) => setLocal(() => showWifi = v),
                ),
                FilterChip(
                  label: Text(isArabic ? 'الجوال' : 'Mobile'),
                  selected: showMobile,
                  onSelected: (v) => setLocal(() => showMobile = v),
                ),
                FilterChip(
                  label: Text(isArabic ? 'فشل فقط' : 'Failures'),
                  selected: onlyFailures,
                  onSelected: (v) => setLocal(() => onlyFailures = v),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                ChoiceChip(
                  label: const Text('Ping'),
                  selected: series == _Series.ping,
                  onSelected: (v) => setLocal(() => series = _Series.ping),
                ),
                ChoiceChip(
                  label: const Text('Loss'),
                  selected: series == _Series.loss,
                  onSelected: (v) => setLocal(() => series = _Series.loss),
                ),
                ChoiceChip(
                  label: const Text('Jitter'),
                  selected: series == _Series.jitter,
                  onSelected: (v) => setLocal(() => series = _Series.jitter),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Text(
              chartTitle(),
              style:
                  TextStyle(color: Colors.white.withOpacity(0.8), fontSize: 13),
            ),
            const SizedBox(height: 10),
            _MiniLineChart(values: chartValues()),
            const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.center,
          children: [
            _chip(
              icon: Icons.today_rounded,
              text: isArabic
                  ? 'اليوم: ${today.length} فحص'
                  : 'Today: ${today.length} checks',
            ),
            _chip(
              icon: Icons.wifi_rounded,
              text: wifi.isEmpty
                  ? (isArabic ? 'Wi‑Fi: —' : 'Wi‑Fi: —')
                  : 'Wi‑Fi: ${avgPing(wifi).round()} ms • ${(avgDown(wifi) / 1000).toStringAsFixed(1)} Mbps',
            ),
            _chip(
              icon: Icons.network_cell_rounded,
              text: mobile.isEmpty
                  ? (isArabic ? 'الجوال: —' : 'Mobile: —')
                  : (isArabic
                      ? 'الجوال: ${avgPing(mobile).round()} ms • ${(avgDown(mobile) / 1000).toStringAsFixed(1)} Mbps'
                      : 'Mobile: ${avgPing(mobile).round()} ms • ${(avgDown(mobile) / 1000).toStringAsFixed(1)} Mbps'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          isArabic ? 'أسوأ 5 نتائج (Ping)' : 'Worst 5 (Ping)',
          style: TextStyle(color: Colors.white.withOpacity(0.8), fontSize: 13),
        ),
        const SizedBox(height: 10),
        ...worst5.take(5).map((r) {
          final ping = r.pingMs == null ? '—' : '${r.pingMs} ms';
          final title = '${r.connectionLabel} • ${r.serverName}';
          return ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.warning_rounded, color: Color(0xFFFFD080)),
            title: Text(title, style: const TextStyle(color: Colors.white)),
            subtitle: Text(
              'Ping $ping',
              style: TextStyle(color: Colors.white.withOpacity(0.65)),
            ),
          );
        }),
        const SizedBox(height: 10),
        Text(
          isArabic ? 'آخر النتائج' : 'Latest results',
          style: TextStyle(color: Colors.white.withOpacity(0.8), fontSize: 13),
        ),
        const SizedBox(height: 10),
        ...view.take(12).map((r) {
          final ping = r.pingMs == null ? '—' : '${r.pingMs} ms';
          final down = r.downloadKbps == null
              ? '—'
              : '${(r.downloadKbps! / 1000).toStringAsFixed(1)} Mbps';
          final title = '${r.connectionLabel} • ${r.serverName}';
          final subtitle = 'Ping $ping • Down $down';
          final ok = r.internetReachable && r.hasLocalNetwork;
          return ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              ok ? Icons.check_circle : Icons.cancel,
              color: ok ? const Color(0xFF7CFF9A) : const Color(0xFFFF8A8A),
            ),
            title: Text(title, style: const TextStyle(color: Colors.white)),
            subtitle: Text(
              subtitle,
              style: TextStyle(color: Colors.white.withOpacity(0.65)),
            ),
          );
        }),
          ],
        );
      },
    );
  }

  Widget _chip({required IconData icon, required String text}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.08),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withOpacity(0.14)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white.withOpacity(0.8)),
          const SizedBox(width: 6),
          Text(
            text,
            style: TextStyle(color: Colors.white.withOpacity(0.9), fontSize: 12),
          ),
        ],
      ),
    );
  }
}

enum _Series { ping, loss, jitter }

class _FixWizardView extends StatelessWidget {
  const _FixWizardView({required this.isArabic, required this.report});

  final bool isArabic;
  final CheckReport? report;

  @override
  Widget build(BuildContext context) {
    final r = report;
    if (r == null) {
      return Text(
        isArabic
            ? 'افحص الاتصال أولاً ثم ارجع هنا.'
            : 'Run a check first, then come back here.',
        style: TextStyle(color: Colors.white.withOpacity(0.8)),
      );
    }

    final cause = _rootCause(r);
    final steps = _steps(r);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          isArabic ? 'السبب الأقرب:' : 'Most likely cause:',
          style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 13),
        ),
        const SizedBox(height: 6),
        Text(
          cause,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 14),
        ...steps.map(
          (s) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2, right: 10),
                  child: Icon(Icons.check, color: Colors.white.withOpacity(0.85)),
                ),
                Expanded(
                  child: Text(
                    s,
                    style: TextStyle(color: Colors.white.withOpacity(0.85)),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          alignment: WrapAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: () => sys_settings.AppSettings.openAppSettings(
                type: sys_settings.AppSettingsType.wifi,
              ),
              icon: const Icon(Icons.wifi_rounded, color: Colors.white),
              label: Text(isArabic ? 'إعدادات Wi‑Fi' : 'Wi‑Fi settings'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: BorderSide(color: Colors.white.withOpacity(0.25)),
              ),
            ),
            OutlinedButton.icon(
              onPressed: () => sys_settings.AppSettings.openAppSettings(
                type: sys_settings.AppSettingsType.settings,
              ),
              icon: const Icon(Icons.settings_rounded, color: Colors.white),
              label: Text(isArabic ? 'إعدادات الجهاز' : 'Device settings'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: BorderSide(color: Colors.white.withOpacity(0.25)),
              ),
            ),
          ],
        ),
      ],
    );
  }

  String _rootCause(CheckReport r) {
    if (!r.hasLocalNetwork) {
      return isArabic ? 'لا يوجد اتصال شبكة' : 'No network connection';
    }
    if (r.captivePortalSuspected) {
      return isArabic ? 'شبكة عامة تحتاج تسجيل دخول' : 'Captive portal sign‑in required';
    }
    if (!r.dnsOk) {
      return isArabic ? 'مشكلة DNS' : 'DNS problem';
    }
    if (r.vpnActive && !r.internetReachable) {
      return isArabic ? 'VPN يسبب المشكلة' : 'VPN may be blocking';
    }
    if (!r.internetReachable) {
      return isArabic ? 'الراوتر أو مزود الخدمة' : 'Router or ISP issue';
    }
    if (r.quality == ConnectionQuality.weak) {
      return isArabic ? 'الإشارة ضعيفة/الشبكة مزدحمة' : 'Weak signal / congestion';
    }
    return isArabic ? 'الاتصال جيد' : 'Connection looks good';
  }

  List<String> _steps(CheckReport r) {
    if (!r.hasLocalNetwork) {
      return [
        isArabic ? 'فعّل Wi‑Fi أو بيانات الجوال.' : 'Turn on Wi‑Fi or mobile data.',
        isArabic ? 'أوقف وضع الطيران.' : 'Disable airplane mode.',
      ];
    }
    if (r.captivePortalSuspected) {
      return [
        isArabic ? 'افتح شبكة الواي فاي وسجّل الدخول.' : 'Open Wi‑Fi and complete the sign‑in.',
        isArabic ? 'إذا ما نفع: انسَ الشبكة وأعد الاتصال.' : 'If stuck: forget network and reconnect.',
      ];
    }
    if (!r.dnsOk) {
      return [
        isArabic ? 'جرّب إعادة تشغيل الراوتر.' : 'Restart the router.',
        isArabic ? 'جرّب شبكة ثانية (Wi‑Fi/الجوال).' : 'Try another network (Wi‑Fi/mobile).',
      ];
    }
    if (r.vpnActive && !r.internetReachable) {
      return [
        isArabic ? 'أوقف الـ VPN مؤقتاً ثم جرّب.' : 'Turn VPN off temporarily, then retry.',
        isArabic ? 'بدّل سيرفر الـ VPN إذا تحتاجه.' : 'Switch VPN server if needed.',
      ];
    }
    if (!r.internetReachable) {
      return [
        isArabic ? 'أعد تشغيل الراوتر.' : 'Restart the router.',
        isArabic ? 'جرّب بيانات الجوال للتأكد.' : 'Try mobile data to confirm.',
      ];
    }
    if (r.quality == ConnectionQuality.weak) {
      return [
        isArabic ? 'اقترب من الراوتر أو بدّل إلى 5GHz إن أمكن.' : 'Move closer or switch to 5GHz if possible.',
        isArabic ? 'أوقف التحميلات الثقيلة على الأجهزة الأخرى.' : 'Stop heavy downloads on other devices.',
      ];
    }
    return [
      isArabic ? 'كل شيء تمام.' : 'All good.',
    ];
  }
}

class _WhyView extends StatelessWidget {
  const _WhyView({
    required this.isArabic,
    required this.phase,
    required this.report,
    required this.stability10,
    required this.onTestSite,
  });

  final bool isArabic;
  final ConnectionUiPhase phase;
  final CheckReport? report;
  final int stability10;
  final Future<void> Function(String name) onTestSite;

  @override
  Widget build(BuildContext context) {
    final r = report;
    if (r == null) {
      return Text(
        isArabic ? 'لا توجد نتيجة بعد. اضغط فحص أولاً.' : 'No result yet. Run a check first.',
        style: TextStyle(color: Colors.white.withOpacity(0.85)),
      );
    }

    final ping = r.pingMs == null ? '—' : '${r.pingMs} ms';
    final jitter = r.jitterMs == null ? '—' : '${r.jitterMs} ms';
    final loss = r.packetLossPct == null ? '—' : '${r.packetLossPct}%';
    final down = r.downloadKbps == null
        ? '—'
        : '${(r.downloadKbps! / 1000).toStringAsFixed(1)} Mbps';

    final reason = () {
      if (!r.hasLocalNetwork) {
        return isArabic
            ? 'ما فيه شبكة مفعلة (Wi‑Fi/بيانات).'
            : 'No active network link (Wi‑Fi/mobile).';
      }
      if (r.captivePortalSuspected) {
        return isArabic
            ? 'الشبكة غالباً تحتاج تسجيل دخول (شبكة عامة).'
            : 'This looks like a captive portal sign‑in.';
      }
      if (!r.dnsOk) {
        return isArabic
            ? 'DNS فيه مشكلة، لذلك مواقع كثيرة ما تفتح.'
            : 'DNS looks blocked, so sites may not resolve.';
      }
      if (!r.internetReachable) {
        return isArabic
            ? 'النت ما يوصل رغم وجود شبكة—غالباً من الراوتر أو المزود.'
            : 'Link exists but internet is not reachable—router/ISP likely.';
      }
      if (r.quality == ConnectionQuality.weak) {
        return isArabic
            ? 'النت يشتغل لكن بطيء (Ping عالي أو سرعة قليلة).'
            : 'Internet works but feels slow (high ping / low speed).';
      }
      return isArabic ? 'الاتصال جيد.' : 'Connection looks good.';
    }();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          isArabic ? 'السبب:' : 'Reason:',
          style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 13),
        ),
        const SizedBox(height: 6),
        Text(
          reason,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w700,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 14),
        Text(
          isArabic ? 'كيف انحسب؟' : 'What we measured',
          style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 13),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.center,
          children: [
            _chip(icon: Icons.speed_rounded, text: 'Ping $ping'),
            _chip(icon: Icons.timeline_rounded, text: 'Jitter $jitter'),
            _chip(icon: Icons.wifi_tethering_error_rounded, text: 'Loss $loss'),
            _chip(icon: Icons.download_rounded, text: 'Down $down'),
            _chip(
              icon: Icons.favorite_rounded,
              text: isArabic ? 'ثبات $stability10/10' : 'Stability $stability10/10',
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          isArabic ? 'اختبار موقع محدد' : 'Test a specific site',
          style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 13),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          alignment: WrapAlignment.center,
          children: [
            OutlinedButton(
              onPressed: () => onTestSite('Google'),
              child: const Text('Google'),
            ),
            OutlinedButton(
              onPressed: () => onTestSite('YouTube'),
              child: const Text('YouTube'),
            ),
            OutlinedButton(
              onPressed: () => onTestSite('X'),
              child: const Text('X'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          isArabic
              ? 'إذا موقع واحد ما يفتح والباقي يفتح، غالباً فلترة/حظر للموقع.'
              : 'If one site fails while others work, it may be filtered/blocked.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white.withOpacity(0.65), fontSize: 12),
        ),
        if (phase == ConnectionUiPhase.noInternet) ...[
          const SizedBox(height: 12),
          Text(
            isArabic
                ? 'لو هذا يتكرر، جرّب إعادة تشغيل الراوتر.'
                : 'If this keeps happening, try restarting your router.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 12),
          ),
        ],
      ],
    );
  }

  Widget _chip({required IconData icon, required String text}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.08),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withOpacity(0.14)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white.withOpacity(0.8)),
          const SizedBox(width: 6),
          Text(
            text,
            style: TextStyle(color: Colors.white.withOpacity(0.9), fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _StatusComposer {
  _StatusComposer({
    required this.phase,
    required this.report,
    required this.isArabic,
  });

  final ConnectionUiPhase phase;
  final CheckReport? report;
  final bool isArabic;

  StatusLines buildLines() {
    switch (phase) {
      case ConnectionUiPhase.idle:
        return StatusLines(
          headline: isArabic ? 'اضغط لفحص الاتصال' : 'Tap to check your connection',
          detail: report != null
              ? (isArabic
                  ? 'آخر نتيجة محفوظة ${_shortTime(report!.at)} (${_plainLink(report!)})'
                  : 'Last result saved at ${_shortTime(report!.at)} (${_plainLink(report!)})')
              : null,
        );
      case ConnectionUiPhase.checking:
        return StatusLines(headline: isArabic ? 'جاري الفحص… لحظة' : 'Checking… one moment.');
      case ConnectionUiPhase.connected:
        return _linesForGoodConnection();
      case ConnectionUiPhase.noInternet:
        return _linesForNoInternet();
      case ConnectionUiPhase.weakConnection:
        return _linesForWeak();
    }
  }

  StatusLines _linesForGoodConnection() {
    final r = report;
    if (r == null) {
      return StatusLines(headline: isArabic ? 'الاتصال جيد' : "You're online", detail: null);
    }
    final link = _plainLink(r);
    final trend = _trendPhrase(r.trend);
    String detail;
    switch (r.quality) {
      case ConnectionQuality.excellent:
        detail = isArabic
            ? '$link. السرعة ممتازة — مناسب للمكالمات ومشاهدة الفيديو.'
            : '$link. Speed looks great — streaming and calls should be smooth.';
        break;
      case ConnectionQuality.good:
        detail = isArabic
            ? '$link. السرعة جيدة للتصفح والرسائل ومعظم الفيديوهات.'
            : '$link. Speed looks fine for browsing, messages, and most videos.';
        break;
      default:
        detail = isArabic
            ? '$link. الاتصال يعمل حالياً.'
            : '$link. Connection looks usable right now.';
    }
    if (trend != null) {
      detail = '$detail $trend';
    }
    final streaming = _streamingReadiness(r);
    final gaming = _gamingScore(r);
    detail =
        '$detail ${isArabic ? 'بث: ' : 'Streaming: '}$streaming • ${isArabic ? 'ألعاب: ' : 'Gaming: '}$gaming';
    return StatusLines(headline: isArabic ? 'الاتصال جيد ✅' : "You're online", detail: detail);
  }

  StatusLines _linesForWeak() {
    final r = report;
    if (r == null) {
      return StatusLines(
        headline: isArabic ? 'الاتصال بطيء ⚠️' : 'Internet works, but feels slow',
        detail: isArabic
            ? 'قد تتقطع المكالمات أو يتأخر تحميل الفيديو. جرّب النصيحة بالأسفل.'
            : 'Videos or calls may buffer. Try the tip below.',
        tip: isArabic
            ? 'اقترب من الراوتر أو جرّب بيانات الجوال.'
            : 'Move closer to your Wi‑Fi router or try mobile data.',
      );
    }
    final link = _plainLink(r);
    final trend = _trendPhrase(r.trend);
    final detail = StringBuffer()
      ..write(
        isArabic
            ? '$link. الشبكة مزدحمة أو الإشارة ضعيفة، لذلك قد تشعر بالبطء.'
            : '$link. The line is busy or far away, so things may feel sluggish.',
      );
    if (trend != null) {
      detail.write(' $trend');
    }
    final tip = _oneShortTip(r);
    return StatusLines(
      headline: isArabic ? 'الاتصال بطيء ⚠️' : 'Internet works, but feels slow',
      detail:
          '${detail.toString()} ${isArabic ? 'بث: ' : 'Streaming: '}${_streamingReadiness(r)} • ${isArabic ? 'ألعاب: ' : 'Gaming: '}${_gamingScore(r)}',
      tip: _localizeHint(tip),
    );
  }

  String _streamingReadiness(CheckReport r) {
    final down = r.downloadKbps ?? 0;
    final ping = r.pingMs ?? 9999;
    final jitter = r.jitterMs ?? 9999;
    final loss = r.packetLossPct ?? 100;
    final ok = down >= 2500 && ping <= 180 && jitter <= 120 && loss <= 5;
    final mid = down >= 900 && ping <= 320 && jitter <= 220 && loss <= 12;
    if (isArabic) {
      if (ok) return 'ممتاز';
      if (mid) return 'مقبول';
      return 'غير مناسب';
    }
    if (ok) return 'Ready';
    if (mid) return 'Maybe';
    return 'Not ready';
  }

  String _gamingScore(CheckReport r) {
    final ping = (r.pingMs ?? 9999).clamp(0, 9999);
    final jitter = (r.jitterMs ?? 9999).clamp(0, 9999);
    final loss = (r.packetLossPct ?? 100).clamp(0, 100);
    var score = 100;
    score -= (ping / 4).round();
    score -= (jitter / 3).round();
    score -= (loss * 3);
    if (score < 0) score = 0;
    if (score > 100) score = 100;

    final score10 = (score / 10).round().clamp(0, 10);
    if (isArabic) {
      if (score10 >= 8) return 'ممتاز $score10/10';
      if (score10 >= 6) return 'جيد $score10/10';
      return 'ضعيف $score10/10';
    }
    if (score10 >= 8) return 'Great $score10/10';
    if (score10 >= 6) return 'OK $score10/10';
    return 'Poor $score10/10';
  }

  StatusLines _linesForNoInternet() {
    final r = report;
    if (r != null &&
        r.internetReachable &&
        r.hasLocalNetwork &&
        phase == ConnectionUiPhase.noInternet) {
      return StatusLines(
        headline: isArabic ? 'لا يوجد شبكة الآن' : 'No network right now',
        detail: isArabic
            ? 'آخر مرة كان الاتصال يعمل ${_shortTime(r.at)} على ${_plainLink(r)}. '
                'فعّل الواي فاي أو بيانات الجوال ثم اضغط فحص مرة أخرى.'
            : 'Last time it worked was ${_shortTime(r.at)} on ${_plainLink(r)}. '
                'Turn Wi‑Fi or mobile data back on, then tap Check again.',
      );
    }
    if (r == null) {
      return StatusLines(
        headline: isArabic ? 'لا يوجد إنترنت' : "Can't reach the internet",
        detail: isArabic
            ? 'الهاتف متصل بالشبكة ولكن الإنترنت لا يعمل. افحص الإشارة أو الراوتر.'
            : 'Your phone is not getting a working web connection. Check signal or router.',
        tip: isArabic
            ? 'أطفئ وشغّل الواي فاي، أو بدّل إلى بيانات الجوال.'
            : 'Try turning Wi‑Fi off and on, or switch to mobile data.',
      );
    }
    final tip = _oneShortTip(r);
    final noun = _linkNoun(r);
    return StatusLines(
      headline: isArabic ? 'لا يوجد إنترنت ❌' : "Can't reach the internet",
      detail: isArabic
          ? 'الـ $noun يعمل، لكن الصفحات لا تفتح. غالباً المشكلة من الراوتر، '
              'مزود الخدمة، أو صفحة تسجيل الدخول في شبكات الواي فاي العامة.'
          : 'Your $noun is on, but pages are not loading. Often it is the router, '
              'the carrier, or a sign‑in page on public Wi‑Fi.',
      tip: _localizeHint(tip),
    );
  }

  String _linkNoun(CheckReport r) {
    if (r.connectionLabel.contains('Wi')) return 'Wi‑Fi';
    if (r.connectionLabel.contains('Mobile')) return 'mobile data';
    return 'connection';
  }

  String _plainLink(CheckReport r) {
    if (isArabic) {
      if (r.connectionLabel.contains('Wi')) return 'متصل على الواي فاي';
      if (r.connectionLabel.contains('Mobile')) return 'متصل على بيانات الجوال';
      if (r.connectionLabel.contains('Ethernet')) return 'متصل على الكيبل';
      return 'متصل على الشبكة';
    }
    if (r.connectionLabel.contains('Wi')) return 'On Wi‑Fi';
    if (r.connectionLabel.contains('Mobile')) return 'On mobile data';
    if (r.connectionLabel.contains('Ethernet')) return 'On Ethernet';
    return 'On your network';
  }

  String? _trendPhrase(ConnectionTrend t) {
    switch (t) {
      case ConnectionTrend.improving:
        return isArabic ? 'أسرع قليلاً من آخر فحص.' : 'A bit faster than your last check.';
      case ConnectionTrend.worsening:
        return isArabic ? 'أبطأ من آخر فحص.' : 'Slower than your last check.';
      case ConnectionTrend.stable:
        return isArabic ? 'تقريباً مثل آخر فحص.' : 'About the same as your last check.';
      case ConnectionTrend.unknown:
        return null;
    }
  }

  String? _oneShortTip(CheckReport r) {
    if (r.hints.isEmpty) return null;
    final t = r.hints.first;
    if (t.length <= 90) return t;
    return '${t.substring(0, 87)}…';
  }

  String? _localizeHint(String? tip) {
    if (!isArabic || tip == null) return tip;
    const map = {
      'Signal looks weak — move closer to the router or window.':
          'الإشارة ضعيفة — اقترب من الراوتر أو من نافذة.',
      'Close heavy downloads on other devices sharing the network.':
          'أوقف التحميلات الثقيلة على الأجهزة الأخرى المتصلة بالشبكة.',
      'Turn on Wi‑Fi or mobile data.': 'فعّل الواي فاي أو بيانات الجوال.',
      'Toggle Airplane mode off, then try again.':
          'أوقف وضع الطيران ثم جرّب مرة أخرى.',
      'Device has a link but no Internet — restart Wi‑Fi or router.':
          'الشبكة موجودة لكن الإنترنت لا يعمل — أعد تشغيل الواي فاي أو الراوتر.',
      'Try switching between Wi‑Fi and mobile data.':
          'جرّب التبديل بين الواي فاي وبيانات الجوال.',
      'On public Wi‑Fi, open the captive portal login page.':
          'على الواي فاي العام، افتح صفحة تسجيل الدخول للشبكة.',
    };
    return map[tip] ?? tip;
  }

  static String _shortTime(DateTime utc) {
    final local = utc.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';
  }
}

/// حلقة مسح تدور على محيط مستطيل بحواف دائرية (حول حجم الزر).
class PerimeterScanPainter extends CustomPainter {
  PerimeterScanPainter({
    required this.progress,
    required this.color,
  });

  final double progress;
  final Color color;

  static const double _padding = 7;
  static const double _cornerRadius = 30;
  static const double _segmentFraction = 0.24;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        -_padding,
        -_padding,
        size.width + _padding * 2,
        size.height + _padding * 2,
      ),
      const Radius.circular(_cornerRadius + _padding),
    );

    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      final len = metric.length;
      final segmentLen = len * _segmentFraction;
      final s = (progress * len) % len;
      final e = s + segmentLen;

      final Path segment;
      if (e <= len) {
        segment = metric.extractPath(s, e);
      } else {
        segment = Path()
          ..addPath(metric.extractPath(s, len), Offset.zero)
          ..addPath(metric.extractPath(0, e - len), Offset.zero);
      }

      final glow = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 9
        ..strokeCap = StrokeCap.round
        ..color = color.withOpacity(0.22);

      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round
        ..color = color.withOpacity(0.92);

      canvas.drawPath(segment, glow);
      canvas.drawPath(segment, stroke);
    }
  }

  @override
  bool shouldRepaint(covariant PerimeterScanPainter oldDelegate) {
    return oldDelegate.progress != progress || oldDelegate.color != color;
  }
}

class GlassButton extends StatelessWidget {
  const GlassButton({
    super.key,
    required this.shimmerController,
    required this.onPressed,
    required this.enabled,
    required this.label,
  });

  final AnimationController shimmerController;
  final VoidCallback onPressed;
  final bool enabled;
  final String label;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(30),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        clipBehavior: Clip.hardEdge,
        children: [
          Material(
            color: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(30),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              borderRadius: BorderRadius.circular(30),
              splashColor: Colors.white.withOpacity(0.2),
              highlightColor: Colors.white.withOpacity(0.08),
              onTap: enabled ? onPressed : null,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 40,
                    vertical: 15,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(30),
                    border: Border.all(
                      color: Colors.white.withOpacity(0.3),
                    ),
                  ),
                  child: Text(
                    label,
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ),
          ),

          Positioned.fill(
            child: IgnorePointer(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(30),
                child: AnimatedBuilder(
                  animation: shimmerController,
                  builder: (context, child) {
                    // Move off-screen → off-screen so the loop "jump" isn't visible.
                    final x = -1.6 + 3.2 * shimmerController.value;
                    return Align(
                      alignment: Alignment(
                        x,
                        0,
                      ),
                      child: Transform.rotate(
                        angle: -0.35,
                        child: Container(
                          width: 95,
                          height: double.infinity,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.centerLeft,
                              end: Alignment.centerRight,
                              colors: [
                                Colors.transparent,
                                Colors.white.withOpacity(0.03),
                                Colors.white.withOpacity(0.09),
                                Colors.white.withOpacity(0.03),
                                Colors.transparent,
                              ],
                              stops: const [0.0, 0.42, 0.5, 0.58, 1.0],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
