import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:pear_messaging/app.dart';
import 'package:pear_messaging/core/services/image_cache_service.dart';
import 'package:pear_messaging/config/flavor_config.dart';
import 'package:pear_messaging/firebase_options.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:pear_messaging/storage/models/message_entity.dart';
import 'package:audio_session/audio_session.dart';
import 'core/services/fcm_service.dart';
import 'core/services/url_preview_service.dart';
import 'core/services/local_storage_service.dart';
import 'core/services/socket_service.dart';
import 'core/services/local_auth_service.dart';
import 'core/services/block_service.dart';
import 'core/services/connection_request_service.dart';
import 'core/services/username_sync_service.dart';
import 'core/services/invitation_storage_service.dart';
import 'core/services/deep_link_service.dart';
import 'core/services/app_update_service.dart';
import 'core/services/review_service.dart';
import 'core/services/region_service.dart';
import 'core/services/membership_service.dart';
import 'core/services/notification_service.dart';

import 'core/services/stripe_subscription_service.dart';
import 'core/services/license_service.dart';
import 'core/services/report_service.dart';
import 'core/services/api_service.dart';
import 'core/services/app_lifecycle_service.dart';
import 'core/services/badge_service.dart';
import 'core/services/secure_key_service.dart';
import 'core/services/secure_encryption_service.dart';
import 'core/services/secure_image_storage_service.dart';
import 'core/services/chat_media_service.dart';
import 'core/services/call_history_service.dart';
import 'core/services/webrtc_call_service.dart';
import 'core/services/call_foreground_service.dart';
import 'core/services/callkit_service.dart';
import 'core/services/identity_service.dart';
import 'core/services/message_crypto_service.dart';
import 'core/services/group_crypto_service.dart';
import 'core/services/message_outbox_service.dart';
import 'core/services/identity_announcement_service.dart';
import 'core/services/identity_verification_service.dart';
import 'core/services/feature_flag_service.dart';
import 'core/services/user_profile_cache.dart';
import 'core/services/profile_avatar_service.dart';
import 'core/utils/device_utils.dart';
import 'features/call/call_controller.dart';

void main() async {
  // Release builds must never emit logcat/console output — decrypted
  // messages, keys, tokens and device ids are logged all over the app via
  // debugPrint. Neutering the global function disables every call site.
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {};
  }

  debugPrint('🚀 main() called - app starting fresh');

  // Initialize flavor config for prod
  FlavorConfig(
    flavor: Flavor.prod,
    appName: 'Vant Chat',
    apiBaseUrl: 'https://vant.chat',
    showDebugBanner: false
  );

  WidgetsFlutterBinding.ensureInitialized();

  // 2. Set the system overlay style globally
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent, // Makes status bar blend in
      statusBarIconBrightness:
          Brightness.dark, // Forces icons (battery/time) to be DARK
      statusBarBrightness:
          Brightness.light, // Required for iOS to show DARK icons
    ),
  );

  // iOS-specific status bar configuration
  if (Platform.isIOS) {
    // Force dark status bar content on iOS
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  }

  // Initialize Hive - CRITICAL for local storage
  await Hive.initFlutter();

  // Register FCM background handler BEFORE Firebase.initializeApp and before
  // other services. This is required for the handler to be available when the
  // app is killed and an FCM message arrives.
  FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

  // Initialize only critical services before app launch
  await initializeCriticalServices();

  // Check if this is a returning user (terms already accepted)
  final termsAccepted = await checkTermsAccepted();

  // Request notification permission directly on app launch (Android 13+ requirement)
  // This shows the system permission popup immediately
  await requestNotificationPermission();

  runApp(PearMessagingApp(skipSplash: termsAccepted));

  // Initialize all non-critical services in background after app starts
  initializeNonCriticalServices();
}

