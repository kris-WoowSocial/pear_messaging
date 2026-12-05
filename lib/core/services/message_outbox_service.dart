import 'package:get/get.dart';

import '../../storage/models/message_entity.dart';
import 'socket_service.dart';

/// WhatsApp-style outgoing-message outbox.
///
/// Re-emits a persisted 'sending' [MessageEntity] through the correct
/// socket path for its type (text / image / file / audio, 1:1 or group).
/// Shared by ChatController (per-chat auto-retry + reconnect flush) and
/// ChatListController (global flush for chats with no open screen).
///
/// Delivery is idempotent: the messageId is reused, so a duplicate emit
/// is deduplicated by the recipient's messageExists check.
class MessageOutboxService extends GetxService {
  /// Returns true when the socket emit was accepted (the server will ack
  /// with 'sent'/'stored' via message_status). False means the send could
  /// not be attempted — offline, or a still-uploading placeholder.
  Future<bool> resendMessage({
    required MessageEntity message,
    required String chatId,
    required String recipientDeviceId,
    required bool isGroup,
    required List<String> memberIds,
  }) async {
    final socket = Get.find<SocketService>();
    if (!socket.isConnected.value) return false;

    final content = message.content;

    // Upload never finished — there is no token to resend.
    if (content.endsWith(':pending')) return false;

    final isImage = message.type == MessageType.image ||
        content.startsWith('MEDIA:') ||
        content.startsWith('IMAGE:');
    final isFile =
        message.type == MessageType.file || content.startsWith('FILE:');
    final isAudio =
        message.type == MessageType.audio || content.startsWith('AUDIO:');

    if (isImage) {
      final token = content.startsWith('MEDIA:')
          ? content.substring(6)
          : content.startsWith('IMAGE:')
              ? content.substring(6)
              : content;
      if (isGroup) {
        return socket.sendGroupMediaMessage(
          groupId: chatId,
          messageId: message.id,
          mediaToken: token,
          memberIds: memberIds,
        );
      }
      return socket.sendMediaMessage(
        messageId: message.id,
        recipientDeviceId: recipientDeviceId,
        mediaToken: token,
        expiresAt: message.expiresAt,
        isViewOnce: message.isViewOnce,
        isForwarded: message.isForwarded,
      );
    }

    if (isFile) {
      final token =
          content.startsWith('FILE:') ? content.substring(5) : content;
      if (isGroup) {
        return socket.sendGroupFileMessage(
          groupId: chatId,
          messageId: message.id,
          mediaToken: token,
          fileName: message.fileName ?? 'file',
          fileSize: message.fileSize ?? 0,
          memberIds: memberIds,
          isCompressed: message.isCompressed ?? false,
          isForwarded: message.isForwarded,
        );
      }
      return socket.sendFileMessage(
        messageId: message.id,
        recipientDeviceId: recipientDeviceId,
        mediaToken: token,
        fileName: message.fileName ?? 'file',
        fileSize: message.fileSize ?? 0,
        isCompressed: message.isCompressed ?? false,
        expiresAt: message.expiresAt,
        isForwarded: message.isForwarded,
      );
    }

    if (isAudio) {
      final token =
          content.startsWith('AUDIO:') ? content.substring(6) : content;
      final duration = message.audioDuration ?? 0;
      if (isGroup) {
        return socket.sendGroupAudioMessage(
          groupId: chatId,
          messageId: message.id,
          mediaToken: token,
          duration: duration,
          memberIds: memberIds,
          waveformData: message.waveformData,
          isForwarded: message.isForwarded,
        );
      }
      return socket.sendAudioMessage(
        messageId: message.id,
        recipientDeviceId: recipientDeviceId,
        mediaToken: token,
        duration: duration,
        waveformData: message.waveformData,
        expiresAt: message.expiresAt,
        isForwarded: message.isForwarded,
      );
    }

    // Text / link / other — re-emit the stored content verbatim.
    if (isGroup) {
      return socket.sendGroupMessage(
        groupId: chatId,
        messageId: message.id,
        payload: content,
        messageType: 'text',
        memberIds: memberIds,
      );
    }
    return socket.sendMessage(
      messageId: message.id,
      recipientDeviceId: recipientDeviceId,
      content: content,
      expiresAt: message.expiresAt,
      isForwarded: message.isForwarded,
    );
  }
}
