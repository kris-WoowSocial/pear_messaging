import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../../features/chat/chat_controller.dart';
import '../../features/chat/chat_message_model.dart';
import '../../features/chat_list/chat_list_controller.dart';
import '../../storage/models/chat_entity.dart';
import '../../storage/models/message_entity.dart';
import 'local_storage_service.dart';
import 'socket_service.dart';

/// Why a single message could not be forwarded.
enum ForwardSkipReason {
  /// Call cards, system notices, tombstones and view-once tiles are not
  /// forwardable by design.
  unsupportedType,

  /// Still uploading — content is `*:pending`, no media ref exists yet.
  stillUploading,

  /// The media token's server-side lifetime has lapsed — the recipient
  /// would only get a dead download link.
  mediaExpired,
}

class ForwardSkip {
  ForwardSkip(this.messageId, this.reason);
  final String messageId;
  final ForwardSkipReason reason;
}

class ForwardTargetResult {
  ForwardTargetResult({required this.chatId});

  final String chatId;
  int sent = 0;
  int failed = 0;
  final List<ForwardSkip> skipped = [];
}

class ForwardSummary {
  final List<ForwardTargetResult> targets = [];

  int get sentCount => targets.fold(0, (a, t) => a + t.sent);
  int get failedCount => targets.fold(0, (a, t) => a + t.failed);

  /// First skip reason worth surfacing to the user, if any.
  String? get failureHint {
    for (final t in targets) {
      for (final s in t.skipped) {
        switch (s.reason) {
          case ForwardSkipReason.stillUploading:
            return 'Some items are still uploading.';
          case ForwardSkipReason.mediaExpired:
            return 'Some media is no longer available.';
          case ForwardSkipReason.unsupportedType:
            return 'Some items can\'t be forwarded.';
        }
      }
    }
    return null;
  }
}

/// Cross-chat message forwarding (WhatsApp-style).
///
/// Re-encrypts each message through the TARGET chat's own E2EE send path —
/// `v3s:`/`v2s:` sealed pairwise for 1:1, `v2g:`/`v3g:` sender-key frames
/// for groups — stamping `forwarded: true` (`fwd` inside the sealed
/// payload, `forwarded` on the group/legacy wire map) so receivers render
/// the "Forwarded" label. Media forwards reuse the existing media ref
/// (`FILE:`/`MEDIA:`/`AUDIO:` content) — no re-upload.
class ForwardService extends GetxService {
  /// WhatsApp parity: a forward batch may target at most 5 chats.
  static const int maxForwardTargets = 5;

  final _uuid = const Uuid();

  LocalStorageService get _storage => Get.find<LocalStorageService>();
  SocketService get _socket => Get.find<SocketService>();