/// Initialize only critical services needed for app to function
Future<void> initializeCriticalServices() async {
  final storageService = await Get.putAsync(() => LocalStorageService().init());
  var deviceId = storageService.deviceId ?? '';
  if (!DeviceUtils.isValidDeviceId(deviceId)) {
    // Self-repair: legacy writers (truncated UUIDs, Android build
    // fingerprints) persisted IDs the server now rejects at register.
    // Mint a server-valid epoch-ms ID — the socket register + FCM upload
    // below pick up the repaired value automatically.
    if (deviceId.isNotEmpty) {
      debugPrint('🔧 Stored deviceId invalid ($deviceId) — self-repairing');
    }
    deviceId = DeviceUtils.generateNewDeviceId();
    await storageService.setDeviceId(deviceId);
  }

  // IdentityService must initialize BEFORE SocketService so the identity
  // bundle is available for the register payload on first connect.
  try {
    await Get.putAsync(() => IdentityService().init());
    debugPrint('✅ IdentityService initialized');
  } catch (e) {
    debugPrint('❌ IdentityService initialization failed: $e');
    debugPrint('⚠️ App will continue without identity keys (legacy mode)');
    Get.put(IdentityService());
  }

  // Orphaned identity: this install has a deviceId but its private keys are
  // gone (secure-storage reads succeeded and returned nothing). Only the
  // confirmed-missing state auto-recovers — 'unreadable' never mints an ID.
  final identityService = Get.find<IdentityService>();
  if (identityService.requiresNewDeviceId.value &&
      identityService.storageState.value == IdentityStorageState.missing) {
    deviceId = await _recoverWithNewDeviceId(storageService, identityService);
  }

  // Register the flag service before the first UI build. The fetch itself
  // still runs in non-critical startup, but the reactive OFF state lets
  // screens subscribe and update as soon as remote values arrive.
  Get.put(FeatureFlagService(), permanent: true);

  // Ratcheted/sealed message crypto — depends on IdentityService +
  // LocalStorageService, used by SocketService send/intake paths.
  Get.put(MessageCryptoService());
  Get.put(GroupCryptoService());
  Get.put(MessageOutboxService());

  final earlySocketService = Get.put(SocketService());
  earlySocketService.init(deviceId);

  // Identity recovery is gated: only the two conflict-class reasons may
  // trigger it, only once per session, and only after the user confirms.
  // Missing/expired challenge, rate limits, bad signatures and server
  // outages must NEVER mint a new device ID.
  var recoveryPromptShown = false;
  void requestIdentityRecovery(String? reason) {
    if (!IdentityService.shouldTriggerIdentityRecovery(reason)) {
      debugPrint('⚠️ Registration rejected (no recovery): $reason');
      return;
    }
    if (recoveryPromptShown) {
      debugPrint('⚠️ Identity recovery already offered this session');
      return;
    }
    recoveryPromptShown = true;
    _showIdentityConflictDialog(() async {
      final newId =
          await _recoverWithNewDeviceId(storageService, identityService);
      await earlySocketService.switchDeviceId(newId);
    });
  }

  earlySocketService.onIdentityConflict = (data) =>
      requestIdentityRecovery('identity_conflict');
  earlySocketService.onRegisterRejected = (data) =>
      requestIdentityRecovery(data['reason'] as String?);
  earlySocketService.onDeviceIdInvalid = (_) =>
      _repairInvalidDeviceId(storageService, earlySocketService);

  // Unreadable secure storage is an error state, never an auto-recovery
  // trigger. Surface it once the UI is up.
  if (identityService.storageState.value == IdentityStorageState.unreadable) {
    Future.delayed(const Duration(seconds: 2),
        () => _showIdentityStorageError(identityService));
  }

  // Undecryptable pin store (key lost / backup restore without the key):
  // every contact looks unpinned, which would let the next announcement
  // win silently. Surface a visible notice instead.
  if (storageService.pinStoreCorrupted.value) {
    Future.delayed(const Duration(seconds: 3),
        () => _showPinStoreCorruptedDialog(storageService));
  }
  await Get.putAsync(() => CallHistoryService().init());
  Get.put(CallController());

  // Initialize secure key service FIRST - Required for encryption
  // Wrapped in try-catch to prevent crash if secure storage fails
  try {
    await Get.putAsync(() => SecureKeyService().init());
    debugPrint('✅ SecureKeyService initialized');
  } catch (e) {
    debugPrint('❌ SecureKeyService initialization failed: $e');
    debugPrint('⚠️ App will continue without secure encryption');
    // Create a dummy service to prevent crashes when other services try to find it
    Get.put(SecureKeyService());
  }

  // Initialize secure encryption service
  try {
    await Get.putAsync(() => SecureEncryptionService().init());
    debugPrint('✅ SecureEncryptionService initialized');
  } catch (e) {
    debugPrint('❌ SecureEncryptionService initialization failed: $e');
    debugPrint('⚠️ App will continue without encryption');
    // Create a dummy service to prevent crashes
    Get.put(SecureEncryptionService());
  }

  // Initialize secure image storage service
  try {
    await Get.putAsync(() => SecureImageStorageService().init());
    debugPrint('✅ SecureImageStorageService initialized');
  } catch (e) {
    debugPrint('❌ SecureImageStorageService initialization failed: $e');
    debugPrint('⚠️ App will continue without secure image storage');
    // Create a dummy service to prevent crashes
    Get.put(SecureImageStorageService());
  }

  // Initialize chat media service
  try {
    await Get.putAsync(() => ChatMediaService().init());
    debugPrint('✅ ChatMediaService initialized');
  } catch (e) {
    debugPrint('❌ ChatMediaService initialization failed: $e');
    debugPrint('⚠️ App will continue without chat media service');
    // Create a dummy service to prevent crashes
    Get.put(ChatMediaService());
  }

  // Initialize storage service - CRITICAL for app data
  // This MUST succeed for the app to function
  try {
    debugPrint('✅ LocalStorageService initialized');
  } catch (e) {
    debugPrint('❌ CRITICAL: LocalStorageService initialization failed: $e');
    debugPrint('❌ App cannot function without local storage');
    rethrow; // This is critical - let the app crash with a clear error
  }

  // Initialize ApiService - all HTTP calls go through this
  try {
    await Get.putAsync(() => ApiService().init());
    debugPrint('✅ ApiService initialized');
  } catch (e) {
    debugPrint('❌ ApiService initialization failed: $e');
    debugPrint('⚠️ App will continue but network features may not work');
    // Create a dummy service to prevent crashes
    Get.put(ApiService());
  }

  // Initialize socket service FIRST - BlockService depends on it
  // Don't wait for socket initialization - let it connect in background
  try {
    debugPrint('✅ SocketService initialized');
  } catch (e) {
    debugPrint('❌ SocketService initialization failed: $e');
    debugPrint('⚠️ App will continue but real-time features may not work');
  }

  // Initialize basic services that depend on SocketService
  Get.put(LocalAuthService());
  Get.put(BlockService()); // Now this can find SocketService
  Get.put(ConnectionRequestService());
  Get.put(
    AppLifecycleService(),
  ); // Track app lifecycle for notification suppression

  try {
    Get.put(await Get.putAsync(() => UsernameSyncService().init()));
    debugPrint('✅ UsernameSyncService initialized');
  } catch (e) {
    debugPrint('❌ UsernameSyncService initialization failed: $e');
    debugPrint('⚠️ App will continue without username sync');
    Get.put(UsernameSyncService());
  }

  // Profile avatar cache + picker/upload service — needs storage, ApiService
  // and SocketService so profile_updated events land in the reactive map.
  try {
    await Get.putAsync(() => UserProfileCache().init());
    Get.put(ProfileAvatarService());
    debugPrint('✅ UserProfileCache + ProfileAvatarService initialized');
  } catch (e) {
    debugPrint('❌ Profile services init failed: $e');
  }

  // Initialize call history service - must be ready before UI renders
  try {
    await Get.find<CallHistoryService>().init();
    debugPrint('✅ CallHistoryService initialized');
  } catch (e) {
    debugPrint('❌ CallHistoryService initialization failed: $e');
    debugPrint('⚠️ App will continue without call history');
    Get.put(CallHistoryService());
  }

  // Initialize CallController for handling incoming calls when app launches from background
  debugPrint('✅ CallController initialized');
}

