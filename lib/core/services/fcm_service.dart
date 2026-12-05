import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:pear_messaging/core/services/notification_service.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/message_pipeline_log.dart';
import '../utils/string_utils.dart';
import 'caller_name_resolver.dart';
import 'user_profile_cache.dart';
import '../../routes/app_routes.dart';
import '../../storage/models/message_entity.dart';
import '../../storage/models/chat_entity.dart';
import '../../features/chat_list/chat_list_controller.dart';
import 'local_storage_service.dart';
import 'socket_service.dart';
import 'block_service.dart';
import 'app_lifecycle_service.dart';
import 'badge_service.dart';
import 'callkit_service.dart';
import 'call_foreground_service.dart';
import 'invite_prompt_gate.dart';
import '../../features/call/call_controller.dart';

// Global notification settings for our custom notifications
// Note: number field will be set dynamically based on total unread count
AndroidNotificationDetails getAndroidNotificationDetails(int badgeCount) {
  return AndroidNotificationDetails(
    'high_importance_channel',
    'High Importance Notifications',
    channelDescription: 'This channel is used for important notifications.',
    importance: Importance.max,
    priority: Priority.max,
    playSound: true,
    enableVibration: true,
    number: badgeCount, // Shows count on long-press for Stock Android
  );
}

// Disabled channel for Firebase automatic notifications
const disabledAndroidNotificationDetails = AndroidNotificationDetails(
  'disabled_channel',
  'Disabled Notifications',
  channelDescription: 'Channel for disabled automatic notifications',
  importance: Importance.none,
  priority: Priority.min,
  playSound: false,
  enableVibration: false,
  enableLights: false,
  showWhen: false,
);

const iosNotificationDetails = DarwinNotificationDetails(
  presentAlert: true,
  presentBadge: true,
  presentSound: true,
);

NotificationDetails getNotificationDetails(int badgeCount) {
  return NotificationDetails(
    android: getAndroidNotificationDetails(badgeCount),
    iOS: iosNotificationDetails,
  );
}

/// Persistent mute check readable from any isolate (SharedPreferences —
/// ChatController writes `muted_chat_<chatId>` alongside the Hive
/// `ChatEntity.mutedUntilMs`). 0/absent = unmuted, -1 = always, >0 = expiry.
/// Muted chats still save messages + update unread badges; only the alert
/// (sound/vibration/banner) is suppressed.
Future<bool> isChatIdMuted(String chatId) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final m = prefs.getInt('muted_chat_$chatId');
    if (m == null || m == 0) return false;
    if (m == -1) return true;
    return DateTime.now().millisecondsSinceEpoch < m;
  } catch (_) {
    return false;
  }
}

/// Top-level function to handle notification taps
Future<void> onNotificationTap(NotificationResponse response) async {
  try {
    if (response.payload == null) return;

    final data = jsonDecode(response.payload!) as Map<String, dynamic>;
    final senderId = data['senderId'] as String?;
    final chatId = data['chatId']?.toString() ?? senderId;
    final isGroup = data['isGroup']?.toString() == 'true';

    if (chatId != null) {
      // Store pending navigation in SharedPreferences so we can navigate
      // even if app was terminated and GetX services aren't ready yet
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pending_notification_sender', chatId);
      await prefs.setBool('pending_notification_is_group', isGroup);

      // Try to navigate immediately if services are already initialized
      try {
        final storageService = Get.find<LocalStorageService>();
        final chat = storageService.getChat(chatId);
        final displayName =
            chat?.userName ?? StringUtils.generateFriendlyName(chatId);
        final members = chat?.members.map((m) => m.toJson()).toList() ?? [];

        // Clear pending navigation since we're handling it now
        await prefs.remove('pending_notification_sender');
        await prefs.remove('pending_notification_is_group');

        // Navigate to chat screen
        Get.toNamed(
          AppRoutes.chat,
          arguments: {
            'chatId': chatId,
            'userName': displayName,
            'recipientDeviceId': isGroup ? chatId : senderId ?? chatId,
            'isGroup': isGroup,
            'members': members,
          },
        );
      } catch (_) {
        // Services not ready yet (app was terminated) — navigation will be
        // handled by checkPendingNotificationNavigation() after app init
        debugPrint(
          '📱 Services not ready, pending navigation stored for: $chatId',
        );
      }
    }
  } catch (e) {
    debugPrint('Error handling notification tap: $e');
  }
}

/// Call this after all services are initialized to handle notification taps
/// that arrived while the app was terminated
Future<void> checkPendingNotificationNavigation() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final chatId = prefs.getString('pending_notification_sender');
    if (chatId == null || chatId.isEmpty) return;

    final isGroup = prefs.getBool('pending_notification_is_group') ?? false;

    await prefs.remove('pending_notification_sender');
    await prefs.remove('pending_notification_is_group');

    final storageService = Get.find<LocalStorageService>();
    final chat = storageService.getChat(chatId);
    final displayName =
        chat?.userName ?? StringUtils.generateFriendlyName(chatId);
    final members = chat?.members.map((m) => m.toJson()).toList() ?? [];

    // Use a small delay to ensure the navigator is ready
    await Future.delayed(const Duration(milliseconds: 500));
    Get.toNamed(
      AppRoutes.chat,
      arguments: {
        'chatId': chatId,
        'userName': displayName,
        'recipientDeviceId': isGroup ? chatId : chatId,
        'isGroup': isGroup,
        'members': members,
      },
    );
    debugPrint('📱 Pending notification navigation completed for: $chatId');
  } catch (e) {
    debugPrint('⚠️ Error handling pending notification navigation: $e');
  }
}

