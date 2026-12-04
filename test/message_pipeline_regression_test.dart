import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Regression tests for "push notification arrived but the message never
/// appeared in the chat thread". Covers the three confirmed root causes:
///
///  1. Server: live socket delivery to a zombie connection was never
///     queued for pending_messages replay — the emit was lost forever.
///  2. Client: pending_messages replay ACKed every message unconditionally,
///     so a transient decrypt failure (identity announce / ratchet not
///     ready right after register) permanently deleted the queue entry.
///  3. Client: decrypt failures poisoned the processed-message dedup sets,
///     and group decrypt failures persisted a '🔒 Encrypted message'
///     placeholder that shadowed the real content via messageExists.
void main() {
  late String chatHandlers;
  late String chatListController;
  late String chatController;
  late String socketService;
  late String pipelineLog;
  late String fcmService;

  setUpAll(() {
    chatHandlers = File('../vant_chatting/server/src/sockets/chat.handlers.js')
        .readAsStringSync();
    chatListController =
        File('lib/features/chat_list/chat_list_controller.dart')
            .readAsStringSync();
    chatController =
        File('lib/features/chat/chat_controller.dart').readAsStringSync();
    socketService =
        File('lib/core/services/socket_service.dart').readAsStringSync();
    pipelineLog =
        File('lib/core/utils/message_pipeline_log.dart').readAsStringSync();
    fcmService = File('lib/core/services/fcm_service.dart').readAsStringSync();
  });

  group('Server: live delivery is replay-queued (zombie socket fix)', () {
    test('queueMessageForReplay exists and stores via ElastiCache', () {
      expect(chatHandlers.contains('queueMessageForReplay'), isTrue);
      expect(
        chatHandlers.contains('elasticacheMessageService.storeMessage'),
        isTrue,
      );
    });

    test('replay copy is queued BEFORE the live socket emit', () {
      final emitIdx = chatHandlers.indexOf(
          'recipientSocket.emit(SERVER_EVENTS.RECEIVE_MESSAGE');
      final queueIdx = chatHandlers.lastIndexOf(
          'await queueMessageForReplay', emitIdx);
      final fnStart =
          chatHandlers.lastIndexOf('if (recipientSocket) {', emitIdx);
      expect(queueIdx, greaterThan(fnStart));
      expect(queueIdx, lessThan(emitIdx));
    });

    test('replay queue write is silent (no sender-facing status emits)', () {
      final fn = chatHandlers.substring(
        chatHandlers.indexOf('async function queueMessageForReplay'),
        chatHandlers.indexOf('async function storeMessageOffline'),
      );
      expect(fn.contains('MESSAGE_STATUS'), isFalse);
      expect(fn.contains('USER_OFFLINE'), isFalse);
    });

    test('message_ack still deletes the replay entry', () {
      expect(
        chatHandlers.contains('elasticacheMessageService.deleteMessage'),
        isTrue,
      );
    });
  });

  group('Client: pending replay acks only persisted messages', () {
    test('chat list pending handler gates acks on _messageExists', () {
      final pending = chatListController.substring(
        chatListController.indexOf('_handlePendingMessages'),
      );
      expect(pending.contains('if (_messageExists(messageId)) {\n        messageIdsToAck.add'), isTrue);
      expect(pending.contains('not persisted — leaving queued'), isTrue);
    });

    test('unpersisted pending messages get a delayed retry', () {
      expect(chatListController.contains('unprocessed'), isTrue);
      expect(chatListController.contains('Scheduling retry'), isTrue);
      expect(
        chatListController.contains('Duration(seconds: 8)'),
        isTrue,
      );
    });

    test('socket_service fallback path also gates acks on persistence', () {
      final proc = socketService.substring(
        socketService.indexOf('Future<void> processPendingMessages'),
      );
      expect(proc.contains('messageExists(messageId)'), isTrue);
      expect(proc.contains('sendMessageAck(messageId)'), isTrue);
    });
  });

  group('Client: decrypt failures never poison dedup or storage', () {
    test('1:1 handler removes messageId from processed set on decrypt fail', () {
      expect(
        chatListController.contains('_processedMessageIds.remove(messageId)'),
        isTrue,
      );
    });

    test('chat controller removes id from in-flight set on decrypt fail', () {
      expect(
        chatController.contains('_processingMessageIds.remove(incomingMessageId)'),
        isTrue,
      );
    });

    test('group decrypt failure drops instead of storing placeholder', () {
      // Both receive paths must null-check decryptForGroup before saving —
      // '🔒 Encrypted message' must never reach storage.
      expect(chatListController.contains('decrypted == null'), isTrue);
      expect(chatController.contains('decrypted == null'), isTrue);
      final clGroup = chatListController.substring(
        chatListController.indexOf('decryptForGroup'),
      );
      expect(clGroup.contains("??\n            '🔒 Encrypted message'"), isFalse);
    });
  });

  group('Diagnostics: structured pipeline checkpoints', () {
    test('pipelineLog is release-safe (kDebugMode gated)', () {
      expect(pipelineLog.contains('kDebugMode'), isTrue);
      expect(pipelineLog.contains('MSGPIPE stage='), isTrue);
    });

    test('checkpoints exist across the pipeline', () {
      expect(fcmService.contains("pipelineLog('push_received'"), isTrue);
      expect(socketService.contains("pipelineLog('socket_connected'"), isTrue);
      expect(socketService.contains("pipelineLog('sync_requested'"), isTrue);
      expect(socketService.contains("pipelineLog('envelope_received'"), isTrue);
      expect(chatListController.contains("pipelineLog('decrypt_result'"), isTrue);
      expect(chatListController.contains("pipelineLog('db_persisted'"), isTrue);
      expect(chatController.contains("pipelineLog('ui_state_emitted'"), isTrue);
    });

    test('pipelineLog truncates message ids and logs no content', () {
      expect(pipelineLog.contains('substring(0, 8)'), isTrue);
      expect(pipelineLog.contains('content'), isFalse);
    });
  });
}