/// Self-repair for a stored deviceId the server rejects on format grounds
/// (legacy truncated-UUID / build-fingerprint IDs). Mints a fresh epoch-ms
/// ID, persists it, and re-registers the socket — which also re-uploads the
/// FCM token. No identity-key conflict exists here, so no confirm gate;
/// the snackbar keeps it visible rather than a silent loop.
Future<void> _repairInvalidDeviceId(
  LocalStorageService storageService,
  SocketService socketService,
) async {
  if (_deviceIdRepairInFlight) return;
  _deviceIdRepairInFlight = true;
  try {
    final newId = DeviceUtils.generateNewDeviceId();
    await storageService.setDeviceId(newId);
    await socketService.switchDeviceId(newId);
    debugPrint('🔧 device_id_invalid: repaired and re-registered');
    Get.snackbar(
      'Device identity reset',
      'Your device ID was reset because the stored ID was invalid. '
          'You are reachable again.',
      snackPosition: SnackPosition.TOP,
      duration: const Duration(seconds: 5),
    );
  } finally {
    _deviceIdRepairInFlight = false;
  }
}

bool _deviceIdRepairInFlight = false;

/// Mint a fresh deviceId + identity keypair after an identity conflict or
/// confirmed-orphan state. Returns the new deviceId. Existing chats are
/// keyed by PEER deviceIds, so changing our own ID does not lose them —
/// but our contacts WILL see us as a new device (surfaced in the dialog).
Future<String> _recoverWithNewDeviceId(
  LocalStorageService storageService,
  IdentityService identityService,
) async {
  final newDeviceId = DeviceUtils.generateNewDeviceId();
  await storageService.setDeviceId(newDeviceId);
  await identityService.regenerateIdentity();
  debugPrint('🆕 Identity recovery complete — new device ID registered');
  return newDeviceId;
}

