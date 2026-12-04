import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:pear_messaging/core/services/api_service.dart';
import 'package:pear_messaging/core/services/fcm_service.dart';
import 'package:pear_messaging/storage/models/connection_request_entity.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants/app_colors.dart';
import '../../core/constants/app_sizes.dart';
import '../../core/services/deep_link_service.dart';
import '../../core/services/group_crypto_service.dart';
import '../../core/services/local_storage_service.dart';
import '../../core/services/membership_service.dart';
import '../../core/services/message_outbox_service.dart';
import '../../core/services/socket_service.dart';
import '../../core/services/user_profile_cache.dart';
import '../../core/services/badge_service.dart';
import '../../core/services/caller_name_resolver.dart';
import '../../core/services/invitation_storage_service.dart';
import '../../core/services/local_auth_service.dart';
import '../../core/services/username_service.dart';
import '../../core/services/username_sync_service.dart';
import '../../core/utils/message_pipeline_log.dart';
import '../../core/utils/string_utils.dart';
import '../../storage/models/chat_entity.dart';
import '../../storage/models/message_entity.dart';
import '../../storage/models/reply_to_entity.dart';
import 'chat_list_model.dart';
import '../../routes/app_routes.dart';

// Use foundation debugPrint to avoid conflicts
import 'package:flutter/foundation.dart' as foundation;

class ChatListController extends GetxController {
  final LocalStorageService _storageService = Get.find();
  final SocketService _socketService = Get.find();
  final ApiService _apiService = ApiService.to;

  final TextEditingController searchController = TextEditingController();
  final TextEditingController userNameController = TextEditingController();
  final RxList<ChatListModel> chats = <ChatListModel>[].obs;
  final RxList<ChatListModel> filteredChats = <ChatListModel>[].obs;

  /// Locked chats — hidden from `chats`/`filteredChats`, surfaced only via
  /// the biometric-gated "Locked chats" entry point.
  final RxList<ChatListModel> lockedChats = <ChatListModel>[].obs;
  bool get hasLockedChats => lockedChats.isNotEmpty;
  final RxList<ConnectionRequestEntity> pendingConnectionRequests =
      <ConnectionRequestEntity>[].obs;
  final Uuid _uuid = const Uuid();
  final Set<String> _processedMessageIds = <String>{};

  // User name editing state
  final RxBool isEditingName = false.obs;
  final RxString currentUserName = ''.obs;
  Timer? _expiryPurgeTimer;

