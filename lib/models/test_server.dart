class TestServer {
  const TestServer({
    required this.id,
    required this.name,
    required this.region,
    required this.probeUrl,
    required this.downloadUrl,
  });

  final String id;
  final String name;
  final String region; // e.g. 'ME' | 'EU' | 'US' | 'Global'

  /// Used for “real internet” check + ping timing.
  final String probeUrl;

  /// Used for approximate download test (small-ish payload).
  final String downloadUrl;
}