/// Confirmation gate for new-ID recovery — never auto-mint a device ID.
void _showIdentityConflictDialog(Future<void> Function() onConfirm) {
  Get.dialog(
    AlertDialog(
      title: const Text('Security verification needed'),
      content: const Text(
        'Your device ID is linked to a different security key on the '
        'server. This can happen after a reinstall or a security event.\n\n'
        'To keep your account secure, Vant can create a new identity for '
        'this device. Your chats stay on this phone, but your contacts '
        'will see you as a new device and may need to re-add you.',
      ),
      actions: [
        TextButton(
          onPressed: () => Get.back(),
          child: const Text('Not now'),
        ),
        TextButton(
          onPressed: () {
            Get.back();
            onConfirm();
          },
          child: const Text('Create new identity'),
        ),
      ],
    ),
    barrierDismissible: false,
  );
}

/// Secure storage present but unreadable — an error state, never a signal
/// to mint a new ID. The user gets a retry and an explicit reset path;
/// reset re-provisions keys under the SAME deviceId (the server binding
/// decides whether that ID is still ours — a conflict then goes through
/// the confirmed new-ID flow).
void _showIdentityStorageError(IdentityService identityService) {
  Get.dialog(
    AlertDialog(
      title: const Text('Secure storage error'),
      content: const Text(
        'Vant could not read this device\'s security keys. Your identity '
        'is unchanged — this can happen after a restore or system update.\n\n'
        'Try again first. Resetting PERMANENTLY replaces this device\'s '
        'identity keys — your contacts will see a new security key for you '
        'and verification codes will change.',
      ),
      actions: [
        TextButton(
          onPressed: () => Get.back(),
          child: const Text('Not now'),
        ),
        TextButton(
          onPressed: () async {
            Get.back();
            // Re-run the read — transient keystore errors often clear.
            await identityService.init();
            if (identityService.storageState.value ==
                IdentityStorageState.unreadable) {
              _showIdentityStorageError(identityService);
            }
          },
          child: const Text('Retry'),
        ),
        TextButton(
          onPressed: () async {
            Get.back();
            await identityService.regenerateIdentity();
            if (Get.isRegistered<SocketService>()) {
              await Get.find<SocketService>().forceReconnect();
            }
          },
          child: const Text('Reset identity keys'),
        ),
      ],
    ),
    barrierDismissible: false,
  );
}

