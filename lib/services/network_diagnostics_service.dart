import 'dart:math' show max;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;

import '../models/check_report.dart';
import '../models/connection_quality.dart';
import '../models/connection_trend.dart';
import '../models/connection_ui_phase.dart';
import '../models/diagnostic_mode.dart';
import '../models/speed_test_size.dart';
import '../models/test_server.dart';

/// فحص الشبكة، الوصول للإنترنت، وقياسات تقريبية (سرعة / زمن استجابة).
class NetworkDiagnosticsService {
  const NetworkDiagnosticsService();

  static const _uploadUrl = 'https://httpbin.org/post';
  static const _dnsUrl = 'https://dns.google/resolve?name=example.com&type=A';
  static const _dnsUrlCf =
      'https://cloudflare-dns.com/dns-query?name=example.com&type=A';
  static const _dnsUrlQuad9 =
      'https://dns.quad9.net/dns-query?name=example.com&type=A';

  static const Map<String, String> siteProbes = {
    'Google': 'https://www.google.com/generate_204',
    'YouTube': 'https://www.youtube.com/generate_204',
    'X': 'https://x.com',
    'Apple': 'https://www.apple.com/library/test/success.html',
  };

  Future<int?> pingOnly(TestServer server, {required DiagnosticMode mode}) async {
    final r = await _measurePing(server.probeUrl, mode: mode);
    return r.avgMs;
  }

  Future<List<PingSample>> livePingSamples(
    TestServer server, {
    Duration duration = const Duration(seconds: 10),
    Duration interval = const Duration(milliseconds: 550),
  }) async {
    final started = DateTime.now();
    final out = <PingSample>[];
    while (DateTime.now().difference(started) < duration) {
      final sw = Stopwatch()..start();
      try {
        final res = await http
            .get(Uri.parse(_cacheBust(server.probeUrl)))
            .timeout(const Duration(seconds: 4));
        sw.stop();
        if (res.statusCode == 200 || res.statusCode == 204) {
          out.add(PingSample(
            at: DateTime.now(),
            ms: sw.elapsedMilliseconds,
            ok: true,
          ));
        } else {
          out.add(PingSample(at: DateTime.now(), ms: null, ok: false));
        }
      } catch (_) {
        sw.stop();
        out.add(PingSample(at: DateTime.now(), ms: null, ok: false));
      }
      await Future<void>.delayed(interval);
    }
    return out;
  }

  Future<Map<String, DnsResult>> dnsCompare() async {
    final out = <String, DnsResult>{};
    out['Google'] = await _dnsProbe(_dnsUrl, accept: 'application/json');
    out['Cloudflare'] =
        await _dnsProbe(_dnsUrlCf, accept: 'application/dns-json');
    out['Quad9'] = await _dnsProbe(_dnsUrlQuad9, accept: 'application/dns-json');
    return out;
  }

  Future<Map<String, bool>> checkSites({
    required List<String> names,
  }) async {
    final out = <String, bool>{};
    for (final n in names) {
      final url = siteProbes[n];
      if (url == null) {
        out[n] = false;
        continue;
      }
      out[n] = await _simpleOk(url);
    }
    return out;
  }

  Future<bool> _simpleOk(String url) async {
    try {
      final res = await http
          .get(Uri.parse(_cacheBust(url)))
          .timeout(const Duration(seconds: 7));
      return res.statusCode >= 200 && res.statusCode < 400;
    } catch (_) {
      return false;
    }
  }

  static ConnectionUiPhase phaseFrom(CheckReport r) {
    if (!r.hasLocalNetwork || !r.internetReachable) {
      return ConnectionUiPhase.noInternet;
    }
    if (r.quality == ConnectionQuality.weak) {
      return ConnectionUiPhase.weakConnection;
    }
    return ConnectionUiPhase.connected;
  }