/// Background message handler (must be top-level function).
/// Runs in a separate Dart isolate — initialises Hive independently so that
/// the message is persisted to local storage before the user even opens the app.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // This runs in its own isolate — the main-isolate debugPrint neuter
  // doesn't reach here, so suppress release logging locally.
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  }
  debugPrint('📱 Background FCM message received: ${message.data}');
  debugPrint('📱 Message notification: ${message.notification}');
  debugPrint('📱 Platform: ${Platform.isIOS ? "iOS" : "Android"}');

  // Initialize Flutter Local Notifications
  const AndroidInitializationSettings initializationSettingsAndroid =
      AndroidInitializationSettings('@drawable/ic_stat_ic_notification');
  const DarwinInitializationSettings initializationSettingsIOS =
      DarwinInitializationSettings(
    requestAlertPermission: true,
    requestBadgePermission: true,
    requestSoundPermission: true,
  );
  const InitializationSettings initializationSettings = InitializationSettings(
    android: initializationSettingsAndroid,
    iOS: initializationSettingsIOS,
  );

  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();
  await flutterLocalNotificationsPlugin.initialize(initializationSettings);

  // Create Android notification channel
  const androidChannel = AndroidNotificationChannel(
    'high_importance_channel',
    'High Importance Notifications',
    description: 'This channel is used for important notifications.',
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
    enableLights: true,
    showBadge: true,
  );

  final androidPlugin =
      flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
  await androidPlugin?.createNotificationChannel(androidChannel);

  // Handle incoming call notifications and cancellations
  if (message.data['type'] == 'incoming_call' ||
      message.data['type'] == 'call_cancelled') {
    final msgType = message.data['type'];
    debugPrint('📞 Background: call-related message ($msgType)');

    if (msgType == 'call_cancelled') {
      // Cancel call on both platforms
      final callId = message.data['callId'] ?? '';
      if (callId.isNotEmpty) {
        await CallKitService.dismissCall(callId);
        try {
          await CallForegroundService().stop();
          debugPrint(
            '📞 Background: stopped foreground service for call_cancelled',
          );
        } catch (e) {
          debugPrint('⚠️ Background: failed to stop foreground service: $e');
        }
      }
      return;
    }

    // Android: incoming_call is handled natively by VantFirebaseMessagingService.
    // Do NOT show a Flutter/CallKit notification here to avoid duplicate UI.
    if (Platform.isAndroid) {
      debugPrint(
        '📞 Background: Android incoming_call handled by native VantFirebaseMessagingService',
      );
      return;
    }

    // iOS: use native CallKit.
    if (Platform.isIOS) {
      debugPrint('📞 Background: iOS showing native CallKit incoming call UI');
      await CallKitService.handleBackgroundMessage(message);
    }
    return;
  }

  // Handle missed call notifications — show local notification with callback action
  if (message.data['type'] == 'missed_call') {
    final callId = message.data['callId'] ?? '';
    final callerId = message.data['callerId'] ?? '';
    final callerName = message.data['callerName'] ?? '';
    if (callId.isNotEmpty && callerId.isNotEmpty) {
      debugPrint(
        '📞 Background: missed_call received, showing local notification for $callerId',
      );
      await NotificationService().initialize();
      await NotificationService().showMissedCallNotification(
        callId: callId,
        callerId: callerId,
        callerName: callerName.isNotEmpty
            ? callerName
            : StringUtils.generateFriendlyName(callerId),
      );
    } else {
      debugPrint('⚠️ Background: missed_call missing callId or callerId');
    }
    return;
  }

  // Handle payment confirmed notifications
  if (message.data['type'] == 'payment_confirmed') {
    try {
      final planId = message.data['planId'] ?? '6_months';
      final planLabel = planId == '1_year' ? '1-Year Plan' : '6-Month Plan';
      await flutterLocalNotificationsPlugin.show(
        DateTime.now().millisecondsSinceEpoch.remainder(100000),
        '🎉 Payment Confirmed!',
        '$planLabel is now active. Enjoy unlimited media sharing!',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'high_importance_channel',
            'High Importance Notifications',
            channelDescription:
                'This channel is used for important notifications.',
            importance: Importance.max,
            priority: Priority.max,
            playSound: true,
            enableVibration: true,
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
          ),
        ),
      );
      debugPrint('📱 Background: payment confirmed notification shown');
    } catch (e) {
      debugPrint('❌ Error showing payment notification: $e');
    }
    return;
  }

  // Handle group invitation / member-added notifications
  if (message.data['type'] == 'group_invitation') {
    try {
      final groupId = message.data['groupId']?.toString() ?? '';
      final groupName = message.data['groupName']?.toString() ?? 'Group chat';
      if (groupId.isNotEmpty) {
        await _saveGroupPlaceholderFromBackground(groupId, groupName);
      }
      await flutterLocalNotificationsPlugin.show(
        DateTime.now().millisecondsSinceEpoch.remainder(100000),
        groupName,
        message.notification?.body ?? 'You were added to a group',
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'high_importance_channel',
            'High Importance Notifications',
            channelDescription:
                'This channel is used for important notifications.',
            importance: Importance.max,
            priority: Priority.max,
            playSound: true,
            enableVibration: true,
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
          ),
        ),
        payload: jsonEncode({
          'senderId': message.data['inviterDeviceId']?.toString() ?? '',
          'chatId': groupId,
          'isGroup': 'true',
        }),
      );
      debugPrint('📱 Background group invitation notification shown: $groupId');
    } catch (e) {
      debugPrint(
          '❌ Background: Error showing group invitation notification: $e');
    }
    return;
  }

  // Emoji reaction push — persist the reaction silently. The FCM
  // notification block is displayed by the OS automatically; nothing else
  // to do here beyond keeping Hive in sync for the next chat open.
  if (message.data['type'] == 'reaction') {
    try {
      final messageId = message.data['messageId']?.toString() ?? '';
      final reactorId = message.data['senderDeviceId']?.toString() ?? '';
      final emoji = message.data['emoji']?.toString() ?? '';
      final action = message.data['action']?.toString() ?? 'add';
      if (messageId.isNotEmpty && reactorId.isNotEmpty && emoji.isNotEmpty) {
        final storageService = LocalStorageService();
        final json = await storageService.getStoredMessageJson(messageId);
        if (json != null) {
          final reactions = json['reactions'] is Map
              ? Map<String, String>.from(json['reactions'] as Map)
              : <String, String>{};
          if (action == 'add') {
            reactions[reactorId] = emoji;
          } else {
            reactions.remove(reactorId);
          }
          await storageService.setMessageReactions(messageId, reactions);
        }
      }
    } catch (e) {
      debugPrint('❌ Background: reaction apply failed: $e');
    }
    return;
  }

  // Connection accepted/declined pushes carry the responder's self-reported
  // name — persist it so the chat shows the real contact name even when the
  // socket response event was missed (killed app, offline). The FCM
  // notification block is displayed by the OS; nothing else needed here.
  if (message.data['type'] == 'connection_accepted' ||
      message.data['type'] == 'connection_declined') {
    try {
      final peerId = (message.data['acceptor'] ??
              message.data['decliner'] ??
              message.data['senderDeviceId'] ??
              '')
          .toString();
      final peerName =
          (message.data['acceptorName'] ?? message.data['responderName'] ?? '')
              .toString()
              .trim();
      if (peerId.isNotEmpty &&
          peerName.isNotEmpty &&
          !peerName.startsWith('@user_') &&
          peerName != peerId) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('chat_name_$peerId', peerName);
        final storageService = LocalStorageService();
        await storageService.init();
        final chat = storageService.getChat(peerId);
        if (chat != null &&
            (chat.userName.isEmpty ||
                chat.userName.startsWith('@user_') ||
                chat.userName == peerId)) {
          await storageService.saveChat(chat.copyWith(userName: peerName));
        }
        debugPrint('💾 Background: persisted responder name for $peerId');
      }
    } catch (e) {
      debugPrint('❌ Background: connection-name persist failed: $e');
    }
    return;
  }

  // Determine message type and identifiers
  final messageType = message.data['type']?.toString() ?? 'message';
  final isGroup = messageType == 'group_message';
  final senderId =
      message.data['senderDeviceId'] ?? message.data['sender'] ?? '';
  final chatId =
      isGroup ? (message.data['groupId']?.toString() ?? senderId) : senderId;

  if (senderId.isEmpty) {
    debugPrint('⚠️ Background FCM: No sender ID found, skipping');
    return;
  }

  // Show notification immediately — but only for data-only pushes. When the
  // FCM payload has a notification block, Android/iOS display it automatically
  // and a local notification here would appear as a duplicate.
  // Muted chats skip the alert entirely but still save the message below.
  final chatMuted = await isChatIdMuted(chatId);
  try {
    if (message.notification == null && !chatMuted) {
      var title = 'New Message';
      const body = 'New message';
      final payload = jsonEncode({
        'senderId': senderId,
        'chatId': chatId,
        'isGroup': isGroup.toString(),
      });

      // If title is a raw device ID (no username found), format it as friendly name
      if (title == senderId && senderId.length > 5) {
        title = '@user_${senderId.substring(senderId.length - 5)}';
      }

      await flutterLocalNotificationsPlugin.show(
        DateTime.now().millisecondsSinceEpoch.remainder(100000),
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'high_importance_channel',
            'High Importance Notifications',
            channelDescription:
                'This channel is used for important notifications.',
            importance: Importance.max,
            priority: Priority.max,
            playSound: true,
            enableVibration: true,
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
          ),
        ),
        payload: payload,
      );

      debugPrint('📱 Background notification shown for sender: $senderId');
    } else {
      debugPrint(
          '📱 System already displayed notification, skipping local show');
    }
  } catch (e) {
    debugPrint('❌ Error showing background notification: $e');
  }

  // Now try to save message to storage (non-critical)
  try {
    await Hive.initFlutter();
    final storageService = LocalStorageService();
    await storageService.init();

    final messageId = message.data['messageId'] ?? '';
    final timestampMs = int.tryParse(message.data['timestamp'] ?? '') ??
        DateTime.now().millisecondsSinceEpoch;
    final encryptedContent = message.data['originalMessage'] ?? '';
    pipelineLog('push_received',
        messageId: messageId,
        reason: 'background',
        extra: {'hasContent': encryptedContent.isNotEmpty});

    if (encryptedContent.isEmpty) {
      debugPrint(
        '📱 Background: contentless FCM payload will be resolved from the socket offline queue',
      );
      return;
    }

    if (messageId.isNotEmpty && senderId.isNotEmpty) {
      // Check if message already exists to prevent duplicate processing
      if (storageService.messageExists(messageId)) {
        debugPrint(
          '💾 Background: message $messageId already exists in storage, skipping',
        );
        return;
      }

      // Mark message as processed in SharedPreferences to prevent foreground handler from processing it
      try {
        final prefs = await SharedPreferences.getInstance();
        final processedKey = 'processed_msg_$messageId';
        await prefs.setBool(processedKey, true);
        debugPrint('💾 Background: marked message $messageId as processed');
      } catch (e) {
        debugPrint('⚠️ Background: Error marking message as processed: $e');
      }

      String contentToStore;
      MessageType msgType = MessageType.text;

      // Try to decrypt encrypted content only. The FCM data payload intentionally
      // never contains the actual message text anymore for privacy reasons.
      // If we cannot decrypt the real content, store a generic placeholder; the
      // real message will be delivered via the encrypted socket when the app opens.
      if (encryptedContent.isNotEmpty) {
        try {
          debugPrint(
            '📱 Background: Attempting to decrypt encrypted content...',
          );
          final env = await SocketService.decryptIncomingEnvelope(
            claimedSenderId: senderId,
            payload: encryptedContent,
          );
          contentToStore = env?.text ?? 'New message';
          debugPrint(
            '📱 Background: Decryption successful, content length: ${contentToStore.length}',
          );

          // Detect media/file messages only after successful decryption
          if (contentToStore.startsWith('FILE:')) {
            msgType = MessageType.file;
            debugPrint('📱 Background: Detected as file message');
          } else if (contentToStore.startsWith('AUDIO:')) {
            msgType = MessageType.audio;
            debugPrint('📱 Background: Detected as audio message');
          } else if (contentToStore.startsWith('IMAGE:') ||
              contentToStore.startsWith('MEDIA:')) {
            msgType = MessageType.image;
            debugPrint('📱 Background: Detected as media message');
          }
        } catch (e) {
          debugPrint('⚠️ Background: Decryption failed: $e');
          contentToStore = 'New message';
          msgType = MessageType.text;
        }
      } else {
        debugPrint(
          '⚠️ Background: No encrypted content in FCM payload; using placeholder',
        );
        contentToStore = 'New message';
        msgType = MessageType.text;
      }

      await storageService.saveMessage(
        MessageEntity(
          id: messageId,
          chatId: chatId,
          senderId: senderId,
          receiverId: isGroup ? chatId : '',
          content: contentToStore,
          timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMs),
          status: MessageStatus.delivered,
          isMe: false,
          type: msgType,
          fileName: message.data['fileName']?.toString(),
          fileSize: int.tryParse(message.data['fileSize']?.toString() ?? ''),
          isViewOnce: message.data['isViewOnce']?.toString() == 'true',
          isForwarded:
              message.data['forwarded']?.toString() == 'true',
        ),
      );
      debugPrint(
        '💾 Background: saved message $messageId to local DB with status: delivered',
      );
      pipelineLog('db_persisted',
          messageId: messageId, reason: 'fcm_background');

      // Update chat entity's last message (but don't increment unreadCount in background)
      // unreadCount will be recalculated when app opens based on actual unread messages
      try {
        final chat = storageService.getChat(chatId);
        if (chat != null) {
          final updatedChat = chat.copyWith(
            lastMessage: msgType == MessageType.image
                ? '📷 Photo'
                : msgType == MessageType.file
                    ? '� Document'
                    : contentToStore,
            lastMessageTime: DateTime.fromMillisecondsSinceEpoch(timestampMs),
          );
          await storageService.saveChat(updatedChat);
          debugPrint('💾 Background: updated last message for chat $chatId');
        } else if (!isGroup) {
          // Create new chat entity only for 1-on-1 if it doesn't exist.
          // For groups, we need the group metadata from the server/API.
          final newChat = ChatEntity(
            id: chatId,
            userName: senderId, // Will be updated when user opens chat
            lastMessage:
                msgType == MessageType.image ? '📷 Photo' : contentToStore,
            lastMessageTime: DateTime.fromMillisecondsSinceEpoch(timestampMs),
            unreadCount: 0, // Will be recalculated when app opens
          );
          await storageService.saveChat(newChat);
          debugPrint(
            '💾 Background: created new chat entity for $chatId with unreadCount: 0',
          );
        }
      } catch (e) {
        debugPrint('⚠️ Background: Error updating chat entity: $e');
      }

      // Queue delivery ack so sender gets 'delivered' status when socket reconnects
      FCMService._storeAcknowledgmentRequestStatic(
        messageId,
        senderId,
        groupId: isGroup ? chatId : null,
      );
    }
  } catch (e) {
    debugPrint('⚠️ Background: Could not save message to storage: $e');
    // Don't fail the notification if storage fails
  }
}

