import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:pear_messaging/features/chat_list/chat_list_model.dart';
import 'package:uuid/uuid.dart';
import '../../core/constants/app_colors.dart';
import '../../core/services/api_service.dart';
import '../../core/services/fcm_service.dart';
import '../../core/services/local_auth_service.dart';
import '../../core/services/local_storage_service.dart';
import '../../core/services/socket_service.dart';
import '../../core/services/block_service.dart';
import '../../core/services/caller_name_resolver.dart';
import '../../core/crypto/media_crypto.dart';
import '../../core/services/group_crypto_service.dart';
import '../../core/services/image_cache_service.dart';
import '../../core/services/media_upload_service.dart';
import '../../core/services/message_crypto_service.dart';
import '../../core/services/message_outbox_service.dart';
import '../../core/services/encryption_service.dart';
import '../../core/services/url_preview_service.dart';
import '../../core/services/badge_service.dart';
import '../../core/utils/message_pipeline_log.dart';
import '../../core/utils/presence_utils.dart';
import '../../storage/models/message_entity.dart';
import '../../storage/models/chat_entity.dart';
import '../../storage/models/group_member_entity.dart';
import '../../storage/models/reply_to_entity.dart';
import '../chat_list/chat_list_controller.dart';
import 'chat_message_model.dart';
import 'view_once_viewer_screen.dart';

class ChatController extends GetxController with WidgetsBindingObserver {
  final LocalStorageService _storageService = Get.find();
  final SocketService _socketService = Get.find();
  final BlockService _blockService = Get.find();
  final UrlPreviewService _urlPreviewService = Get.find();
  final _uuid = const Uuid(); // Initialize UUID generator

  // Guards against duplicate UI bubbles when the same messageId is delivered
  // twice in quick succession (e.g. a live socket event racing a
  // pending-messages replay on reconnect). Must be checked/added
  // synchronously before any `await` in the receive handlers below.
  final Set<String> _processingMessageIds = {};

  bool _isDisposed = false;
  bool _isScreenActive = false;
  final Map<String, Timer> _messageTimeouts = {};
  static const int _messageTimeoutSeconds = 45;

  /// WhatsApp-style auto-retry: a 'sending' message that times out is
  /// resent automatically up to this many times (clock stays visible
  /// during retries) before it is marked failed with a manual resend.
  static const int _maxAutoRetries = 3;
  final Map<String, int> _messageRetryAttempts = {};

  /// Upload progress per messageId (0.0 → 1.0). Consumed by the bubble widget.
  final Map<String, RxDouble> uploadProgressMap = {};

  // URL Preview
  final Rx<UrlPreview?> currentUrlPreview = Rx<UrlPreview?>(null);
  final RxBool isPreviewLoading = false.obs;

  late String chatId;
  late String
      recipientDeviceId; // The recipient's device ID for socket messaging
  late String myDeviceId;
  late bool isGroup;
  final RxList<GroupMemberEntity> groupMembers = <GroupMemberEntity>[].obs;

  /// Current member deviceIds for group sender-key rotation/distribution.
  List<String> get _groupMemberIds => groupMembers
      .map((m) => m.deviceId)
      .where((id) => id.isNotEmpty)
      .toList();
  final RxInt groupMemberCount = 0.obs;

  /// Multi-select state for the WhatsApp-style forward batch — long-press
  /// selects the first message, single taps toggle while a selection is
  /// active, clearing empties the set and exits selection mode.
  final RxSet<String> selectedMessageIds = <String>{}.obs;

  bool get isSelectionMode => selectedMessageIds.isNotEmpty;

  void toggleMessageSelection(String messageId) {
    if (!selectedMessageIds.remove(messageId)) {
      selectedMessageIds.add(messageId);
    }
  }

  void clearMessageSelection() {
    selectedMessageIds.clear();
  }

  /// Enter selection mode with [messageId] pre-selected — the per-message
  /// forward (↗) icon uses this so multi-share starts from that tap.
  void startForwardSelection(String messageId) {
    selectedMessageIds
      ..clear()
      ..add(messageId);
  }

  /// Selected messages in chronological (send) order for forwarding.
  List<ChatMessageModel> get selectedMessages {
    final selected = messages
        .where((m) => selectedMessageIds.contains(m.id))
        .toList();
    selected.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return selected;
  }

  final TextEditingController messageController = TextEditingController();
  final ScrollController scrollController = ScrollController();
  final FocusNode messageFocusNode = FocusNode();

  final RxList<ChatMessageModel> messages = <ChatMessageModel>[].obs;
  final RxBool isConnected = false.obs;
  final RxString connectionStatus = 'Offline'.obs;
  final RxBool isTyping = false.obs;

  final RxBool recipientTyping = false.obs;
  final RxBool recipientOnline = false.obs;
  final RxBool hasText = false.obs;
  final Rx<DateTime?> recipientLastSeen = Rx<DateTime?>(null);
  final RxString displayName = ''.obs;

  /// Peer's persisted avatar URL — the live value is resolved by VantAvatar
  /// through UserProfileCache; this is only the initial/hydrated seed.
  String? get peerAvatarUrl =>
      _storageService.getChat(isGroup ? chatId : recipientDeviceId)?.avatarUrl;
  final RxBool isBlockedByMe = false.obs;
  final RxBool hasBlockedMe = false.obs;
  final RxBool isBlocked = false.obs; // true if either direction is blocked
  final RxDouble scrollPosition = 0.0.obs; // For floating button visibility
  final RxString recipientStatus = ''.obs; // For UI display
  final RxBool isMuted = false.obs; // Notification mute status for this chat

  /// Disappearing-messages timer for this chat (seconds; 0 = off).
  /// Mirror of `ChatEntity.disappearingAfterSeconds` for reactive UI.
  final RxInt disappearingAfterSeconds = 0.obs;

  /// Mirror of `ChatEntity.isLocked` — driving the chat-lock toggle in
  /// settings. Locked chats are hidden from the main list behind auth.
  final RxBool isChatLocked = false.obs;

  /// Who may change this chat's disappearing timer: anyone in 1:1; in
  /// groups, admins only when the admins list is populated (otherwise
  /// every member).
  bool get canChangeDisappearingTimer {
    if (!isGroup) return true;
    final admins = _storageService.getChat(chatId)?.admins ?? const [];
    return admins.isEmpty || admins.contains(myDeviceId);
  }

  Timer? _expiryPurgeTimer;

  // 1:1 typing indicator state — _typingStopTimer emits `false` after 3s of
  // inactivity; _typingClearTimer is the 5s safety that clears a stale
  // "typing..." if the peer's `false` relay is lost.
  Timer? _typingStopTimer;
  Timer? _typingClearTimer;
  int _lastTypingSentMs = 0;
  bool _groupWasTyping = false;

  // Reply state management
  final Rx<ReplyToEntity?> replyToMessage = Rx<ReplyToEntity?>(null);

  // Pagination
  static const int _pageSize = 30;
  final RxBool hasMoreMessages = true.obs;
  final RxBool isLoadingMore = false.obs;
  List<MessageEntity> _allMessageEntities = [];