  Future<CheckReport> runDiagnostic({
    CheckReport? previous,
    required TestServer server,
    required DiagnosticMode mode,
    required SpeedTestSize speedSize,
  }) async {
    final connectivity = await Connectivity().checkConnectivity();
    final hasLink = _hasPhysicalLink(connectivity);
    final label = _connectionLabel(connectivity);
    final vpnActive = connectivity.contains(ConnectivityResult.vpn);

    var reachable = false;
    int? pingMs;
    int? jitterMs;
    int? packetLossPct;
    double? downloadKbps;
    double? uploadKbps;
    var dnsOk = true;
    var captivePortalSuspected = false;

    if (hasLink) {
      final ping = await _measurePing(server.probeUrl, mode: mode);
      pingMs = ping.avgMs;
      jitterMs = ping.jitterMs;
      packetLossPct = ping.packetLossPct;
      reachable = pingMs != null;
      if (reachable) {
        downloadKbps =
            await _measureDownloadKbps(server.downloadUrl, mode: mode, size: speedSize);
        uploadKbps = await _measureUploadKbps(mode: mode, size: speedSize);
      }
    }

    if (hasLink && !reachable) {
      final probe = await _singleProbe(server.probeUrl);
      reachable = probe.ok;
      captivePortalSuspected = probe.captivePortalSuspected;
      if (reachable) {
        final ping = await _measurePing(server.probeUrl, mode: mode);
        pingMs ??= ping.avgMs;
        jitterMs ??= ping.jitterMs;
        packetLossPct ??= ping.packetLossPct;
        downloadKbps ??=
            await _measureDownloadKbps(server.downloadUrl, mode: mode, size: speedSize);
        uploadKbps ??= await _measureUploadKbps(mode: mode, size: speedSize);
      }
    }

    if (hasLink) {
      dnsOk = await _dnsCheck();
    }

    final quality = _qualityFor(
      hasLink: hasLink,
      reachable: reachable,
      pingMs: pingMs,
      downloadKbps: downloadKbps,
    );

    final trend = _trendFor(previous, pingMs, downloadKbps);
    final hints = _buildHints(
      hasLink: hasLink,
      reachable: reachable,
      quality: quality,
      dnsOk: dnsOk,
      captivePortalSuspected: captivePortalSuspected,
      vpnActive: vpnActive,
    );

    return CheckReport(
      at: DateTime.now().toUtc(),
      connectionLabel: label,
      serverName: server.name,
      serverId: server.id,
      hasLocalNetwork: hasLink,
      internetReachable: reachable,
      dnsOk: dnsOk,
      captivePortalSuspected: captivePortalSuspected,
      vpnActive: vpnActive,
      mode: mode,
      pingMs: pingMs,
      jitterMs: jitterMs,
      packetLossPct: packetLossPct,
      downloadKbps: downloadKbps,
      uploadKbps: uploadKbps,
      quality: quality,
      trend: trend,
      hints: hints,
    );
  }

  bool _hasPhysicalLink(List<ConnectivityResult> r) {
    if (r.isEmpty) return false;
    return !r.every((e) => e == ConnectivityResult.none);
  }

  String _connectionLabel(List<ConnectivityResult> r) {
    if (!_hasPhysicalLink(r)) return 'No link';
    if (r.contains(ConnectivityResult.wifi)) return 'Wi‑Fi';
    if (r.contains(ConnectivityResult.mobile)) {
      return 'Mobile data (4G/5G)';
    }
    if (r.contains(ConnectivityResult.ethernet)) return 'Ethernet';
    if (r.contains(ConnectivityResult.vpn)) return 'VPN';
    return 'Other';
  }

  Future<_ProbeResult> _singleProbe(String probeUrl) async {
    try {
      final uri = Uri.parse(_cacheBust(probeUrl));
      final res = await http
          .get(uri)
          .timeout(const Duration(seconds: 8));
      final ok = res.statusCode == 204 || res.statusCode == 200;
      final loc = res.headers['location'];
      final captive = (res.statusCode >= 300 && res.statusCode < 400) ||
          (loc != null && loc.isNotEmpty) ||
          (uri.path.contains('generate_204') && res.statusCode == 200);
      return _ProbeResult(ok: ok, captivePortalSuspected: captive);
    } catch (_) {
      return const _ProbeResult(ok: false, captivePortalSuspected: false);
    }
  }