/// Creates a minimal placeholder group chat so a notification tap can open it.
/// The full metadata is refreshed from the API when the chat screen loads.
Future<void> _saveGroupPlaceholderFromBackground(
  String groupId,
  String groupName,
) async {
  try {
    await Hive.initFlutter();
    final storageService = LocalStorageService();
    await storageService.init();

    if (storageService.getChat(groupId) != null) return;

    await storageService.saveChat(
      ChatEntity(
        id: groupId,
        userName: groupName,
        isGroup: true,
        groupName: groupName,
      ),
    );
    debugPrint('💾 Background: saved group placeholder for $groupId');
  } catch (e) {
    debugPrint('⚠️ Background: could not save group placeholder: $e');
  }
}

/// FCM Service for handling push notifications
class FCMService extends GetxService {
  final FirebaseMessaging _messaging = FirebaseMessaging.instance;
  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  final LocalStorageService _storageService = Get.find();
  SocketService? _socketService;
  String? _fcmToken;

  String? get fcmToken => _fcmToken;

  /// The device ID of the chat currently open on screen.
  /// Foreground notifications are suppressed for this sender.
  static String? activeChatId;

  /// Dedup guard: tracks the last callId shown via CallKit to avoid
  /// double-triggering when both FCM and socket INCOMING_CALL arrive.
  static String? _lastShownCallId;

