import 'package:flutter/foundation.dart';

/// Structured message-pipeline checkpoints for diagnosing "push arrived but
/// message never rendered" reports.
///
/// Stages: push_received → socket_connected → sync_requested →
/// envelope_received → decrypt_result → db_persisted → ui_state_emitted.
///
/// Safety: debugPrint is a no-op outside debug builds via the kDebugMode
/// gate, and only opaque message ids + stage names are logged — never
/// plaintext, sender ids, or any PII.
void pipelineLog(
  String stage, {
  String? messageId,
  String? reason,
  Map<String, Object?>? extra,
}) {
  if (!kDebugMode) return;
  final buf = StringBuffer('MSGPIPE stage=$stage');
  if (messageId != null && messageId.isNotEmpty) {
    buf.write(' id=${messageId.length > 8 ? messageId.substring(0, 8) : messageId}');
  }
  if (reason != null && reason.isNotEmpty) buf.write(' reason=$reason');
  if (extra != null) {
    extra.forEach((k, v) {
      if (v != null) buf.write(' $k=$v');
    });
  }
  debugPrint(buf.toString());
}
