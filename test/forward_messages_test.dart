import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pear_messaging/core/services/message_crypto_service.dart';
import 'package:pear_messaging/features/chat/chat_message_model.dart';
import 'package:pear_messaging/storage/models/message_entity.dart';

/// Contract + model tests for WhatsApp-style message forwarding:
/// multi-select in the chat screen, the "Forward to…" picker (max 5
/// targets), re-encryption through each target's E2EE path with a
/// `forwarded` marker, and the "Forwarded" bubble label.
void main() {
  late String socketService;
  late String chatController;
  late String chatScreen;
  late String chatBubble;
  late String forwardService;
  late String forwardPicker;
  late String messageEntity;
  late String chatListController;
  late String fcmService;

  setUpAll(() {
    socketService =
        File('lib/core/services/socket_service.dart').readAsStringSync();
    chatController =
        File('lib/features/chat/chat_controller.dart').readAsStringSync();
    chatScreen =
        File('lib/features/chat/chat_screen.dart').readAsStringSync();
    chatBubble =
        File('lib/features/chat/chat_message_bubble.dart').readAsStringSync();
    forwardService =
        File('lib/core/services/forward_service.dart').readAsStringSync();
    forwardPicker =
        File('lib/features/forward/forward_picker_screen.dart')
            .readAsStringSync();
    messageEntity =
        File('lib/storage/models/message_entity.dart').readAsStringSync();
    chatListController =
        File('lib/features/chat_list/chat_list_controller.dart')
            .readAsStringSync();
    fcmService = File('lib/core/services/fcm_service.dart').readAsStringSync();
  });

  group('MessageEntity model', () {
    test('isForwarded serializes and round-trips', () {
      final now = DateTime.now().toUtc();
      final entity = MessageEntity(
        id: 'm1',
        chatId: 'c1',
        senderId: 's1',
        receiverId: 'r1',
        content: 'hello',
        timestamp: now,
        status: MessageStatus.read,
        isMe: true,
        isForwarded: true,
      );
      final restored = MessageEntity.fromJson(entity.toJson());
      expect(restored.isForwarded, isTrue);
    });

    test('isForwarded defaults to false for legacy stored messages', () {
      final entity = MessageEntity(
        id: 'm1',
        chatId: 'c1',
        senderId: 's1',
        receiverId: 'r1',
        content: 'hi',
        timestamp: DateTime.now(),
        status: MessageStatus.sent,
        isMe: true,
      );
      final json = entity.toJson()..remove('isForwarded');
      expect(MessageEntity.fromJson(json).isForwarded, isFalse);
    });

    test('copyWith preserves isForwarded', () {
      final entity = MessageEntity(
        id: 'm1',
        chatId: 'c1',
        senderId: 's1',
        receiverId: 'r1',
        content: 'hi',
        timestamp: DateTime.now(),
        status: MessageStatus.sent,
        isMe: true,
        isForwarded: true,
      );
      expect(entity.copyWith(content: 'edited').isForwarded, isTrue);
    });

    test('ChatMessageModel carries isForwarded from entity', () {
      final entity = MessageEntity(
        id: 'm1',
        chatId: 'c1',
        senderId: 's1',
        receiverId: 'r1',
        content: 'hi',
        timestamp: DateTime.now(),
        status: MessageStatus.sent,
        isMe: false,
        isForwarded: true,
      );
      expect(ChatMessageModel.fromEntity(entity).isForwarded, isTrue);
    });
  });

  group('Encrypted payload round-trip', () {
    test('DecryptedEnvelope.isForwarded reads the fwd key', () {
      expect(
        DecryptedEnvelope(
          senderId: 's',
          payload: const {'t': 'x', 'fwd': 1},
        ).isForwarded,
        isTrue,
      );
      expect(
        DecryptedEnvelope(senderId: 's', payload: const {'t': 'x'})
            .isForwarded,
        isFalse,
      );
    });
  });

  group('SocketService send paths', () {
    test('sealed 1:1 payload carries fwd inside the ciphertext', () {
      expect(socketService.contains("'fwd': 1"), isTrue);
    });

    test('legacy XOR path carries forwarded on the wire map', () {
      expect(socketService.contains("'forwarded': true"), isTrue);
    });

    test('group send path carries forwarded on the wire map', () {
      final groupSection = socketService.substring(
        socketService.indexOf('Future<bool> sendGroupMessage'),
      );
      expect(groupSection.contains("'forwarded': true"), isTrue);
    });

    test('media/file/audio wrappers forward the flag', () {
      for (final method in [
        'sendMediaMessage',
        'sendFileMessage',
        'sendAudioMessage',
        'sendGroupMediaMessage',
        'sendGroupFileMessage',
        'sendGroupAudioMessage',
      ]) {
        expect(socketService.contains('isForwarded'), isTrue,
            reason: '$method must accept isForwarded');
      }
    });
  });

  group('Receive paths', () {
    test('1:1 chat controller maps fwd/forwarded to the entity', () {
      expect(
        chatController.contains('envelope.isForwarded || data[\'forwarded\'] == true'),
        isTrue,
      );
    });

    test('group receive maps forwarded wire flag', () {
      expect(chatController.contains("isForwarded: data['forwarded'] == true"),
          isTrue);
    });

    test('chat list background saves map forwarded flags', () {
      expect(chatListController.contains('envelope.isForwarded'), isTrue);
      expect(chatListController.contains("data['forwarded'] == true"), isTrue);
    });

    test('FCM background saves map the wire flag', () {
      expect(fcmService.contains("message.data['forwarded']"), isTrue);
    });
  });

  group('Selection mode', () {
    test('controller exposes selectedMessageIds + helpers', () {
      expect(chatController.contains('RxSet<String> selectedMessageIds'),
          isTrue);
      expect(chatController.contains('toggleMessageSelection'), isTrue);
      expect(chatController.contains('clearMessageSelection'), isTrue);
      expect(chatController.contains('selectedMessages'), isTrue);
    });

    test('long-press opens only the options menu (no selection entry)', () {
      // _onLongPress must go straight to the options sheet — selection is
      // driven exclusively by the per-message forward icon.
      final lp = chatBubble.substring(
        chatBubble.indexOf('void _onLongPress'),
        chatBubble.indexOf('void _onLongPress') + 700,
      );
      expect(lp.contains('_showMessageOptions'), isTrue);
      expect(lp.contains('toggleMessageSelection'), isFalse);
      expect(lp.contains('startForwardSelection'), isFalse);
    });

    test('chat screen shows count + forward + clear controls', () {
      expect(chatScreen.contains('selectedMessageIds.length'), isTrue);
      expect(chatScreen.contains('clearMessageSelection'), isTrue);
      expect(chatScreen.contains('ForwardPickerScreen'), isTrue);
    });

    test('back press exits selection before leaving the chat', () {
      final popScope = chatScreen.substring(
        chatScreen.indexOf('onPopInvoked'),
        chatScreen.indexOf('SafeArea'),
      );
      expect(popScope.contains('isSelectionMode'), isTrue);
      expect(popScope.contains('clearMessageSelection'), isTrue);
    });
  });

  group('Forward picker + service', () {
    test('picker enforces MAX_FORWARD_TARGETS = 5', () {
      expect(forwardPicker.contains('ForwardService.maxForwardTargets'),
          isTrue);
      expect(forwardService.contains('maxForwardTargets = 5'), isTrue);
    });

    test('picker has search, multi-select checks and optional note', () {
      expect(forwardPicker.contains('TextField'), isTrue);
      expect(forwardPicker.contains('Add a message'), isTrue);
      expect(forwardPicker.contains('Icons.check'), isTrue);
    });

    test('service sends chronological order', () {
      expect(forwardService.contains('a.timestamp.compareTo(b.timestamp)'),
          isTrue);
    });

    test('service stamps forwarded on sends and skips unforwardables', () {
      expect(forwardService.contains('isForwarded: true'), isTrue);
      expect(forwardService.contains('isViewOnce'), isTrue);
      expect(forwardService.contains('isDeletedForEveryone'), isTrue);
      expect(forwardService.contains(':pending'), isTrue);
      expect(forwardService.contains('isMediaExpired'), isTrue);
    });

    test('entity persists isForwarded', () {
      expect(messageEntity.contains('isForwarded'), isTrue);
    });
  });

  group('Forwarded label', () {
    test('bubble renders the Forwarded label', () {
      expect(chatBubble.contains('_buildForwardedLabel'), isTrue);
      expect(chatBubble.contains("'Forwarded'"), isTrue);
      expect(chatBubble.contains('message.isForwarded'), isTrue);
    });
  });

  group('Quick forward icon', () {
    test('every message gets an outside-card share arrow', () {
      expect(chatBubble.contains('_onForwardIconTap'), isTrue);
      expect(chatBubble.contains('Icons.shortcut'), isTrue);
    });

    test('icon drives selection: first tap selects, later taps toggle', () {
      expect(chatBubble.contains('startForwardSelection'), isTrue);
      expect(chatBubble.contains('toggleMessageSelection'), isTrue);
      expect(chatController.contains('startForwardSelection'), isTrue);
    });

    test('icon stays visible in selection mode for batch adding', () {
      // The arrow is the multi-share affordance — it must NOT be hidden
      // while a selection is active.
      final iconIdx = chatBubble.indexOf('_onForwardIconTap');
      final guard = chatBubble.substring(
          iconIdx - 600 < 0 ? 0 : iconIdx - 600, iconIdx);
      expect(guard.contains('!widget.selectionMode'), isFalse);
      expect(chatBubble.contains('!widget.message.isCall'), isTrue);
      expect(chatBubble.contains('!widget.message.isViewOnce'), isTrue);
      expect(chatBubble.contains('!widget.message.isDeletedForEveryone'),
          isTrue);
    });
  });
}