  /// Called by CallController when socket delivers incoming_call first,
  /// so FCM delivery (which arrives shortly after) is deduplicated.
  static void setLastShownCallId(String callId) {
    _lastShownCallId = callId;
  }

  /// Global app foreground state to suppress iOS notifications when app is open
  static bool isAppInForeground = false;

  /// Initialize FCM service
  Future<FCMService> init() async {
    debugPrint('🚀 Initializing FCM Service...');
    debugPrint('📱 Platform: ${Platform.isIOS ? "iOS" : "Android"}');

    try {
      // Find socket service if available
      _socketService = Get.find<SocketService>();
      debugPrint('✅ Found SocketService');
    } catch (e) {
      debugPrint('⚠️ SocketService not found, will register token later');
    }

    try {
      // Initialize notifications
      debugPrint('🔔 Initializing notifications...');
      const androidSettings = AndroidInitializationSettings(
        '@drawable/ic_stat_ic_notification',
      );
      final iosSettings = DarwinInitializationSettings(
        requestAlertPermission: true,
        requestBadgePermission: true,
        requestSoundPermission: true,
      );
      final initSettings = InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      );

      // Initialize with tap handler
      await _notifications.initialize(
        initSettings,
        onDidReceiveNotificationResponse: onNotificationTap,
      );

      // Create notification channels
      const highImportanceChannel = AndroidNotificationChannel(
        'high_importance_channel',
        'High Importance Notifications',
        description: 'This channel is used for important notifications.',
        importance: Importance.max,
        playSound: true,
        enableVibration: true,
        enableLights: true,
        showBadge: true,
      );
      const disabledChannel = AndroidNotificationChannel(
        'disabled_channel',
        'Disabled Notifications',
        description: 'Channel for disabled automatic notifications',
        importance: Importance.none,
        playSound: false,
        enableVibration: false,
        enableLights: false,
        showBadge: false,
      );

      // Register channels
      final androidPlugin =
          _notifications.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(highImportanceChannel);
      await androidPlugin?.createNotificationChannel(disabledChannel);
      debugPrint('✅ Notifications initialized');

      // Request notification permissions BEFORE getting FCM token
      // Note: On Android 13+, permission is requested via NotificationPermissionScreen before app starts
      // This is a fallback check and handles iOS permissions
      try {
        if (Platform.isAndroid) {
          final status = await Permission.notification.status;
          debugPrint('📱 Android notification permission status: $status');

          if (!status.isGranted) {
            debugPrint(
              '⚠️ Android notification permission not granted - notifications may not work',
            );
          }
        }

        // On an iOS first launch this prompt must not stack with the invite
        // flow — wait until the invite step (name sheet → invite match or
        // fallback sheet) is done. Timed out so a stuck gate can never kill
        // notifications.
        if (Platform.isIOS) {
          final prefs = await SharedPreferences.getInstance();
          final nameSetupDone =
              prefs.getBool('initial_name_setup_completed') ?? false;
          if (!nameSetupDone && !InvitePromptGate.isInviteStepDone) {
            debugPrint('📱 iOS first launch — deferring notification prompt '
                'until the invite step completes');
            await InvitePromptGate.inviteDone.timeout(
              const Duration(seconds: 180),
              onTimeout: () =>
                  debugPrint('⚠️ Invite gate timed out — asking anyway'),
            );
          }
        }

        // Request Firebase messaging permission (primarily for iOS)
        debugPrint('🔍 Requesting Firebase messaging permissions...');
        final settings = await _messaging.requestPermission(
          alert: true,
          announcement: false,
          badge: true,
          carPlay: false,
          criticalAlert: false,
          provisional: false,
          sound: true,
        );
        debugPrint(
          '✅ Firebase notification permission: ${settings.authorizationStatus}',
        );

        // iOS-specific debugging
        if (Platform.isIOS) {
          debugPrint('📱 iOS FCM Configuration:');
          debugPrint(
            '   - Authorization Status: ${settings.authorizationStatus}',
          );
          debugPrint('   - Alert: ${settings.alert}');
        }
      } catch (e) {
        debugPrint('❌ Failed to request notification permissions: $e');
      }

      // Get FCM token with error handling
      // On iOS, we must wait for the APNS token before getToken() will succeed
      try {
        debugPrint('🔍 Getting FCM token...');

        if (Platform.isIOS) {
          // Wait for APNS token to be available (it arrives asynchronously from Apple)
          String? apnsToken;
          const maxAttempts = 10;
          for (int i = 0; i < maxAttempts; i++) {
            apnsToken = await _messaging.getAPNSToken();
            if (apnsToken != null) {
              debugPrint('✅ APNS token received on attempt ${i + 1}');
              break;
            }
            debugPrint(
              '⏳ APNS token not yet available (attempt ${i + 1}/$maxAttempts), waiting...',
            );
            await Future.delayed(const Duration(seconds: 1));
          }
          if (apnsToken == null) {
            debugPrint(
              '⚠️ APNS token not available after $maxAttempts attempts, skipping FCM token fetch',
            );
          }
        }

        _fcmToken = await _messaging.getToken();
        if (_fcmToken != null) {
          debugPrint('✅ FCM token obtained: ${_fcmToken!.substring(0, 20)}...');
          debugPrint('📏 Token length: ${_fcmToken!.length}');
        } else {
          debugPrint('⚠️ FCM token is null');
        }
      } catch (e) {
        debugPrint('❌ Failed to get FCM token: $e');
        // Continue without FCM token - app should still work
      }

      // Set up message handlers with error handling
      // Note: FirebaseMessaging.onBackgroundMessage is registered in main() before
      // runApp so it is available when the app is killed. Do not register it here.
      try {
        FirebaseMessaging.onMessage.listen(_handleForegroundMessage);

        // Handle notification tap when app is opened from terminated state
        FirebaseMessaging.onMessageOpenedApp.listen(_handleNotificationTap);

        // Check if app was opened from a notification (terminated state)
        final initialMessage = await _messaging.getInitialMessage();
        if (initialMessage != null) {
          debugPrint('📱 App opened from notification: ${initialMessage.data}');
          _handleNotificationTap(initialMessage);
        }

        debugPrint('✅ Message handlers set up');
      } catch (e) {
        debugPrint('❌ Failed to set up message handlers: $e');
      }

      // Set up token refresh listener and register token
      if (_fcmToken != null && _fcmToken!.isNotEmpty) {
        debugPrint('🔧 Setting up token refresh listener...');
        _setupTokenRefreshListener();
        debugPrint('✅ Token refresh listener set up');

        // Register token with socket if available
        if (_socketService != null && _socketService!.isConnected.value) {
          debugPrint('📱 FCM init: Registering token with socket...');
          debugPrint('📱 Token to register: ${_fcmToken!.substring(0, 20)}...');
          await _socketService!.registerFCMToken(_fcmToken!);
          debugPrint('✅ FCM token registered with socket during init');
        } else {
          debugPrint(
            '📱 FCM init: Socket not ready, token will be registered later',
          );
          debugPrint(
            '📱 Socket status: ${_socketService != null ? "Found but not connected" : "Not found"}',
          );
        }
      } else {
        debugPrint('⚠️ FCM token is null or empty after init');
        debugPrint('⚠️ Token value: $_fcmToken');
      }

      debugPrint('✅ FCM Service initialization complete');
      return this;
    } catch (e) {
      debugPrint('❌ Error initializing FCM service: $e');
      debugPrint('📱 FCM Service will continue without full functionality');
      _fcmToken = null;
      return this; // Don't crash the app, continue without FCM
    }
  }

  /// Handle foreground message
  void _handleForegroundMessage(RemoteMessage message) async {
    debugPrint('📱 Foreground message received: ${message.data}');
    debugPrint(
      '📱 Firebase notification title: ${message.notification?.title}',
    );
    debugPrint('📱 Firebase notification body: ${message.notification?.body}');

    // Handle call-related FCM messages
    final msgType = message.data['type'];
    final callId = message.data['callId'] ?? '';

    // Connection accepted/declined: persist the responder's self-reported
    // name so the chat shows the real contact name even if the socket
    // response event raced or was missed. Falls through to the generic
    // path afterwards so the notification still displays.
    if (msgType == 'connection_accepted' || msgType == 'connection_declined') {
      try {
        final peerId = (message.data['acceptor'] ??
                message.data['decliner'] ??
                message.data['senderDeviceId'] ??
                '')
            .toString();
        final peerName = (message.data['acceptorName'] ??
                message.data['responderName'] ??
                '')
            .toString()
            .trim();
        if (peerId.isNotEmpty &&
            peerName.isNotEmpty &&
            !peerName.startsWith('@user_') &&
            peerName != peerId) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('chat_name_$peerId', peerName);
          final chat = _storageService.getChat(peerId);
          if (chat != null &&
              (chat.userName.isEmpty ||
                  chat.userName.startsWith('@user_') ||
                  chat.userName == peerId)) {
            await _storageService.saveChat(chat.copyWith(userName: peerName));
          }
          debugPrint('💾 Foreground: persisted responder name for $peerId');
        }
      } catch (e) {
        debugPrint('❌ Foreground: connection-name persist failed: $e');
      }
    }

    if (msgType == 'call_cancelled') {
      debugPrint(
        '📞 Foreground: call_cancelled received, dismissing CallKit UI for $callId',
      );
      if (callId.isNotEmpty) {
        await CallKitService.dismissCall(callId);
      }
      // Reset call state so any open call screen closes reactively.
      // (socket call_terminated may arrive first, but FCM is a reliable fallback)
      if (Get.isRegistered<CallController>()) {
        Get.find<CallController>().resetCallStateForRemoteEnd();
      }
      // Stop the active-call foreground service/notification so it doesn't linger
      try {
        await CallForegroundService().stop();
        debugPrint(
          '📞 Foreground: stopped foreground service for call_cancelled',
        );
      } catch (e) {
        debugPrint('⚠️ Foreground: failed to stop foreground service: $e');
      }
      return;
    }

    if (msgType == 'missed_call') {
      final callerId = message.data['callerId'] ?? '';
      final callerName = message.data['callerName'] ?? '';
      debugPrint('📞 Foreground: missed_call received for $callerId');
      if (callId.isNotEmpty && callerId.isNotEmpty) {
        await NotificationService().showMissedCallNotification(
          callId: callId,
          callerId: callerId,
          callerName: callerName.isNotEmpty
              ? callerName
              : StringUtils.generateFriendlyName(callerId),
        );
      }
      return;
    }

    if (msgType == 'incoming_call') {
      // Dedup: don't double-trigger if socket INCOMING_CALL already showed the UI
      if (callId.isNotEmpty && callId == _lastShownCallId) {
        debugPrint(
          '📞 Foreground: Dedup — UI already shown for $callId, skipping FCM',
        );
        return;
      }

      // If the custom incoming call screen is already open, skip entirely
      final currentRoute = Get.currentRoute;
      if (currentRoute == '/call/incoming' || currentRoute == '/call/active') {
        debugPrint(
          '📞 Foreground: Custom call screen already open ($currentRoute), skipping',
        );
        return;
      }

      _lastShownCallId = callId;

      // On Android: incoming call UI is handled by the native
      // VantFirebaseMessagingService (full-screen activity or Flutter broadcast).
      // On iOS: the socket delivers the custom in-app incoming call screen.
      if (Platform.isIOS) {
        debugPrint('📞 Foreground: iOS call handled by socket custom UI');
      } else {
        // Android: native service handles it. Socket will also trigger its own UI.
        debugPrint(
          '📞 Foreground: Android incoming_call handled by native service',
        );
      }
      return;
    }

    // Emoji reaction push — route through the active reaction handler
    // (ChatController when its chat is open, ChatListController otherwise);
    // it updates both the in-memory lists and Hive. No local notification:
    // the socket relay already covers live delivery and this push is the
    // backgrounded-peer path.
    if (msgType == 'reaction') {
      try {
        final handler = _socketService?.onMessageReaction;
        if (handler != null) {
          handler(Map<String, dynamic>.from(message.data));
        }
      } catch (e) {
        debugPrint('⚠️ Foreground: reaction handler failed: $e');
      }
      return;
    }

    // Handle payment confirmed notification
    if (message.data['type'] == 'payment_confirmed') {
      final planId = message.data['planId'] ?? '6_months';
      final planLabel = planId == '1_year' ? '1-Year Plan' : '6-Month Plan';
      debugPrint('💳 Foreground: payment confirmed for plan: $planId');

      // Activate membership in local storage
      try {
        final membershipService = Get.find();
        await (membershipService as dynamic).activateMembership(
          selectedPlan: planId,
          purchaseId: message.data['txHash'] ??
              'fcm_${DateTime.now().millisecondsSinceEpoch}',
        );
        debugPrint('✅ Membership activated from FCM: $planId');
      } catch (e) {
        debugPrint('⚠️ Could not activate membership from FCM: $e');
      }

      // Show local notification
      await _notifications.show(
        DateTime.now().millisecondsSinceEpoch.remainder(100000),
        '🎉 Payment Confirmed!',
        '$planLabel is now active. Enjoy unlimited media sharing!',
        getNotificationDetails(0),
      );
      return;
    }

    // Handle group invitation / member-added notifications
    if (message.data['type'] == 'group_invitation') {
      try {
        final groupId = message.data['groupId']?.toString() ?? '';
        final groupName = message.data['groupName']?.toString() ?? 'Group chat';
        final inviterId = message.data['inviterDeviceId']?.toString() ?? '';
        if (groupId.isNotEmpty) {
          final chat = _storageService.getChat(groupId);
          if (chat == null) {
            await _storageService.saveChat(
              ChatEntity(
                id: groupId,
                userName: groupName,
                isGroup: true,
                groupName: groupName,
              ),
            );
          }
          // Refresh the chat list so the group appears
          try {
            Get.find<ChatListController>().loadChats();
          } catch (_) {}
        }

        if (activeChatId == groupId) {
          debugPrint(
              '📱 Foreground: suppress group invitation notification, user is in the group');
          return;
        }

        final body = message.notification?.body ??
            '${StringUtils.generateFriendlyName(inviterId)} added you to $groupName';
        await _notifications.show(
          DateTime.now().millisecondsSinceEpoch.remainder(100000),
          groupName,
          body,
          getNotificationDetails(0),
          payload: jsonEncode({
            'senderId': inviterId,
            'chatId': groupId,
            'isGroup': 'true',
          }),
        );
        debugPrint(
            '📱 Foreground group invitation notification shown: $groupId');
      } catch (e) {
        debugPrint(
            '❌ Foreground: Error showing group invitation notification: $e');
      }
      return;
    }

    // Get sender info first so we can check suppression
    final messageType = message.data['type']?.toString() ?? 'message';
    final isGroup = messageType == 'group_message';
    final senderId =
        message.data['senderDeviceId'] ?? message.data['sender'] ?? '';
    final chatId =
        isGroup ? (message.data['groupId']?.toString() ?? senderId) : senderId;
    debugPrint(
        '📱 Foreground message sender id: $senderId, chat: $chatId, group: $isGroup');

    // ── Persist to local DB (socket may be disconnected or slow) ──
    final messageId = message.data['messageId'] ?? '';
    final timestampMs = int.tryParse(message.data['timestamp'] ?? '') ??
        DateTime.now().millisecondsSinceEpoch;
    final encryptedContent = message.data['originalMessage'] ?? '';
    pipelineLog('push_received',
        messageId: messageId,
        reason: isGroup ? 'group' : 'dm',
        extra: {'hasContent': encryptedContent.isNotEmpty});

    if (messageId.isNotEmpty &&
        senderId.isNotEmpty &&
        encryptedContent.isNotEmpty) {
      // Check if message already exists to prevent duplicate processing
      if (_storageService.messageExists(messageId)) {
        debugPrint(
          '💾 Foreground: message $messageId already exists, skipping',
        );
        return;
      }

      // Check if message was already processed by background handler
      try {
        final prefs = await SharedPreferences.getInstance();
        final processedKey = 'processed_msg_$messageId';
        if (prefs.getBool(processedKey) ?? false) {
          debugPrint(
            '💾 Foreground: message $messageId already processed by background, skipping',
          );
          // Clean up the processed flag after successful deduplication
          await prefs.remove(processedKey);
          return;
        }
      } catch (e) {
        debugPrint('⚠️ Foreground: Error checking processed messages: $e');
      }

      // Check bidirectional block status before processing message (1-on-1 only)
      if (!isGroup) {
        try {
          final blockService = Get.find<BlockService>();

          // Check if messaging is allowed in both directions
          if (!blockService.isMessagingAllowed(senderId)) {
            if (blockService.isUserBlocked(senderId)) {
              debugPrint(
                  '🚫 FCM message from user I blocked $senderId ignored');
            } else if (blockService.hasUserBlockedMe(senderId)) {
              debugPrint(
                '🚫 FCM message from user who blocked me $senderId ignored',
              );
            } else {
              debugPrint('🚫 FCM message from $senderId ignored (blocking)');
            }
            return;
          }
        } catch (e) {
          debugPrint('⚠️ Could not check block status for FCM message: $e');
          // Continue processing if block service is not available
        }
      }

      if (!_storageService.messageExists(messageId)) {
        String contentToStore;
        MessageType msgType = MessageType.text;

        // Always try to decrypt encrypted content first to detect image messages
        if (encryptedContent.isNotEmpty) {
          try {
            debugPrint(
              '📱 Foreground: Attempting to decrypt encrypted content...',
            );
            final env = await SocketService.decryptIncomingEnvelope(
              claimedSenderId: senderId,
              payload: encryptedContent,
            );
            contentToStore = env?.text ?? 'New message';
            debugPrint(
              '📱 Foreground: Decryption successful, content length: ${contentToStore.length}',
            );

            // Detect media/file messages only after successful decryption
            // Check for exact MEDIA: or IMAGE: prefix at the start
            if (contentToStore.startsWith('FILE:')) {
              msgType = MessageType.file;
              debugPrint('📱 Foreground: Detected as file message');
            } else if (contentToStore.startsWith('AUDIO:')) {
              msgType = MessageType.audio;
              debugPrint('📱 Foreground: Detected as audio message');
            } else if (contentToStore.startsWith('IMAGE:') ||
                contentToStore.startsWith('MEDIA:')) {
              msgType = MessageType.image;
              debugPrint('📱 Foreground: Detected as media message');
            } else {
              // For text messages, we can use notification body if it's more readable.
              // Never for v2 envelopes — their notification body is a generic
              // label that must not overwrite the decrypted content.
              final notificationBody = message.notification?.body;
              if (!encryptedContent.startsWith('v2') &&
                  notificationBody != null &&
                  notificationBody.isNotEmpty) {
                debugPrint(
                  '📱 Foreground: Using notification body as content for text message',
                );
                contentToStore = notificationBody;
              }
            }
          } catch (e) {
            debugPrint('⚠️ Foreground: Decryption failed: $e');
            debugPrint('⚠️ Foreground: Falling back to notification body');
            final notificationBody = message.notification?.body;
            if (notificationBody != null && notificationBody.isNotEmpty) {
              contentToStore = notificationBody;
              msgType = MessageType.text;
            } else {
              contentToStore = 'New message';
              msgType = MessageType.text;
            }
          }
        } else {
          // No encrypted content, fall back to notification body
          final notificationBody = message.notification?.body;
          if (notificationBody != null && notificationBody.isNotEmpty) {
            debugPrint(
              '📱 Foreground: Using notification body as content (no encrypted content)',
            );
            contentToStore = notificationBody;
            msgType = MessageType.text;
          } else {
            contentToStore = 'New message';
            msgType = MessageType.text;
          }
        }

        try {
          await _storageService.saveMessage(
            MessageEntity(
              id: messageId,
              chatId: chatId,
              senderId: senderId,
              receiverId: isGroup ? chatId : '',
              content: contentToStore, // Original MEDIA:token preserved
              timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMs),
              status: MessageStatus.delivered,
              isMe: false,
              type: msgType, // Correct type for media messages
              fileName: message.data['fileName']?.toString(),
              fileSize:
                  int.tryParse(message.data['fileSize']?.toString() ?? ''),
              isViewOnce: message.data['isViewOnce']?.toString() == 'true',
              isForwarded:
                  message.data['forwarded']?.toString() == 'true',
            ),
          );
          debugPrint(
            '💾 Foreground: saved message $messageId to local DB (type: $msgType)',
          );
          pipelineLog('db_persisted',
              messageId: messageId, reason: 'fcm_foreground');

          // Update chat entity's unreadCount
          try {
            final chat = _storageService.getChat(chatId);
            if (chat != null) {
              final currentUnreadCount = chat.unreadCount;
              final updatedChat = chat.copyWith(
                lastMessage: msgType == MessageType.image
                    ? '📷 Photo'
                    : msgType == MessageType.file
                        ? '� Document'
                        : contentToStore,
                lastMessageTime:
                    DateTime.fromMillisecondsSinceEpoch(timestampMs),
                unreadCount: currentUnreadCount + 1,
              );
              await _storageService.saveChat(updatedChat);
              debugPrint(
                '💾 Foreground: updated unreadCount for chat $chatId: $currentUnreadCount -> ${currentUnreadCount + 1}',
              );
            } else if (!isGroup) {
              // Create new chat entity only for 1-on-1 if it doesn't exist.
              // Group metadata must come from server; skip creation here.
              final newChat = ChatEntity(
                id: chatId,
                userName: senderId, // Will be updated when user opens chat
                lastMessage:
                    msgType == MessageType.image ? '📷 Photo' : contentToStore,
                lastMessageTime: DateTime.fromMillisecondsSinceEpoch(
                  timestampMs,
                ),
                unreadCount: 1,
              );
              await _storageService.saveChat(newChat);
              debugPrint(
                '💾 Foreground: created new chat entity for $chatId with unreadCount: 1',
              );
            }

            // Recalculate badge count from local storage
            try {
              final allChats = _storageService.getAllChats();
              final totalUnread = allChats.fold<int>(
                0,
                (sum, chat) => sum + chat.unreadCount,
              );
              final badgeService = Get.find<BadgeService>();
              await badgeService.setTotalUnreadCount(totalUnread);
              debugPrint('🔔 Foreground: badge recalculated: $totalUnread');
            } catch (e) {
              debugPrint('⚠️ Foreground: Error recalculating badge: $e');
            }
          } catch (e) {
            debugPrint(
              '⚠️ Foreground: Error updating unreadCount for chat $chatId: $e',
            );
          }
        } catch (e) {
          debugPrint('💾 Foreground: error saving message to local DB: $e');
        }
      } else {
        debugPrint(
          '💾 Foreground: message $messageId already in DB, skipping save',
        );
      }
    }

    // ── Show notification for foreground messages ──
    // Only show notification if user is not currently in this chat
    // On iOS, also suppress if app is in foreground (like WhatsApp behavior)
    bool shouldSuppressNotification = false;
    String suppressReason = '';

    if (senderId.isNotEmpty && activeChatId == senderId) {
      shouldSuppressNotification = true;
      suppressReason = 'user is in chat with: $senderId';
    } else if (await isChatIdMuted(chatId)) {
      shouldSuppressNotification = true;
      suppressReason = 'chat is muted: $chatId';
    } else if (Platform.isIOS && AppLifecycleService.instance.isInForeground) {
      shouldSuppressNotification = true;
      suppressReason = 'app is in foreground on iOS';
    }

    if (!shouldSuppressNotification && senderId.isNotEmpty) {
      try {
        var title = message.notification?.title ?? 'New Message';
        var body =
            message.notification?.body ?? 'You have a new encrypted message';

        // Locked chats never leak the sender name or preview text in the
        // notification banner — the chat content stays behind the auth gate.
        // "Hide message content in notifications" gets the same treatment —
        // the server already genericizes the body, but this covers pushes
        // sent before the pref synced.
        try {
          if (Get.isRegistered<LocalStorageService>()) {
            final storage = Get.find<LocalStorageService>();
            final lockedChat = storage
                .getChat(isGroup ? chatId : senderId);
            if (lockedChat?.isLocked == true ||
                storage.hideNotificationPreview) {
              title = 'Vant Chat';
              body = 'You have a new encrypted message';
            }
          }
        } catch (e) {
          debugPrint('⚠️ Notification privacy check failed: $e');
        }

        // If title is a raw device ID (no username found), format it as friendly name
        if (title == senderId && senderId.length > 5) {
          title = '@user_${senderId.substring(senderId.length - 5)}';
        }

        await showTestNotification(title, body, senderId);
        debugPrint('📱 Foreground notification shown for sender: $senderId');
      } catch (e) {
        debugPrint('❌ Error showing foreground notification: $e');
      }
    } else if (shouldSuppressNotification) {
      debugPrint('📱 Skipping notification - $suppressReason');
    }
  }

  /// Handle notification tap from Firebase (background/terminated state)
  Future<void> _handleNotificationTap(RemoteMessage message) async {
    debugPrint('📱 Notification tapped: ${message.data}');

    final senderId =
        message.data['senderDeviceId'] ?? message.data['sender'] ?? '';
    if (senderId.isEmpty) return;

    // Notification-block pushes (connection_accepted, calls) bypass the
    // message handlers entirely — the tap is the FIRST place the payload
    // name can be consumed. Resolve payload -> saved contact -> server
    // profile -> friendly, never trusting a stale ChatEntity placeholder.
    final payloadName = (message.data['acceptorName'] ??
            message.data['responderName'] ??
            message.data['senderName'] ??
            message.data['userName'] ??
            message.data['callerName'] ??
            '')
        .toString();

    final resolvedName = await CallerNameResolver.resolve(
      senderId,
      payloadName: payloadName,
      savedNameLookup: (id) => _storageService.getDisplayName(id),
    );

    // Persist the real name so the ChatEntity/chat list upgrade now —
    // the pending chat saved @user_xxxx at request time and nothing else
    // overwrote it while the app was backgrounded.
    if (!CallerNameResolver.isPlaceholder(resolvedName, senderId)) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('chat_name_$senderId', resolvedName);
        final chat = _storageService.getChat(senderId);
        if (chat != null &&
            CallerNameResolver.isPlaceholder(chat.userName, senderId)) {
          await _storageService.saveChat(chat.copyWith(userName: resolvedName));
        }
      } catch (e) {
        debugPrint('⚠️ Tap-name persist failed: $e');
      }
    }

    final avatarUrl = Get.isRegistered<UserProfileCache>()
        ? Get.find<UserProfileCache>().avatarFor(senderId)
        : '';

    Get.toNamed(
      AppRoutes.chat,
      arguments: {
        'chatId': senderId,
        'userName': resolvedName,
        'avatarUrl': avatarUrl,
        'recipientDeviceId': senderId,
      },
    );
    debugPrint('📱 Navigating to chat with: $resolvedName');
  }

  /// Setup token refresh listener
  void _setupTokenRefreshListener() {
    _messaging.onTokenRefresh.listen((token) {
      debugPrint('🔄 FCM token refreshed: $token');
      _fcmToken = token;

      // Register new token with socket if available
      if (_socketService != null) {
        _socketService!.registerFCMToken(token).then((_) {
          debugPrint('✅ New FCM token registered with socket');
        }).catchError((e) {
          debugPrint('❌ Error registering token with socket: $e');
        });
      }
    });
  }

  /// Debug method to check FCM token status
  void debugTokenStatus() {
    debugPrint('🔍 FCM Token Status Debug:');
    debugPrint('   - Token exists: ${_fcmToken != null}');
    debugPrint('   - Token empty: ${_fcmToken?.isEmpty ?? true}');
    debugPrint('   - Token length: ${_fcmToken?.length ?? 0}');
    debugPrint(
      '   - Token preview: ${_fcmToken?.substring(0, math.min(20, _fcmToken?.length ?? 0))}...',
    );
    debugPrint('   - Socket available: ${_socketService != null}');
    debugPrint(
      '   - Socket connected: ${_socketService?.isConnected.value ?? false}',
    );
  }

  /// Cancel the notification shown for a specific sender (called when chat is opened)
  Future<void> cancelNotificationForSender(String senderId) async {
    if (senderId.isEmpty) return;
    final notificationId = senderId.hashCode.abs() % 100000;
    await _notifications.cancel(notificationId);
    debugPrint(
      '🔕 Notification cancelled for sender: $senderId (id: $notificationId)',
    );
  }

  /// Register token if socket service becomes available
  Future<void> registerTokenIfAvailable() async {
    try {
      _socketService ??= Get.find<SocketService>();
      if (_fcmToken != null && _fcmToken!.isNotEmpty) {
        debugPrint(
          '📱 Registering FCM token: ${_fcmToken!.substring(0, 20)}...',
        );
        await _socketService!.registerFCMToken(_fcmToken!);
        debugPrint('✅ FCM token registered with socket service');
      } else {
        debugPrint('⚠️ FCM token is null or empty, cannot register');
      }
    } catch (e) {
      debugPrint('⚠️ Error registering FCM token: $e');
    }
  }

  /// Show local notification (for testing purposes and iOS fallback)
  Future<void> showTestNotification(
    String title,
    String body,
    String senderId,
  ) async {
    try {
      debugPrint('🔔 DEBUG: showTestNotification called');
      debugPrint('🔔 DEBUG: title: $title, body: $body, senderId: $senderId');

      final payload = jsonEncode({'senderId': senderId});
      debugPrint('🔔 DEBUG: payload created: $payload');

      final notificationId = DateTime.now().millisecondsSinceEpoch.remainder(
            100000,
          );
      debugPrint('🔔 DEBUG: notificationId: $notificationId');

      // Get current badge count for notification
      int badgeCount = 0;
      try {
        final badgeService = Get.find<BadgeService>();
        badgeCount = await badgeService.getTotalUnreadCount();
      } catch (e) {
        debugPrint('⚠️ Could not get badge count for notification: $e');
      }

      await _notifications.show(
        notificationId,
        title,
        body,
        getNotificationDetails(badgeCount),
        payload: payload,
      );

      debugPrint('📢 Local notification shown successfully: $title -> $body');
    } catch (e) {
      debugPrint('❌ Error showing notification: $e');
      debugPrint('❌ Stack trace: ${StackTrace.current}');
    }
  }

  /// Store acknowledgment request for later processing (static version)
  /// [groupId] is optional; when provided, a group message acknowledgment is sent.
  static void _storeAcknowledgmentRequestStatic(
    String messageId,
    String senderId, {
    String? groupId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      // Get existing acknowledgments
      final acknowledgments =
          prefs.getStringList('pending_acknowledgments') ?? [];

      // Add new acknowledgment; format: messageId:senderId:groupId (groupId empty for 1-on-1)
      acknowledgments.add('$messageId:$senderId:${groupId ?? ''}');

      // Save back
      await prefs.setStringList('pending_acknowledgments', acknowledgments);

      debugPrint(
        '💾 Stored acknowledgment request (static) for $messageId from $senderId${groupId != null ? ' group $groupId' : ''}',
      );
    } catch (e) {
      debugPrint('⚠️ Error storing acknowledgment request (static): $e');
    }
  }

  /// Send all pending delivery acknowledgments when socket connects
  static Future<void> sendPendingAcknowledgments() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final acknowledgments =
          prefs.getStringList('pending_acknowledgments') ?? [];

      if (acknowledgments.isEmpty) {
        debugPrint('📤 No pending acknowledgments to send');
        return;
      }

      debugPrint(
        '📤 Sending ${acknowledgments.length} pending acknowledgments',
      );

      // Get socket service
      if (!Get.isRegistered<SocketService>()) {
        debugPrint(
          '⚠️ SocketService not registered, cannot send acknowledgments',
        );
        return;
      }

      final socketService = Get.find<SocketService>();

      if (!socketService.isConnected.value) {
        debugPrint('⚠️ Socket not connected, keeping acknowledgments pending');
        return;
      }

      // Send acknowledgments
      final sentAcknowledgments = <String>[];
      for (final acknowledgment in acknowledgments) {
        try {
          final parts = acknowledgment.split(':');
          if (parts.length >= 2) {
            final messageId = parts[0];
            final groupId = parts.length > 2 ? parts[2] : '';
            if (groupId.isNotEmpty) {
              socketService.sendGroupMessageAck(
                messageId: messageId,
                groupId: groupId,
              );
            } else {
              socketService.sendMessageAck(messageId);
            }
            sentAcknowledgments.add(acknowledgment);

            debugPrint('✅ Sent delivery acknowledgment for $messageId');
          }
        } catch (e) {
          debugPrint('⚠️ Error sending acknowledgment for $acknowledgment: $e');
        }
      }

      // Remove sent acknowledgments from pending list
      final remainingAcknowledgments = acknowledgments
          .where((ack) => !sentAcknowledgments.contains(ack))
          .toList();

      await prefs.setStringList(
        'pending_acknowledgments',
        remainingAcknowledgments,
      );

      debugPrint(
        '📤 Sent ${sentAcknowledgments.length} acknowledgments, ${remainingAcknowledgments.length} remaining',
      );
    } catch (e) {
      debugPrint('⚠️ Error sending pending acknowledgments: $e');
    }
  }
}