  Future<_PingResult> _measurePing(
    String probeUrl, {
    required DiagnosticMode mode,
  }) async {
    final count = mode == DiagnosticMode.detailed ? 7 : 3;
    final samples = <int>[];
    var fails = 0;
    for (var i = 0; i < count; i++) {
      final sw = Stopwatch()..start();
      try {
        await http
            .get(Uri.parse(_cacheBust(probeUrl)))
            .timeout(const Duration(seconds: 8));
        sw.stop();
        samples.add(sw.elapsedMilliseconds);
      } catch (_) {
        sw.stop();
        fails++;
      }
    }
    if (samples.isEmpty) {
      return _PingResult(
        avgMs: null,
        jitterMs: null,
        packetLossPct: (fails * 100 / count).round(),
      );
    }
    final avg = samples.reduce((a, b) => a + b) / samples.length;
    final jitter = samples.length < 2
        ? 0
        : (samples.reduce(max) - samples.reduce((a, b) => a < b ? a : b));
    return _PingResult(
      avgMs: avg.round(),
      jitterMs: jitter,
      packetLossPct: (fails * 100 / count).round(),
    );
  }

  Future<double?> _measureDownloadKbps(
    String downloadUrl, {
    required DiagnosticMode mode,
    required SpeedTestSize size,
  }) async {
    try {
      final base = mode == DiagnosticMode.detailed ? 900000 : 350000;
      final bytesHint = size == SpeedTestSize.medium ? (base * 2) : base;
      final sw = Stopwatch()..start();
      final res = await http
          .get(Uri.parse(_cacheBust(_tuneDownload(downloadUrl, bytesHint))))
          .timeout(const Duration(seconds: 25));
      sw.stop();
      if (res.statusCode != 200) return null;
      final bytes = res.bodyBytes.length;
      final sec = sw.elapsedMicroseconds / 1e6;
      if (sec <= 0) return null;
      return (bytes * 8) / 1000 / sec;
    } catch (_) {
      return null;
    }
  }