/// Pin store exists but can't be decrypted — explicit user choice to reset.
/// After reset, all contacts return to unverified/TOFU: previously verified
/// contacts must be re-verified (the reset wipes their pins too).
void _showPinStoreCorruptedDialog(LocalStorageService storageService) {
  Get.dialog(
    AlertDialog(
      title: const Text('Verification data unreadable'),
      content: const Text(
        'Your saved contact security keys can\'t be read on this device — '
        'this can happen after restoring from a backup.\n\n'
        'If you reset verification data, every contact becomes unverified '
        'again and you should compare safety codes again for important '
        'chats.',
      ),
      actions: [
        TextButton(
          onPressed: () => Get.back(),
          child: const Text('Later'),
        ),
        TextButton(
          onPressed: () async {
            Get.back();
            await storageService.resetPeerIdentityStore();
          },
          child: const Text('Reset verification data'),
        ),
      ],
    ),
    barrierDismissible: false,
  );
}

/// Initialize non-critical services in background after app launches
void initializeNonCriticalServices() async {
  try {
    // Configure the global audio session so voice messages play through the
    // main speaker and mix correctly with other apps / calls.
    if (!Platform.isIOS) {
      final session = await AudioSession.instance;
      await session.configure(
        const AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playback,
          avAudioSessionCategoryOptions:
              AVAudioSessionCategoryOptions.defaultToSpeaker,
          avAudioSessionMode: AVAudioSessionMode.defaultMode,
          androidAudioAttributes: AndroidAudioAttributes(
            contentType: AndroidAudioContentType.speech,
            flags: AndroidAudioFlags.none,
            usage: AndroidAudioUsage.media,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gainTransientMayDuck,
          androidWillPauseWhenDucked: true,
        ),
      );
      debugPrint('🔊 Audio session configured');
    }
  } catch (e) {
    debugPrint('⚠️ Audio session configuration failed: $e');
  }

  try {
    // Initialize Firebase FIRST - FCM depends on it!
    await _initializeFirebase();
    debugPrint('✅ Firebase initialized');
  } catch (e) {
    debugPrint('❌ Firebase initialization failed: $e');
    debugPrint('⚠️ App will continue without Firebase');
  }

  try {
    // Initialize Firebase Analytics in background
    _initializeFirebaseAnalytics();
  } catch (e) {
    debugPrint('❌ Firebase Analytics initialization failed: $e');
  }

  try {
    // Set preferred orientations in background
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  } catch (e) {
    debugPrint('❌ Failed to set preferred orientations: $e');
  }

  try {
    // IMPORTANT: Initialize InvitationStorageService FIRST before DeepLinkService
    // DeepLinkService depends on InvitationStorageService to store deep link data
    // for deferred deep linking (when user installs app from Play Store after clicking link)
    await Get.putAsync(() => InvitationStorageService().init());
    debugPrint('✅ InvitationStorageService initialized');
  } catch (e) {
    debugPrint('❌ InvitationStorageService initialization failed: $e');
    debugPrint('⚠️ App will continue without invitation storage');
    Get.put(InvitationStorageService());
  }

  // Initialize CallKit native UI event listeners BEFORE FCM so any incoming call
  // shown by FCM can have its accept/decline/end events handled immediately.
  try {
    await CallKitService().initialize();
    debugPrint('✅ CallKitService initialized');
  } catch (e) {
    debugPrint('❌ CallKitService initialization failed: $e');
    debugPrint('⚠️ App will continue without native CallKit events');
  }

  // Run remaining non-critical initializations in parallel for speed
  // Each wrapped in try-catch to prevent one failure from blocking others
  final futures = <Future>[];

  // Identity announcement — spreads our identity bundle to existing contacts
  // (TOFU propagation). Safe to run in background; retries while offline.
  futures.add(Future(() {
    try {
      Get.put(IdentityAnnouncementService());
    } catch (e) {
      debugPrint('❌ IdentityAnnouncementService init failed: $e');
    }
  }));

  // Feature flags — Remote Config, all new capabilities default OFF.
  futures.add(Future(() async {
    try {
      final flags = Get.isRegistered<FeatureFlagService>()
          ? Get.find<FeatureFlagService>()
          : Get.put(FeatureFlagService(), permanent: true);
      await flags.init();
    } catch (e) {
      debugPrint('❌ FeatureFlagService init failed: $e');
      if (!Get.isRegistered<FeatureFlagService>()) {
        Get.put(FeatureFlagService(), permanent: true); // defaults stay off
      }
    }
  }));

  // Verification service — QR/safety-code key verification. The service
  // itself is passive (listens for verify_echo only); UI is flag-gated.
  futures.add(Future(() {
    try {
      Get.put(IdentityVerificationService());
    } catch (e) {
      debugPrint('❌ IdentityVerificationService init failed: $e');
    }
  }));

  // FCM for push notifications - now Firebase is ready
  futures.add(
    Get.putAsync(() => FCMService().init()).catchError((e) {
      debugPrint('❌ FCMService initialization failed: $e');
      debugPrint('⚠️ App will continue without push notifications');
      return Get.put(FCMService());
    }),
  );

  // Image cache - not critical for launch
  futures.add(
    Get.putAsync(() => ImageCacheService().init()).catchError((e) {
      debugPrint('❌ ImageCacheService initialization failed: $e');
      debugPrint('⚠️ App will continue without image cache');
      return Get.put(ImageCacheService());
    }),
  );

  // Deep linking service - must run AFTER InvitationStorageService is ready.
  // Handles vant.chat universal/app links, the vantchat:// scheme, and the
  // Play Install Referrer for Android deferred attribution.
  futures.add(
    Get.putAsync(() => DeepLinkService().init()).catchError((e) {
      debugPrint('❌ DeepLinkService initialization failed: $e');
      debugPrint('⚠️ App will continue without deep linking');
      return Get.put(DeepLinkService());
    }),
  );

  // App updates - not critical for immediate use
  futures.add(
    Get.putAsync(() => AppUpdateService().init()).catchError((e) {
      debugPrint('❌ AppUpdateService initialization failed: $e');
      debugPrint('⚠️ App will continue without app updates');
      return Get.put(AppUpdateService());
    }),
  );

  // In-app review - not critical for immediate use
  futures.add(
    Get.putAsync(() => ReviewService().init()).catchError((e) {
      debugPrint('❌ ReviewService initialization failed: $e');
      debugPrint('⚠️ App will continue without in-app review');
      return Get.put(ReviewService());
    }),
  );

  // Region detection for pricing
  futures.add(
    Get.putAsync(() => RegionService().init()).catchError((e) {
      debugPrint('❌ RegionService initialization failed: $e');
      debugPrint('⚠️ App will continue without region detection');
      return Get.put(RegionService());
    }),
  );

  // Membership tracking
  futures.add(
    Get.putAsync(() => MembershipService().init()).catchError((e) {
      debugPrint('❌ MembershipService initialization failed: $e');
      debugPrint('⚠️ App will continue without membership tracking');
      return Get.put(MembershipService());
    }),
  );

  // Stripe subscription service (7-day trial)
  futures.add(
    Get.putAsync(() => StripeSubscriptionService().init()).catchError((e) {
      debugPrint('❌ StripeSubscriptionService initialization failed: $e');
      debugPrint('⚠️ App will continue without the Stripe subscription flow');
      return Get.put(StripeSubscriptionService());
    }),
  );

  // License redemption service (.vantlic upload in Profile)
  futures.add(
    Get.putAsync(() => LicenseService().init()).catchError((e) {
      debugPrint('❌ LicenseService initialization failed: $e');
      debugPrint('⚠️ App will continue without license redemption');
      return Get.put(LicenseService());
    }),
  );

  // URL preview service for link previews
  futures.add(
    Get.putAsync(() => UrlPreviewService().init()).catchError((e) {
      debugPrint('❌ UrlPreviewService initialization failed: $e');
      debugPrint('⚠️ App will continue without URL previews');
      return Get.put(UrlPreviewService());
    }),
  );

  try {
    await Future.wait(futures);
    debugPrint('✅ Non-critical async services initialized');
  } catch (e) {
    debugPrint('⚠️ Some non-critical services failed to initialize: $e');
  }

  // Initialize badge service (not async, doesn't need to be in Future.wait)
  try {
    Get.put(BadgeService());
    debugPrint('✅ BadgeService initialized');
  } catch (e) {
    debugPrint('❌ BadgeService initialization failed: $e');
  }

  // Recalculate badge count from local storage on app startup
  // Count actual unread messages based on message status, not chat.unreadCount
  try {
    final storageService = Get.find<LocalStorageService>();
    final allChats = storageService.getAllChats();
    int totalUnread = 0;

    for (final chat in allChats) {
      final messages = await storageService.getChatMessages(chat.id);
      final unreadCount = messages
          .where((msg) => !msg.isMe && msg.status != MessageStatus.read)
          .length;
      totalUnread += unreadCount;

      // Update chat entity's unreadCount to match actual count
      if (chat.unreadCount != unreadCount) {
        final updatedChat = chat.copyWith(unreadCount: unreadCount);
        await storageService.saveChat(updatedChat);
      }
    }

    final badgeService = Get.find<BadgeService>();
    await badgeService.setTotalUnreadCount(totalUnread);
    debugPrint('📊 Badge count recalculated on startup: $totalUnread');
  } catch (e) {
    debugPrint('⚠️ Error recalculating badge on startup: $e');
  }

  // Initialize report service - not async, very fast
  try {
    Get.put(ReportService());
    debugPrint('✅ ReportService initialized');
  } catch (e) {
    debugPrint('❌ ReportService initialization failed: $e');
  }

  // Initialize foreground service channel for Android call persistence
  try {
    if (Platform.isAndroid) {
      await CallForegroundService.initialize();
      debugPrint('✅ CallForegroundService initialized');
    }
  } catch (e) {
    debugPrint('❌ CallForegroundService initialization failed: $e');
  }

  // Initialize notification service for WhatsApp-style call notifications
  try {
    await NotificationService().initialize();
    debugPrint('✅ NotificationService initialized');
  } catch (e) {
    debugPrint('❌ NotificationService initialization failed: $e');
  }

  // Initialize WebRTC call service
  try {
    Get.put(WebRTCCallService());
    await Get.find<WebRTCCallService>().initialize();
    debugPrint('✅ WebRTCCallService initialized');
  } catch (e) {
    debugPrint('❌ WebRTCCallService initialization failed: $e');
    debugPrint('⚠️ App will continue without WebRTC calls');
    Get.put(WebRTCCallService());
  }

  // Initialize CallController to listen for incoming calls
  try {
    Get.put(CallController());
    debugPrint('✅ CallController initialized');
  } catch (e) {
    debugPrint('❌ CallController initialization failed: $e');
  }

  // Check if user accepted a call while app was killed (cold-start resync)
  try {
    await Get.find<CallController>().setPendingAutoAcceptFromStorage();
  } catch (e) {
    debugPrint('❌ Error handling pending accepted call: $e');
  }

  debugPrint('✅ Non-critical services initialized in background');

  // Handle notification tap that arrived while app was terminated
  try {
    await checkPendingNotificationNavigation();
  } catch (e) {
    debugPrint('❌ Error handling pending notification navigation: $e');
  }

  // Check app link handler status after initialization
  try {
    _checkAppLinkHandler();
  } catch (e) {
    debugPrint('❌ Error checking app link handler: $e');
  }
}

