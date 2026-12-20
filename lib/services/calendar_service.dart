import 'dart:io';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// Launches native Android Calendar insert intent (zero permissions) or falls
/// back to sharing an .ics calendar event file on other platforms.
class CalendarService {
  static const MethodChannel _channel =
      MethodChannel('com.mochirondesu.lap_deck/platform');

  static Future<bool> addQuotaResetEvent({
    required String title,
    required String description,
    required DateTime resetTimeUtc,
    Duration duration = const Duration(minutes: 15),
  }) async {
    final startLocal = resetTimeUtc.toLocal();
    final endLocal = startLocal.add(duration);

    if (Platform.isAndroid) {
      try {
        final ok = await _channel.invokeMethod<bool>('addCalendarEvent', {
          'title': title,
          'description': description,
          'beginTimeMs': startLocal.millisecondsSinceEpoch,
          'endTimeMs': endLocal.millisecondsSinceEpoch,
        });
        if (ok == true) return true;
      } catch (_) {
        // Fall through to .ics share fallback
      }
    }

    // Fallback: generate a standard RFC 5545 .ics file and share it
    try {
      final ics = _buildIcsContent(
        title: title,
        description: description,
        startUtc: resetTimeUtc.toUtc(),
        endUtc: resetTimeUtc.toUtc().add(duration),
      );
      final dir = await getTemporaryDirectory();
      final safeName = title
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
          .replaceAll(RegExp(r'^_|_$'), '');
      final file = File('${dir.path}/${safeName}_reset.ics');
      await file.writeAsString(ics);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'text/calendar')],
          subject: title,
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  static String _fmtUtc(DateTime dt) =>
      DateFormat("yyyyMMdd'T'HHmmss'Z'").format(dt.toUtc());

  static String _escapeIcs(String text) => text
      .replaceAll('\\', '\\\\')
      .replaceAll('\n', '\\n')
      .replaceAll(',', '\\,')
      .replaceAll(';', '\\;');

  static String _buildIcsContent({
    required String title,
    required String description,
    required DateTime startUtc,
    required DateTime endUtc,
  }) {
    final now = _fmtUtc(DateTime.now().toUtc());
    final uid = 'lapdeck-quota-${startUtc.millisecondsSinceEpoch}@lapdeck';
    return [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'PRODID:-//LapDeck//Antigravity Quota//EN',
      'BEGIN:VEVENT',
      'UID:$uid',
      'DTSTAMP:$now',
      'DTSTART:${_fmtUtc(startUtc)}',
      'DTEND:${_fmtUtc(endUtc)}',
      'SUMMARY:${_escapeIcs(title)}',
      'DESCRIPTION:${_escapeIcs(description)}',
      'BEGIN:VALARM',
      'ACTION:DISPLAY',
      'DESCRIPTION:${_escapeIcs(title)}',
      'TRIGGER:-PT5M',
      'END:VALARM',
      'END:VEVENT',
      'END:VCALENDAR',
      '',
    ].join('\r\n');
  }
}
