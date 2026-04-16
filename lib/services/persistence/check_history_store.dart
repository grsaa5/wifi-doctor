import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../models/check_report.dart';

const _kHistory = 'wd_check_history';
const _kLast = 'wd_last_report';

class CheckHistoryStore {
  CheckHistoryStore(this._prefs);

  final SharedPreferences _prefs;
  static const int maxEntries = 20;

  Future<List<CheckReport>> loadHistory() async {
    final raw = _prefs.getString(_kHistory);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .map((e) => CheckReport.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> append(CheckReport report) async {
    final list = await loadHistory();
    list.insert(0, report);
    if (list.length > maxEntries) {
      list.removeRange(maxEntries, list.length);
    }
    await _prefs.setString(
      _kHistory,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
    await _prefs.setString(_kLast, jsonEncode(report.toJson()));
  }

  Future<CheckReport?> loadLastReport() async {
    final raw = _prefs.getString(_kLast);
    if (raw == null || raw.isEmpty) return null;
    try {
      return CheckReport.fromJson(
        Map<String, dynamic>.from(jsonDecode(raw) as Map),
      );
    } catch (_) {
      return null;
    }
  }

  static Future<CheckReport?> readLastReport(SharedPreferences prefs) async {
    final raw = prefs.getString(_kLast);
    if (raw == null || raw.isEmpty) return null;
    try {
      return CheckReport.fromJson(
        Map<String, dynamic>.from(jsonDecode(raw) as Map),
      );
    } catch (_) {
      return null;
    }
  }
}