/// Initialize Firebase in background (was blocking app launch)
Future<void> _initializeFirebase() async {
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
    debugPrint('✅ Firebase initialized in background');
  } catch (e) {
    if (e.toString().contains('duplicate-app')) {
      debugPrint('⚠️ Firebase already initialized');
    } else {
      debugPrint('❌ Firebase initialization error: $e');
    }
  }
}

/// Initialize Firebase Analytics in background
void _initializeFirebaseAnalytics() async {
  try {
    FirebaseAnalytics analytics = FirebaseAnalytics.instance;
    await analytics.logAppOpen();
    debugPrint('✅ Firebase Analytics initialized in background');
  } catch (e) {
    debugPrint('⚠️ Error initializing Firebase Analytics: $e');
  }
}

/// Check app link handler status (non-blocking)
void _checkAppLinkHandler() async {
  try {
    final deepLinkService = Get.find<DeepLinkService>();
    final isDefault = await deepLinkService.isDefaultLinkHandler();
    if (!isDefault) {
      debugPrint('⚠️ App is not set as default link handler');
    } else {
      debugPrint('✅ App is set as default link handler');
    }
  } catch (e) {
    debugPrint('⚠️ Error checking app link handler: $e');
  }
}

/// Check if terms have been accepted (for fast startup)
Future<bool> checkTermsAccepted() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('terms_accepted') ?? false;
  } catch (e) {
    debugPrint('⚠️ Error checking terms status: $e');
    return false;
  }
}

