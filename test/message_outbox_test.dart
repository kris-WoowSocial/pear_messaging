import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Contract tests for WhatsApp-style outgoing-message reliability:
/// clock icon until server ack, automatic retries while connected,
/// offline messages keep the clock and flush on reconnect, and the
/// failed state offers a manual resend. Also covers the server-side
/// status-receipt queue that prevents delivered/read ticks from being
/// lost while the sender is offline.
void main() {
  late String chatController;
  late String chatListController;
  late String outboxService;
  late String bubble;
  late String chatHandlers;
  late String connectionJs;
  late String statusReceipt;

  setUpAll(() {
    chatController =
        File('lib/features/chat/chat_controller.dart').readAsStringSync();
    chatListController =
        File('lib/features/chat_list/chat_list_controller.dart')
            .readAsStringSync();
    outboxService =
        File('lib/core/services/message_outbox_service.dart')
            .readAsStringSync();
    bubble =
        File('lib/features/chat/chat_message_bubble.dart').readAsStringSync();
    chatHandlers = File('../vant_chatting/server/src/sockets/chat.handlers.js')
        .readAsStringSync();
    connectionJs =
        File('../vant_chatting/server/src/sockets/connection.js')
            .readAsStringSync();
    statusReceipt = File(
            '../vant_chatting/server/src/services/status_receipt.service.js')
        .readAsStringSync();
  });

  group('Client: auto-retry keeps the clock until server ack', () {
    test('auto-retry budget exists and is bounded', () {
      expect(chatController.contains('_maxAutoRetries'), isTrue);
      expect(chatController.contains('_messageRetryAttempts'), isTrue);
    });

    test('timeout routes through _handleMessageTimeout, not instant fail',
        () {
      expect(chatController.contains('_handleMessageTimeout'), isTrue);
      // The Timer callback must delegate — a direct failed-write here
      // would skip auto-retry entirely.
      final timerIdx = chatController.indexOf('_messageTimeouts[messageId] =');
      final cb = chatController.substring(timerIdx, timerIdx + 300);
      expect(cb.contains('_handleMessageTimeout(messageId)'), isTrue);
    });

    test('offline timeout reschedules instead of failing (clock stays)', () {
      final fnStart =
          chatController.indexOf('void _handleMessageTimeout');
      final fn = chatController.substring(fnStart, fnStart + 4000);
      expect(fn.contains('!_socketService.isConnected.value'), isTrue);
      expect(fn.contains('_scheduleMessageTimeout(messageId)'), isTrue);
    });

    test('failed only after retry budget exhausted', () {
      final fnStart =
          chatController.indexOf('void _handleMessageTimeout');
      final fn = chatController.substring(fnStart, fnStart + 4000);
      expect(fn.contains('attempts > _maxAutoRetries'), isTrue);
      expect(fn.contains('MessageStatus.failed'), isTrue);
    });

    test('terminal statuses clear the retry budget', () {
      expect(chatController.contains('_messageRetryAttempts.remove'), isTrue);
      // Cleared on dispose too — no leaked counters across chats.
      expect(
          chatController.contains('_messageRetryAttempts.clear()'), isTrue);
    });

    test('manual resend resets the auto-retry budget', () {
      final retryIdx = chatController.indexOf('retrySendMessage');
      final fn = chatController.substring(retryIdx, retryIdx + 3000);
      expect(fn.contains('_messageRetryAttempts.remove(messageId)'), isTrue);
    });
  });

  group('Client: outbox resend covers every message type', () {
    test('shared outbox service handles image/file/audio/text', () {
      expect(outboxService.contains('sendMediaMessage'), isTrue);
      expect(outboxService.contains('sendGroupMediaMessage'), isTrue);
      expect(outboxService.contains('sendFileMessage'), isTrue);
      expect(outboxService.contains('sendGroupFileMessage'), isTrue);
      expect(outboxService.contains('sendAudioMessage'), isTrue);
      expect(outboxService.contains('sendGroupAudioMessage'), isTrue);
      expect(outboxService.contains('sendMessage('), isTrue);
      expect(outboxService.contains('sendGroupMessage('), isTrue);
    });

    test('outbox skips still-uploading placeholders', () {
      expect(outboxService.contains(":pending"), isTrue);
    });

    test('chat flush delegates to the shared resend path', () {
      final flushIdx = chatController.indexOf('Future<void> _flushOutbox');
      final fn = chatController.substring(flushIdx, flushIdx + 2000);
      expect(fn.contains('_resendChatMessage'), isTrue);
    });

    test('chat resend resolves the stored entity for resend', () {
      final fnStart = chatController.indexOf('_resendChatMessage');
      final fn = chatController.substring(fnStart, fnStart + 2500);
      expect(fn.contains('MessageOutboxService'), isTrue);
      expect(fn.contains('resendMessage'), isTrue);
    });

    test('global flush covers chats with no open screen', () {
      expect(chatListController.contains('_flushAllChatOutboxes'), isTrue);
      // Triggered on every reconnect, not just chat-open.
      expect(chatListController.contains('ever(_socketService.isConnected'),
          isTrue);
      // Scans persisted 'sending' messages across all chats.
      expect(chatListController.contains('MessageStatus.sending'), isTrue);
      expect(chatListController.contains('getAllChats'), isTrue);
    });
  });

  group('Client: WhatsApp-style status UI', () {
    test('sending shows clock, sent single check, delivered double', () {
      expect(bubble.contains('MessageStatus.sending'), isTrue);
      expect(bubble.contains('Icons.access_time'), isTrue);
      expect(bubble.contains('Icons.check,'), isTrue);
      expect(bubble.contains('Icons.done_all'), isTrue);
    });

    test('failed shows red badge and a resend affordance', () {
      expect(bubble.contains('MessageStatus.failed'), isTrue);
      expect(bubble.contains('retrySendMessage'), isTrue);
      expect(bubble.contains('BoxShape.circle'), isTrue);
    });
  });

  group('Server: status receipts survive sender-offline acks', () {
    test('receipt service queues and drains per-device', () {
      expect(statusReceipt.contains('pushReceipt'), isTrue);
      expect(statusReceipt.contains('drainReceipts'), isTrue);
      expect(statusReceipt.contains('status:'), isTrue);
    });

    String sliceFrom(String src, String marker, int len) {
      final i = src.indexOf(marker);
      return src.substring(i, (i + len).clamp(0, src.length));
    }

    test('message_ack queues delivered receipt when sender offline', () {
      final fn = sliceFrom(
          chatHandlers, 'async function handleMessageAck', 9000);
      expect(fn.contains('pushReceipt'), isTrue);
      expect(fn.contains('MESSAGE_STATUS.DELIVERED'), isTrue);
    });

    test('read_ack queues read receipt when sender offline', () {
      final fn =
          sliceFrom(chatHandlers, 'async function handleReadAck', 6000);
      expect(fn.contains('pushReceipt'), isTrue);
      expect(fn.contains('MESSAGE_STATUS.READ'), isTrue);
    });

    test('ack resolves sender from replay-queue entries too', () {
      // queueMessageForReplay stores senderDeviceId (not originalSender) —
      // without the fallback, acks for live-delivered messages lose the
      // sender after a server restart empties messageSenderMap.
      final fn = sliceFrom(
          chatHandlers, 'async function handleMessageAck', 9000);
      expect(fn.contains('deletedFromCache.senderDeviceId'), isTrue);
    });

    test('register replays drained receipts as message_status', () {
      expect(connectionJs.contains('drainReceipts'), isTrue);
      expect(connectionJs.contains('SERVER_EVENTS.MESSAGE_STATUS'), isTrue);
    });
  });
}