  @override
  void onInit() {
    final initStart = DateTime.now();
    debugPrint(
        '⏱️ ChatController.onInit() START: ${initStart.millisecondsSinceEpoch}');
    super.onInit();

    // Get arguments
    final args = Get.arguments as Map<String, dynamic>;
    chatId = args['chatId'] ?? '';
    // Notification taps can carry a stale @user_xxxxx placeholder (the
    // pending chat was saved before the responder's real name arrived).
    // Prefer any real name — argument first, then saved contact name —
    // and never let a placeholder overwrite a real one.
    final argName = (args['userName'] ?? '').toString();
    displayName.value = CallerNameResolver.resolveSync(
          chatId,
          payloadName: argName,
          savedNameLookup: (id) => _storageService.getDisplayName(id),
        ) ??
        _storageService.getDisplayName(chatId);
    // Async upgrade: storage may still hold a placeholder even when the
    // server profile already knows the responder's real name.
    if (CallerNameResolver.isPlaceholder(displayName.value, chatId)) {
      unawaited(CallerNameResolver.resolve(
        chatId,
        payloadName: argName,
        savedNameLookup: (id) => _storageService.getDisplayName(id),
      ).then((name) {
        if (!CallerNameResolver.isPlaceholder(name, chatId)) {
          displayName.value = name;
        }
      }));
    }
    recipientDeviceId = args['recipientDeviceId'] ?? '';
    myDeviceId = args['myDeviceId'] ?? '';
    isGroup = args['isGroup'] as bool? ?? false;

    if (isGroup) {
      final membersJson = args['members'] as List<dynamic>? ?? [];
      groupMembers.value = membersJson
          .map((m) => GroupMemberEntity.fromJson(m is Map<String, dynamic>
              ? m
              : Map<String, dynamic>.from(m as Map)))
          .toList();
      groupMemberCount.value = groupMembers.length;
    }

    // Initialize scroll position
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scrollController.hasClients) {
        scrollPosition.value = scrollController.offset;
      }
    });

    // Add scroll listener for floating button
    scrollController.addListener(() {
      if (scrollController.hasClients) {
        scrollPosition.value = scrollController.offset;
      }
    });

    // hasText must mirror the ACTUAL field content after every mutation —
    // typing, clear(), paste, delete, picker returns, failed sends.
    // TextEditingController listeners fire for all of these; onChanged
    // alone misses programmatic clear() (send path) so buttons got stuck.
    messageController.addListener(_syncHasText);
    _syncHasText();

    if (!isGroup) {
      // Initialize block state from global service
      _updateLocalBlockState();

      // Listen to global block state changes
      ever(_blockService.blockedUsersRx, (Map<String, bool> blockedUsers) {
        // Update local block state when global block state changes
        _updateLocalBlockState();
      });
    }

    // Setup socket listeners
    _setupSocketListeners();
    unawaited(_socketService.processPendingMessages());

    // Listen to connection status
    ever(_socketService.isConnected, (bool connected) {
      isConnected.value = connected;
      connectionStatus.value = connected ? 'Online' : 'Offline';

      // Check recipient presence and block status when we connect
      if (connected && !isGroup) {
        _checkRecipientPresence();
        _checkBlockStatus();
      } else if (!isGroup) {
        recipientOnline.value = false;
        _updatePresenceStatus();
      }
    });

    // Set initial connection status
    isConnected.value = _socketService.isConnected.value;
    connectionStatus.value =
        _socketService.isConnected.value ? 'Online' : 'Offline';

    if (!isGroup) {
      // Load last seen timestamp from storage
      _loadLastSeenFromStorage();

      // Check recipient presence if already connected
      if (_socketService.isConnected.value) {
        _checkRecipientPresence();
        _checkBlockStatus();
      }
    }

    // Mark this chat as active so foreground notifications are suppressed
    FCMService.activeChatId = isGroup ? chatId : recipientDeviceId;

    // Dismiss any existing notification for this sender
    _dismissNotificationForSender(isGroup ? chatId : recipientDeviceId);

    // Load messages after first frame so navigation animation starts instantly
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadMessages();
      _markMessagesAsRead();

      // Decrement badge count by this chat's unread count
      _decrementBadgeForChat();

      // Also refresh from storage to catch any messages saved by background FCM handler
      // This ensures messages from notifications are visible immediately
      refreshMessagesFromStorage();

      // Add another refresh after a short delay to catch any race conditions
      Future.delayed(const Duration(milliseconds: 500), () {
        refreshMessagesFromStorage();
        _markMessagesAsRead();
      });
    });
    _isScreenActive = true;
    debugPrint('📱 ChatController.onInit: _isScreenActive set to true');

    // Disappearing messages: hydrate the timer and start the purge worker.
    disappearingAfterSeconds.value =
        _storageService.getChat(chatId)?.disappearingAfterSeconds ?? 0;
    isChatLocked.value = _storageService.getChat(chatId)?.isLocked ?? false;
    isMuted.value = _storageService.getChat(chatId)?.isMuted ?? false;
    _expiryPurgeTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _purgeExpiredFromUi(),
    );

    // Register lifecycle observer to detect app background/foreground
    WidgetsBinding.instance.addObserver(this);

    final initEnd = DateTime.now();
    debugPrint(
        '⏱️ ChatController.onInit() END: ${initEnd.millisecondsSinceEpoch} (${initEnd.difference(initStart).inMicroseconds}μs)');
  }

  Future<void> _loadMessages() async {
    final loadStart = DateTime.now();
    debugPrint('⏱️ _loadMessages() START: ${loadStart.millisecondsSinceEpoch}');
    try {
      final storageStart = DateTime.now();
      _allMessageEntities = await _storageService.getChatMessages(chatId);
      final storageEnd = DateTime.now();
      debugPrint(
          '⏱️ getChatMessages() took: ${storageEnd.difference(storageStart).inMicroseconds}μs');

      final totalCount = _allMessageEntities.length;

      // Load only the last _pageSize messages initially
      final startIndex = (totalCount - _pageSize).clamp(0, totalCount);

      final mapStart = DateTime.now();
      messages.value = _allMessageEntities
          .sublist(startIndex)
          .map((msg) => ChatMessageModel.fromEntity(msg))
          .toList();
      final mapEnd = DateTime.now();
      debugPrint(
          '⏱️ Message mapping took: ${mapEnd.difference(mapStart).inMicroseconds}μs');

      hasMoreMessages.value = startIndex > 0;

      final loadEnd = DateTime.now();
      debugPrint(
          '📨 Loaded ${messages.length} of $totalCount messages for chat: $chatId');
      debugPrint(
          '⏱️ _loadMessages() TOTAL: ${loadEnd.difference(loadStart).inMicroseconds}μs');

      // Mark any delivered messages as read since user is now viewing the chat
      _markMessagesAsRead();
    } catch (e) {
      debugPrint('📨 Error getting messages: $e');
    }
  }

  /// Load older messages when user scrolls to top
  void loadMoreMessages() {
    if (isLoadingMore.value || !hasMoreMessages.value) return;
    isLoadingMore.value = true;

    try {
      final currentDisplayed = messages.length;
      final totalCount = _allMessageEntities.length;
      final remainingCount = totalCount - currentDisplayed;

      if (remainingCount <= 0) {
        hasMoreMessages.value = false;
        isLoadingMore.value = false;
        return;
      }

      // Load next batch of older messages
      final loadCount = remainingCount.clamp(0, _pageSize);
      final startIndex = remainingCount - loadCount;
      final olderMessages = _allMessageEntities
          .sublist(startIndex, startIndex + loadCount)
          .map((msg) => ChatMessageModel.fromEntity(msg))
          .toList();

      // Prepend older messages to the beginning
      messages.insertAll(0, olderMessages);

      hasMoreMessages.value = startIndex > 0;
      debugPrint(
          '📨 Loaded ${olderMessages.length} more messages. Total displayed: ${messages.length}');
    } catch (e) {
      debugPrint('📨 Error loading more messages: $e');
    } finally {
      isLoadingMore.value = false;
    }
  }

  /// Refresh messages from local storage (called when app resumes from background)
  Future<void> refreshMessagesFromStorage() async {
    try {
      debugPrint('🔄 Refreshing messages from storage for chat: $chatId');
      _allMessageEntities = await _storageService.getChatMessages(chatId);
      final totalCount = _allMessageEntities.length;

      if (totalCount == 0) {
        messages.clear();
        hasMoreMessages.value = false;
        return;
      }

      // Keep showing at least as many messages as currently displayed
      final currentCount = messages.length;
      final maxDisplay = totalCount > 0 ? totalCount : 0;
      final displayCount = currentCount > 0
          ? currentCount.clamp(_pageSize.clamp(0, maxDisplay), maxDisplay)
          : _pageSize.clamp(0, maxDisplay);

      // Ensure startIndex is valid
      final startIndex = (totalCount - displayCount).clamp(0, totalCount);

      // Safety check before sublist
      if (startIndex >= totalCount) {
        debugPrint(
            '⚠️ Invalid startIndex: $startIndex >= $totalCount, using 0');
        messages.value = _allMessageEntities
            .map((msg) => ChatMessageModel.fromEntity(msg))
            .toList();
        hasMoreMessages.value = false;
        return;
      }

      final newMessages = _allMessageEntities
          .sublist(startIndex)
          .map((msg) => ChatMessageModel.fromEntity(msg))
          .toList();

      // Preserve any in-flight pending messages (e.g. images/files still
      // uploading) that haven't been persisted to storage yet. Without this,
      // a storage refresh (triggered by app resume, e.g. after the file
      // picker backgrounds the app) would wipe out the pending bubble while
      // the upload is still in progress.
      final newMessageIds = newMessages.map((m) => m.id).toSet();
      final stillPendingMessages = messages
          .where((m) =>
              !newMessageIds.contains(m.id) &&
              (m.status == MessageStatus.sending ||
                  uploadProgressMap.containsKey(m.id)))
          .toList();
      if (stillPendingMessages.isNotEmpty) {
        newMessages.addAll(stillPendingMessages);
      }

      final lastNewId = newMessages.isNotEmpty ? newMessages.last.id : null;
      final lastCurrentId = messages.isNotEmpty ? messages.last.id : null;
      if (newMessages.length != messages.length || lastNewId != lastCurrentId) {
        debugPrint(
            '📬 Found new messages from storage (${messages.length} → ${newMessages.length}, preserved ${stillPendingMessages.length} pending)');
        messages.value = newMessages;
        hasMoreMessages.value = startIndex > 0;
      }
    } catch (e, stackTrace) {
      debugPrint('🔄 Error refreshing messages from storage: $e');
      debugPrint('Stack trace: $stackTrace');
    }
  }

  // Store the previous handlers to chain/restore calls when this controller closes
  Function(Map<String, dynamic>)? _previousMessageHandler;
  Function(Map<String, dynamic>)? _previousGroupMessageHandler;
  Function(Map<String, dynamic>)? _previousGroupTypingHandler;
  Function(Map<String, dynamic>)? _previousReactionHandler;
  Function(Map<String, dynamic>)? _previousMessageDeletedHandler;
  Function(Map<String, dynamic>)? _previousMessageEditedHandler;
  Function(Map<String, dynamic>)? _previousDisappearHandler;
  Function(Map<String, dynamic>)? _previousViewOnceHandler;
  Function(Map<String, dynamic>)? _previousTypingHandler;

  /// Check recipient's online presence
  void _checkRecipientPresence() {
    if (isGroup) return;
    _socketService.checkPresence(recipientDeviceId);
  }

  /// Check block status with the recipient
  void _checkBlockStatus() {
    if (isGroup) return;
    _socketService.checkBlockStatus(recipientDeviceId);
  }

  /// Block the current chat recipient
  void blockUser() {
    if (isGroup) return;
    _blockService.blockUser(recipientDeviceId);
    // Update local state to match global state
    _updateLocalBlockState();
  }

  /// Unblock the current chat recipient
  void unblockUser() {
    if (isGroup) return;
    _blockService.unblockUser(recipientDeviceId);
    // Update local state to match global state
    _updateLocalBlockState();
  }

  /// Update local block state from global BlockService
  void _updateLocalBlockState() {
    final isBlockedGlobally = _blockService.isUserBlocked(recipientDeviceId);
    final wasBlocked = isBlockedByMe.value;
    isBlockedByMe.value = isBlockedGlobally;
    isBlocked.value = isBlockedGlobally || hasBlockedMe.value;

    // Log when block state changes
    if (wasBlocked != isBlockedGlobally) {
      debugPrint(
          '🔄 Chat block state updated for $recipientDeviceId: ${wasBlocked ? "blocked" : "unblocked"} → ${isBlockedGlobally ? "blocked" : "unblocked"}');
    }
  }

  /// Update presence status using PresenceUtils
  void _updatePresenceStatus() {
    recipientStatus.value = PresenceUtils.getPresenceText(
      recipientOnline.value,
      recipientLastSeen.value,
    );
  }

  /// Load last seen timestamp from storage
  void _loadLastSeenFromStorage() {
    if (isGroup) return;
    try {
      final timestamp = _storageService.getLastSeen(recipientDeviceId);
      if (timestamp != null) {
        recipientLastSeen.value =
            DateTime.fromMillisecondsSinceEpoch(timestamp);
        _updatePresenceStatus();
      }
    } catch (e) {
      debugPrint('⚠️ Error loading last seen from storage: $e');
    }
  }

  /// Save last seen timestamp to storage
  void _saveLastSeenToStorage() {
    if (isGroup) return;
    try {
      if (recipientLastSeen.value != null) {
        _storageService.setLastSeen(
          recipientDeviceId,
          recipientLastSeen.value!.millisecondsSinceEpoch,
        );
      }
    } catch (e) {
      debugPrint('⚠️ Error saving last seen to storage: $e');
    }
  }

  /// Mark all unread messages from this chat as read
  Future<void> _markMessagesAsRead() async {
    debugPrint('📖 Marking messages as read...');
    debugPrint('📖 Total messages in chat: ${messages.length}');

    // Debug: Show all message statuses
    for (final msg in messages) {
      debugPrint(
          '📖 Message ${msg.id}: isMe=${msg.isMe}, status=${msg.status}');
    }

    // Find all unread messages from the recipient in this chat
    final unreadMessages = messages
        .where((msg) => !msg.isMe && msg.status != MessageStatus.read)
        .toList();

    debugPrint(
        '📖 Found ${unreadMessages.length} unread messages to mark as read');
    for (final msg in unreadMessages) {
      debugPrint(
          '📖 Unread message: ${msg.id} - isMe: ${msg.isMe} - status: ${msg.status}');
    }

    // Update message status in storage and UI
    for (final message in unreadMessages) {
      debugPrint('📖 Marking message as read: ${message.id}');

      try {
        // Check original status before updating to determine if we should send read acknowledgment
        final originalStatus = message.status;
        debugPrint(
            '📖 Original message status: ${message.id} -> $originalStatus');

        // Update in storage first
        await _storageService.updateMessageStatus(
            message.id, MessageStatus.read);

        // Update in UI + entity store (same staleness fix as
        // _updateMessageStatusIfNotRead — reactions rebuild from entities)
        final index = messages.indexWhere((msg) => msg.id == message.id);
        if (index != -1) {
          messages[index] =
              messages[index].copyWith(status: MessageStatus.read);
        }
        final entityIdx =
            _allMessageEntities.indexWhere((m) => m.id == message.id);
        if (entityIdx >= 0) {
          _allMessageEntities[entityIdx] = _allMessageEntities[entityIdx]
              .copyWith(status: MessageStatus.read);
        }

        // Send read acknowledgment to sender for delivered messages
        // This ensures sender sees blue checkmarks even if message was delivered while app was in background
        // Check original status BEFORE it was updated to read
        if (originalStatus == MessageStatus.delivered) {
          debugPrint(
              '📖 Sending read acknowledgment for delivered message: ${message.id} to recipient: $recipientDeviceId');
          if (isGroup) {
            _socketService.sendGroupReadAck(
              messageId: message.id,
              groupId: chatId,
            );
          } else {
            _socketService.sendReadAck(message.id, recipientDeviceId);
          }
        } else {
          debugPrint(
              '📖 Not sending read acknowledgment for message ${message.id} - original status: $originalStatus');
        }
      } catch (e) {
        debugPrint('❌ Error marking message as read: ${message.id}, $e');
      }
    }

    // Always clear the entity-level unread badge when the chat is opened —
    // not only when unread messages exist. A cross-chat preview leak can
    // leave a phantom unreadCount > 0 on a chat that contains zero unread
    // messages, and opening it must still clear the badge.
    var clearedUnreadBadge = false;
    try {
      final chat = _storageService.getChat(chatId);
      if (chat != null && chat.unreadCount != 0) {
        await _storageService.saveChat(chat.copyWith(unreadCount: 0));
        clearedUnreadBadge = true;
        debugPrint('📖 Reset unreadCount to 0 for chat: $chatId');
      }
    } catch (e) {
      debugPrint('⚠️ Error resetting unreadCount for chat $chatId: $e');
    }

    if (unreadMessages.isNotEmpty || clearedUnreadBadge) {
      if (unreadMessages.isNotEmpty) {
        debugPrint(
            '📖 Marked ${unreadMessages.length} messages as read for chat: $chatId');
      }

      // Recalculate total unread count and update badge
      try {
        final chatListController = Get.find<ChatListController>();
        await chatListController.recalculateTotalUnreadCount();
        debugPrint('📖 Recalculated total unread count and updated badge');
      } catch (e) {
        debugPrint('⚠️ Error recalculating total unread count: $e');
      }

      // Notify ChatListController to refresh unread counts
      try {
        final chatListController = Get.find<ChatListController>();
        debugPrint('📖 Refreshing chat list to update unread counts');
        chatListController.loadChats();
      } catch (e) {
        debugPrint(
            '⚠️ ChatListController not found, unread count will update on restart');
      }
    } else {
      debugPrint('📖 No unread messages found to mark as read');
    }
  }

  void _setupSocketListeners() {
    // Store the previous handler (from ChatListController)
    _previousMessageHandler = _socketService.onMessageReceived;
    _previousReactionHandler = _socketService.onMessageReaction;
    _socketService.onMessageReaction = _handleIncomingReaction;
    _previousMessageDeletedHandler = _socketService.onMessageDeleted;
    _socketService.onMessageDeleted = _handleIncomingDeleted;
    _previousMessageEditedHandler = _socketService.onMessageEdited;
    _socketService.onMessageEdited = _handleIncomingEdited;
    _previousDisappearHandler = _socketService.onDisappearTimerSet;
    _socketService.onDisappearTimerSet = _handleDisappearTimerSet;
    _previousViewOnceHandler = _socketService.onViewOnceOpened;
    _socketService.onViewOnceOpened = _handleViewOnceOpened;
    _previousTypingHandler = _socketService.onTyping;

    // Setup presence listeners when socket connects
    _setupPresenceListeners();

    // Re-setup listeners when socket reconnects
    ever(_socketService.isConnected, (bool connected) {
      if (connected) {
        _setupPresenceListeners();
        // Flush any messages that were queued while the socket was offline
        _flushOutbox();
        _flushControlOutbox();
        // Safety net: refresh from storage after reconnect to catch any messages
        // that arrived via FCM or other paths while socket was disconnected.
        // Delay allows pending_messages to arrive and be processed first.
        Future.delayed(const Duration(milliseconds: 1000), () {
          refreshMessagesFromStorage();
          _markMessagesAsRead();
        });
      }
    });

    // Socket may already be connected (app started online, chat opened
    // later) — the ever() above only fires on transitions, so flush any
    // 'sending' messages persisted from a previous session now.
    if (_socketService.isConnected.value) {
      _flushOutbox();
    }
  }

  void _setupPresenceListeners() {
    // Remove existing listeners to avoid duplicates
    _socketService.socket?.off('presence_status');
    _socketService.socket?.off('device_online');
    _socketService.socket?.off('device_offline');

    // Setup block event listeners (only relevant for 1-on-1 chats)
    if (!isGroup) {
      _setupBlockListeners();
    }

    // Connection request listener is now handled in onMessageReceived above

    if (isGroup) {
      _setupGroupSocketListeners();
      return;
    }

    // 1:1 typing indicator — chain any previous handler, then update the
    // appbar subtitle. A 5s safety timer clears "typing..." if the peer's
    // `false` relay is lost (disconnect mid-typing, etc.).
    _socketService.onTyping = (Map<String, dynamic> data) {
      _previousTypingHandler?.call(data);
      final senderId =
          data['senderId']?.toString() ?? data['chatId']?.toString() ?? '';
      if (senderId != recipientDeviceId) return;
      final typing = data['isTyping'] as bool? ?? false;
      recipientTyping.value = typing;
      _typingClearTimer?.cancel();
      if (typing) {
        _typingClearTimer = Timer(const Duration(seconds: 5), () {
          recipientTyping.value = false;
        });
      }
    };

    // Handle presence status responses
    _socketService.socket?.on('presence_status', (data) {
      debugPrint('📡 Presence status received: $data');
      if (data['deviceId'] == recipientDeviceId) {
        recipientOnline.value = data['online'] ?? false;

        // Update last seen if user was online
        if (recipientOnline.value) {
          recipientLastSeen.value = DateTime.now();
          _saveLastSeenToStorage();
        }

        _updatePresenceStatus();
      }
    });

    // Handle device online/offline broadcasts
    _socketService.socket?.on('device_online', (data) {
      debugPrint('📡 Device came online: $data');
      if (data['deviceId'] == recipientDeviceId) {
        recipientOnline.value = true;
        recipientLastSeen.value = DateTime.now();
        _saveLastSeenToStorage();
        _updatePresenceStatus();
      }
    });

    _socketService.socket?.on('device_offline', (data) {
      debugPrint('📡 Device went offline: $data');
      if (data['deviceId'] == recipientDeviceId) {
        recipientOnline.value = false;
        recipientLastSeen.value = DateTime.now();
        _saveLastSeenToStorage();
        _updatePresenceStatus();
      }
    });

    // Handle incoming messages - chain with previous handler
    _socketService.onMessageReceived = (Map<String, dynamic> data) async {
      debugPrint('📩 ChatController received message: $data');

      // Guard against the same message being delivered twice in quick
      // succession (e.g. live delivery racing a pending-messages replay).
      // Must run before any `await` so a second concurrent event can't
      // slip through while the first is still mid-flight.
      final incomingMessageId = data['messageId'] as String?;
      if (incomingMessageId != null) {
        if (_processingMessageIds.contains(incomingMessageId)) {
          debugPrint(
              '🔁 Duplicate message event ignored (already in flight): $incomingMessageId');
          return;
        }
        _processingMessageIds.add(incomingMessageId);
      }

      // Always call the previous handler first (ChatListController)
      // This ensures chat list is updated
      final previousResult = _previousMessageHandler?.call(data);
      if (previousResult is Future) await previousResult;

      // Match backend field names: messageId, senderDeviceId, encryptedPayload, timestamp
      // Sealed (v2s) packets omit senderDeviceId — the real sender lives in
      // the signed inner envelope, so decrypt first.
      final envelope = await SocketService.decryptIncomingEnvelope(
        claimedSenderId: data['senderDeviceId'] as String?,
        payload: data['encryptedPayload']?.toString() ?? '',
      );
      if (envelope == null) {
        // Transient decrypt failures (identity/ratchet not ready) must not
        // poison the in-flight dedup set — a later redelivery of the same
        // messageId would otherwise be skipped for the whole session.
        if (incomingMessageId != null) {
          _processingMessageIds.remove(incomingMessageId);
        }
        pipelineLog('decrypt_result',
            messageId: incomingMessageId?.toString(), reason: 'fail');
        debugPrint(
            '⚠️ Dropping undecryptable message ${data['messageId']}');
        return;
      }
      final senderId = envelope.senderId;
      if (senderId.isEmpty) {
        if (incomingMessageId != null) {
          _processingMessageIds.remove(incomingMessageId);
        }
        return;
      }

      // Group sender-key distribution rides the pairwise channel as a
      // VGK1: control payload — store the key, never render a bubble.
      if (Get.isRegistered<GroupCryptoService>() &&
          await Get.find<GroupCryptoService>()
              .maybeHandleKeyDistribution(senderId, envelope.text)) {
        debugPrint('🔑 Consumed VGK1 key payload from $senderId');
        return;
      }

      // Only add to UI if message is from the current chat recipient
      if (senderId == recipientDeviceId) {
        // Check if sender is blocked by current user
        if (isBlockedByMe.value) {
          debugPrint('🚫 Message from blocked user $senderId ignored');
          return;
        }

        var decryptedContent = envelope.text;
        final timestamp =
            DateTime.fromMillisecondsSinceEpoch(data['timestamp'] ?? 0);

        // Check if message already exists in Hive (FCM may have saved it) or UI
        final messageId = data['messageId'] ?? _uuid.v4();
        final existsInUi = messages.any((m) => m.id == messageId);
        if (existsInUi) {
          debugPrint('🔁 Socket message $messageId already in UI, skipping');
          return;
        }

        // Check if message exists in Hive but not in UI (race condition fix)
        final existsInHive = _storageService.messageExists(messageId);
        if (existsInHive) {
          debugPrint(
              '🔁 Socket message $messageId exists in Hive but not UI, adding to UI');
          // Load the message from Hive and add to UI
          final savedMessages =
              await _storageService.getChatMessages(recipientDeviceId);
          final savedMessage =
              savedMessages.firstWhere((m) => m.id == messageId,
                  orElse: () => MessageEntity(
                        id: '',
                        chatId: '',
                        senderId: '',
                        receiverId: '',
                        content: '',
                        timestamp: DateTime.now(),
                        status: MessageStatus.sending,
                        isMe: false,
                      ));
          if (savedMessage.id.isNotEmpty) {
            _appendMessage(savedMessage);
            _scrollToBottom();
            // Mark as read if screen is active
            if (_isScreenActive) {
              _updateMessageStatusIfNotRead(messageId, MessageStatus.read);
              _socketService.sendReadAck(messageId, senderId);
            }
            return;
          }
        }

        // Determine message type
        MessageType messageType = MessageType.text;
        if (decryptedContent.startsWith('FILE:')) {
          messageType = MessageType.file;
        } else if (decryptedContent.startsWith('MEDIA:') ||
            decryptedContent.startsWith('IMAGE:')) {
          messageType = MessageType.image;
        } else if (decryptedContent.startsWith('AUDIO:')) {
          messageType = MessageType.audio;
        }

        // Parse reply metadata if present — the sealed payload carries it
        // inside the ciphertext, legacy packets on the wire map.
        ReplyToEntity? replyTo;
        final replyToJson = envelope.replyTo ?? data['replyTo'];
        if (replyToJson != null) {
          try {
            replyTo =
                ReplyToEntity.fromJson(replyToJson as Map<String, dynamic>);
            debugPrint('🔁 Reply metadata parsed: ${replyTo.messageId}');
          } catch (e) {
            debugPrint('⚠️ Failed to parse reply metadata: $e');
          }
        }

        // Check if message already exists in storage (saved by FCM background handler)
        final messageExists = _storageService.messageExists(messageId);
        debugPrint(
            '📨 Socket message: $messageId, chatId: $chatId, messageExists: $messageExists, _isScreenActive: $_isScreenActive');

        // Mark as read only if:
        // 1. User is actively viewing this chat screen AND
        // 2. Message doesn't already exist in storage (to prevent overwriting FCM-saved delivered status)
        final messageStatus = (_isScreenActive && !messageExists)
            ? MessageStatus.read
            : MessageStatus.delivered;

        debugPrint('📨 Socket message status: $messageStatus');

        final message = MessageEntity(
          id: messageId,
          chatId: chatId,
          senderId: senderId,
          receiverId: myDeviceId,
          content: decryptedContent,
          timestamp: timestamp,
          status: messageStatus,
          isMe: false,
          type: messageType,
          replyTo: replyTo,
          fileName: envelope.fileName ?? data['fileName'] as String?,
          fileSize: envelope.fileSize ?? data['fileSize'] as int?,
          isCompressed:
              envelope.compressed ?? data['compressed'] as bool?,
          audioDuration: envelope.duration ?? data['duration'] as int?,
          waveformData:
              envelope.waveformData ?? data['waveformData'] as String?,
          // Sender-stamped expiry wins; saveMessage stamps one from the
          // chat timer when the payload doesn't carry it.
          expiresAt: envelope.expiresAt ?? (data['expiresAt'] as num?)?.toInt(),
          // View-once: render "[1] Photo" tile; media is fetched only on tap.
          isViewOnce: envelope.isViewOnce || data['isViewOnce'] == true,
          // Forwarded marker — sealed payloads carry 'fwd' inside the
          // ciphertext; the legacy XOR path puts 'forwarded' on the wire.
          isForwarded: envelope.isForwarded || data['forwarded'] == true,
        );

        await _storageService.saveMessage(message);

        pipelineLog('decrypt_result',
            messageId: incomingMessageId?.toString(), reason: 'ok');
        // Add message to chat
        _appendMessage(message);
        pipelineLog('ui_state_emitted',
            messageId: messageId.toString(), reason: 'chat_open');

        // Send read ack only if screen is active
        if (_isScreenActive) {
          _socketService.sendReadAck(messageId, senderId);
          // Update storage status to read (saved as delivered by ChatListController)
          _updateMessageStatusIfNotRead(messageId, MessageStatus.read);
        }

        _scrollToBottom();
      }
    };

    // Handle message status updates
    _socketService.onMessageStatus = (String messageId, String status) {
      debugPrint('📊 Message status update: $messageId -> $status');
      final index = messages.indexWhere((msg) => msg.id == messageId);
      if (index != -1) {
        MessageStatus newStatus;
        switch (status) {
          case 'sent':
            newStatus = MessageStatus.sent;
            break;
          case 'delivered':
            newStatus = MessageStatus.delivered;
            break;
          case 'stored':
            newStatus = MessageStatus.sent; // Backend stored message = sent
            break;
          case 'read':
            newStatus = MessageStatus.read;
            break;
          case 'failed':
            // Never downgrade from sent/delivered/read to failed
            // Server might send stale 'failed' status after message is already delivered
            if (messages[index].status != MessageStatus.sending) {
              debugPrint(
                  '📊 Ignoring failed status for $messageId - current status: ${messages[index].status} (not sending)');
              return;
            }
            newStatus = MessageStatus.failed;
            break;
          default:
            newStatus = MessageStatus.sending;
        }

        // If message is already read, don't downgrade to any other status
        if (messages[index].status == MessageStatus.read) {
          debugPrint('📊 Skipping status update for $messageId - already read');
          return;
        }

        debugPrint(
            '📊 Updating message status: $messageId ${messages[index].status} -> $newStatus');

        // Prevent status downgrade (e.g., from delivered back to sent, or from sent back to failed)
        final currentStatus = messages[index].status;
        if (_isStatusDowngrade(currentStatus, newStatus)) {
          debugPrint(
              '📊 Ignoring status downgrade for $messageId: $currentStatus -> $newStatus');
          return;
        }

        // Cancel timeout if message is successfully sent/delivered/read
        if (newStatus == MessageStatus.sent ||
            newStatus == MessageStatus.delivered ||
            newStatus == MessageStatus.read) {
          _messageTimeouts[messageId]?.cancel();
          _messageTimeouts.remove(messageId);
        }

        // Delegate to _updateMessageStatusIfNotRead which persists to Hive
        // and updates UI while preserving all fields (type, mediaToken, replyTo, etc.)
        _updateMessageStatusIfNotRead(messageId, newStatus);
      }
    };

    // Handle user offline notification
    _socketService.onUserOffline = (String recipientId) {
      if (recipientId == recipientDeviceId) {
        debugPrint('👤 Recipient is offline, message will be stored');
      }
    };
  }

  /// Setup group-specific socket listeners.
  void _setupGroupSocketListeners() {
    // Save the previous handlers so we can restore them when this screen closes.
    // Do NOT call socket.off(...) here; SocketService owns the IO listeners and
    // they simply dispatch to the current callback. Removing them would prevent
    // group_message_status and other group events from ever reaching the UI.
    _previousGroupMessageHandler ??= _socketService.onGroupMessageReceived;
    _previousGroupTypingHandler ??= _socketService.onGroupTyping;

    _socketService.onGroupMessageReceived = (Map<String, dynamic> data) async {
      debugPrint('📩 ChatController received group message: $data');

      final groupId = data['groupId']?.toString();
      final senderId = data['senderDeviceId']?.toString();
      final messageId = data['messageId']?.toString() ?? _uuid.v4();

      if (groupId == null || groupId != chatId) {
        debugPrint('🔁 Group message not for current chat, ignoring');
        return;
      }

      // Guard against duplicate delivery races (see onMessageReceived above).
      if (_processingMessageIds.contains(messageId)) {
        debugPrint(
            '🔁 Duplicate group message event ignored (already in flight): $messageId');
        return;
      }
      _processingMessageIds.add(messageId);

      final existsInUi = messages.any((m) => m.id == messageId);
      if (existsInUi) {
        debugPrint(
            '🔁 Group socket message $messageId already in UI, skipping');
        return;
      }

      final existsInHive = _storageService.messageExists(messageId);
      if (existsInHive) {
        final savedMessages = await _storageService.getChatMessages(chatId);
        final savedMessage = savedMessages.firstWhere(
          (m) => m.id == messageId,
          orElse: () => MessageEntity(
            id: '',
            chatId: '',
            senderId: '',
            receiverId: '',
            content: '',
            timestamp: DateTime.now(),
            status: MessageStatus.sending,
            isMe: false,
          ),
        );
        if (savedMessage.id.isNotEmpty) {
          _appendMessage(savedMessage);
          _scrollToBottom();
          if (_isScreenActive) {
            _socketService.sendGroupReadAck(
                messageId: messageId, groupId: groupId);
            _updateMessageStatusIfNotRead(messageId, MessageStatus.read);
          }
          return;
        }
      }

      final cipherText = data['encryptedPayload']?.toString() ?? '';
      // v2g:/v3g: group sender-key frames → AES-256-GCM; anything else is
      // a legacy XOR payload handled inside decryptForGroup.
      final decrypted = await Get.find<GroupCryptoService>().decryptForGroup(
            groupId: groupId,
            senderDeviceId: senderId ?? '',
            payload: cipherText,
          );
      if (decrypted == null) {
        // Never persist '🔒 Encrypted message' — it would shadow the real
        // content via messageExists dedup on every later redelivery.
        _processingMessageIds.remove(messageId);
        debugPrint('⚠️ Group message $messageId undecryptable — dropped');
        return;
      }
      final decryptedContent = decrypted;
      final timestamp = DateTime.fromMillisecondsSinceEpoch(
          data['timestamp'] ?? DateTime.now().millisecondsSinceEpoch);

      MessageType messageType = MessageType.text;
      if (decryptedContent.startsWith('FILE:')) {
        messageType = MessageType.file;
      } else if (decryptedContent.startsWith('MEDIA:') ||
          decryptedContent.startsWith('IMAGE:')) {
        messageType = MessageType.image;
      } else if (decryptedContent.startsWith('AUDIO:')) {
        messageType = MessageType.audio;
      }

      ReplyToEntity? replyTo;
      if (data['replyTo'] != null) {
        try {
          replyTo =
              ReplyToEntity.fromJson(data['replyTo'] as Map<String, dynamic>);
        } catch (e) {
          debugPrint('⚠️ Failed to parse group reply metadata: $e');
        }
      }

      final messageStatus = (_isScreenActive && !existsInHive)
          ? MessageStatus.read
          : MessageStatus.delivered;

      final senderName = _storageService.getDisplayName(senderId ?? '');

      final message = MessageEntity(
        id: messageId,
        chatId: chatId,
        senderId: senderId ?? '',
        receiverId: chatId,
        content: decryptedContent,
        timestamp: timestamp,
        status: messageStatus,
        isMe: senderId == myDeviceId,
        type: messageType,
        replyTo: replyTo,
        senderName: senderName,
        fileName: data['fileName'] as String?,
        fileSize: data['fileSize'] as int?,
        isCompressed: data['compressed'] as bool?,
        audioDuration: data['duration'] as int?,
        waveformData: data['waveformData'] as String?,
        isForwarded: data['forwarded'] == true,
      );

      await _storageService.saveMessage(message);
      _appendMessage(message);
      pipelineLog('ui_state_emitted',
          messageId: messageId, reason: 'group');

      if (_isScreenActive) {
        _socketService.sendGroupReadAck(messageId: messageId, groupId: groupId);
        _updateMessageStatusIfNotRead(messageId, MessageStatus.read);
      }

      _scrollToBottom();
    };

    _socketService.onGroupMessageStatus = (Map<String, dynamic> data) {
      debugPrint('📊 Group message status update: $data');
      final messageId = data['messageId']?.toString();
      final totalMembers = data['totalMembers'] as int?;
      final deliveredTo = data['deliveredTo'] as List<dynamic>?;
      final readBy = data['readBy'] as List<dynamic>?;
      final serverStatus = data['status']?.toString().toLowerCase();

      if (messageId == null) return;

      final index = messages.indexWhere((msg) => msg.id == messageId);
      if (index == -1) return;

      final deliveredCount = deliveredTo?.length ?? 0;
      final readCount = readBy?.length ?? 0;

      // Derive the tick status from the explicit server status and the member counts.
      // We only upgrade the status; _updateMessageStatusIfNotRead prevents downgrades.
      MessageStatus? newStatus;
      if (serverStatus == 'failed') {
        newStatus = MessageStatus.failed;
      } else if (totalMembers != null && totalMembers > 0) {
        if (readCount >= totalMembers) {
          newStatus = MessageStatus.read;
        } else if (deliveredCount >= totalMembers) {
          newStatus = MessageStatus.delivered;
        } else if (serverStatus == 'sent' ||
            deliveredCount > 0 ||
            readCount > 0) {
          // Server has accepted the message and begun delivery.
          newStatus = MessageStatus.sent;
        }
      } else if (serverStatus == 'sent') {
        newStatus = MessageStatus.sent;
      }

      if (newStatus != null) {
        _updateMessageStatusIfNotRead(messageId, newStatus);
      }

      _updateMessageCounts(
        messageId: messageId,
        totalMembers: totalMembers,
        deliveredCount: deliveredCount,
        readCount: readCount,
      );
    };

    _socketService.onGroupTyping = (Map<String, dynamic> data) {
      debugPrint('👥 Group typing indicator: $data');
      final groupId = data['groupId']?.toString();
      if (groupId != chatId) return;
      final typing = data['isTyping'] as bool? ?? false;
      recipientTyping.value = typing;
      if (!typing) {
        Future.delayed(const Duration(seconds: 3), () {
          if (recipientTyping.value) recipientTyping.value = false;
        });
      }
    };

    _socketService.onGroupInfoUpdated = (Map<String, dynamic> data) async {
      debugPrint('👥 ChatController group info updated: $data');
      final groupId = data['groupId']?.toString();
      if (groupId != chatId) return;
      await _refreshGroupInfo();
    };

    _socketService.onGroupMemberAdded = (Map<String, dynamic> data) async {
      debugPrint('👥 ChatController group member added: $data');
      final groupId = data['groupId']?.toString();
      if (groupId != chatId) return;
      await _refreshGroupInfo();
    };

    _socketService.onGroupMemberRemoved = (Map<String, dynamic> data) async {
      debugPrint('👥 ChatController group member removed: $data');
      final groupId = data['groupId']?.toString();
      if (groupId != chatId) return;
      final removedDeviceId = data['deviceId']?.toString();
      if (removedDeviceId == myDeviceId) {
        // Current user was removed from the group — wipe group keys.
        if (Get.isRegistered<GroupCryptoService>()) {
          unawaited(Get.find<GroupCryptoService>().clearGroup(groupId!));
        }
        Get.offAllNamed('/main');
        Get.snackbar('Removed', 'You were removed from the group');
        return;
      }
      await _refreshGroupInfo();
    };

    _socketService.onGroupMemberLeft = (Map<String, dynamic> data) async {
      debugPrint('👥 ChatController group member left: $data');
      final groupId = data['groupId']?.toString();
      if (groupId != chatId) return;
      await _refreshGroupInfo();
    };

    _socketService.onGroupDissolved = (Map<String, dynamic> data) {
      debugPrint('👥 ChatController group dissolved: $data');
      final groupId = data['groupId']?.toString();
      if (groupId != chatId) return;
      if (Get.isRegistered<GroupCryptoService>()) {
        unawaited(Get.find<GroupCryptoService>().clearGroup(groupId!));
      }
      Get.offAllNamed('/main');
      Get.snackbar('Group dissolved', 'This group has been dissolved');
    };
  }

  Future<void> _refreshGroupInfo() async {
    try {
      if (myDeviceId.isEmpty) return;
      final response = await ApiService.to.getGroup(
        groupId: chatId,
        deviceId: myDeviceId,
      );
      final groupData = response['group'] as Map<String, dynamic>?;
      if (groupData == null) return;

      await _storageService.saveGroupChatFromApi(groupData,
          myDeviceId: myDeviceId);
      final chat = _storageService.getChat(chatId);
      if (chat != null) {
        displayName.value = chat.groupName ?? chat.userName;
        groupMembers.value = List.from(chat.members);
        groupMemberCount.value = chat.members.length;
      }
    } catch (e) {
      debugPrint('⚠️ Failed to refresh group info: $e');
    }
  }

  /// Setup block event listeners
  void _setupBlockListeners() {
    // Handle block status response
    _socketService.onBlockStatus = (Map<String, dynamic> data) {
      debugPrint('🚫 Block status received: $data');
      if (data['status'] == 'success' &&
          data['targetDeviceId'] == recipientDeviceId) {
        // Redis returns 0/1 integers instead of booleans
        isBlockedByMe.value =
            data['isBlockedByMe'] == true || data['isBlockedByMe'] == 1;
        hasBlockedMe.value =
            data['hasBlockedMe'] == true || data['hasBlockedMe'] == 1;
        isBlocked.value = isBlockedByMe.value || hasBlockedMe.value;
        debugPrint(
            '🚫 Block state updated - blockedByMe: ${isBlockedByMe.value}, blockedMe: ${hasBlockedMe.value}');
      }
    };

    // Handle user blocked notification (real-time)
    _socketService.onUserBlocked = (Map<String, dynamic> data) {
      debugPrint('🚫 User blocked event: $data');
      final status = data['status'] as String?;
      if (status == 'success' && data['targetDeviceId'] == recipientDeviceId) {
        // I blocked the recipient
        isBlockedByMe.value = true;
        isBlocked.value = true;
      } else if (status == 'blocked_by_other' &&
          data['blockerDeviceId'] == recipientDeviceId) {
        // Recipient blocked me
        hasBlockedMe.value = true;
        isBlocked.value = true;
      }
    };

    // Handle user unblocked notification (real-time)
    _socketService.onUserUnblocked = (Map<String, dynamic> data) {
      debugPrint('✅ User unblocked event: $data');
      final status = data['status'] as String?;
      if (status == 'success' && data['targetDeviceId'] == recipientDeviceId) {
        // I unblocked the recipient
        isBlockedByMe.value = false;
        isBlocked.value = hasBlockedMe.value;
      } else if (status == 'unblocked_by_other' &&
          data['unblockerDeviceId'] == recipientDeviceId) {
        // Recipient unblocked me
        hasBlockedMe.value = false;
        isBlocked.value = isBlockedByMe.value;

        // Check global block state before sending
        _updateLocalBlockState();

        // Prevent sending if blocked
        if (isBlocked.value) {
          debugPrint('🚫 Cannot send message - user is blocked');
          Get.snackbar(
            'Blocked',
            'You cannot send messages to this user',
            snackPosition: SnackPosition.TOP,
            backgroundColor: Colors.red.shade100,
            colorText: Colors.red.shade800,
            duration: const Duration(seconds: 3),
          );
          messageController.clear();
          return;
        }

        final messageId = _uuid.v4();
        final timestamp = DateTime.now();

        // Create message entity for text message with sending status
        final message = MessageEntity(
          id: messageId,
          chatId: chatId,
          senderId: myDeviceId,
          receiverId: recipientDeviceId,
          content: 'Hello',
          timestamp: timestamp,
          status: MessageStatus.sending,
          isMe: true,
        );

        // Add to UI immediately with sending status
        _appendMessage(message);
        messages.refresh(); // Force UI update

        // Save locally
        _storageService.saveMessage(message);

        // Update chat list immediately after sending
        _updateChatListAfterSending('Hello', timestamp);

        // Send via socket
        _socketService
            .sendMessage(
          messageId: messageId,
          recipientDeviceId: recipientDeviceId,
          content: 'Hello',
        )
            .then((success) {
          if (success) {
            _updateMessageStatusIfNotRead(messageId, MessageStatus.sent);
          }
          // If !success (socket disconnected): message stays in 'sending' state.
          // _flushOutbox() will retry automatically when socket reconnects.
          // Do not mark as failed immediately - let timeout mechanism handle it.
        });

        _scrollToBottom();
      }
    };
  }

  void sendMessage() {
    final text = messageController.text.trim();
    if (text.isEmpty) return;

    // Edit mode: sendMessage() doubles as the edit-submit path.
    if (editingMessage.value != null) {
      submitEdit();
      return;
    }

    // Prevent sending if blocked (1-on-1 only)
    if (!isGroup && isBlocked.value) {
      debugPrint('🚫 Cannot send message - user is blocked');
      return;
    }

    // Clear URL preview when sending message
    clearUrlPreview();

    final messageId = _uuid.v4();
    final timestamp = DateTime.now();
    final expiresAt = _newMessageExpiresAt;

    // Create message entity with reply metadata if present
    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: text,
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      replyTo: replyToMessage.value,
      expiresAt: expiresAt,
    );

    // Add to UI
    _appendMessage(message);

    // Clear input and reply state
    messageController.clear();
    final replyToData = replyToMessage.value?.toJson();
    cancelReply();

    // Save locally
    _storageService.saveMessage(message);

    // Update chat list immediately after sending
    _updateChatListAfterSending(text, timestamp);

    if (isGroup) {
      if (_groupWasTyping) {
        _groupWasTyping = false;
        _socketService.sendGroupTyping(groupId: chatId, isTyping: false);
      }
      // Send via group socket with reply metadata
      _socketService
          .sendGroupMessage(
        groupId: chatId,
        messageId: messageId,
        payload: text,
        messageType: 'text',
        memberIds: _groupMemberIds,
        replyTo: replyToData,
      )
          .then((success) {
        if (!success) {
          debugPrint(
              '⚠️ Group socket send failed for $messageId - keeping in sending state for retry');
        }
      });
    } else {
      // Send via socket with reply metadata
      _socketService
          .sendMessage(
        messageId: messageId,
        recipientDeviceId: recipientDeviceId,
        content: text,
        replyTo: replyToData,
        expiresAt: expiresAt,
      )
          .then((success) {
        // Don't update status locally - wait for server status update
        // This prevents race condition where server sends 'failed' before local 'sent' update
        // Server will send 'sent'/'delivered'/'read' status via onMessageStatus callback
        if (!success) {
          debugPrint(
              '⚠️ Socket send failed for $messageId - keeping in sending state for retry');
        }
      });
    }

    // Schedule timeout so message eventually shows as failed if never delivered
    _scheduleMessageTimeout(messageId);

    if (!isGroup) _emitTyping(false);

    _scrollToBottom();
  }

  /// Derives the input-bar button state from the live controller text.
  /// Bound as a TextEditingController listener in onInit so it fires for
  /// every mutation — including clear() after send, which onChanged misses.
  void _syncHasText() {
    hasText.value = messageController.text.trim().isNotEmpty;
  }

  void onTyping(String text) {
    _syncHasText();

    // Send typing indicator for groups — emit `false` once when the field
    // goes empty so members aren't left showing a stale indicator.
    if (isGroup) {
      final typing = text.isNotEmpty;
      if (typing || _groupWasTyping) {
        _socketService.sendGroupTyping(groupId: chatId, isTyping: typing);
      }
      _groupWasTyping = typing;
    } else {
      _emitTyping(text.isNotEmpty);
    }

    // Handle URL preview
    _handleUrlPreview(text);
  }

  /// Emit a 1:1 typing indicator. `true` is throttled to ~1 emit per 3s
  /// (each buys ~3s of "typing..." on the peer's screen); `false` always
  /// fires — on inactivity timeout, on send, and on screen close.
  void _emitTyping(bool typing) {
    // For 1:1 chats chatId IS the peer device id — fall back to it if the
    // recipientDeviceId argument wasn't provided (e.g. opened from the
    // chat list).
    final target = recipientDeviceId.isNotEmpty ? recipientDeviceId : chatId;
    if (target.isEmpty) return;
    _typingStopTimer?.cancel();
    if (typing) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastTypingSentMs >= 3000) {
        _lastTypingSentMs = now;
        _socketService.sendTyping(
          recipientId: target,
          isTyping: true,
        );
      }
      _typingStopTimer = Timer(const Duration(seconds: 3), () {
        _socketService.sendTyping(
          recipientId: target,
          isTyping: false,
        );
      });
    } else {
      _socketService.sendTyping(
        recipientId: target,
        isTyping: false,
      );
    }
  }

  /// Handle URL preview while typing
  void _handleUrlPreview(String text) {
    // "Disable link previews" (Settings → Advanced) — never fetch OG
    // metadata: no request leaves this device, no preview renders.
    if (_storageService.disableLinkPreviews) {
      currentUrlPreview.value = null;
      isPreviewLoading.value = false;
      return;
    }

    final urls = _urlPreviewService.extractUrls(text);

    if (urls.isEmpty) {
      // Clear preview if no URLs
      currentUrlPreview.value = null;
      return;
    }

    // Show loading state
    isPreviewLoading.value = true;

    // Preview the first URL found (WhatsApp shows one preview at a time)
    final firstUrl = urls.first;
    _urlPreviewService.previewUrlWithDebounce(firstUrl, (preview) {
      if (!_isDisposed) {
        currentUrlPreview.value = preview;
        isPreviewLoading.value = false;
      }
    });
  }

  /// Clear URL preview (call when sending message)
  void clearUrlPreview() {
    currentUrlPreview.value = null;
    isPreviewLoading.value = false;
  }

  /// Update chat list after sending a message
  void _updateChatListAfterSending(String messageContent, DateTime timestamp) {
    try {
      final chatListController = Get.find<ChatListController>();

      // Find the current chat in the list
      final chatIndex = chatListController.chats.indexWhere(
          (chat) => chat.id == (isGroup ? chatId : recipientDeviceId));

      if (chatIndex != -1) {
        // Update existing chat
        final existingChat = chatListController.chats[chatIndex];
        final updatedChat = ChatListModel(
          id: existingChat.id,
          userName: existingChat.userName,
          lastMessage: messageContent,
          lastMessageTime: timestamp,
          unreadCount: existingChat.unreadCount, // Keep existing unread count
          isGroup: existingChat.isGroup,
        );

        // Move to top of list and update
        chatListController.chats.removeAt(chatIndex);
        chatListController.chats.insert(0, updatedChat);

        // Persist last-message update to storage, preserving existing entity fields
        final existingEntity = _storageService.getChat(updatedChat.id);
        if (existingEntity != null) {
          _storageService.saveChat(existingEntity.copyWith(
            lastMessage: updatedChat.lastMessage,
            lastMessageTime: updatedChat.lastMessageTime,
          ));
        } else {
          _storageService.saveChat(
            ChatEntity(
              id: updatedChat.id,
              userName: updatedChat.userName,
              lastMessage: updatedChat.lastMessage,
              lastMessageTime: updatedChat.lastMessageTime,
              unreadCount: updatedChat.unreadCount,
              isReply: replyToMessage.value != null,
              replyContent: replyToMessage.value?.content,
              isGroup: updatedChat.isGroup,
            ),
          );
        }

        // Update filtered chats to trigger UI refresh
        chatListController.filteredChats.value =
            List.from(chatListController.chats);

        debugPrint('✅ Chat list updated after sending message');
      } else if (!isGroup) {
        // Chat doesn't exist in list yet — create and persist it now so it
        // survives app restarts and appears in the chat list immediately.
        debugPrint(
            '📝 Chat not in list yet — creating new chat entry for: $recipientDeviceId');

        final newChat = ChatEntity(
          id: recipientDeviceId,
          userName: displayName.value,
          lastMessage: messageContent,
          lastMessageTime: timestamp,
          unreadCount: 0,
          isReply: replyToMessage.value != null,
          replyContent: replyToMessage.value?.content,
        );
        _storageService.saveChat(newChat);

        final newChatModel = ChatListModel(
          id: recipientDeviceId,
          userName: displayName.value,
          lastMessage: messageContent,
          lastMessageTime: timestamp,
          unreadCount: 0,
          isReply: replyToMessage.value != null,
          replyContent: replyToMessage.value?.content,
        );
        chatListController.chats.insert(0, newChatModel);
        chatListController.filteredChats.value =
            List.from(chatListController.chats);

        debugPrint(
            '✅ New chat entry created and persisted for: $recipientDeviceId');
      }
    } catch (e) {
      debugPrint(
          '⚠️ ChatListController not found, chat list will update on next load: $e');
    }
  }

  /// Step 1 of WhatsApp-style image send:
  /// Add the bubble immediately with [localBytes] preview and uploading state.
  /// Returns the messageId so the caller can track progress and finalize.
  /// [isViewOnce] marks the bubble as a "[1] Photo" view-once item.
  Future<String?> createPendingImageMessage(
    Uint8List localBytes, {
    bool isViewOnce = false,
  }) async {
    if (!isGroup) {
      _updateLocalBlockState();
      if (isBlocked.value) {
        debugPrint('🚫 Cannot send image - user is blocked');
        return null;
      }
    }

    final messageId = _uuid.v4();
    final timestamp = DateTime.now();

    uploadProgressMap[messageId] = 0.0.obs;

    try {
      final cacheService = Get.find<ImageCacheService>();
      await cacheService.cacheImageById(messageId, localBytes);
    } catch (_) {}

    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: 'MEDIA:pending',
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      type: MessageType.image,
      isViewOnce: isViewOnce,
    );

    _appendMessage(message);
    messages.refresh();
    _scrollToBottom();
    return messageId;
  }

  /// Step 2 of WhatsApp-style image send:
  /// Called after upload completes. Updates bubble content with real token
  /// and fires the socket event.
  Future<bool> finalizeImageMessage(String messageId, String token) async {
    uploadProgressMap.remove(messageId);

    final index = messages.indexWhere((msg) => msg.id == messageId);
    if (index == -1) return false;

    final timestamp = messages[index].timestamp;
    final isViewOnce = messages[index].isViewOnce;

    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: 'MEDIA:$token',
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      type: MessageType.image,
      isViewOnce: isViewOnce,
    );

    messages[index] = ChatMessageModel.fromEntity(message);
    _upsertEntity(message);
    messages.refresh();
    _storageService.saveMessage(message);
    _updateChatListAfterSending('📷 Photo', timestamp);

    try {
      final success = isGroup
          ? await _socketService.sendGroupMediaMessage(
              groupId: chatId,
              messageId: messageId,
              mediaToken: token,
              memberIds: _groupMemberIds,
            )
          : await _socketService.sendMediaMessage(
              messageId: messageId,
              recipientDeviceId: recipientDeviceId,
              mediaToken: token,
              expiresAt: _newMessageExpiresAt,
              isViewOnce: isViewOnce,
            );

      if (success) {
        final idx = messages.indexWhere((msg) => msg.id == messageId);
        if (idx != -1) {
          _updateMessageStatusIfNotRead(messageId, MessageStatus.sent);
          _messageTimeouts[messageId]?.cancel();
          _messageTimeouts.remove(messageId);
        }
      }
      _scheduleMessageTimeout(messageId);
      return true;
    } catch (e) {
      debugPrint('❌ Error finalizing image message: $e');
      _scheduleMessageTimeout(messageId);
      return true;
    }
  }

  /// Legacy entry point kept for backward compatibility.
  Future<bool> sendImageMessage(String token, Uint8List localBytes) async {
    final msgId = await createPendingImageMessage(localBytes);
    if (msgId == null) return false;
    return finalizeImageMessage(msgId, token);
  }

  /// Encrypt + upload + finalize for a pending image bubble whose bytes are
  /// already in the image cache (keyed by messageId). Used by multi-image
  /// sequential sends and by tap-to-retry on a failed upload. On failure the
  /// bubble is marked failed — never silently removed.
  Future<bool> uploadPendingImage(String messageId) async {
    if (messages.indexWhere((msg) => msg.id == messageId) == -1) return false;
    try {
      final bytes =
          await Get.find<ImageCacheService>().getCachedImageById(messageId);
      if (bytes == null || bytes.isEmpty) {
        debugPrint('❌ No cached bytes for pending image $messageId');
        await _updateMessageStatusIfNotRead(messageId, MessageStatus.failed);
        return false;
      }
      uploadProgressMap[messageId] ??= 0.0.obs;
      final isViewOnce =
          messages.firstWhereOrNull((m) => m.id == messageId)?.isViewOnce ??
              false;
      final media = await MediaCrypto.encryptBlob(bytes);
      final token = await MediaUploadService.uploadImage(
        media.blob,
        onProgress: (progress) {
          uploadProgressMap[messageId]?.value = progress;
        },
        isViewOnce: isViewOnce,
      );
      return finalizeImageMessage(messageId, media.refFor(token));
    } catch (e) {
      debugPrint('❌ Image upload failed for $messageId: $e');
      uploadProgressMap.remove(messageId);
      await _updateMessageStatusIfNotRead(messageId, MessageStatus.failed);
      return false;
    }
  }

  /// Multi-image send (WhatsApp-style): each image becomes its own bubble in
  /// order and uploads SEQUENTIALLY through the same pipeline a single image
  /// uses. A failure marks only that bubble failed (tap-to-retry); the rest
  /// continue. Callers pre-trim to [maxPerBatch]; the cap is enforced here too.
  Future<List<String?>> sendImagesSequentially(
    List<Uint8List> images, {
    int maxPerBatch = 5,
    bool isViewOnce = false,
  }) async {
    final results = <String?>[];
    for (final bytes in images.take(maxPerBatch)) {
      final messageId =
          await createPendingImageMessage(bytes, isViewOnce: isViewOnce);
      if (messageId == null) {
        results.add(null);
        continue;
      }
      await uploadPendingImage(messageId);
      results.add(messageId);
    }
    return results;
  }

  /// Step 1 of file/document send:
  /// Add the bubble immediately with file metadata and uploading state.
  Future<String?> createPendingFileMessage({
    required String fileName,
    required int fileSize,
    Uint8List? localBytes,
  }) async {
    if (!isGroup) {
      _updateLocalBlockState();
      if (isBlocked.value) {
        debugPrint('🚫 Cannot send file - user is blocked');
        return null;
      }
    }

    final messageId = _uuid.v4();
    final timestamp = DateTime.now();

    uploadProgressMap[messageId] = 0.0.obs;

    // Cache the original raw file bytes locally so the sender can preview/open
    // the file instantly without needing to re-download it from the (one-time)
    // media server.
    if (localBytes != null) {
      try {
        final cacheService = Get.find<ImageCacheService>();
        await cacheService.cacheImageById(messageId, localBytes);
      } catch (_) {}
    }

    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: 'FILE:pending',
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      type: MessageType.file,
      fileName: fileName,
      fileSize: fileSize,
    );

    _appendMessage(message);
    messages.refresh();
    _scrollToBottom();
    return messageId;
  }

  /// Step 2 of file/document send:
  /// Called after upload completes. Updates bubble content with real token
  /// and fires the socket event.
  Future<bool> finalizeFileMessage({
    required String messageId,
    required String token,
    required String fileName,
    required int fileSize,
    bool isCompressed = false,
  }) async {
    uploadProgressMap.remove(messageId);

    final index = messages.indexWhere((msg) => msg.id == messageId);
    if (index == -1) return false;

    final timestamp = messages[index].timestamp;

    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: 'FILE:$token',
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      type: MessageType.file,
      fileName: fileName,
      fileSize: fileSize,
      isCompressed: isCompressed,
    );

    messages[index] = ChatMessageModel.fromEntity(message);
    _upsertEntity(message);
    messages.refresh();
    _storageService.saveMessage(message);
    _updateChatListAfterSending('📎 $fileName', timestamp);

    try {
      final success = isGroup
          ? await _socketService.sendGroupFileMessage(
              groupId: chatId,
              messageId: messageId,
              mediaToken: token,
              fileName: fileName,
              fileSize: fileSize,
              memberIds: _groupMemberIds,
              isCompressed: isCompressed,
            )
          : await _socketService.sendFileMessage(
              messageId: messageId,
              recipientDeviceId: recipientDeviceId,
              mediaToken: token,
              fileName: fileName,
              fileSize: fileSize,
              isCompressed: isCompressed,
              expiresAt: _newMessageExpiresAt,
            );

      if (success) {
        final idx = messages.indexWhere((msg) => msg.id == messageId);
        if (idx != -1) {
          _updateMessageStatusIfNotRead(messageId, MessageStatus.sent);
          _messageTimeouts[messageId]?.cancel();
          _messageTimeouts.remove(messageId);
        }
      }
      _scheduleMessageTimeout(messageId);
      return true;
    } catch (e) {
      debugPrint('❌ Error finalizing file message: $e');
      _scheduleMessageTimeout(messageId);
      return true;
    }
  }

  /// Step 1 of audio/voice message send:
  /// Add the bubble immediately with audio metadata and cached raw bytes.
  Future<String?> createPendingAudioMessage({
    required int duration,
    required String waveformData,
    Uint8List? localBytes,
  }) async {
    if (!isGroup) {
      _updateLocalBlockState();
      if (isBlocked.value) {
        debugPrint('🚫 Cannot send audio - user is blocked');
        return null;
      }
    }

    final messageId = _uuid.v4();
    final timestamp = DateTime.now();

    uploadProgressMap[messageId] = 0.0.obs;

    // Cache the original audio bytes so the sender can play instantly
    if (localBytes != null) {
      try {
        final cacheService = Get.find<ImageCacheService>();
        await cacheService.cacheImageById(messageId, localBytes);
      } catch (_) {}
    }

    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: 'AUDIO:pending',
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      type: MessageType.audio,
      audioDuration: duration,
      waveformData: waveformData,
    );

    _appendMessage(message);
    messages.refresh();
    _scrollToBottom();
    return messageId;
  }

  /// Step 2 of audio/voice message send:
  /// Called after upload completes. Updates bubble content with real token
  /// and fires the socket event.
  Future<bool> finalizeAudioMessage({
    required String messageId,
    required String token,
    required int duration,
    required String waveformData,
  }) async {
    uploadProgressMap.remove(messageId);

    final index = messages.indexWhere((msg) => msg.id == messageId);
    if (index == -1) return false;

    final timestamp = messages[index].timestamp;

    final message = MessageEntity(
      id: messageId,
      chatId: chatId,
      senderId: myDeviceId,
      receiverId: isGroup ? chatId : recipientDeviceId,
      content: 'AUDIO:$token',
      timestamp: timestamp,
      status: MessageStatus.sending,
      isMe: true,
      type: MessageType.audio,
      audioDuration: duration,
      waveformData: waveformData,
    );

    messages[index] = ChatMessageModel.fromEntity(message);
    _upsertEntity(message);
    messages.refresh();
    _storageService.saveMessage(message);
    _updateChatListAfterSending('🎤 Voice message', timestamp);

    try {
      final success = isGroup
          ? await _socketService.sendGroupAudioMessage(
              groupId: chatId,
              messageId: messageId,
              mediaToken: token,
              duration: duration,
              memberIds: _groupMemberIds,
              waveformData: waveformData,
            )
          : await _socketService.sendAudioMessage(
              messageId: messageId,
              recipientDeviceId: recipientDeviceId,
              mediaToken: token,
              duration: duration,
              waveformData: waveformData,
              expiresAt: _newMessageExpiresAt,
            );

      if (success) {
        final idx = messages.indexWhere((msg) => msg.id == messageId);
        if (idx != -1) {
          _updateMessageStatusIfNotRead(messageId, MessageStatus.sent);
          _messageTimeouts[messageId]?.cancel();
          _messageTimeouts.remove(messageId);
        }
      }
      _scheduleMessageTimeout(messageId);
      return true;
    } catch (e) {
      debugPrint('❌ Error finalizing audio message: $e');
      _scheduleMessageTimeout(messageId);
      return true;
    }
  }

  /// Update contact name for this chat
  Future<void> updateContactName(String newName) async {
    try {
      final chat = _storageService.getChat(chatId);
      if (chat != null) {
        // Update name
        final updatedChat = chat.copyWith(userName: newName);
        await _storageService.saveChat(updatedChat);
        displayName.value = newName;

        // Notify ChatListController to refresh
        try {
          final chatListController = Get.find<ChatListController>();
          chatListController.loadChats();
        } catch (e) {
          debugPrint(
              '⚠️ ChatListController not found, changes will be visible on restart');
        }

        Get.snackbar(
          'Success',
          'Contact name updated',
          snackPosition: SnackPosition.TOP,
          duration: const Duration(seconds: 2),
        );
      }
    } catch (e) {
      debugPrint('❌ Error updating contact name: $e');
      Get.snackbar(
        'Error',
        'Failed to update contact name',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 2),
      );
    }
  }

  void showDeleteConfirmation() {
    Get.defaultDialog(
      title: 'Delete Chat',
      middleText:
          'Are you sure you want to delete this chat? This action cannot be undone.',
      textConfirm: 'Delete',
      textCancel: 'Cancel',
      confirmTextColor: Colors.white,
      buttonColor: AppColors.error,
      onConfirm: () async {
        try {
          await _storageService.deleteChat(chatId);

          // Notify ChatListController to refresh
          try {
            final chatListController = Get.find<ChatListController>();
            chatListController.loadChats();
          } catch (e) {
            debugPrint(
                '⚠️ ChatListController not found, changes will be visible on restart');
          }

          Get.back(); // Close dialog
          Get.back(); // Go back to chat list
          Get.snackbar(
            'Success',
            'Chat deleted successfully',
            snackPosition: SnackPosition.TOP,
            duration: const Duration(seconds: 2),
          );
        } catch (e) {
          debugPrint('❌ Error deleting chat: $e');
          Get.snackbar(
            'Error',
            'Failed to delete chat',
            snackPosition: SnackPosition.TOP,
            duration: const Duration(seconds: 2),
          );
        }
      },
    );
  }

  /// Clear all messages from this chat (keep chat object, remove only messages)
  Future<void> clearChatMessages() async {
    try {
      debugPrint('🧹 Clearing all messages for chat: $chatId');

      // Clear messages from UI
      messages.clear();

      // Clear messages from storage but keep chat
      await _storageService.clearChatMessages(chatId);

      // Update chat in storage to reset last message and unread count
      final chat = _storageService.getChat(chatId);
      if (chat != null) {
        final updatedChat = chat.copyWith(
          unreadCount: 0,
          clearLastMessage: true,
          clearLastMessageTime: true,
        );
        await _storageService.saveChat(updatedChat);
      }

      // Notify ChatListController to refresh
      try {
        final chatListController = Get.find<ChatListController>();
        chatListController.loadChats();
      } catch (e) {
        debugPrint(
            '⚠️ ChatListController not found, changes will be visible on restart');
      }

      debugPrint('✅ All messages cleared successfully for chat: $chatId');
    } catch (e) {
      debugPrint('❌ Error clearing chat messages: $e');
      rethrow; // Re-throw to handle in UI
    }
  }

  /// Scroll to bottom of chat
  void _scrollToBottom({bool requiredAnimation = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scrollController.hasClients) {
        // Add a small delay to ensure new message is fully rendered
        Future.delayed(const Duration(milliseconds: 100), () {
          if (scrollController.hasClients) {
            // Since ListView has reverse: true, scroll to 0.0 to show newest messages
            scrollController.animateTo(
              0.0,
              duration: requiredAnimation
                  ? const Duration(milliseconds: 300)
                  : Duration(milliseconds: 100),
              curve: Curves.easeOut,
            );
          }
        });
      }
    });
  }

  /// Public method to scroll to bottom (for floating button)
  void scrollToBottom() {
    _scrollToBottom(requiredAnimation: true);
  }

  /// Update display name for this chat
  void updateDisplayName(String newName) {
    displayName.value = newName;

    // Update the chat entity in storage
    final existingChat = _storageService.getChat(chatId);
    if (existingChat != null) {
      final updatedChat = ChatEntity(
        id: existingChat.id,
        userName: newName,
        lastMessage: existingChat.lastMessage,
        lastMessageTime: existingChat.lastMessageTime,
        unreadCount: existingChat.unreadCount,
      );
      _storageService.saveChat(updatedChat);

      // Update chat list
      try {
        final chatListController = Get.find<ChatListController>();
        chatListController.loadChats();
      } catch (e) {
        debugPrint('⚠️ Could not update chat list: $e');
      }
    }

    Get.snackbar(
      'Updated',
      'Contact name updated to $newName',
      snackPosition: SnackPosition.TOP,
      backgroundColor: Colors.green.shade100,
      colorText: Colors.green.shade800,
    );
  }

  /// Save test message (for debugging)
  Future<void> saveTestMessage(MessageEntity message) async {
    await _storageService.saveMessage(message);
  }

  /// Delete this chat
  void deleteChat() {
    // Delete from storage
    _storageService.deleteChat(isGroup ? chatId : recipientDeviceId);
    // Note: Individual message deletion not implemented in storage service
    // Messages will be cleaned up when chat is deleted

    // Update chat list
    try {
      final chatListController = Get.find<ChatListController>();
      chatListController.loadChats();
    } catch (e) {
      debugPrint('⚠️ Could not update chat list: $e');
    }

    Get.back(); // Go back to chat list
    Get.snackbar(
      'Deleted',
      'Chat deleted successfully',
      snackPosition: SnackPosition.TOP,
      backgroundColor: Colors.red.shade100,
      colorText: Colors.red.shade800,
    );
  }

  /// Dismiss the notification for a specific sender from the notification shade
  void _dismissNotificationForSender(String senderId) {
    if (senderId.isEmpty) return;
    try {
      Get.find<FCMService>().cancelNotificationForSender(senderId);
    } catch (e) {
      debugPrint('⚠️ Could not dismiss notification: $e');
    }
  }

  /// Flush all messages currently in 'sending' state through the socket.
  /// Called automatically every time the socket (re)connects and once on
  /// chat open if the socket is already connected.
  Future<void> _flushOutbox() async {
    if (!_socketService.isConnected.value) return;

    final pendingMessages = messages
        .where((m) => m.isMe && m.status == MessageStatus.sending)
        .toList();

    if (pendingMessages.isEmpty) return;

    debugPrint('📤 Flushing ${pendingMessages.length} pending message(s)...');

    for (final msg in pendingMessages) {
      if (_isDisposed) break;
      final success = await _resendChatMessage(msg);

      if (success) {
        final index = messages.indexWhere((m) => m.id == msg.id);
        if (index != -1) {
          _updateMessageStatusIfNotRead(msg.id, MessageStatus.sent);
          _messageTimeouts[msg.id]?.cancel();
          _messageTimeouts.remove(msg.id);
          debugPrint('✅ Outbox flushed message: ${msg.id}');
        }
      }
    }
  }

  /// Re-emit a single 'sending' message through the correct socket path
  /// for its type. Delegates to [MessageOutboxService] — the same logic
  /// ChatListController uses for the global background flush.
  Future<bool> _resendChatMessage(ChatMessageModel msg) async {
    MessageEntity? entity;
    for (final e in _allMessageEntities) {
      if (e.id == msg.id) {
        entity = e;
        break;
      }
    }
    if (entity == null) {
      // Not in the in-memory window (e.g. older page) — fall back to storage.
      final stored = await _storageService.getChatMessages(chatId);
      for (final e in stored) {
        if (e.id == msg.id) {
          entity = e;
          break;
        }
      }
    }
    if (entity == null) return false;
    if (!Get.isRegistered<MessageOutboxService>()) return false;
    return Get.find<MessageOutboxService>().resendMessage(
      message: entity,
      chatId: chatId,
      recipientDeviceId: recipientDeviceId,
      isGroup: isGroup,
      memberIds: _groupMemberIds,
    );
  }

  /// Timeout fired for a 'sending' message. WhatsApp parity: while the
  /// socket is down the clock stays and the reconnect outbox handles
  /// delivery; while connected we auto-resend up to [_maxAutoRetries]
  /// times before surfacing the failed state with a manual resend.
  void _handleMessageTimeout(String messageId) {
    if (_isDisposed) return;
    _messageTimeouts.remove(messageId);

    final index = messages.indexWhere(
      (msg) => msg.id == messageId && msg.status == MessageStatus.sending,
    );
    if (index == -1) return;

    final msg = messages[index];

    // Upload still pending — nothing to retry at the socket layer.
    if (msg.content.endsWith(':pending')) {
      debugPrint('⏰ Message timeout → failed (upload pending): $messageId');
      _updateMessageStatusIfNotRead(messageId, MessageStatus.failed);
      return;
    }

    if (!_socketService.isConnected.value) {
      // Offline: keep the clock, keep waiting — _flushOutbox delivers on
      // reconnect. Reschedule so a stuck state can't linger forever if
      // the connection state is stale.
      debugPrint('⏰ Message timeout while offline — keeping clock: $messageId');
      _scheduleMessageTimeout(messageId);
      return;
    }

    final attempts = (_messageRetryAttempts[messageId] ?? 0) + 1;
    _messageRetryAttempts[messageId] = attempts;

    if (attempts > _maxAutoRetries) {
      debugPrint(
          '⏰ Message timeout → failed after $attempts attempts: $messageId');
      _messageRetryAttempts.remove(messageId);
      _updateMessageStatusIfNotRead(messageId, MessageStatus.failed);
      return;
    }

    debugPrint(
        '🔁 Auto-retry $attempts/$_maxAutoRetries for message: $messageId');
    _resendChatMessage(msg).then((success) {
      if (_isDisposed) return;
      if (success) {
        // Emit succeeded — wait for the server 'sent'/'stored' status.
        // Keep the existing timeout window for the ack.
        _scheduleMessageTimeout(messageId);
      } else {
        // Could not emit — treat as another failed attempt immediately.
        _handleMessageTimeout(messageId);
      }
    }).catchError((Object e) {
      debugPrint('❌ Auto-retry error for $messageId: $e');
      if (!_isDisposed) _handleMessageTimeout(messageId);
    });
  }

  /// Reset a failed message back to 'sending' and attempt delivery.
  /// Called when the user taps the retry button on a failed message.
  Future<void> retrySendMessage(String messageId) async {
    final index = messages.indexWhere((msg) => msg.id == messageId);
    if (index == -1) return;

    // An image that never finished UPLOADING (still 'MEDIA:pending') has no
    // token to resend — re-run the upload pipeline instead of the outbox.
    final msg = messages[index];
    if (msg.type == MessageType.image &&
        (msg.content == 'MEDIA:pending' || msg.mediaToken == null)) {
      await _updateMessageStatusIfNotRead(messageId, MessageStatus.sending);
      await uploadPendingImage(messageId);
      return;
    }

    // Await so messages[index].status is 'sending' before _flushOutbox reads it
    await _updateMessageStatusIfNotRead(messageId, MessageStatus.sending);

    // Manual resend gets a fresh auto-retry budget
    _messageRetryAttempts.remove(messageId);

    // Cancel any lingering timeout so we get a fresh window
    _messageTimeouts[messageId]?.cancel();
    _messageTimeouts.remove(messageId);

    if (_socketService.isConnected.value) {
      _flushOutbox();
    } else {
      // Socket offline — schedule timeout and wait for reconnect
      _scheduleMessageTimeout(messageId);
    }
    debugPrint('🔁 Retry queued for message: $messageId');
  }

  /// Update message status only if it's not already read (optimization)
  Future<void> _updateMessageStatusIfNotRead(
      String messageId, MessageStatus newStatus) async {
    try {
      // Get current message to check its status
      final index = messages.indexWhere((msg) => msg.id == messageId);
      if (index == -1) {
        debugPrint('⚠️ Message not found for status update: $messageId');
        return;
      }

      final currentStatus = messages[index].status;

      // If message is already read, don't update to any other status
      if (currentStatus == MessageStatus.read) {
        debugPrint(
            '📊 Skipping status update for $messageId - already read (current: $currentStatus, requested: $newStatus)');
        return;
      }

      debugPrint(
          '📊 Updating message status: $messageId $currentStatus -> $newStatus');

      // Update in storage
      await _storageService.updateMessageStatus(messageId, newStatus);

      // Keep the entity store in sync — reaction/purge paths rebuild UI
      // models from it and would otherwise resurrect the stale status
      // (this is what made ticks regress to the clock after reacting).
      final entityIdx =
          _allMessageEntities.indexWhere((m) => m.id == messageId);
      if (entityIdx >= 0) {
        _allMessageEntities[entityIdx] =
            _allMessageEntities[entityIdx].copyWith(status: newStatus);
      }

      // Update in UI
      messages[index] = messages[index].copyWith(status: newStatus);

      // Terminal progress clears the auto-retry budget — a fresh 'sending'
      // cycle (e.g. manual resend) starts from zero again.
      if (newStatus == MessageStatus.sent ||
          newStatus == MessageStatus.delivered ||
          newStatus == MessageStatus.read) {
        _messageRetryAttempts.remove(messageId);
      }
    } catch (e) {
      debugPrint('❌ Error updating message status: $e');
    }
  }

  /// Update group message delivery/read counts in UI and storage.
  Future<void> _updateMessageCounts({
    required String messageId,
    int? totalMembers,
    int? deliveredCount,
    int? readCount,
  }) async {
    try {
      final index = messages.indexWhere((msg) => msg.id == messageId);
      if (index == -1) return;

      messages[index] = messages[index].copyWith(
        totalMembers: totalMembers ?? messages[index].totalMembers,
        deliveredCount: deliveredCount ?? messages[index].deliveredCount,
        readCount: readCount ?? messages[index].readCount,
      );

      // Persist counts to storage
      final storedMessages = await _storageService.getChatMessages(chatId);
      final stored = storedMessages.firstWhere(
        (m) => m.id == messageId,
        orElse: () => MessageEntity(
          id: '',
          chatId: '',
          senderId: '',
          receiverId: '',
          content: '',
          timestamp: DateTime.now(),
          status: MessageStatus.sending,
          isMe: false,
        ),
      );
      if (stored.id.isNotEmpty) {
        await _storageService.saveMessage(stored.copyWith(
          totalMembers: totalMembers ?? stored.totalMembers,
          deliveredCount: deliveredCount ?? stored.deliveredCount,
          readCount: readCount ?? stored.readCount,
        ));
      }
    } catch (e) {
      debugPrint('❌ Error updating group message counts: $e');
    }
  }

  /// Start a timer for a message in 'sending' state.
  /// If the message is still undelivered after [_messageTimeoutSeconds], mark it failed.
  void _scheduleMessageTimeout(String messageId) {
    _messageTimeouts[messageId]?.cancel();
    _messageTimeouts[messageId] = Timer(
      const Duration(seconds: _messageTimeoutSeconds),
      () => _handleMessageTimeout(messageId),
    );
  }

  /// Check if a status change would be a downgrade
  /// Prevents reverting from higher status (sent/delivered/read) to lower status (sending/failed)
  bool _isStatusDowngrade(MessageStatus current, MessageStatus newStatus) {
    const statusOrder = [
      MessageStatus.sending,
      MessageStatus.failed,
      MessageStatus.sent,
      MessageStatus.delivered,
      MessageStatus.read,
    ];
    final currentIndex = statusOrder.indexOf(current);
    final newIndex = statusOrder.indexOf(newStatus);
    return newIndex < currentIndex;
  }

  /// Called when chat screen becomes visible (foreground)
  void setScreenActive() {
    _isScreenActive = true;
    debugPrint(
        '📱 Chat screen active - messages will be marked as read when user opens chat');

    // Refresh messages to ensure any background messages are loaded
    refreshMessagesFromStorage();

    // Don't auto-mark as read here - only mark when user explicitly opens the chat
    // This prevents marking messages as read when app resumes from background
  }

  /// Decrement badge count by this chat's unread count
  Future<void> _decrementBadgeForChat() async {
    try {
      final chat = _storageService.getChat(chatId);
      if (chat != null && chat.unreadCount > 0) {
        final badgeService = Get.find<BadgeService>();
        await badgeService.decrementBadge(chat.unreadCount);
        // Immediately update app icon to prevent ghost count
        final newTotal = await badgeService.getTotalUnreadCount();
        await badgeService.updateAppIconBadge(newTotal);
        debugPrint(
            '🔔 Badge decremented by ${chat.unreadCount} for chat $chatId');
      }
    } catch (e) {
      debugPrint('⚠️ Error decrementing badge for chat: $e');
    }
  }

  /// Called when chat screen goes to background
  void setScreenInactive() {
    _isScreenActive = false;
    debugPrint('📱 Chat screen inactive - messages will stay delivered');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    debugPrint('📱 App lifecycle changed: $state');
    switch (state) {
      case AppLifecycleState.resumed:
        // App came to foreground - refresh messages but don't auto-mark as read
        // Messages should only be marked as read when user explicitly opens the chat
        setScreenActive();
        // Refresh messages to catch any saved by background FCM handler
        refreshMessagesFromStorage();
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.inactive:
        // App went to background - stop marking messages as read
        setScreenInactive();
        break;
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        setScreenInactive();
        break;
    }
  }

  @override
  void onClose() {
    _isDisposed = true;
    _isScreenActive = false;

    // Unregister lifecycle observer
    WidgetsBinding.instance.removeObserver(this);

    for (final timer in _messageTimeouts.values) {
      timer.cancel();
    }
    _messageTimeouts.clear();
    _messageRetryAttempts.clear();

    // Clear active chat so notifications resume for this sender
    if (FCMService.activeChatId == recipientDeviceId) {
      FCMService.activeChatId = null;
    }

    // Restore the previous handlers when controller is disposed so the chat list
    // (or any other screen) can receive group events again.
    if (_previousMessageHandler != null) {
      _socketService.onMessageReceived = _previousMessageHandler;
    }
    _socketService.onMessageReaction = _previousReactionHandler;
    _socketService.onMessageDeleted = _previousMessageDeletedHandler;
    _socketService.onMessageEdited = _previousMessageEditedHandler;
    _socketService.onDisappearTimerSet = _previousDisappearHandler;
    _socketService.onViewOnceOpened = _previousViewOnceHandler;
    _socketService.onTyping = _previousTypingHandler;
    // Stop typing indicators on exit — never leave "typing..." stuck on the
    // peer's screen.
    _typingStopTimer?.cancel();
    _typingClearTimer?.cancel();
    if (!isGroup) {
      _emitTyping(false);
    } else {
      // Group typing likewise emits `false` on exit so the group member
      // list doesn't keep showing a stale indicator.
      _socketService.sendGroupTyping(groupId: chatId, isTyping: false);
    }
    _expiryPurgeTimer?.cancel();
    _expiryPurgeTimer = null;
    if (_previousGroupMessageHandler != null) {
      _socketService.onGroupMessageReceived = _previousGroupMessageHandler;
    }
    if (_previousGroupTypingHandler != null) {
      _socketService.onGroupTyping = _previousGroupTypingHandler;
    }
    // Status updates are only relevant while inside the chat screen.
    _socketService.onGroupMessageStatus = null;

    // Safely dispose controllers
    try {
      messageController.dispose();
    } catch (e) {
      debugPrint('⚠️ Error disposing messageController: $e');
    }

    try {
      scrollController.dispose();
    } catch (e) {
      debugPrint('⚠️ Error disposing scrollController: $e');
    }

    try {
      messageFocusNode.dispose();
    } catch (e) {
      debugPrint('⚠️ Error disposing messageFocusNode: $e');
    }

    super.onClose();
  }

  /// Mute picker — WhatsApp-style durations, persisted on the ChatEntity so
  /// mute survives restarts and is honored by notification paths.
  void toggleMute() {
    if (isMuted.value) {
      _applyMute(0);
      return;
    }
    Get.bottomSheet(
      SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          decoration: const BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const Text(
                'Mute notifications',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              _muteOption('8 hours', const Duration(hours: 8)),
              _muteOption('1 week', const Duration(days: 7)),
              _muteOption('Always', null),
            ],
          ),
        ),
      ),
      isScrollControlled: true,
    );
  }

  Widget _muteOption(String label, Duration? duration) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(
        label,
        style: const TextStyle(color: AppColors.textPrimary),
      ),
      onTap: () {
        Get.back();
        _applyMute(duration == null
            ? -1
            : DateTime.now().add(duration).millisecondsSinceEpoch);
      },
    );
  }

  /// Persist a mute: [untilMs] 0 = unmute, -1 = always, >0 = expiry.
  Future<void> _applyMute(int untilMs) async {
    try {
      final chat = _storageService.getChat(chatId);
      if (chat == null) return;
      await _storageService.saveChat(chat.copyWith(mutedUntilMs: untilMs));
      // Mirror to SharedPreferences so the background FCM isolate can check
      // mute state without opening Hive.
      try {
        final prefs = await SharedPreferences.getInstance();
        if (untilMs == 0) {
          await prefs.remove('muted_chat_$chatId');
        } else {
          await prefs.setInt('muted_chat_$chatId', untilMs);
        }
      } catch (_) {}
      isMuted.value = untilMs != 0;
      Get.snackbar(
        isMuted.value ? 'Muted' : 'Unmuted',
        isMuted.value
            ? 'Notifications muted for this chat'
            : 'Notifications enabled for this chat',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 2),
      );
    } catch (e) {
      debugPrint('⚠️ Failed to update mute: $e');
    }
  }

  /// Show block confirmation dialog
  void showBlockConfirmation() {
    Get.dialog(
      Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: Colors.white,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 70,
                height: 70,
                decoration: BoxDecoration(
                  color: Colors.orange.shade100,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.block,
                  size: 36,
                  color: Colors.orange.shade700,
                ),
              ),
              const SizedBox(height: 20),
              Text(
                'Block User',
                style: Get.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: Colors.grey.shade800,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Blocked users will no longer be able to send you messages. You can unblock them anytime.',
                style: Get.textTheme.bodyMedium?.copyWith(
                  color: Colors.grey.shade600,
                  height: 1.4,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Get.back(),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text('Cancel'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () {
                        Get.back();
                        blockUser();
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.orange.shade600,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text('Block'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Show report dialog
  void showReportDialog() {
    Get.bottomSheet(
      Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 20),
              decoration: BoxDecoration(
                color: Colors.grey[300],
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const Text(
              'Report User',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 16),
            const Text(
              'Please select a reason for reporting this user:',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            _buildReportOption('Spam', 'Sending unsolicited messages'),
            _buildReportOption('Inappropriate Content',
                'Sharing offensive or harmful content'),
            _buildReportOption(
                'Harassment', 'Bullying or threatening behavior'),
            _buildReportOption('Fake Account', 'Impersonating someone else'),
            _buildReportOption('Other', 'Other reason not listed above'),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Get.back(),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    child: const Text('Cancel'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReportOption(String title, String subtitle) {
    return ListTile(
      title: Text(title),
      subtitle: Text(subtitle,
          style: TextStyle(fontSize: 12, color: Colors.grey[600])),
      onTap: () {
        Get.back(); // Close bottom sheet
        _submitReport(title);
      },
      contentPadding: EdgeInsets.zero,
    );
  }

  void _submitReport(String reason) {
    // For now, just show a confirmation message
    // In a real app, this would send the report to a server
    Get.snackbar(
      'Report Submitted',
      'Thank you for reporting. We will review this user.',
      snackPosition: SnackPosition.TOP,
      backgroundColor: Colors.green.shade100,
      colorText: Colors.green.shade800,
      duration: const Duration(seconds: 3),
    );

    debugPrint('📝 User reported: $recipientDeviceId for reason: $reason');
  }

  /// Show clear chat dialog
  void showClearChatDialog() {
    Get.dialog(
      Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: Colors.white,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 70,
                height: 70,
                decoration: BoxDecoration(
                  color: Colors.orange.shade100,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.clear_all,
                  size: 36,
                  color: Colors.orange.shade700,
                ),
              ),
              const SizedBox(height: 20),
              Text(
                'Clear All Messages',
                style: Get.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: Colors.grey.shade800,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'This will permanently delete all messages in this chat. This action cannot be undone.',
                style: Get.textTheme.bodyMedium?.copyWith(
                  color: Colors.grey.shade600,
                  height: 1.4,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Get.back(),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text('Cancel'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () {
                        Get.back();
                        clearChatMessages();
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.orange.shade600,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text('Clear'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Toggle an emoji reaction on a message (WhatsApp-style: one emoji per
  /// user — reacting again with the same emoji removes it, a different
  /// emoji replaces it). Applies optimistically, then relays to the peer.
  Future<void> toggleReaction(ChatMessageModel message, String emoji) async {
    final reactions = Map<String, String>.from(message.reactions);
    final action = reactions[myDeviceId] == emoji ? 'remove' : 'add';
    if (action == 'add') {
      reactions[myDeviceId] = emoji;
    } else {
      reactions.remove(myDeviceId);
    }
    await _applyReactionUpdate(message.id, reactions);

    // 1:1 → direct relay to the peer. Group → server fans out to all
    // other members (chatId is the group's id).
    if (isGroup || recipientDeviceId.isNotEmpty) {
      _socketService.sendReaction(
        messageId: message.id,
        chatId: chatId,
        recipientId: isGroup ? '' : recipientDeviceId,
        emoji: emoji,
        action: action,
      );
    }
  }

  /// Incoming reaction relayed by the server (peer reacted to a message).
  /// Keys off the peer deviceId + messageId — the relayed chatId is the
  /// sender's own chat key, not ours, so it must not be used for routing.
  void _handleIncomingReaction(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    final reactorId = data['senderDeviceId'] as String?;
    final emoji = data['emoji'] as String?;
    final action = data['action'] as String?;
    if (messageId == null || reactorId == null || emoji == null) return;
    if (isGroup) {
      // Group fanout — match on groupId, skip our own relayed echo.
      if (data['chatId'] != chatId || reactorId == myDeviceId) return;
    } else if (reactorId != recipientDeviceId) {
      return;
    }

    final idx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    if (idx >= 0) {
      final reactions =
          Map<String, String>.from(_allMessageEntities[idx].reactions);
      if (action == 'add') {
        reactions[reactorId] = emoji;
      } else {
        reactions.remove(reactorId);
      }
      unawaited(_applyReactionUpdate(messageId, reactions));
      return;
    }

    // Message isn't in the loaded page (older than the window) — merge
    // straight into the Hive box so it still renders on scroll-back.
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

  /// Keep `_allMessageEntities` authoritative — every path that adds or
  /// finalizes a message must go through here so reactions, purge and
  /// pagination can find the entity (a UI-only add used to leave reactions
  /// dead until the next storage reload).
  void _upsertEntity(MessageEntity entity) {
    final idx = _allMessageEntities.indexWhere((m) => m.id == entity.id);
    if (idx >= 0) {
      _allMessageEntities[idx] = entity;
    } else {
      _allMessageEntities.add(entity);
    }
  }

  /// Append a new message to both the entity store and the UI list.
  void _appendMessage(MessageEntity entity) {
    _upsertEntity(entity);
    if (!messages.any((m) => m.id == entity.id)) {
      messages.add(ChatMessageModel.fromEntity(entity));
    }
  }

  /// Public entry used by ForwardService to mirror a forwarded copy into
  /// this screen when the forwarded-to chat happens to be the open one.
  void appendIncomingEntity(MessageEntity entity) {
    _appendMessage(entity);
    scrollToBottom();
  }

  /// Replace a message's reactions in memory, the Rx list and the Hive box.
  Future<void> _applyReactionUpdate(
    String messageId,
    Map<String, String> reactions,
  ) async {
    final idx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    _allMessageEntities[idx] =
        _allMessageEntities[idx].copyWith(reactions: reactions);
    final listIdx = messages.indexWhere((m) => m.id == messageId);
    if (listIdx >= 0) {
      messages[listIdx] = ChatMessageModel.fromEntity(_allMessageEntities[idx]);
    }
    await _storageService.setMessageReactions(messageId, reactions);
  }

  // ---------- Delete for everyone / Edit sent messages ----------

  /// The message currently being edited, or null — drives the composer's
  /// "Edit message" preview bar and routes [sendMessage] into [submitEdit].
  final Rx<ChatMessageModel?> editingMessage = Rx<ChatMessageModel?>(null);

  /// Whether `msg` may still be edited (WhatsApp's 15-minute window, own
  /// non-deleted plain-text messages only).
  bool canEditMessage(ChatMessageModel msg) {
    return msg.isMe &&
        !msg.isDeletedForEveryone &&
        msg.type == MessageType.text &&
        DateTime.now().difference(msg.timestamp) <
            const Duration(minutes: 15);
  }

  /// Enter edit mode — the composer pre-fills with the current text and an
  /// "Edit message" bar replaces the reply preview.
  void startEdit(ChatMessageModel msg) {
    if (!canEditMessage(msg)) return;
    editingMessage.value = msg;
    messageController.text = msg.content;
    messageController.selection = TextSelection.fromPosition(
      TextPosition(offset: msg.content.length),
    );
  }

  /// Leave edit mode without sending — clears the pre-filled text.
  void cancelEdit() {
    if (editingMessage.value != null) {
      messageController.clear();
      editingMessage.value = null;
    }
  }

  /// Submit an edited message. Keeps the same messageId and original
  /// timestamp; re-encrypts for the socket; marks the entity `isEdited`.
  void submitEdit() {
    final msg = editingMessage.value;
    final newText = messageController.text.trim();
    if (msg == null || newText.isEmpty) return;
    if (!canEditMessage(msg)) {
      cancelEdit();
      return;
    }
    if (newText == msg.content) {
      cancelEdit();
      return;
    }

    final editedAt = DateTime.now().toUtc();
    final idx = _allMessageEntities.indexWhere((m) => m.id == msg.id);
    if (idx >= 0) {
      _allMessageEntities[idx] = _allMessageEntities[idx].copyWith(
        content: newText,
        isEdited: true,
        editedAt: editedAt,
      );
      final listIdx = messages.indexWhere((m) => m.id == msg.id);
      if (listIdx >= 0) {
        messages[listIdx] =
            ChatMessageModel.fromEntity(_allMessageEntities[idx]);
      }
    }
    unawaited(_storageService.setMessageEdited(msg.id, newText, editedAt));

    // Keep the chat-list preview in sync when the edited message is the
    // chat's last message.
    if (messages.isNotEmpty && messages.last.id == msg.id) {
      _updateChatListLastMessage(newText, msg.timestamp);
    }

    // Encrypt the edit through the same channel codec as sends: v3s:/v2s:
    // sealed envelope for E2EE-capable 1:1 peers, v2g:/v3g: sender keys for
    // groups, legacy XOR only for peers that never advertised E2EE. Edits
    // must not be weaker than the messages they replace.
    unawaited(_relayEditedMessage(msg, newText, editedAt));
    cancelEdit();
  }

  /// Seal-and-relay an edit: encrypts [newText] for this chat's channel,
  /// then emits edit_message or queues it in the persistent outbox.
  Future<void> _relayEditedMessage(
      ChatMessageModel msg, String newText, DateTime editedAt) async {
    String encrypted;
    if (isGroup) {
      final plan = await Get.find<GroupCryptoService>().encryptForGroup(
        groupId: chatId,
        memberIds: _groupMemberIds,
        plaintext: newText,
      );
      if (plan == null) {
        debugPrint('⚠️ Group edit: no sender key for $chatId — not sent');
        return;
      }
      encrypted = plan.ciphertext;
      // Fresh-key distribution mirrors message sends: emit VGK1 pairwise
      // payloads before the edit so members can open it.
      if (plan.keyMessage != null) {
        await _socketService.distributeGroupKeyMessages(
          plan.distributeTo,
          plan.keyMessage!,
        );
      }
    } else if (Get.isRegistered<MessageCryptoService>() &&
        Get.find<MessageCryptoService>().canSealTo(recipientDeviceId)) {
      final sealed = await Get.find<MessageCryptoService>().sealForPeer(
        recipientDeviceId,
        {'t': newText},
      );
      if (sealed == null) {
        debugPrint('⚠️ Edit seal failed for E2EE peer $recipientDeviceId');
        return;
      }
      encrypted = sealed;
    } else {
      encrypted = EncryptionService.encryptMessage(newText);
    }

    final payload = <String, dynamic>{
      'eventType': 'edit_message',
      'queueKey': 'edit:${msg.id}',
      'messageId': msg.id,
      'chatId': chatId,
      if (isGroup) 'groupId': chatId,
      'recipientId': recipientDeviceId,
      'senderId': myDeviceId,
      'encryptedText': encrypted,
      'editedAt': editedAt.millisecondsSinceEpoch,
    };
    if (_socketService.isConnected.value) {
      _socketService.sendEditMessage(
        messageId: msg.id,
        chatId: chatId,
        recipientId: recipientDeviceId,
        senderId: myDeviceId,
        encryptedText: encrypted,
        groupId: isGroup ? chatId : null,
        editedAt: editedAt.millisecondsSinceEpoch,
      );
    } else {
      unawaited(_storageService.enqueueControlEvent(payload));
    }
  }

  /// Delete for everyone — tombstone locally right away (content/media/reply
  /// stripped), then relay the event over the socket or queue it in the
  /// persistent outbox while offline.
  Future<void> deleteMessageForEveryone(String messageId) async {
    final msg = messages.firstWhereOrNull((m) => m.id == messageId);
    if (msg == null || !msg.isMe || msg.isDeletedForEveryone) return;

    final deletedAt = DateTime.now().toUtc();
    _applyTombstoneInMemory(messageId, deletedAt);
    await _storageService.setMessageDeletedForEveryone(messageId, deletedAt);
    await _updateChatListAfterDelete(msg, isMe: true);

    final payload = <String, dynamic>{
      'eventType': 'delete_message',
      'queueKey': 'delete:$messageId',
      'messageId': messageId,
      'chatId': chatId,
      if (isGroup) 'groupId': chatId,
      'recipientId': recipientDeviceId,
      'senderId': myDeviceId,
      'deletedAt': deletedAt.millisecondsSinceEpoch,
    };
    if (_socketService.isConnected.value) {
      _socketService.sendDeleteMessage(
        messageId: messageId,
        chatId: chatId,
        recipientId: recipientDeviceId,
        senderId: myDeviceId,
        groupId: isGroup ? chatId : null,
        deletedAt: deletedAt.millisecondsSinceEpoch,
      );
    } else {
      await _storageService.enqueueControlEvent(payload);
    }
  }

  /// Delete for me — hard-remove locally only; the peer keeps their copy.
  Future<void> deleteMessageForMe(String messageId) async {
    final idx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    final msg = idx >= 0 ? _allMessageEntities[idx] : null;
    _allMessageEntities.removeWhere((m) => m.id == messageId);
    messages.removeWhere((m) => m.id == messageId);
    if (replyToMessage.value?.messageId == messageId) {
      replyToMessage.value = null;
    }
    if (editingMessage.value?.id == messageId) cancelEdit();
    await _storageService.deleteMessage(messageId);
    if (msg != null) {
      await _updateChatListAfterDelete(
        ChatMessageModel.fromEntity(msg),
        isMe: msg.isMe,
      );
    }
  }

  /// Shared tombstone write for in-memory state (entity + Rx list).
  void _applyTombstoneInMemory(String messageId, DateTime deletedAt) {
    final idx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    _allMessageEntities[idx] =
        _allMessageEntities[idx].toTombstone(deletedAt: deletedAt);
    final listIdx = messages.indexWhere((m) => m.id == messageId);
    if (listIdx >= 0) {
      messages[listIdx] =
          ChatMessageModel.fromEntity(_allMessageEntities[idx]);
    }
  }

  /// Incoming `message_deleted` — sender tombstoned a message in this chat.
  void _handleIncomingDeleted(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    if (messageId == null) return;
    final deletedAtMs = data['deletedAt'];
    final deletedAt = deletedAtMs is int
        ? DateTime.fromMillisecondsSinceEpoch(deletedAtMs, isUtc: true)
        : DateTime.now().toUtc();
    _applyTombstoneInMemory(messageId, deletedAt);
    unawaited(() async {
      await _storageService.setMessageDeletedForEveryone(
          messageId, deletedAt);
      final entityIdx =
          _allMessageEntities.indexWhere((m) => m.id == messageId);
      if (entityIdx >= 0) {
        await _updateChatListAfterDelete(
          ChatMessageModel.fromEntity(_allMessageEntities[entityIdx]),
          isMe: false,
        );
      }
    }());
  }

  /// Incoming `message_edited` — re-decrypt, mark Edited, refresh preview.
  /// Silently ignored if the message was already deleted for everyone.
  void _handleIncomingEdited(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    final encryptedText = data['encryptedText'] as String?;
    if (messageId == null || encryptedText == null) return;
    final editedAtMs = data['editedAt'];
    final editedAt = editedAtMs is int
        ? DateTime.fromMillisecondsSinceEpoch(editedAtMs, isUtc: true)
        : DateTime.now().toUtc();

    final idx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    if (_allMessageEntities[idx].isDeletedForEveryone) return;

    unawaited(() async {
      // Same codec routing as sends: v2g:/v3g: group sender keys,
      // v2s:/v3s: sealed pairwise envelopes, v2:/v3: inner ratchet, XOR
      // legacy only.
      String? newText;
      try {
        if (encryptedText.startsWith('v2g:') ||
            encryptedText.startsWith('v3g:')) {
          newText = await Get.find<GroupCryptoService>().decryptForGroup(
            groupId: data['groupId'] as String? ?? chatId,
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
      _applyIncomingEdit(idx, newText, messageId, editedAt);
    }());
  }

  /// Apply a decrypted incoming edit: update entity, model list, storage,
  /// and the chat-list preview when it is the last message.
  void _applyIncomingEdit(
      int idx, String newText, String messageId, DateTime editedAt) {

    _allMessageEntities[idx] = _allMessageEntities[idx].copyWith(
      content: newText,
      isEdited: true,
      editedAt: editedAt,
    );
    final listIdx = messages.indexWhere((m) => m.id == messageId);
    if (listIdx >= 0) {
      messages[listIdx] =
          ChatMessageModel.fromEntity(_allMessageEntities[idx]);
    }
    unawaited(_storageService.setMessageEdited(messageId, newText, editedAt));
    if (messages.isNotEmpty && messages.last.id == messageId) {
      _updateChatListLastMessage(newText, _allMessageEntities[idx].timestamp);
    }
  }

  /// Flush control events (delete-for-everyone / edit) queued while the
  /// socket was offline — called on reconnect alongside [_flushOutbox].
  Future<void> _flushControlOutbox() async {
    final events = await _storageService.getControlOutboxEvents();
    for (final event in events) {
      if (_isDisposed || !_socketService.isConnected.value) return;
      final type = event['eventType'];
      final queueKey = event['queueKey'] as String? ??
          '$type:${event['messageId']}';
      try {
        if (type == 'delete_message') {
          _socketService.sendDeleteMessage(
            messageId: event['messageId'],
            chatId: event['chatId'] ?? chatId,
            recipientId: event['recipientId'],
            senderId: event['senderId'],
            groupId: event['groupId'],
            deletedAt: event['deletedAt'],
          );
        } else if (type == 'edit_message') {
          _socketService.sendEditMessage(
            messageId: event['messageId'],
            chatId: event['chatId'] ?? chatId,
            recipientId: event['recipientId'],
            senderId: event['senderId'],
            encryptedText: event['encryptedText'],
            groupId: event['groupId'],
            editedAt: event['editedAt'],
          );
        } else {
          continue;
        }
        await _storageService.removeControlEvent(queueKey);
      } catch (e) {
        debugPrint('⚠️ Control outbox flush failed for $queueKey: $e');
      }
    }
  }

  /// Update the chat-list entry after a message in this chat was deleted.
  /// `msg` is the (already tombstoned or pre-delete) message; `isMe`
  /// controls which tombstone label the preview shows.
  Future<void> _updateChatListAfterDelete(
    ChatMessageModel msg, {
    required bool isMe,
  }) async {
    final chatEntity = _storageService.getChat(chatId);
    if (chatEntity == null) return;

    final lastEntity =
        _allMessageEntities.isNotEmpty ? _allMessageEntities.last : null;
    final bool deletedWasLast = lastEntity == null ||
        lastEntity.id == msg.id;
    if (!deletedWasLast) return;

    final String preview;
    final DateTime previewTime;
    if (lastEntity == null) {
      // Delete-for-me removed the only message in the chat.
      preview =
          isMe ? 'You deleted this message' : 'This message was deleted';
      previewTime = msg.timestamp;
    } else if (lastEntity.isDeletedForEveryone) {
      preview = lastEntity.isMe
          ? 'You deleted this message'
          : 'This message was deleted';
      previewTime = lastEntity.timestamp;
    } else {
      preview = lastEntity.content;
      previewTime = lastEntity.timestamp;
    }

    // Decrement unread when an unread incoming message was tombstoned.
    int unreadDelta = 0;
    if (!isMe &&
        !msg.isMe &&
        msg.status != MessageStatus.read &&
        chatEntity.unreadCount > 0) {
      unreadDelta = -1;
    }

    final updated = chatEntity.copyWith(
      lastMessage: preview,
      lastMessageTime: previewTime,
      unreadCount: chatEntity.unreadCount + unreadDelta,
    );
    await _storageService.saveChat(updated);
    _refreshChatListEntry(preview, previewTime, unreadDelta);
  }

  /// Keep the chat-list preview in sync after an edit of the last message.
  void _updateChatListLastMessage(String text, DateTime timestamp) {
    final chatEntity = _storageService.getChat(chatId);
    if (chatEntity == null) return;
    unawaited(_storageService.saveChat(chatEntity.copyWith(
      lastMessage: text,
      lastMessageTime: timestamp,
    )));
    _refreshChatListEntry(text, timestamp, 0);
  }

  /// Mirror a last-message change into the live chat list in place.
  void _refreshChatListEntry(
      String preview, DateTime time, int unreadDelta) {
    try {
      final clc = Get.find<ChatListController>();
      final i = clc.chats.indexWhere((c) => c.id == chatId);
      if (i == -1) return;
      final old = clc.chats[i];
      clc.chats.removeAt(i);
      clc.chats.insert(
        i,
        ChatListModel(
          id: old.id,
          userName: old.userName,
          lastMessage: preview,
          lastMessageTime: time,
          unreadCount: old.unreadCount + unreadDelta,
          isGroup: old.isGroup,
          isReply: old.isReply,
          replyContent: old.replyContent,
          avatarUrl: old.avatarUrl,
          isLocked: old.isLocked,
        ),
      );
    } catch (_) {}
  }

  // ---------- Disappearing messages ----------

  /// Human-readable label for a timer value (seconds).
  static String disappearTimerLabel(int seconds) {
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

  /// Expiry (epoch ms) for a message being sent now, or null when the timer
  /// is off. Storage re-derives this on every save path as a fallback.
  int? get _newMessageExpiresAt {
    final seconds = disappearingAfterSeconds.value;
    if (seconds <= 0) return null;
    return DateTime.now().millisecondsSinceEpoch + seconds * 1000;
  }

  /// Chat lock toggle — auth-gated both directions so a borrowed unlocked
  /// phone can't expose a hidden chat. Locking hides the chat from the main
  /// list behind the "Locked chats" gate.
  Future<void> toggleChatLock() async {
    final newValue = !isChatLocked.value;
    try {
      final auth = Get.find<LocalAuthService>();
      if (!await auth.isAvailable()) {
        Get.snackbar(
          'Not Available',
          'Set up device biometrics or a PIN to lock chats',
          snackPosition: SnackPosition.TOP,
        );
        return;
      }
      if (!await auth.authenticate()) return;
    } catch (e) {
      debugPrint('⚠️ Chat-lock auth failed: $e');
      return;
    }
    await _storageService.setChatLocked(chatId, newValue);
    isChatLocked.value = newValue;
    if (Get.isRegistered<ChatListController>()) {
      Get.find<ChatListController>().loadChats();
    }
    Get.snackbar(
      newValue ? 'Chat locked' : 'Chat unlocked',
      newValue
          ? 'Find it under "Locked chats" on the chats screen'
          : 'Chat restored to the main list',
      snackPosition: SnackPosition.TOP,
    );
  }

  /// Change this chat's disappearing-messages timer: persist, notify the
  /// peer, and insert a system bubble. `seconds == 0` turns it off.
  Future<void> setDisappearingTimer(int seconds) async {
    disappearingAfterSeconds.value = seconds;
    final chat = _storageService.getChat(chatId);
    if (chat != null) {
      await _storageService
          .saveChat(chat.copyWith(disappearingAfterSeconds: seconds));
    }
    if (isGroup || recipientDeviceId.isNotEmpty) {
      _socketService.sendDisappearingTimer(
        chatId: chatId,
        recipientId: isGroup ? '' : recipientDeviceId,
        seconds: seconds,
      );
    }
    await _insertSystemMessage(seconds > 0
        ? 'You set disappearing messages to ${disappearTimerLabel(seconds)}'
        : 'You turned disappearing messages off');
  }

  /// Peer changed the timer — mirror it and surface a system bubble.
  void _handleDisappearTimerSet(Map<String, dynamic> data) {
    final seconds = (data['disappearingAfterSeconds'] as num?)?.toInt();
    final senderId = data['senderDeviceId'] as String?;
    if (seconds == null) return;
    if (isGroup) {
      // Group fanout — match on groupId, skip our own relayed echo.
      if (data['chatId'] != chatId || senderId == myDeviceId) return;
    } else if (senderId != recipientDeviceId) {
      return;
    }

    disappearingAfterSeconds.value = seconds;
    final chat = _storageService.getChat(chatId);
    if (chat != null) {
      unawaited(_storageService
          .saveChat(chat.copyWith(disappearingAfterSeconds: seconds)));
    }
    final name = displayName.value.isNotEmpty ? displayName.value : 'Contact';
    unawaited(_insertSystemMessage(seconds > 0
        ? '$name set disappearing messages to ${disappearTimerLabel(seconds)}'
        : '$name turned disappearing messages off'));
  }

  /// Recipient tapped the "[1] Photo" tile: fetch the one-time blob, show it
  /// in the full-screen secure viewer, then mark + purge + notify the sender.
  Future<void> openViewOncePhoto(ChatMessageModel message) async {
    if (message.isMe || !message.isViewOnce || message.isViewOnceOpened) {
      return;
    }
    final ref = MediaCrypto.extractRef(message.content);
    final token = message.mediaToken ?? ref?.token;
    if (token == null || token == 'pending') return;

    try {
      final blob = await MediaUploadService.downloadImage(token);
      if (blob == null) {
        // Already consumed elsewhere or expired — it can never be viewed.
        await markViewOnceAsOpened(message.id);
        Get.snackbar(
          'Photo',
          'This photo is no longer available',
          snackPosition: SnackPosition.TOP,
        );
        return;
      }
      final bytes = ref != null
          ? await MediaCrypto.decryptForRef(blob, ref)
          : MediaCrypto.decryptLegacyBlob(blob);
      if (bytes == null) {
        Get.snackbar(
          'Photo',
          'Could not open this photo',
          snackPosition: SnackPosition.TOP,
        );
        return;
      }

      // Full-screen viewer — returns when the user exits/dismisses.
      await Get.to(() => ViewOnceViewerScreen(imageBytes: bytes));
      await markViewOnceAsOpened(message.id);
    } catch (e) {
      debugPrint('❌ openViewOncePhoto failed: $e');
      Get.snackbar(
        'Photo',
        'Could not open this photo',
        snackPosition: SnackPosition.TOP,
      );
    }
  }

  /// Recipient-side completion: flag the entity, wipe the local media bytes,
  /// persist a box-level write (no re-encryption), and notify the sender.
  Future<void> markViewOnceAsOpened(String messageId) async {
    final entityIdx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    final entity = entityIdx >= 0 ? _allMessageEntities[entityIdx] : null;
    if (entity != null && entity.isViewOnceOpened) return; // idempotent

    if (entity != null) {
      _allMessageEntities[entityIdx] = entity.copyWith(isViewOnceOpened: true);
    }
    unawaited(_storageService.setMessageViewOnceOpened(messageId));

    // Purge decrypted bytes from both cache layers.
    try {
      await Get.find<ImageCacheService>().removeCachedImageById(messageId);
    } catch (_) {}

    final uiIdx = messages.indexWhere((m) => m.id == messageId);
    if (uiIdx >= 0 && !messages[uiIdx].isViewOnceOpened) {
      messages[uiIdx] = messages[uiIdx].copyWith(isViewOnceOpened: true);
      messages.refresh();
    }

    _socketService.sendViewOnceOpened(
      messageId: messageId,
      chatId: entity?.chatId ?? chatId,
      recipientId: entity?.senderId ?? recipientDeviceId,
    );
  }

  /// Sender-side notice: the recipient opened (and destroyed) this photo.
  void _handleViewOnceOpened(Map<String, dynamic> data) {
    final messageId = data['messageId'] as String?;
    if (messageId == null) return;
    final idx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    if (idx >= 0 && _allMessageEntities[idx].isMe) {
      unawaited(_applyViewOnceOpened(messageId));
    } else {
      // Outside the loaded page (or not mine) — box-level write only.
      unawaited(_storageService.setMessageViewOnceOpened(messageId));
    }
  }

  /// Mark the stored entity as opened without emitting the socket event
  /// (used for incoming `view_once_opened` notices).
  Future<void> _applyViewOnceOpened(String messageId) async {
    final entityIdx = _allMessageEntities.indexWhere((m) => m.id == messageId);
    if (entityIdx < 0 || _allMessageEntities[entityIdx].isViewOnceOpened) {
      return;
    }
    _allMessageEntities[entityIdx] =
        _allMessageEntities[entityIdx].copyWith(isViewOnceOpened: true);
    unawaited(_storageService.setMessageViewOnceOpened(messageId));
    // Drop the sender's own cached copy — once opened, the media should be
    // unrecoverable on both devices.
    try {
      unawaited(Get.find<ImageCacheService>().removeCachedImageById(messageId));
    } catch (_) {}
    final uiIdx = messages.indexWhere((m) => m.id == messageId);
    if (uiIdx >= 0 && !messages[uiIdx].isViewOnceOpened) {
      messages[uiIdx] = messages[uiIdx].copyWith(isViewOnceOpened: true);
      messages.refresh();
    }
  }

  /// Insert a lightweight centered system bubble into this chat thread.
  Future<void> _insertSystemMessage(String text) async {
    final entity = MessageEntity(
      id: 'sys_${_uuid.v4()}',
      chatId: chatId,
      senderId: 'system',
      receiverId: myDeviceId,
      content: text,
      timestamp: DateTime.now(),
      status: MessageStatus.read,
      isMe: false,
      type: MessageType.system,
    );
    await _storageService.saveMessage(entity);
    if (_isDisposed) return;
    _appendMessage(entity);
    _scrollToBottom();
  }

  /// Drop disappeared messages from the box and the in-memory lists.
  Future<void> _purgeExpiredFromUi() async {
    final expired = await _storageService.purgeExpiredMessages();
    if (expired.isEmpty || _isDisposed) return;
    _allMessageEntities.removeWhere((m) => expired.contains(m.id));
    messages.removeWhere((m) => expired.contains(m.id));
  }

  /// Start replying to a message
  void startReply(ChatMessageModel message) {
    debugPrint('🔁 Starting reply to message: ${message.id}');
    debugPrint('🔁 Message type: ${message.type}');
    debugPrint('🔁 Is image: ${message.isImage}');
    debugPrint('🔁 Media token: ${message.mediaToken}');

    String? thumbnailData;
    if (message.isImage) {
      thumbnailData = _getCachedImageData(message.id);
      debugPrint(
          '🔁 Thumbnail data available: ${thumbnailData != null ? "Yes (${thumbnailData.length} chars)" : "No"}');
    }

    replyToMessage.value = ReplyToEntity(
      messageId: message.id,
      content: message.content,
      senderName: message.isMe ? 'You' : displayName.value,
      senderId: message.isMe ? myDeviceId : recipientDeviceId,
      type: message.type,
      mediaThumbnail: thumbnailData,
    );

    // Focus on input field
    messageFocusNode.requestFocus();

    debugPrint('🔁 Started replying to message: ${message.id}');
  }

  /// Cancel reply mode
  void cancelReply() {
    replyToMessage.value = null;
    debugPrint('🔁 Reply mode cancelled');
  }

  /// Get cached image data as base64 string for reply thumbnails
  String? _getCachedImageData(String messageId) {
    try {
      final cacheService = Get.find<ImageCacheService>();
      // Try to get cached image by message ID first
      final cachedData = cacheService.getCachedImage(messageId);
      if (cachedData != null) {
        return base64Encode(cachedData);
      }

      // If not found by message ID, try to find the message and get its media token
      final message = messages.firstWhereOrNull((msg) => msg.id == messageId);
      if (message != null && message.mediaToken != null) {
        final mediaData = cacheService.getCachedImage(message.mediaToken!);
        if (mediaData != null) {
          return base64Encode(mediaData);
        }
      }
    } catch (e) {
      debugPrint('⚠️ Could not get cached image data for reply: $e');
    }
    return null;
  }

  /// Check if currently in reply mode
  bool get isReplying => replyToMessage.value != null;

  /// Scroll to a specific message by ID
  void scrollToMessage(String messageId) {
    final index = messages.indexWhere((msg) => msg.id == messageId);
    if (index != -1 && scrollController.hasClients) {
      try {
        // Since ListView is reversed, we need to calculate the correct position
        // In a reversed ListView, index 0 is at the bottom (newest)
        // The scroll position needs to account for this reversal
        final reversedIndex = messages.length - 1 - index;

        // Calculate approximate position based on reversed index
        final itemHeight = 80.0;
        final targetPosition = reversedIndex * itemHeight;

        // Clamp to valid scroll range
        final maxScroll = scrollController.position.maxScrollExtent;
        final clampedPosition = targetPosition.clamp(0.0, maxScroll);

        scrollController.animateTo(
          clampedPosition,
          duration: Duration(milliseconds: 300),
          curve: Curves.easeInOut,
        );

        debugPrint(
            '📍 Scrolled to message: $messageId at index $index (reversed: $reversedIndex)');
      } catch (e) {
        debugPrint('❌ Error scrolling to message: $e');
      }
    } else {
      debugPrint('⚠️ Message not found: $messageId');
    }
  }
}