/// Request notification permission directly (Android 13+ requirement)
/// Shows the system permission popup immediately on app launch
Future<void> requestNotificationPermission() async {
  try {
    if (Platform.isAndroid) {
      // Android 13+ permission handling
      final status = await Permission.notification.status;
      debugPrint('📱 Android notification permission status: $status');

      if (status.isDenied) {
        debugPrint('📱 Requesting Android notification permission...');
        final result = await Permission.notification.request();
        debugPrint('📱 Android notification permission result: $result');
      } else if (status.isPermanentlyDenied) {
        debugPrint(
          '⚠️ Notification permission permanently denied - user must enable in settings',
        );
      } else if (status.isGranted) {
        debugPrint('✅ Notification permission already granted');
      }
    } else if (Platform.isIOS) {
      // iOS notification permission handling
      debugPrint('📱 iOS: Requesting notification permissions via Firebase...');
      // Firebase will handle iOS permissions when FCM is initialized
      // This is handled in FCMService.init() with requestPermission()
    }
  } catch (e) {
    debugPrint('⚠️ Error requesting notification permission: $e');
  }
}

/// Request microphone permission for audio calls
/// Shows the system permission popup immediately on app launch
/// NOTE: On iOS, if permission was previously denied, the system won't show the dialog again
/// The user must manually enable it in Settings
Future<void> requestMicrophonePermission() async {
  try {
    final status = await Permission.microphone.status;
    debugPrint('🎤 Microphone permission status: $status');

    if (status.isGranted) {
      debugPrint('✅ Microphone permission already granted');
      return;
    }

    if (status.isPermanentlyDenied) {
      debugPrint(
        '⚠️ Microphone permission permanently denied - user must enable in Settings',
      );
      // Snackbar is shown by SplashController where Get context is ready
      return;
    }

    // Request permission if not granted (including denied but not permanently)
    debugPrint('🎤 Requesting microphone permission...');
    final result = await Permission.microphone.request();
    debugPrint('🎤 Microphone permission result: $result');
  } catch (e) {
    debugPrint('⚠️ Error requesting microphone permission: $e');
  }
}