  /// Forward [messages] (re-sorted chronologically) into each target chat.
  /// Sends [note] as a normal text message afterward in each target.
  /// Returns a per-target summary — partial failures never abort the batch.
  Future<ForwardSummary> forwardMessages({
    required List<ChatMessageModel> messages,
    required List<ChatEntity> targets,
    String? note,
  }) async {
    final summary = ForwardSummary();
    final myDeviceId = _storage.deviceId ?? '';
    final trimmedNote = note?.trim() ?? '';

    final ordered = List<ChatMessageModel>.from(messages)
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));

    for (final target in targets) {
      final result = ForwardTargetResult(chatId: target.id);
      summary.targets.add(result);

      final memberIds = target.isGroupChat
          ? target.members
              .map((m) => m.deviceId)
              .where((id) => id.isNotEmpty)
              .toList()
          : const <String>[];

      // Disappearing-message timer belongs to the TARGET chat — stamp the
      // sender-side expiry from its timer, not the source chat's.
      final expiresAt = target.disappearingAfterSeconds > 0
          ? DateTime.now().millisecondsSinceEpoch +
              target.disappearingAfterSeconds * 1000
          : null;

      for (final msg in ordered) {
        final skip = _skipReason(msg);
        if (skip != null) {
          result.failed++;
          result.skipped.add(ForwardSkip(msg.id, skip));
          continue;
        }

        final sent = await _forwardOne(
          msg,
          target: target,
          memberIds: memberIds,
          myDeviceId: myDeviceId,
          expiresAt: expiresAt,
        );
        if (sent) {
          result.sent++;
        } else {
          result.failed++;
        }
      }

      // Optional user-typed note — a normal message, not marked forwarded.
      if (trimmedNote.isNotEmpty) {
        await _sendText(
          trimmedNote,
          target: target,
          memberIds: memberIds,
          myDeviceId: myDeviceId,
          expiresAt: expiresAt,
          isForwarded: false,
        );
      }

      await _refreshChatList(target.id);
    }

    return summary;
  }

  /// Null = forwardable; otherwise the reason it must be skipped.
  ForwardSkipReason? _skipReason(ChatMessageModel msg) {
    if (msg.isCall ||
        msg.type == MessageType.system ||
        msg.isDeletedForEveryone ||
        msg.isViewOnce) {
      return ForwardSkipReason.unsupportedType;
    }
    // `X:pending` content means the upload hasn't finished — no media ref.
    if (msg.content.endsWith(':pending')) {
      return ForwardSkipReason.stillUploading;
    }
    if ((msg.isImage || msg.isFile || msg.isAudio) && msg.isMediaExpired) {
      return ForwardSkipReason.mediaExpired;
    }
    return null;
  }

  /// Persist + send one forwarded message into [target].
  Future<bool> _forwardOne(
    ChatMessageModel msg, {
    required ChatEntity target,
    required List<String> memberIds,
    required String myDeviceId,
    required int? expiresAt,
  }) async {
    final entity = _newEntity(
      msg,
      target: target,
      myDeviceId: myDeviceId,
      expiresAt: expiresAt,
      isForwarded: true,
    );
    await _storage.saveMessage(entity);
    _mirrorToOpenChat(entity, target.id);

    try {
      if (target.isGroupChat) {
        return await _socket.sendGroupMessage(
          groupId: target.id,
          messageId: entity.id,
          payload: msg.content,
          messageType: _wireType(msg),
          memberIds: memberIds,
          fileName: msg.fileName,
          fileSize: msg.fileSize,
          isCompressed: msg.isCompressed,
          duration: msg.audioDuration,
          waveformData: msg.waveformData,
          isForwarded: true,
        );
      }
      return await _socket.sendMessage(
        messageId: entity.id,
        recipientDeviceId: target.id,
        content: msg.content,
        fileName: msg.fileName,
        fileSize: msg.fileSize,
        isCompressed: msg.isCompressed,
        duration: msg.audioDuration,
        waveformData: msg.waveformData,
        expiresAt: expiresAt,
        isForwarded: true,
      );
    } catch (e) {
      debugPrint('❌ Forward send failed for ${entity.id}: $e');
      return false;
    }
  }

  /// Persist + send a plain text message (the optional forward note).
  Future<void> _sendText(
    String text, {
    required ChatEntity target,
    required List<String> memberIds,
    required String myDeviceId,
    required int? expiresAt,
    required bool isForwarded,
  }) async {
    final entity = MessageEntity(
      id: _uuid.v4(),
      chatId: target.id,
      senderId: myDeviceId,
      receiverId: target.id,
      content: text,
      timestamp: DateTime.now(),
      status: MessageStatus.sending,
      isMe: true,
      expiresAt: expiresAt,
      isForwarded: isForwarded,
    );
    await _storage.saveMessage(entity);
    _mirrorToOpenChat(entity, target.id);

    try {
      if (target.isGroupChat) {
        await _socket.sendGroupMessage(
          groupId: target.id,
          messageId: entity.id,
          payload: text,
          messageType: 'text',
          memberIds: memberIds,
          isForwarded: isForwarded,
        );
      } else {
        await _socket.sendMessage(
          messageId: entity.id,
          recipientDeviceId: target.id,
          content: text,
          expiresAt: expiresAt,
          isForwarded: isForwarded,
        );
      }
    } catch (e) {
      debugPrint('❌ Forward note send failed for ${entity.id}: $e');
    }
  }

  /// Build the stored copy of a forwarded message — same content/type/media
  /// metadata, new id/timestamp, no reply chain or reactions carried over.
  MessageEntity _newEntity(
    ChatMessageModel msg, {
    required ChatEntity target,
    required String myDeviceId,
    required int? expiresAt,
    required bool isForwarded,
  }) {
    return MessageEntity(
      id: _uuid.v4(),
      chatId: target.id,
      senderId: myDeviceId,
      receiverId: target.id,
      content: msg.content,
      timestamp: DateTime.now(),
      status: MessageStatus.sending,
      isMe: true,
      type: msg.type,
      fileName: msg.fileName,
      fileSize: msg.fileSize,
      isCompressed: msg.isCompressed,
      audioDuration: msg.audioDuration,
      waveformData: msg.waveformData,
      expiresAt: expiresAt,
      isForwarded: isForwarded,
    );
  }

  /// `messageType` label the group wire map carries for receiver previews.
  String _wireType(ChatMessageModel msg) {
    if (msg.isAudio) return 'audio';
    if (msg.isFile) return 'file';
    if (msg.isImage) return 'image';
    return 'text';
  }

  /// If the target chat screen is currently open, append the bubble live.
  void _mirrorToOpenChat(MessageEntity entity, String targetId) {
    try {
      if (Get.isRegistered<ChatController>()) {
        final ctrl = Get.find<ChatController>();
        if (ctrl.chatId == targetId) {
          ctrl.appendIncomingEntity(entity);
          ctrl.scrollToBottom();
        }
      }
    } catch (_) {}
  }

  /// Bump the target's last-message preview and re-sort the chat list.
  Future<void> _refreshChatList(String chatId) async {
    final messages = await _storage.getChatMessages(chatId);
    if (messages.isEmpty) return;
    final latest = messages.last;
    final chat = _storage.getChat(chatId);
    if (chat != null) {
      await _storage.saveChat(chat.copyWith(
        lastMessage: _previewFor(latest),
        lastMessageTime: latest.timestamp,
      ));
    }
    if (Get.isRegistered<ChatListController>()) {
      Get.find<ChatListController>().loadChats();
    }
  }

  String _previewFor(MessageEntity m) {
    switch (m.type) {
      case MessageType.image:
        return '📷 Photo';
      case MessageType.file:
        return '📎 ${m.fileName ?? 'File'}';
      case MessageType.audio:
        return '🎤 Voice message';
      default:
        return m.content;
    }
  }
}