  @override
  void onInit() {
    super.onInit();

    // Reset active chat ID when on chat list - show all notifications
    FCMService.activeChatId = null;

    _authenticateIfNeeded();
    loadChats(); // This calls loadConnectionRequests internally
    loadConnectionRequests(); // Explicitly load connection requests before checking pending invitation
    _checkPendingInvitation();
    // Deferred deep-link intake: fresh installs arriving via a store click
    // claim their invite here — AFTER onboarding has registered deviceId.
    unawaited(() async {
      try {
        await Get.find<DeepLinkService>()
            .checkDeferredDeepLinkOnFirstLaunch();
      } catch (e) {
        debugPrint('⚠️ Deferred deep-link check failed: $e');
      }
    }());
    _setupSocketListeners();
    // Disappearing messages: purge expired rows every minute. The box-level
    // sweep is idempotent — safe alongside ChatController's purge, which
    // owns UI-list pruning while a chat is open.
    _expiryPurgeTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _storageService.purgeExpiredMessages(),
    );
    _loadUserName();
    _syncExistingUsernames();
    _syncMembership();
    _syncGroupsFromServer();
    unawaited(_reconcileChatPreviews());
  }

  /// One-shot startup repair for previews/unread badges that drifted from
  /// the stored message history (e.g. a message's preview persisted onto a
  /// different chat's entity when `chats` re-sorted mid-handler). For every
  /// chat that HAS local messages, lastMessage/lastMessageTime/unreadCount
  /// are rebuilt from the real latest message. Chats with no local messages
  /// (invite placeholders, fresh FCM rows) are left untouched.
  bool _didReconcilePreviews = false;

  Future<void> _reconcileChatPreviews() async {
    if (_didReconcilePreviews) return;
    _didReconcilePreviews = true;
    try {
      for (final chat in _storageService.getAllChats()) {
        final messages = await _storageService.getChatMessages(chat.id);
        if (messages.isEmpty) continue;

        // getChatMessages returns ascending timestamp order.
        final latest = messages.last;
        final expectedPreview = _previewTextForMessage(latest);
        final actualUnread = messages
            .where((m) => !m.isMe && m.status != MessageStatus.read)
            .length;

        if (chat.lastMessage != expectedPreview ||
            chat.lastMessageTime != latest.timestamp ||
            chat.unreadCount != actualUnread) {
          await _storageService.saveChat(
            chat.copyWith(
              lastMessage: expectedPreview,
              lastMessageTime: latest.timestamp,
              unreadCount: actualUnread,
            ),
          );
          debugPrint('🩹 Repaired preview/unread for chat ${chat.id}');
        }
      }
      loadChats();
    } catch (e) {
      debugPrint('⚠️ Chat preview reconciliation failed: $e');
    }
  }

  /// Chat-list preview text for a stored message — mirrors the display
  /// transforms applied when messages arrive.
  static String _previewTextForMessage(MessageEntity message) {
    if (message.isDeletedForEveryone) {
      return message.isMe
          ? 'You deleted this message'
          : 'This message was deleted';
    }
    switch (message.type) {
      case MessageType.audio:
        return '🎤 Voice message';
      case MessageType.image:
        return message.isViewOnce ? '📷 View once photo' : '📷 Photo';
      case MessageType.file:
        return '📄 Document';
      case MessageType.call:
        return '📞 Call';
      default:
        return message.content;
    }
  }

  /// Sync membership from server in background on app open.
  /// Only calls API if no active plan is stored locally.
  void _syncMembership() {
    Future.microtask(() async {
      try {
        final deviceId = _storageService.deviceId;
        if (deviceId == null) return;
        final membershipService = Get.find<MembershipService>();
        await membershipService.syncMembershipFromServer(deviceId);
      } catch (e) {
        foundation.debugPrint('⚠️ Membership sync failed: $e');
      }
    });
  }

  /// Sync groups from server in background on app open.
  void _syncGroupsFromServer() {
    Future.microtask(() async {
      try {
        final deviceId = _storageService.deviceId;
        if (deviceId == null) return;
        final groups = await _apiService.getGroupsForDevice(deviceId);
        for (final group in groups) {
          final groupData = group is Map<String, dynamic>
              ? group
              : Map<String, dynamic>.from(group as Map);
          await _storageService.saveGroupChatFromApi(groupData,
              myDeviceId: deviceId);
        }
        loadChats();
        debugPrint('🔄 Synced ${groups.length} groups from server');
      } catch (e) {
        debugPrint('⚠️ Failed to sync groups from server: $e');
      }
    });
  }

  /// Sync existing usernames to backend on app startup
  void _syncExistingUsernames() {
    // Run in background to not block UI
    Future.microtask(() async {
      try {
        final usernameSyncService = Get.find<UsernameSyncService>();

        // Ensure THIS device's display name is registered on the backend.
        // Devices that previously hit the 409 collision (username taken by
        // another user) stayed unregistered — peers saw @user_xxxxx. Now
        // that duplicates are allowed, verify-and-push heals them: corrects
        // a missing OR stale registry entry (e.g. an old uniquified name).
        final deviceId = _storageService.deviceId;
        final myName = _storageService.getUserName();
        if (deviceId != null &&
            deviceId.isNotEmpty &&
            myName != null &&
            myName.trim().isNotEmpty) {
          final registered = await usernameSyncService.getUsername(deviceId);
          if (registered != myName.trim()) {
            await usernameSyncService.syncUsername(deviceId, myName.trim());
            debugPrint(
              '🔄 Own username healed on backend: "$registered" -> "$myName"',
            );
          }
        }

        await usernameSyncService.syncAllChatNames();
        debugPrint('🔄 Existing usernames synced to backend on startup');
      } catch (e) {
        debugPrint('⚠️ Failed to sync existing usernames: $e');
      }
    });
  }

  /// Check for pending invitations (for returning users who skip splash)
  void _checkPendingInvitation() {
    try {
      final invitationService = Get.find<InvitationStorageService>();
      final pendingInvitation = invitationService.getPendingInvitation();

      if (pendingInvitation != null) {
        debugPrint(
          '📋 Found pending invitation in chat list: ${pendingInvitation['deviceId']}',
        );

        final deviceId = pendingInvitation['deviceId']!;

        // Check if there's already a connection request for this device
        // If so, don't auto-navigate - let the user interact with the connection request card
        final existingConnectionRequest = pendingConnectionRequests
            .where((request) => request.senderDeviceId == deviceId)
            .firstOrNull;

        if (existingConnectionRequest != null) {
          debugPrint(
            '📋 Connection request already exists for this device, skipping auto-navigation',
          );
          // Clear the pending invitation since we're handling it via connection request
          invitationService.clearPendingInvitation();
          debugPrint(
            '📋 Cleared pending invitation - user should use connection request card',
          );
          return;
        }

        // Enhanced validation: Check if chat already exists
        final existingChat = _storageService.getChat(deviceId);
        if (existingChat != null) {
          debugPrint(
            '📋 Chat already exists for device $deviceId, clearing pending invitation',
          );
          invitationService.clearPendingInvitation();
          return;
        }

        // Enhanced validation: Check for any connection request involving this device
        final anyExistingRequest = pendingConnectionRequests.any(
          (request) =>
              request.senderDeviceId == deviceId ||
              request.receiverDeviceId == deviceId,
        );

        if (anyExistingRequest) {
          debugPrint(
            '📋 Connection request already exists involving device $deviceId, clearing pending invitation',
          );
          invitationService.clearPendingInvitation();
          return;
        }

        // final userName = pendingInvitation['userName']!;

        // // Navigate to chat screen with pending connection
        // Future.microtask(() {
        //   debugPrint("location 2");
        //   Get.offAllNamed(
        //     AppRoutes.chat,
        //     arguments: {
        //       'chatId': deviceId,
        //       'userName': userName,
        //       'recipientDeviceId': deviceId,
        //       'isPendingConnection': true,
        //       'firstMessageSent': false,
        //     },
        //   );
        // });

        // Clear the pending invitation after processing
        invitationService.clearPendingInvitation();
        debugPrint('✅ Navigated to conversation from pending invitation');
      }
    } catch (e) {
      debugPrint('⚠️ Error checking pending invitations: $e');
    }
  }

  /// Authenticate user if biometric auth is enabled (for returning users who skip splash)
  Future<void> _authenticateIfNeeded() async {
    try {
      // Check if auth is enabled by user
      if (!_storageService.isAuthEnabled) {
        return;
      }

      final authService = Get.find<LocalAuthService>();
      final isAvailable = await authService.isAvailable();

      if (!isAvailable) {
        return;
      }

      final authenticated = await authService.authenticate();
      if (!authenticated) {
        // Auth failed - show error and retry option
        Get.snackbar(
          'Authentication Failed',
          'Please authenticate to continue',
          snackPosition: SnackPosition.TOP,
          duration: const Duration(seconds: 5),
          mainButton: TextButton(
            onPressed: () => _authenticateIfNeeded(),
            child: const Text('Retry', style: TextStyle(color: Colors.white)),
          ),
        );
      }
    } catch (e) {
      debugPrint('⚠️ Auth check error: $e');
    }
  }

  /// Load the current user's display name
  void _loadUserName() {
    final deviceId = _storageService.deviceId ?? '';
    currentUserName.value = _storageService.getDisplayName(deviceId);
    userNameController.text = currentUserName.value;
  }

  /// Get the current user's display name (reactive)
  String get userDisplayName => currentUserName.value;

  /// Set user name from anywhere in the app (centralized method)
  Future<void> setUserName(String name) async {
    final trimmedName = name.trim();
    if (trimmedName.isNotEmpty) {
      await _storageService.setUserName(trimmedName);
      currentUserName.value = trimmedName;
      userNameController.text = trimmedName;

      // Sync username to backend for notification titles
      try {
        final deviceId = _storageService.deviceId ?? '';
        if (deviceId.isNotEmpty) {
          final usernameSyncService = Get.find<UsernameSyncService>();
          await usernameSyncService.syncUsername(deviceId, trimmedName);
          debugPrint(
            '🔄 Username synced to backend: $deviceId -> $trimmedName',
          );
        }
      } catch (e) {
        debugPrint('⚠️ Failed to sync username to backend: $e');
      }
    }
  }

  /// Start editing the user name
  void startEditingName() {
    userNameController.text = currentUserName.value;
    isEditingName.value = true;
  }

  /// Save the edited user name
  Future<void> saveUserName() async {
    final newName = userNameController.text.trim();
    if (newName.isNotEmpty) {
      await setUserName(newName);
    }
    isEditingName.value = false;
  }

  /// Cancel editing the user name
  void cancelEditingName() {
    userNameController.text = currentUserName.value;
    isEditingName.value = false;
  }

  void _setupSocketListeners() {
    // Listen for incoming messages to create/update conversations
    _socketService.onMessageReceived = _handleIncomingMessage;
    _socketService.onMessageReaction = _handleIncomingReaction;
    _socketService.onMessageDeleted = _handleIncomingDeleted;
    _socketService.onMessageEdited = _handleIncomingEdited;
    _socketService.onDisappearTimerSet = _handleDisappearTimerSet;
    _socketService.onViewOnceOpened = _handleViewOnceOpened;
    _socketService.onPendingMessages = _handlePendingMessages;
    _socketService.onGroupMessageReceived = _handleGroupMessage;

    // WhatsApp-style outbox: whenever the socket (re)connects, flush any
    // persisted 'sending' messages across ALL chats — including chats with
    // no open ChatController, whose timers died with the screen.
    ever(_socketService.isConnected, (bool connected) {
      if (connected) _flushAllChatOutboxes();
    });
    if (_socketService.isConnected.value) {
      _flushAllChatOutboxes();
    }

    // Listen for group management events
    _socketService.onGroupCreated = _onGroupCreated;
    _socketService.onGroupMemberAdded = _onGroupMemberChange;
    _socketService.onGroupMemberRemoved = _onGroupMemberChange;
    _socketService.onGroupMemberLeft = _onGroupMemberChange;
    _socketService.onGroupInfoUpdated = _onGroupInfoUpdated;
    _socketService.onGroupDissolved = _onGroupDissolved;

    _socketService.processPendingMessages();
  }

  /// Resend every persisted 'sending' message across all chats after a
  /// socket (re)connect. Covers messages whose ChatController was closed
  /// (its timers died with the screen) — without this they'd sit on the
  /// clock forever until the chat is reopened.
  Future<void> _flushAllChatOutboxes() async {
    if (!Get.isRegistered<MessageOutboxService>()) return;
    final outbox = Get.find<MessageOutboxService>();

    for (final chat in _storageService.getAllChats()) {
      try {
        final chatMessages = await _storageService.getChatMessages(chat.id);
        final pending = chatMessages
            .where((m) =>
                m.isMe &&
                m.status == MessageStatus.sending &&
                !m.content.endsWith(':pending'))
            .toList();
        if (pending.isEmpty) continue;

        final isGroupChat = chat.isGroupChat;
        final memberIds = chat.members
            .map((m) => m.deviceId)
            .where((id) => id.isNotEmpty)
            .toList();

        for (final msg in pending) {
          if (!_socketService.isConnected.value) return;
          final success = await outbox.resendMessage(
            message: msg,
            chatId: chat.id,
            recipientDeviceId: chat.id,
            isGroup: isGroupChat,
            memberIds: memberIds,
          );
          if (success) {
            await _storageService.updateMessageStatus(
                msg.id, MessageStatus.sent);
            foundation.debugPrint(
                '✅ Global outbox flushed message: ${msg.id}');
          }
        }
      } catch (e) {
        foundation.debugPrint('⚠️ Outbox flush failed for chat ${chat.id}: $e');
      }
    }
  }

  /// Persist a peer's emoji reaction while no chat screen is open — storage
  /// only; the bubble renders it on next open.
  void _handleIncomingReaction(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    final reactorId = data['senderDeviceId'] as String?;
    final emoji = data['emoji'] as String?;
    final action = data['action'] as String?;
    if (messageId == null || reactorId == null || emoji == null) return;
    unawaited(() async {
      final json = await _storageService.getStoredMessageJson(messageId);
      if (json == null) return;
      final reactions = json['reactions'] is Map
          ? Map<String, String>.from(json['reactions'] as Map)
          : <String, String>{};
      if (action == 'add') {
        reactions[reactorId] = emoji;
      } else {
        reactions.remove(reactorId);
      }
      await _storageService.setMessageReactions(messageId, reactions);
    }());
  }

  /// Persist a peer's disappearing-timer change while no chat screen is
  /// open: update the stored ChatEntity and insert the system bubble so it
  /// appears when the thread is next opened. The open-chat variant lives in
  /// ChatController (handler swap), so the two never run together.
  /// Sender-side view-once notice while no chat screen is open: flip the
  /// stored entity's `isViewOnceOpened` so the bubble reads "Opened" when
  /// the thread is next viewed. The open-chat variant lives in
  /// ChatController (handler swap), so the two never run together.
  void _handleViewOnceOpened(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    if (messageId == null) return;
    unawaited(_storageService.setMessageViewOnceOpened(messageId));
  }

  /// Incoming `message_deleted` while no chat screen is open — tombstone the
  /// stored message and refresh the chat's preview/unread badge. The
  /// open-chat variant lives in ChatController (handler swap), so the two
  /// never run together.
  void _handleIncomingDeleted(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    if (messageId == null) return;
    final deletedAtMs = data['deletedAt'];
    final deletedAt = deletedAtMs is int
        ? DateTime.fromMillisecondsSinceEpoch(deletedAtMs, isUtc: true)
        : DateTime.now().toUtc();
    unawaited(() async {
      final chatId =
          (await _storageService.getStoredMessageJson(messageId))?['chatId']
              as String?;
      await _storageService.setMessageDeletedForEveryone(
          messageId, deletedAt);
      if (chatId != null) {
        await _refreshChatPreview(chatId);
      }
    }());
  }

  /// Incoming `message_edited` while no chat screen is open — decrypt the
  /// new text, mark the entity Edited, refresh the preview. Ignored when the
  /// message was already tombstoned.
  void _handleIncomingEdited(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    final encryptedText = data['encryptedText'] as String?;
    if (messageId == null || encryptedText == null) return;
    final editedAtMs = data['editedAt'];
    final editedAt = editedAtMs is int
        ? DateTime.fromMillisecondsSinceEpoch(editedAtMs, isUtc: true)
        : DateTime.now().toUtc();
    unawaited(() async {
      final json = await _storageService.getStoredMessageJson(messageId);
      if (json == null) return;
      if (json['isDeletedForEveryone'] == true) return;
      // Same codec routing as sends: v2g:/v3g: group frames, v2s:/v3s:
      // sealed pairwise envelopes, XOR legacy only.
      String? newText;
      try {
        if (encryptedText.startsWith('v2g:') ||
            encryptedText.startsWith('v3g:')) {
          newText = await Get.find<GroupCryptoService>().decryptForGroup(
            groupId: data['groupId'] as String? ??
                json['chatId'] as String? ??
                '',
            senderDeviceId: data['senderDeviceId'] as String? ?? '',
            payload: encryptedText,
          );
        } else {
          final envelope = await SocketService.decryptIncomingEnvelope(
            claimedSenderId: data['senderDeviceId'] as String?,
            payload: encryptedText,
          );
          newText = envelope?.text;
        }
      } catch (_) {
        newText = null;
      }
      if (newText == null || newText.isEmpty) return;
      await _storageService.setMessageEdited(messageId, newText, editedAt);
      final chatId = json['chatId'] as String?;
      if (chatId != null) {
        await _refreshChatPreview(chatId);
      }
    }());
  }

  /// Recompute one chat's lastMessage/lastMessageTime/unreadCount from the
  /// real stored history after a delete/edit control event, then reload.
  Future<void> _refreshChatPreview(String chatId) async {
    final chat = _storageService.getChat(chatId);
    if (chat == null) return;
    final messages = await _storageService.getChatMessages(chatId);
    if (messages.isEmpty) return;
    final latest = messages.last;
    final unread = messages
        .where((m) => !m.isMe && m.status != MessageStatus.read)
        .length;
    await _storageService.saveChat(chat.copyWith(
      lastMessage: _previewTextForMessage(latest),
      lastMessageTime: latest.timestamp,
      unreadCount: unread,
    ));
    loadChats();
  }

  void _handleDisappearTimerSet(Map<String, dynamic> data) {
    final seconds = (data['disappearingAfterSeconds'] as num?)?.toInt();
    final senderId = data['senderDeviceId'] as String?;
    if (seconds == null || senderId == null) return;
    unawaited(() async {
      // 1:1 chats are keyed by the peer's deviceId
      final chat = _storageService.getChat(senderId);
      if (chat != null) {
        await _storageService
            .saveChat(chat.copyWith(disappearingAfterSeconds: seconds));
      }
      final name =
          (chat?.userName.isNotEmpty ?? false) ? chat!.userName : 'Contact';
      await _storageService.saveMessage(MessageEntity(
        id: 'sys_${_uuid.v4()}',
        chatId: senderId,
        senderId: 'system',
        receiverId: _storageService.deviceId ?? '',
        content: seconds > 0
            ? '$name set disappearing messages to ${_disappearTimerLabel(seconds)}'
            : '$name turned disappearing messages off',
        timestamp: DateTime.now(),
        status: MessageStatus.read,
        isMe: false,
        type: MessageType.system,
      ));
    }());
  }

  static String _disappearTimerLabel(int seconds) {
    switch (seconds) {
      case 86400:
        return '24 hours';
      case 604800:
        return '7 days';
      case 7776000:
        return '90 days';
      default:
        return 'off';
    }
  }

  Future<void> _handleIncomingMessage(Map<String, dynamic> data) async {
    debugPrint('📬 CHAT LIST LOG: _handleIncomingMessage called');
    debugPrint('🔍 CHAT LIST LOG: Incoming message data: $data');
    debugPrint(
      '🔍 CHAT LIST LOG: Current device ID: ${_storageService.deviceId}',
    );

    // Match backend field names: messageId, senderDeviceId, encryptedPayload, timestamp
    // Sealed (v2s) packets omit senderDeviceId — the real sender is inside
    // the signed inner envelope, so decrypt before attributing the chat.
    final messageId = data['messageId'] as String? ?? _uuid.v4();
    final cipherText = data['encryptedPayload'] as String? ?? '';
    final timestamp =
        data['timestamp'] as int? ?? DateTime.now().millisecondsSinceEpoch;

    // Check if this message has already been processed (in-memory)
    if (_processedMessageIds.contains(messageId)) {
      debugPrint(
        '⚠️ Message already processed (in-memory), skipping: $messageId',
      );
      return;
    }

    // Check if message already exists in Hive (FCM may have saved it)
    final messageWasAlreadyInStorage = _storageService.messageExists(messageId);
    if (messageWasAlreadyInStorage) {
      debugPrint(
        '🔁 Message $messageId already in Hive (FCM), skipping insert and notification',
      );
      return;
    }

    // Mark message as processed
    _processedMessageIds.add(messageId);

    // Decrypt the envelope — handles v2/v2s ratchet+seal and legacy XOR.
    final envelope = await SocketService.decryptIncomingEnvelope(
      claimedSenderId: data['senderDeviceId'] as String?,
      payload: cipherText,
    );
    if (envelope == null) {
      // Transient failures (identity announce / ratchet state not ready
      // yet) must not poison the dedup set — otherwise every later
      // redelivery of this messageId is skipped for the whole session.
      _processedMessageIds.remove(messageId);
      pipelineLog('decrypt_result', messageId: messageId, reason: 'fail');
      debugPrint('⚠️ Dropping undecryptable message $messageId');
      return;
    }
    pipelineLog('decrypt_result', messageId: messageId, reason: 'ok');
    final senderId = envelope.senderId;
    if (senderId.isEmpty) {
      _processedMessageIds.remove(messageId);
      return;
    }

    // Group sender-key distribution rides the pairwise channel as a
    // VGK1: control payload — store the key, never show a chat preview.
    if (Get.isRegistered<GroupCryptoService>() &&
        await Get.find<GroupCryptoService>()
            .maybeHandleKeyDistribution(senderId, envelope.text)) {
      debugPrint('🔑 CHAT LIST LOG: consumed VGK1 key payload from $senderId');
      return;
    }

    // First contact from this sender — pull their live profile so the new
    // chat row and chat screen render their photo/name immediately.
    if (Get.isRegistered<UserProfileCache>() &&
        (Get.find<UserProfileCache>().avatarByDeviceId[senderId] ?? '')
            .isEmpty) {
      unawaited(Get.find<UserProfileCache>().fetchAndCacheProfile(senderId));
    }

    // Parse reply metadata if present — sealed payloads carry it inside the
    // ciphertext, legacy packets on the wire map.
    ReplyToEntity? replyToEntity;
    final replyToJson = envelope.replyTo ?? data['replyTo'];
    if (replyToJson != null) {
      try {
        final replyTo = replyToJson as Map<String, dynamic>;
        replyToEntity = ReplyToEntity.fromJson(replyTo);
        debugPrint(
          '🔁 CHAT LIST LOG: Reply metadata parsed - content: ${replyToEntity.content}',
        );
      } catch (e) {
        debugPrint('⚠️ CHAT LIST LOG: Failed to parse reply metadata: $e');
      }
    }

    debugPrint('📋 CHAT LIST LOG: Parsed message data:');
    debugPrint('  - senderId: $senderId');
    debugPrint('  - messageId: $messageId');
    debugPrint('  - timestamp: $timestamp');

    // Decrypt message content
    final decryptedContent = envelope.text;
    final messageTime = DateTime.fromMillisecondsSinceEpoch(timestamp);

    // Check if this is an image/audio/file message
    final bool isImageMessage = decryptedContent.startsWith('MEDIA:') ||
        decryptedContent.startsWith('IMAGE:');
    final bool isAudioMessage = decryptedContent.startsWith('AUDIO:');
    final bool isFileMessage = decryptedContent.startsWith('FILE:');
    final String content = decryptedContent;
    final MessageType messageType = isAudioMessage
        ? MessageType.audio
        : isFileMessage
            ? MessageType.file
            : isImageMessage
                ? MessageType.image
                : MessageType.text;

    // Check if chat exists for this sender
    final existingChatIndex = chats.indexWhere((chat) => chat.id == senderId);
    debugPrint(
      '🔍 DEBUG: Existing chat index for sender $senderId: $existingChatIndex',
    );

    // Save the message FIRST before calculating unread count
    final message = MessageEntity(
      id: messageId,
      chatId: senderId,
      senderId: senderId,
      receiverId: _storageService.deviceId ?? '',
      content: content,
      timestamp: messageTime,
      status: MessageStatus.delivered,
      isMe: false,
      type: messageType,
      replyTo: replyToEntity,
      // View-once flag — the "[1] Photo" tile must render (and never
      // pre-fetch) even when this message is saved outside an open chat.
      isViewOnce: envelope.isViewOnce || data['isViewOnce'] == true,
      isForwarded: envelope.isForwarded || data['forwarded'] == true,
    );

    // Save message to storage
    await _storageService.saveMessage(message);
    pipelineLog('db_persisted', messageId: messageId);
    debugPrint('💾 DEBUG: Message saved to storage');

    if (existingChatIndex == -1) {
      debugPrint('🆕 DEBUG: No existing chat found, checking storage...');
      // Check if we have an existing chat in storage (might not be in memory)
      final existingChat = _storageService.getChat(senderId);

      if (existingChat != null) {
        // Chat exists in storage, add to memory and update
        debugPrint('📝 Found existing chat in storage for sender: $senderId');

        final actualUnreadCount = await _calculateUnreadCount(senderId);
        final isViewOnceMessage =
            envelope.isViewOnce || data['isViewOnce'] == true;
        final displayMessage = isAudioMessage
            ? '🎤 Voice message'
            : (isImageMessage
                ? (isViewOnceMessage ? '📷 View once photo' : '📷 Photo')
                : content);

        // Update in storage
        final updatedChat = existingChat.copyWith(
          lastMessage: displayMessage,
          lastMessageTime: messageTime,
          unreadCount: actualUnreadCount,
          isReply: replyToEntity != null,
          replyContent: replyToEntity?.content,
        );
        _storageService.saveChat(updatedChat);

        // Update filtered chats
        filteredChats.value = List.from(chats);
      } else {
        // No existing chat - check if this is a response to our invitation
        debugPrint(
          '📩 CHAT LIST LOG: Received message from unknown sender: $senderId',
        );
        debugPrint(
          '🔍 CHAT LIST LOG: Checking if this is a response to our invitation...',
        );

        // Check if we have a chat with "Invitation sent" status (meaning we sent them an invitation)
        final allChats = _storageService.getAllChats();
        debugPrint(
          '📚 CHAT LIST LOG: Found ${allChats.length} existing chats in storage',
        );

        final invitationChat = allChats
            .where(
              (chat) =>
                  chat.id == senderId &&
                  (chat.lastMessage?.contains('Invitation sent') == true ||
                      chat.lastMessage?.contains('waiting for response') ==
                          true),
            )
            .firstOrNull;

        debugPrint(
          '🔍 CHAT LIST LOG: Invitation chat search result: ${invitationChat?.toJson()}',
        );

        if (invitationChat != null) {
          // This is a response to our invitation - create regular chat, not connection request
          debugPrint(
            '✅ CHAT LIST LOG: This is a response to our invitation - creating regular chat',
          );
          debugPrint(
            '📋 CHAT LIST LOG: Found invitation chat: ${invitationChat.toJson()}',
          );

          final displayName = invitationChat.userName.isNotEmpty &&
                  invitationChat.userName != invitationChat.id
              ? invitationChat.userName
              : StringUtils.generateFriendlyName(senderId);
          final actualUnreadCount = await _calculateUnreadCount(senderId);
          final displayMessage = isAudioMessage
              ? '🎤 Voice message'
              : (isImageMessage ? '📷 Photo' : content);

          debugPrint(
            '🏗️ CHAT LIST LOG: Creating regular chat for invitation response:',
          );
          debugPrint('  - displayName: $displayName');
          debugPrint('  - actualUnreadCount: $actualUnreadCount');
          debugPrint('  - displayMessage: $displayMessage');

          final chatModel = ChatListModel(
            id: senderId,
            userName: displayName,
            lastMessage: displayMessage,
            lastMessageTime: messageTime,
            unreadCount: actualUnreadCount,
            isReply: replyToEntity != null,
            replyContent: replyToEntity?.content,
          );

          // Update the existing invitation chat to regular chat
          final updatedChat = ChatEntity(
            id: senderId,
            userName: displayName,
            lastMessage: displayMessage,
            lastMessageTime: messageTime,
            unreadCount: actualUnreadCount,
            isReply: replyToEntity != null,
            replyContent: replyToEntity?.content,
          );

          await _storageService.saveChat(updatedChat);

          // Add to UI
          chats.add(chatModel);
          chats.sort(
            (a, b) => b.lastMessageTime!.compareTo(a.lastMessageTime!),
          );
          filteredChats.value = List.from(chats);

          debugPrint(
            '✅ CHAT LIST LOG: Regular chat created for invitation response',
          );
        } else {
          // Unknown sender sent us a message - they already accepted to chat
          // Create a direct chat instead of connection request
          debugPrint(
            '✅ CHAT LIST LOG: Received message from new contact - creating direct chat',
          );
          debugPrint(
            '📋 CHAT LIST LOG: Sender ID: $senderId, Message: $content',
          );

          // Fetch username from server for display
          String displayName = _storageService.getDisplayName(senderId);
          try {
            final usernameData = await UsernameService.getUsername(senderId);
            if (usernameData?.username != null) {
              displayName = usernameData!.username;
              debugPrint(
                '✅ CHAT LIST LOG: Fetched username from server: $displayName',
              );
            }
          } catch (e) {
            debugPrint('⚠️ CHAT LIST LOG: Could not fetch username: $e');
          }

          final actualUnreadCount = await _calculateUnreadCount(senderId);
          final displayMessage = isAudioMessage
              ? '🎤 Voice message'
              : (isImageMessage ? '📷 Photo' : content);

          final chatModel = ChatListModel(
            id: senderId,
            userName: displayName,
            lastMessage: displayMessage,
            lastMessageTime: messageTime,
            unreadCount: actualUnreadCount,
            isReply: replyToEntity != null,
            replyContent: replyToEntity?.content,
          );

          // Create and save new chat
          final newChat = ChatEntity(
            id: senderId,
            userName: displayName,
            lastMessage: displayMessage,
            lastMessageTime: messageTime,
            unreadCount: actualUnreadCount,
            isReply: replyToEntity != null,
            replyContent: replyToEntity?.content,
          );

          await _storageService.saveChat(newChat);
          debugPrint('💾 CHAT LIST LOG: Direct chat saved to storage');

          // Add to UI
          chats.add(chatModel);
          chats.sort(
            (a, b) => b.lastMessageTime!.compareTo(a.lastMessageTime!),
          );
          filteredChats.value = List.from(chats);

          debugPrint(
            '✅ CHAT LIST LOG: Direct chat created for new contact: $displayName',
          );
        }

        // Send message acknowledgment
        if (_socketService.isConnected.value) {
          _socketService.sendMessageAck(messageId);
          debugPrint('✅ Message acknowledgment sent for: $messageId');
        }

        return; // Exit after handling new contact
      }
    } else {
      // Update existing chat AFTER message is saved
      debugPrint('📝 Updating existing chat for sender: $senderId');

      // Calculate actual unread count by counting unread messages (now includes the new message)
      final actualUnreadCount = await _calculateUnreadCount(senderId);

      // Display "🎤 Voice message" or "📷 Photo" for media in chat list
      final displayMessage = isAudioMessage
          ? '🎤 Voice message'
          : (isImageMessage ? '📷 Photo' : content);

      // Re-resolve the target strictly by senderId AFTER the awaits above.
      // `existingChatIndex` was captured before saveMessage/_calculateUnreadCount
      // suspended; concurrent handlers, loadChats() rebuilds and move-to-top
      // re-sort `chats` in between, so indexing the list with it can return a
      // DIFFERENT chat. Using its id here would persist this message's
      // preview/unread onto the wrong ChatEntity (cross-chat preview leak).
      final storedChat = _storageService.getChat(senderId);
      final liveIndex = chats.indexWhere((chat) => chat.id == senderId);
      final liveChat = liveIndex != -1 ? chats[liveIndex] : null;
      final displayName = storedChat?.userName.isNotEmpty == true
          ? storedChat!.userName
          : (liveChat?.userName.isNotEmpty == true
              ? liveChat!.userName
              : senderId);

      // Persist via copyWith of the stored entity so fields this handler
      // doesn't own (lock, mute, group meta, disappearing timer, avatar)
      // survive. The id is senderId — never a possibly-stale list entry.
      final updatedEntity =
          (storedChat ?? ChatEntity(id: senderId, userName: displayName))
              .copyWith(
        lastMessage: displayMessage,
        lastMessageTime: messageTime,
        unreadCount: actualUnreadCount,
        isReply: replyToEntity != null,
        replyContent: replyToEntity?.content,
      );
      _storageService.saveChat(updatedEntity);

      final updatedChat = ChatListModel(
        id: senderId,
        userName: displayName,
        lastMessage: displayMessage,
        lastMessageTime: messageTime,
        unreadCount: actualUnreadCount,
        isReply: replyToEntity != null,
        replyContent: replyToEntity?.content,
        isGroup: liveChat?.isGroup ?? updatedEntity.isGroupChat,
        avatarUrl: liveChat?.avatarUrl ?? updatedEntity.avatarUrl,
        isLocked: liveChat?.isLocked ?? updatedEntity.isLocked,
      );

      // Move to top of list — remove by id, never by the stale index.
      chats.removeWhere((chat) => chat.id == senderId);
      chats.insert(0, updatedChat);

      // Update filtered chats to trigger UI refresh
      filteredChats.value = List.from(chats);
    }

    // Send message acknowledgment to mark as delivered on sender's side
    debugPrint('🔄 Attempting to send message acknowledgment for: $messageId');
    debugPrint('🔗 Socket connected: ${_socketService.isConnected.value}');

    if (_socketService.isConnected.value) {
      _socketService.sendMessageAck(messageId);
      debugPrint('✅ Message acknowledgment sent for: $messageId');
    } else {
      debugPrint('❌ Cannot send acknowledgment - socket not connected');
    }

    // Update filtered chats
    filteredChats.value = List.from(chats);
  }

  Future<void> _handlePendingMessages(
      List<Map<String, dynamic>> messages) async {
    foundation.debugPrint('📬 Handling ${messages.length} pending messages');

    // Sort messages by timestamp to maintain order
    messages.sort((a, b) {
      final timestampA = a['timestamp'] ?? 0;
      final timestampB = b['timestamp'] ?? 0;
      return timestampA.compareTo(timestampB);
    });

    // Collect message IDs for delivery acknowledgments
    final List<String> messageIdsToAck = [];
    final List<Map<String, dynamic>> unprocessed = [];

    // Route each message through the full onMessageReceived chain so that
    // ChatController (if open) also adds the message to its list.
    // If ChatController is not active, onMessageReceived == _handleIncomingMessage
    // so the behavior is identical to before.
    for (final message in messages) {
      final messageId = message['messageId'];
      if (messageId == null) continue;

      // Control events (delete-for-everyone / edit) reference an EXISTING
      // messageId, so route them before the dedup check — otherwise they
      // would be dropped as "already in Hive". They get no delivery ack.
      final eventType = message['eventType'];
      if (eventType == 'message_deleted') {
        final handler = _socketService.onMessageDeleted;
        if (handler != null) {
          handler(message);
        } else {
          _handleIncomingDeleted(message);
        }
        continue;
      }
      if (eventType == 'message_edited') {
        final handler = _socketService.onMessageEdited;
        if (handler != null) {
          handler(message);
        } else {
          _handleIncomingEdited(message);
        }
        continue;
      }

      // Route through the full onMessageReceived chain so that
      // ChatController (if open) also adds the message to its list.
      // If ChatController is not active, onMessageReceived == _handleIncomingMessage
      // so the behavior is identical to before.
      if (!_messageExists(messageId)) {
        final handler = _socketService.onMessageReceived;
        if (handler != null) {
          final result = handler(message);
          if (result is Future) await result;
        } else {
          await _handleIncomingMessage(message);
        }
      } else {
        foundation.debugPrint(
          '📋 Message already in Hive (FCM), skipping insert but sending ack: $messageId',
        );
      }

      // ACK ONLY what actually persisted. Previously every pending id was
      // acked unconditionally — a transient decrypt failure (identity
      // announce not yet processed, ratchet state not ready right after
      // register) permanently deleted the queue entry server-side and the
      // message became a phantom: push seen, content never delivered.
      // Unpersisted messages stay queued and retry on the next register.
      if (_messageExists(messageId)) {
        messageIdsToAck.add(messageId);
      } else {
        foundation.debugPrint(
          '⏳ Pending message $messageId not persisted — leaving queued for retry',
        );
        unprocessed.add(message);
      }
    }

    // Send delivery acknowledgments for all received messages
    if (messageIdsToAck.isNotEmpty) {
      foundation.debugPrint(
        '📤 Sending delivery acknowledgments for ${messageIdsToAck.length} messages',
      );
      for (final messageId in messageIdsToAck) {
        _socketService.sendMessageAck(messageId);
      }
    }

    // One-shot retry for messages that didn't persist on the first pass.
    // Right after register, sealed (v3s) envelopes can fail to open because
    // the peer's identity announce hasn't been processed yet — the queue
    // entry survives server-side (no ack was sent), and identity state is
    // normally settled within a few seconds.
    if (unprocessed.isNotEmpty) {
      foundation.debugPrint(
        '🔁 Scheduling retry for ${unprocessed.length} unpersisted pending messages',
      );
      unawaited(Future.delayed(const Duration(seconds: 8), () async {
        for (final message in unprocessed) {
          final id = message['messageId']?.toString();
          if (id == null || id.isEmpty || _messageExists(id)) continue;
          final handler = _socketService.onMessageReceived;
          try {
            if (handler != null) {
              final result = handler(message);
              if (result is Future) await result;
            } else {
              await _handleIncomingMessage(message);
            }
          } catch (e) {
            foundation.debugPrint('⚠️ Pending retry failed for $id: $e');
            continue;
          }
          if (_messageExists(id)) {
            _socketService.sendMessageAck(id);
          }
        }
      }));
    }
  }

  /// Handle an incoming group message.
  Future<void> _handleGroupMessage(Map<String, dynamic> data) async {
    debugPrint('📬 CHAT LIST LOG: _handleGroupMessage called');
    debugPrint('🔍 CHAT LIST LOG: Incoming group message data: $data');

    final groupId = data['groupId']?.toString();
    final senderId = data['senderDeviceId']?.toString();
    final messageId = data['messageId']?.toString() ?? _uuid.v4();
    final cipherText = data['encryptedPayload']?.toString() ?? '';
    final timestamp =
        data['timestamp'] as int? ?? DateTime.now().millisecondsSinceEpoch;

    if (groupId == null || senderId == null) {
      debugPrint('⚠️ CHAT LIST LOG: Invalid group message payload: $data');
      return;
    }

    if (_processedMessageIds.contains(messageId)) {
      debugPrint('⚠️ Group message already processed, skipping: $messageId');
      return;
    }
    _processedMessageIds.add(messageId);

    if (_storageService.messageExists(messageId)) {
      debugPrint('🔁 Group message $messageId already in storage, skipping');
      return;
    }

    // Parse reply metadata if present
    ReplyToEntity? replyToEntity;
    if (data['replyTo'] != null) {
      try {
        replyToEntity = ReplyToEntity.fromJson(
          Map<String, dynamic>.from(data['replyTo'] as Map),
        );
      } catch (e) {
        debugPrint('⚠️ Failed to parse group reply metadata: $e');
      }
    }

    // v2g:/v3g: group sender-key frames → AES-256-GCM under the sender's
    // group key; anything else is a legacy XOR payload handled inside
    // decryptForGroup.
    final decrypted = Get.isRegistered<GroupCryptoService>()
        ? await Get.find<GroupCryptoService>().decryptForGroup(
              groupId: groupId,
              senderDeviceId: senderId,
              payload: cipherText,
            )
        : SocketService.decryptMessage(cipherText);
    if (decrypted == null) {
      // Never persist a placeholder — '🔒 Encrypted message' used to be
      // stored here, which permanently shadowed the real content via
      // messageExists dedup. Drop + unmark so a redelivery can retry.
      _processedMessageIds.remove(messageId);
      debugPrint('⚠️ Group message $messageId undecryptable — dropped');
      return;
    }
    final decryptedContent = decrypted;
    final messageTime = DateTime.fromMillisecondsSinceEpoch(timestamp);
    final isImageMessage = decryptedContent.startsWith('MEDIA:') ||
        decryptedContent.startsWith('IMAGE:');
    final isAudioMessage = decryptedContent.startsWith('AUDIO:');
    final isFileMessage = decryptedContent.startsWith('FILE:');
    final content = decryptedContent;
    final messageType = isAudioMessage
        ? MessageType.audio
        : isFileMessage
            ? MessageType.file
            : isImageMessage
                ? MessageType.image
                : MessageType.text;

    // Ensure the group chat exists locally; fetch from server if missing.
    ChatEntity? groupChat = _storageService.getChat(groupId);
    if (groupChat == null) {
      try {
        final deviceId = _storageService.deviceId ?? '';
        if (deviceId.isNotEmpty) {
          final response =
              await _apiService.getGroup(groupId: groupId, deviceId: deviceId);
          final groupData = response['group'] as Map<String, dynamic>?;
          if (groupData != null) {
            groupChat = await _storageService.saveGroupChatFromApi(groupData,
                myDeviceId: deviceId);
          }
        }
      } catch (e) {
        debugPrint('⚠️ Failed to fetch group info for $groupId: $e');
      }
    }

    // Save message
    final message = MessageEntity(
      id: messageId,
      chatId: groupId,
      senderId: senderId,
      receiverId: groupId,
      content: content,
      timestamp: messageTime,
      status: MessageStatus.delivered,
      isMe: senderId == _storageService.deviceId,
      type: messageType,
      replyTo: replyToEntity,
      isForwarded: data['forwarded'] == true,
    );
    await _storageService.saveMessage(message);

    // Send delivery ack
    if (_socketService.isConnected.value) {
      _socketService.sendGroupMessageAck(
          messageId: messageId, groupId: groupId);
    }

    // Update UI
    loadChats();

    // Show notification if not currently viewing this group
    if (FCMService.activeChatId != groupId) {
      final badgeService = Get.find<BadgeService>();
      await badgeService.incrementBadge();
    }
  }

  /// Handle group_created event (e.g. when added to a new group).
  Future<void> _onGroupCreated(Map<String, dynamic> data) async {
    debugPrint('👥 CHAT LIST LOG: group_created: $data');
    final groupData = data['group'] as Map<String, dynamic>?;
    if (groupData == null) return;
    await _saveGroupAndRefresh(groupData);
  }

  /// Handle group member added/removed/left events.
  Future<void> _onGroupMemberChange(Map<String, dynamic> data) async {
    debugPrint('👥 CHAT LIST LOG: group member change: $data');
    final groupId = data['groupId']?.toString();
    if (groupId == null) return;
    await _refreshGroupFromServer(groupId);
  }

  /// Handle group_info_updated event.
  Future<void> _onGroupInfoUpdated(Map<String, dynamic> data) async {
    debugPrint('👥 CHAT LIST LOG: group_info_updated: $data');
    final groupId = data['groupId']?.toString();
    if (groupId == null) return;
    await _refreshGroupFromServer(groupId);
  }

  /// Handle group_dissolved event.
  Future<void> _onGroupDissolved(Map<String, dynamic> data) async {
    debugPrint('👥 CHAT LIST LOG: group_dissolved: $data');
    final groupId = data['groupId']?.toString();
    if (groupId == null) return;
    if (Get.isRegistered<GroupCryptoService>()) {
      unawaited(Get.find<GroupCryptoService>().clearGroup(groupId));
    }
    await _storageService.deleteChat(groupId);
    loadChats();
  }

  Future<void> _saveGroupAndRefresh(Map<String, dynamic> groupData) async {
    final deviceId = _storageService.deviceId;
    if (deviceId == null || deviceId.isEmpty) return;
    await _storageService.saveGroupChatFromApi(groupData, myDeviceId: deviceId);
    loadChats();
  }

  Future<void> _refreshGroupFromServer(String groupId) async {
    final deviceId = _storageService.deviceId;
    if (deviceId == null || deviceId.isEmpty) return;
    try {
      final response =
          await _apiService.getGroup(groupId: groupId, deviceId: deviceId);
      final groupData = response['group'] as Map<String, dynamic>?;
      if (groupData != null) {
        await _storageService.saveGroupChatFromApi(groupData,
            myDeviceId: deviceId);
        loadChats();
      }
    } catch (e) {
      debugPrint('⚠️ Failed to refresh group $groupId: $e');
    }
  }

  /// Check if message already exists locally (deduplication)
  bool _messageExists(String messageId) {
    try {
      return _storageService.messageExists(messageId);
    } catch (e) {
      debugPrint('⚠️ Error checking message existence: $e');
      return false;
    }
  }

  void loadChats() {
    try {
      final allChats = _storageService.getAllChats();
      debugPrint('📦 Loaded ${allChats.length} chats from storage');

      chats.clear();
      lockedChats.clear();
      for (final chat in allChats) {
        final model = ChatListModel(
          id: chat.id,
          userName: chat.isGroupChat
              ? (chat.groupName ?? chat.userName)
              : chat.userName,
          lastMessage: chat.lastMessage ?? '',
          lastMessageTime: chat.lastMessageTime ?? DateTime.now(),
          unreadCount: chat.unreadCount,
          isGroup: chat.isGroupChat,
          avatarUrl: chat.avatarUrl,
          isLocked: chat.isLocked,
        );
        if (chat.isLocked) {
          lockedChats.add(model);
        } else {
          chats.add(model);
        }
      }

      // Sort by last message time (most recent first)
      int byTime(ChatListModel a, ChatListModel b) {
        final aTime =
            a.lastMessageTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bTime =
            b.lastMessageTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        return bTime.compareTo(aTime);
      }

      chats.sort(byTime);
      lockedChats.sort(byTime);

      filteredChats.value = List.from(chats);

      // Recalculate total unread count and update badge
      recalculateTotalUnreadCount();
    } catch (e) {
      debugPrint('❌ Error loading chats: $e');
    }
  }

  void loadConnectionRequests() {
    try {
      final requests = _storageService.getPendingConnectionRequests();
      pendingConnectionRequests.clear();
      pendingConnectionRequests.addAll(requests);
      debugPrint(
        '📦 DEBUG: Loaded ${requests.length} pending connection requests',
      );
      for (var request in requests) {
        debugPrint(
          '📋 DEBUG: Request - ID: ${request.id}, Sender: ${request.senderDeviceId}, Content: ${request.messageContent}',
        );
      }
    } catch (e) {
      debugPrint('❌ ERROR: Loading connection requests: $e');
    }
  }

  void removeConnectionRequest(String requestId) {
    pendingConnectionRequests.removeWhere((request) => request.id == requestId);
    debugPrint('🗑️ Removed connection request from UI: $requestId');
  }

  void searchChats(String query) {
    if (query.isEmpty) {
      filteredChats.value = chats;
    } else {
      filteredChats.value = chats
          .where(
            (chat) =>
                chat.userName.toLowerCase().contains(query.toLowerCase()) ||
                (chat.lastMessage?.toLowerCase().contains(
                          query.toLowerCase(),
                        ) ??
                    false),
          )
          .toList();
    }
  }

  /// Create a new group and open it.
  Future<void> createGroup({
    required String name,
    required List<String> memberDeviceIds,
  }) async {
    try {
      final deviceId = _storageService.deviceId;
      if (deviceId == null || deviceId.isEmpty) {
        Get.snackbar('Error', 'Device ID not available');
        return;
      }

      final response = await _apiService.createGroup(
        name: name.trim(),
        createdBy: deviceId,
        memberDeviceIds: memberDeviceIds,
      );
      final groupData = response['group'] as Map<String, dynamic>?;
      if (groupData == null) {
        Get.snackbar('Error', 'Failed to create group');
        return;
      }

      final chat = await _storageService.saveGroupChatFromApi(
        groupData,
        myDeviceId: deviceId,
      );
      if (chat == null) {
        Get.snackbar('Error', 'Failed to save group');
        return;
      }

      loadChats();

      Get.toNamed(
        AppRoutes.chat,
        arguments: {
          'chatId': chat.id,
          'userName': chat.groupName ?? chat.userName,
          'recipientDeviceId': chat.id,
          'myDeviceId': deviceId,
          'isGroup': true,
          'members': chat.members.map((m) => m.toJson()).toList(),
        },
      );
    } catch (e) {
      debugPrint('❌ Error creating group: $e');
      Get.snackbar('Error', 'Failed to create group: $e');
    }
  }

  /// Biometric/PIN gate into the locked-chats view. On success refreshes
  /// storage so the list shows latest previews, then opens the screen.
  Future<void> openLockedChats() async {
    try {
      final authService = Get.find<LocalAuthService>();
      if (!await authService.isAvailable()) {
        Get.snackbar(
          'Not Available',
          'Set up device biometrics or a PIN to view locked chats',
          snackPosition: SnackPosition.TOP,
        );
        return;
      }
      final authenticated = await authService.authenticate();
      if (!authenticated) return;
      loadChats();
      Get.toNamed(AppRoutes.lockedChats);
    } catch (e) {
      debugPrint('⚠️ Locked-chats auth failed: $e');
    }
  }

  /// Unlock a chat from the LockedChatsScreen (auth-gated) and move it
  /// back into the main list.
  Future<void> unlockChat(ChatListModel chat) async {
    try {
      final authService = Get.find<LocalAuthService>();
      final authenticated = await authService.authenticate();
      if (!authenticated) return;
      await _storageService.setChatLocked(chat.id, false);
      loadChats();
    } catch (e) {
      debugPrint('⚠️ Unlock chat failed: $e');
    }
  }

  void openChat(ChatListModel chat) {
    // Check if this is a pending connection request for the sender
    bool isPendingConnection = false;
    bool firstMessageSent = false;

    // Check if the last message indicates a pending connection
    if (chat.lastMessage == 'Connection request sent...') {
      isPendingConnection = true;
      firstMessageSent = true; // Since they already sent the request
    }

    final isGroup = chat.isGroup;
    final chatEntity = _storageService.getChat(chat.id);

    Get.toNamed(
      AppRoutes.chat,
      arguments: {
        'chatId': chat.id,
        'userName': chat.userName,
        'recipientDeviceId': chat.id, // Use chat ID as recipient device ID
        'myDeviceId': _storageService.deviceId, // Add current user's device ID
        'isPendingConnection': isPendingConnection,
        'firstMessageSent': firstMessageSent,
        'isGroup': isGroup,
        'members': chatEntity?.members.map((m) => m.toJson()).toList() ?? [],
      },
    );
  }

  void showChatOptions(ChatListModel chat) {
    final nameController = TextEditingController(text: chat.userName);

    Get.bottomSheet(
      Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: const EdgeInsets.all(AppSizes.paddingL),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Row(
              children: [
                Container(
                  width: 50,
                  height: 50,
                  decoration: const BoxDecoration(
                    color: AppColors.senderBubble,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.person,
                    color: AppColors.textPrimary,
                    size: 30,
                  ),
                ),
                const SizedBox(width: AppSizes.paddingM),
                Expanded(
                  child: Text('Edit Contact', style: Get.textTheme.titleLarge),
                ),
              ],
            ),
            const SizedBox(height: AppSizes.paddingXL),

            // Name field
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Contact Name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: AppSizes.paddingXL),

            // Action buttons
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () {
                      final newName = nameController.text.trim();
                      if (newName.isNotEmpty) {
                        _renameChatUser(chat, newName);
                      }
                      Get.back();
                    },
                    icon: const Icon(Icons.save),
                    label: const Text('Save'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(width: AppSizes.paddingM),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Get.back();
                      _showDeleteConfirmation(chat);
                    },
                    icon: const Icon(Icons.delete),
                    label: const Text('Delete Chat'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.error,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
      isScrollControlled: true,
    );
  }

  void _renameChatUser(ChatListModel chat, String newName) {
    // Update the chat in storage
    final chatEntity = ChatEntity(
      id: chat.id,
      userName: newName,
      lastMessage: chat.lastMessage,
      lastMessageTime: chat.lastMessageTime,
      unreadCount: chat.unreadCount,
      isReply: chat.isReply,
      replyContent: chat.replyContent,
    );
    _storageService.saveChat(chatEntity);

    // Update the local list
    final index = chats.indexWhere((c) => c.id == chat.id);
    if (index != -1) {
      chats[index] = ChatListModel(
        id: chat.id,
        userName: newName,
        lastMessage: chat.lastMessage,
        lastMessageTime: chat.lastMessageTime,
        unreadCount: chat.unreadCount,
      );

      // Update filtered chats as well
      final filteredIndex = filteredChats.indexWhere((c) => c.id == chat.id);
      if (filteredIndex != -1) {
        filteredChats[filteredIndex] = chats[index];
      }
    }

    Get.snackbar(
      'Success',
      'Chat name updated to "$newName"',
      snackPosition: SnackPosition.TOP,
      duration: const Duration(seconds: 2),
    );
  }

  void _deleteChat(ChatListModel chat) async {
    try {
      debugPrint('🗑️ Attempting to delete chat: ${chat.id}');

      // Delete chat and all its messages from local storage
      await _storageService.deleteChat(chat.id);

      // Remove from UI list
      chats.removeWhere((c) => c.id == chat.id);

      // Update filtered chats as well
      filteredChats.value = List.from(chats);

      Get.snackbar(
        'Deleted',
        'Chat deleted successfully',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 2),
      );

      debugPrint('✅ Chat deleted from UI: ${chat.id}');
    } catch (e) {
      debugPrint('❌ Failed to delete chat: $e');
      Get.snackbar(
        'Error',
        'Failed to delete chat: $e',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 3),
      );
    }
  }

  /// Calculate actual unread count for a chat by counting unread messages in storage
  Future<int> _calculateUnreadCount(String chatId) async {
    try {
      final messages = await _storageService.getChatMessages(chatId);
      return messages
          .where((msg) => !msg.isMe && msg.status != MessageStatus.read)
          .length;
    } catch (e) {
      debugPrint('📊 Error calculating unread count for $chatId: $e');
      return 0;
    }
  }

  /// Recalculate total unread count across all chats and update badge
  Future<void> recalculateTotalUnreadCount() async {
    try {
      final allChats = _storageService.getAllChats();
      final totalUnread = allChats.fold<int>(
        0,
        (sum, chat) => sum + chat.unreadCount,
      );
      debugPrint('📊 Total unread count recalculated: $totalUnread');

      final badgeService = Get.find<BadgeService>();
      await badgeService.setTotalUnreadCount(totalUnread);
    } catch (e) {
      debugPrint('⚠️ Error recalculating total unread count: $e');
    }
  }

  void _showDeleteConfirmation(ChatListModel chat) {
    Get.defaultDialog(
      title: 'Delete Chat',
      middleText:
          'Are you sure you want to delete this conversation with ${chat.userName}? This action cannot be undone.',
      textConfirm: 'Delete',
      textCancel: 'Cancel',
      confirmTextColor: Colors.white,
      cancelTextColor: Colors.blue,
      buttonColor: Colors.red,
      onConfirm: () {
        _deleteChat(chat);
        Get.back(); // Close dialog
      },
    );
  }

  /// Get current device ID for sharing
  String getDeviceId() {
    return _storageService.deviceId ?? 'Unknown Device';
  }

  /// Initialize chat from scanned QR code - now sends connection request
  /// Persist an inviter's avatar (from QR/invite-link payloads) onto the ChatEntity
  /// and the live profile cache so every surface shows it immediately.
  Future<void> _applyInviterAvatar(String deviceId, String avatarUrl) async {
    try {
      if (Get.isRegistered<UserProfileCache>()) {
        await Get.find<UserProfileCache>().setAvatar(deviceId, avatarUrl);
      } else {
        final existing = _storageService.getChat(deviceId);
        if (existing != null) {
          await _storageService
              .saveChat(existing.copyWith(avatarUrl: avatarUrl));
        }
      }
    } catch (e) {
      debugPrint('⚠️ Failed to apply inviter avatar: $e');
    }
  }

  Future<void> initializeChatFromQR(String deviceId,
      {String? userName, String? avatarUrl}) async {
    try {
      // Persist the inviter's avatar immediately so the chat opens showing it.
      if (avatarUrl != null && avatarUrl.isNotEmpty) {
        unawaited(_applyInviterAvatar(deviceId, avatarUrl));
      }
      // QR payloads can predate the inviter's latest photo — always pull
      // the live profile so the chat opens with their current avatar.
      if (Get.isRegistered<UserProfileCache>()) {
        unawaited(Get.find<UserProfileCache>().fetchAndCacheProfile(deviceId));
      }

      // Check if chat already exists in memory list
      ChatListModel? existingChatModel = chats.firstWhereOrNull(
        (chat) => chat.id == deviceId,
      );

      // If not in memory, check storage
      if (existingChatModel == null) {
        final storedChat = _storageService.getChat(deviceId);
        if (storedChat != null) {
          // Convert stored chat to model
          existingChatModel = ChatListModel(
            id: storedChat.id,
            userName: storedChat.userName,
            lastMessage: storedChat.lastMessage,
            lastMessageTime: storedChat.lastMessageTime,
            unreadCount: storedChat.unreadCount,
          );
          // Add to memory list
          chats.insert(0, existingChatModel);
        }
      }

      if (existingChatModel != null) {
        // Chat exists, show message and navigate
        Get.snackbar(
          'Opening Chat',
          'Continuing conversation with ${existingChatModel.userName}',
          snackPosition: SnackPosition.TOP,
          backgroundColor: Colors.blue,
          colorText: Colors.white,
          duration: const Duration(seconds: 2),
        );

        // Navigate to existing chat (replacing QR scanner screen)
        Get.offAllNamed(
          AppRoutes.chat,
          arguments: {
            'chatId': deviceId,
            'userName': existingChatModel.userName,
            'recipientDeviceId': deviceId,
            'myDeviceId':
                _storageService.deviceId, // Add current user's device ID
          },
          predicate: (route) => route.settings.name == AppRoutes.chatList,
        );
        return;
      }

      // New contact - navigate to chat screen with pending connection state
      // Connection request will be sent when user types their first message
      try {
        // Resolve the real display name: QR-carried name -> saved contact ->
        // server profile -> friendly fallback. The bare getDisplayName()
        // used to return the generated @user_xxxxx handle for new contacts.
        final friendlyName = await CallerNameResolver.resolve(
          deviceId,
          payloadName: userName,
        );

        debugPrint(
          '📱 DEBUG: Navigating to chat screen for new contact: $deviceId',
        );

        // Persist the chat so it survives app restarts
        final newChatEntity = ChatEntity(
          id: deviceId,
          userName: friendlyName,
          lastMessage: '',
          lastMessageTime: DateTime.now(),
          unreadCount: 0,
          isReply: false,
          replyContent: null,
        );
        await _storageService.saveChat(newChatEntity);
        // User explicitly added this contact — known for strict-mode gates.
        _storageService.markContactKnown(deviceId);

        // Add to in-memory list so it shows immediately in the chat list
        final newChatModel = ChatListModel(
          id: deviceId,
          userName: friendlyName,
          lastMessage: '',
          lastMessageTime: DateTime.now(),
          unreadCount: 0,
        );
        chats.insert(0, newChatModel);
        filteredChats.value = List.from(chats);

        // Navigate to chat screen so user can send first message
        // Do NOT send connection request here - wait for first message
        Get.offAllNamed(
          AppRoutes.chat,
          arguments: {
            'chatId': deviceId,
            'userName': friendlyName,
            'recipientDeviceId': deviceId,
            'myDeviceId':
                _storageService.deviceId, // Add current user's device ID
            'isPendingConnection': true,
            'firstMessageSent': false,
          },
          predicate: (route) => route.settings.name == AppRoutes.chatList,
        );
      } catch (e) {
        Get.snackbar(
          'Error',
          'Failed to process QR code: ${e.toString()}',
          snackPosition: SnackPosition.TOP,
          duration: const Duration(seconds: 3),
        );
      }
    } catch (e) {
      Get.snackbar(
        'Error',
        'Failed to initialize chat from QR: ${e.toString()}',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 3),
      );
    }
  }

  @override
  void onClose() {
    _expiryPurgeTimer?.cancel();
    _expiryPurgeTimer = null;
    searchController.dispose();
    super.onClose();
  }
}