  Future<double?> _measureUploadKbps({
    required DiagnosticMode mode,
    required SpeedTestSize size,
  }) async {
    try {
      final baseKb = mode == DiagnosticMode.detailed ? 240 : 120;
      final kb = size == SpeedTestSize.medium ? baseKb * 2 : baseKb;
      final body = List<int>.filled(kb * 1024, 0);
      final sw = Stopwatch()..start();
      final res = await http
          .post(Uri.parse(_uploadUrl), body: body)
          .timeout(const Duration(seconds: 25));
      sw.stop();
      if (res.statusCode != 200) return null;
      final sec = sw.elapsedMicroseconds / 1e6;
      if (sec <= 0) return null;
      return (body.length * 8) / 1000 / sec;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _dnsCheck() async {
    try {
      final res = await http
          .get(Uri.parse(_dnsUrl))
          .timeout(const Duration(seconds: 6));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<DnsResult> _dnsProbe(String url, {required String accept}) async {
    final sw = Stopwatch()..start();
    try {
      final res = await http
          .get(Uri.parse(_cacheBust(url)), headers: {'accept': accept})
          .timeout(const Duration(seconds: 6));
      sw.stop();
      return DnsResult(ok: res.statusCode == 200, ms: sw.elapsedMilliseconds);
    } catch (_) {
      sw.stop();
      return const DnsResult(ok: false, ms: null);
    }
  }

  String _tuneDownload(String url, int bytesHint) {
    if (!url.contains('/__down')) return url;
    final uri = Uri.parse(url);
    final qp = Map<String, String>.from(uri.queryParameters);
    qp['bytes'] = bytesHint.toString();
    return uri.replace(queryParameters: qp).toString();
  }

  String _cacheBust(String url) {
    final uri = Uri.parse(url);
    final qp = Map<String, String>.from(uri.queryParameters);
    qp['wd'] = DateTime.now().microsecondsSinceEpoch.toString();
    return uri.replace(queryParameters: qp).toString();
  }

  ConnectionQuality _qualityFor({
    required bool hasLink,
    required bool reachable,
    required int? pingMs,
    required double? downloadKbps,
  }) {
    if (!hasLink || !reachable) return ConnectionQuality.unknown;
    final p = pingMs ?? 9999;
    final d = downloadKbps ?? 0;
    if (p > 350 || d < 400) return ConnectionQuality.weak;
    if (p > 180 || d < 2500) return ConnectionQuality.good;
    return ConnectionQuality.excellent;
  }

  ConnectionTrend _trendFor(
    CheckReport? previous,
    int? pingMs,
    double? downloadKbps,
  ) {
    if (previous == null) return ConnectionTrend.unknown;
    final pp = previous.pingMs;
    final pd = previous.downloadKbps;
    if (pp == null && pd == null) return ConnectionTrend.unknown;
    if (pingMs == null && downloadKbps == null) {
      return ConnectionTrend.unknown;
    }

    var score = 0;
    if (pp != null && pingMs != null) {
      if (pingMs < pp - 25) score++;
      if (pingMs > pp + 25) score--;
    }
    if (pd != null && downloadKbps != null) {
      if (downloadKbps > pd * 1.15) score++;
      if (downloadKbps < pd * 0.85) score--;
    }
    if (score > 0) return ConnectionTrend.improving;
    if (score < 0) return ConnectionTrend.worsening;
    return ConnectionTrend.stable;
  }

  List<String> _buildHints({
    required bool hasLink,
    required bool reachable,
    required ConnectionQuality quality,
    required bool dnsOk,
    required bool captivePortalSuspected,
    required bool vpnActive,
  }) {
    if (!hasLink) {
      return const [
        'Turn on Wi‑Fi or mobile data.',
        'Toggle Airplane mode off, then try again.',
      ];
    }
    if (!reachable) {
      if (captivePortalSuspected) {
        return const [
          'This Wi‑Fi may require sign‑in — open the login page.',
          'If it keeps looping, forget the network and reconnect.',
        ];
      }
      if (!dnsOk) {
        return const [
          'DNS seems blocked — try switching DNS or restarting router.',
          'Try switching between Wi‑Fi and mobile data.',
        ];
      }
      if (vpnActive) {
        return const [
          'VPN is active — try turning it off temporarily.',
          'If needed, change VPN server then retry.',
        ];
      }
      return const [
        'Device has a link but no Internet — restart Wi‑Fi or router.',
        'Try switching between Wi‑Fi and mobile data.',
        'On public Wi‑Fi, open the captive portal login page.',
      ];
    }
    if (quality == ConnectionQuality.weak) {
      return const [
        'Signal looks weak — move closer to the router or window.',
        'Close heavy downloads on other devices sharing the network.',
      ];
    }
    return const [];
  }

  /// تباين بسيط بين جولات الفحص (للمساعدة في تقييم الاستقرار).
  static double stabilityJitterHint(List<CheckReport> recent) {
    if (recent.length < 2) return 0;
    final pings = recent
        .map((e) => e.pingMs)
        .whereType<int>()
        .take(5)
        .toList();
    if (pings.length < 2) return 0;
    var maxDiff = 0;
    for (var i = 1; i < pings.length; i++) {
      maxDiff = max(maxDiff, (pings[i] - pings[i - 1]).abs());
    }
    return maxDiff.toDouble();
  }
}

class _ProbeResult {
  const _ProbeResult({required this.ok, required this.captivePortalSuspected});
  final bool ok;
  final bool captivePortalSuspected;
}

class _PingResult {
  const _PingResult({
    required this.avgMs,
    required this.jitterMs,
    required this.packetLossPct,
  });
  final int? avgMs;
  final int? jitterMs;
  final int packetLossPct;
}

class PingSample {
  const PingSample({required this.at, required this.ms, required this.ok});
  final DateTime at;
  final int? ms;
  final bool ok;
}

class DnsResult {
  const DnsResult({required this.ok, required this.ms});
  final bool ok;
  final int? ms;
}
