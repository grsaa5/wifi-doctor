import 'connection_quality.dart';
import 'connection_trend.dart';
import 'diagnostic_mode.dart';

/// نتيجة جولة فحص واحدة (شبكة + إنترنت + سرعات تقريبية).
class CheckReport {
  const CheckReport({
    required this.at,
    required this.connectionLabel,
    required this.serverName,
    required this.serverId,
    required this.hasLocalNetwork,
    required this.internetReachable,
    required this.dnsOk,
    required this.captivePortalSuspected,
    required this.vpnActive,
    required this.mode,
    required this.quality,
    required this.trend,
    required this.hints,
    this.pingMs,
    this.jitterMs,
    this.packetLossPct,
    this.downloadKbps,
    this.uploadKbps,
  });

  final DateTime at;
  final String connectionLabel;
  final String serverName;
  final String serverId;
  final bool hasLocalNetwork;
  final bool internetReachable;
  final bool dnsOk;
  final bool captivePortalSuspected;
  final bool vpnActive;
  final DiagnosticMode mode;
  final int? pingMs;
  final int? jitterMs;
  final int? packetLossPct; // 0-100
  final double? downloadKbps;
  final double? uploadKbps;
  final ConnectionQuality quality;
  final ConnectionTrend trend;
  final List<String> hints;

  Map<String, dynamic> toJson() => {
        'at': at.toIso8601String(),
        'connectionLabel': connectionLabel,
        'serverName': serverName,
        'serverId': serverId,
        'hasLocalNetwork': hasLocalNetwork,
        'internetReachable': internetReachable,
        'dnsOk': dnsOk,
        'captivePortalSuspected': captivePortalSuspected,
        'vpnActive': vpnActive,
        'mode': mode.name,
        'pingMs': pingMs,
        'jitterMs': jitterMs,
        'packetLossPct': packetLossPct,
        'downloadKbps': downloadKbps,
        'uploadKbps': uploadKbps,
        'quality': quality.name,
        'trend': trend.name,
        'hints': hints,
      };

  factory CheckReport.fromJson(Map<String, dynamic> j) {
    return CheckReport(
      at: DateTime.tryParse(j['at'] as String? ?? '')?.toUtc() ??
          DateTime.now().toUtc(),
      connectionLabel: j['connectionLabel'] as String? ?? '—',
      serverName: j['serverName'] as String? ?? 'Cloudflare',
      serverId: j['serverId'] as String? ?? 'cloudflare',
      hasLocalNetwork: j['hasLocalNetwork'] as bool? ?? false,
      internetReachable: j['internetReachable'] as bool? ?? false,
      dnsOk: j['dnsOk'] as bool? ?? true,
      captivePortalSuspected: j['captivePortalSuspected'] as bool? ?? false,
      vpnActive: j['vpnActive'] as bool? ?? false,
      mode: DiagnosticMode.values.firstWhere(
        (e) => e.name == (j['mode'] as String? ?? ''),
        orElse: () => DiagnosticMode.quick,
      ),
      pingMs: (j['pingMs'] as num?)?.round(),
      jitterMs: (j['jitterMs'] as num?)?.round(),
      packetLossPct: (j['packetLossPct'] as num?)?.round(),
      downloadKbps: (j['downloadKbps'] as num?)?.toDouble(),
      uploadKbps: (j['uploadKbps'] as num?)?.toDouble(),
      quality: ConnectionQuality.values.firstWhere(
        (e) => e.name == j['quality'],
        orElse: () => ConnectionQuality.unknown,
      ),
      trend: ConnectionTrend.values.firstWhere(
        (e) => e.name == j['trend'],
        orElse: () => ConnectionTrend.unknown,
      ),
      hints: (j['hints'] as List<dynamic>?)?.map((e) => '$e').toList() ?? [],
    );
  }
}
