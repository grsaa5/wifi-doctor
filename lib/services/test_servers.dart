import '../models/test_server.dart';

/// A small curated list of endpoints that are usually reachable.
///
/// NOTE: These are “best-effort” public endpoints. Some networks may block
/// certain hosts, which will naturally affect results.
class TestServers {
  TestServers._();

  static const List<TestServer> all = [
    TestServer(
      id: 'cloudflare',
      name: 'Cloudflare',
      region: 'Global',
      probeUrl: 'https://connectivitycheck.gstatic.com/generate_204',
      downloadUrl: 'https://speed.cloudflare.com/__down?bytes=350000',
    ),
    TestServer(
      id: 'google',
      name: 'Google',
      region: 'Global',
      probeUrl: 'https://www.google.com/generate_204',
      // Small image; cache-busting is added at runtime.
      downloadUrl:
          'https://www.google.com/images/branding/googlelogo/2x/googlelogo_color_272x92dp.png',
    ),
    TestServer(
      id: 'apple',
      name: 'Apple',
      region: 'Global',
      probeUrl: 'https://www.apple.com/library/test/success.html',
      downloadUrl: 'https://www.apple.com/library/test/success.html',
    ),
    // Regional extras (best effort public endpoints)
    TestServer(
      id: 'cloudflare_eu',
      name: 'Cloudflare (EU)',
      region: 'EU',
      probeUrl: 'https://www.google.com/generate_204',
      downloadUrl: 'https://speed.cloudflare.com/__down?bytes=350000',
    ),
    TestServer(
      id: 'cloudflare_us',
      name: 'Cloudflare (US)',
      region: 'US',
      probeUrl: 'https://www.google.com/generate_204',
      downloadUrl: 'https://speed.cloudflare.com/__down?bytes=350000',
    ),
  ];

  static const String defaultId = 'cloudflare';

  static TestServer byId(String? id) {
    final key = (id == null || id.isEmpty) ? defaultId : id;
    return all.firstWhere(
      (s) => s.id == key,
      orElse: () => all.firstWhere((s) => s.id == defaultId),
    );
  }
}

