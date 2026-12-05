import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/constants/app_colors.dart';
import '../../core/constants/app_sizes.dart';
import '../../core/crypto/media_crypto.dart';
import '../../core/services/image_cache_service.dart';
import '../../core/services/image_download_service.dart';
import '../../core/services/media_upload_service.dart';
import '../../core/services/local_storage_service.dart';
import '../../core/services/url_preview_service.dart';
import '../../core/utils/time_utils.dart';
import '../../storage/models/message_entity.dart';
import '../call/call_controller.dart';
import 'chat_controller.dart';
import 'chat_message_model.dart';
import '../../core/widgets/report_bottom_sheet.dart';
import 'widgets/quoted_message_bubble.dart';
import 'widgets/audio_message_bubble.dart';

class ChatMessageBubble extends StatefulWidget {
  final ChatMessageModel message;
  final bool isGroup;

  /// True while the chat screen's multi-select mode is active — suppresses
  /// inner taps (media open, swipe-reply) so taps toggle selection, and
  /// keeps long-press on the options sheet for single-message actions.
  final bool selectionMode;

  const ChatMessageBubble({
    super.key,
    required this.message,
    this.isGroup = false,
    this.selectionMode = false,
  });

  @override
  State<ChatMessageBubble> createState() => _ChatMessageBubbleState();
}

class _ChatMessageBubbleState extends State<ChatMessageBubble> {
  final RxBool _isExpanded = false.obs;
  final RxBool _showExpandButton = false.obs;
  final Rx<UrlPreview?> _urlPreview = Rx<UrlPreview?>(null);
  final RxBool _isPreviewLoading = false.obs;

  static const int _maxLines = 7;
  String _lastProcessedContent = '';

  late final UrlPreviewService _urlPreviewService;
  final Rx<Uint8List?> _cachedImageData = Rx<Uint8List?>(null);
  final RxBool _isLoadingImage = false.obs;
  final RxBool _isExpired = false.obs;
  final RxDouble _downloadProgress = 0.0.obs;

  // File preview state
  final RxBool _isDownloadingFile = false.obs;
  final RxDouble _fileDownloadProgress = 0.0.obs;

  // Static in-memory cache shared across all bubble instances
  static final Map<String, Uint8List> _memoryCache = {};

  /// Strict account settings: media from senders we never engaged with is
  /// not auto-downloaded — the bubble renders a tap-to-download tile until
  /// the user explicitly asks for it. Own messages and cached bytes are
  /// exempt (a cache hit never touches the network anyway).
  bool get _strictMediaGated {
    if (widget.message.isMe) return false;
    try {
      final storage = Get.find<LocalStorageService>();
      return storage.strictAccountSettings &&
          !storage.isKnownContact(widget.message.senderId ?? '');
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    _lastProcessedContent = widget.message.content;
    _checkTextLength();

    // Initialize URL preview service
    try {
      _urlPreviewService = Get.find<UrlPreviewService>();
      _loadUrlPreview();
    } catch (e) {
      debugPrint('⚠️ Could not initialize UrlPreviewService: $e');
    }

    // For image messages, check cache synchronously for instant display
    if (widget.message.isImage) {
      _checkCacheSynchronously();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Re-check text length when dependencies change (like theme changes)
    if (_lastProcessedContent != widget.message.content) {
      _lastProcessedContent = widget.message.content;
      _resetAndCheckTextLength();
    }
  }

  /// Check cache synchronously for instant display of cached images
  void _checkCacheSynchronously() {
    // View-once media is never preloaded — it only exists in memory between
    // the recipient's tap and the full-screen viewer closing.
    if (widget.message.isViewOnce) return;
    try {
      final cacheService = Get.find<ImageCacheService>();

      // Check static memory cache first
      final memCached = _memoryCache[widget.message.id];
      if (memCached != null) {
        _cachedImageData.value = memCached;
        return;
      }

      // Check service memory cache (synchronous)
      final syncCached = cacheService.getCachedImageByIdSync(widget.message.id);
      if (syncCached != null) {
        _cachedImageData.value = syncCached;
        _memoryCache[widget.message.id] = syncCached;
        return;
      }

      // If not in memory cache, check if it exists in disk cache
      if (cacheService.isImageCachedById(widget.message.id)) {
        // Image is in disk cache, load it asynchronously
        _preloadImageData();
      }
    } catch (e) {
      debugPrint('❌ Error checking cache synchronously: $e');
    }
  }

  @override
  void didUpdateWidget(ChatMessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);

    // If message content changed, reset state and reload
    if (oldWidget.message.content != widget.message.content ||
        oldWidget.message.id != widget.message.id) {
      _resetAndCheckTextLength();
      _cachedImageData.value = null;
      _isLoadingImage.value = false;
      _lastProcessedContent = widget.message.content;

      // Reload image if this is an image message (strict-gated senders
      // wait for an explicit tap instead of auto-downloading)
      if (widget.message.isImage && !_strictMediaGated) {
        _preloadImageData();
      }
    }
  }

  /// Reset state and re-check text length
  void _resetAndCheckTextLength() {
    _isExpanded.value = false;
    _showExpandButton.value = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _checkTextLength();
      }
    });
  }

  void _preloadImageData() async {
    if (widget.message.isViewOnce) return; // never pre-fetch view-once media
    if (_isLoadingImage.value) return;

    // Check static memory cache first — instant, no disk I/O
    final memCached = _memoryCache[widget.message.id];
    if (memCached != null) {
      _cachedImageData.value = memCached;
      return;
    }

    // Clear any existing cached data first to prevent showing wrong image
    _cachedImageData.value = null;
    _isLoadingImage.value = true;

    try {
      final imageData = await _processImageData();
      // Only set the cached data if we're still loading the same message
      if (_isLoadingImage.value) {
        _cachedImageData.value = imageData;
        _isLoadingImage.value = false;
      }
    } catch (e) {
      debugPrint('❌ Error preloading image: $e');
      _isLoadingImage.value = false;
      // Retry after a short delay
      Future.delayed(const Duration(seconds: 2), () {
        if (_cachedImageData.value == null && !_isLoadingImage.value) {
          _preloadImageData();
        }
      });
    }
  }

  void _checkTextLength() {
    // Skip for non-text messages
    if (widget.message.isImage ||
        widget.message.content.startsWith('MEDIA:') ||
        widget.message.content.startsWith('IMAGE:')) {
      _showExpandButton.value = false;
      return;
    }

    // Create text painter to measure text with proper styling
    final textPainter = TextPainter(
      text: TextSpan(
        text: widget.message.content,
        style: TextStyle(
          fontSize: AppSizes.fontM,
          fontWeight: FontWeight.w500, // Match actual text style
          color: Colors.black, // Match actual text color
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: _maxLines,
    );

    // Layout the text with the same constraints as the actual text widget
    // Use a reasonable width that matches the bubble constraints
    final maxWidth = AppSizes.maxMessageWidth - (AppSizes.paddingM * 2);
    textPainter.layout(maxWidth: maxWidth);

    // Check if text exceeds the max lines
    final didExceedMaxLines = textPainter.didExceedMaxLines;

    // Additional safety check: also consider character count for very long single lines
    final isLongContent = widget.message.content.length > 200;

    // Update reactive variable
    _showExpandButton.value = didExceedMaxLines || isLongContent;

    debugPrint('🔍 Text check for message ${widget.message.id}: '
        'length=${widget.message.content.length}, '
        'didExceedMaxLines=$didExceedMaxLines, '
        'isLongContent=$isLongContent, '
        'showExpandButton=${_showExpandButton.value}');
  }

  @override
  Widget build(BuildContext context) {
    // System events (disappearing-timer changes, etc.) render as a centered
    // pill — no bubble, alignment, gestures, or options sheet.
    if (widget.message.type == MessageType.system) {
      return Center(
        child: Container(
          margin: const EdgeInsets.symmetric(
            vertical: AppSizes.paddingXS,
            horizontal: AppSizes.paddingL,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.grey.shade200,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            widget.message.content,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppSizes.fontXS,
              color: Colors.grey.shade700,
            ),
          ),
        ),
      );
    }

    final hasLinks = _hasLinks(widget.message.content);
    final shouldWrapToContent = _shouldWrapToContent();

    return GestureDetector(
      onPanEnd: (details) {
        // Check if it's a horizontal swipe (disabled while selecting)
        if (!widget.selectionMode &&
            details.velocity.pixelsPerSecond.dx.abs() > 300) {
          // Swipe right for received messages, swipe left for sent messages
          if (!widget.message.isDeletedForEveryone &&
              ((widget.message.isMe &&
                      details.velocity.pixelsPerSecond.dx < -300) ||
                  (!widget.message.isMe &&
                      details.velocity.pixelsPerSecond.dx > 300))) {
            try {
              final chatController = Get.find<ChatController>();
              chatController.startReply(widget.message);
            } catch (e) {
              debugPrint('⚠️ Could not start reply: $e');
            }
          }
        }
      },
      child: Container(
        margin: EdgeInsets.only(
          top: AppSizes.paddingXS,
          bottom: AppSizes.paddingXS,
        ),
        child: Row(
          mainAxisAlignment: widget.message.isMe
              ? MainAxisAlignment.end
              : MainAxisAlignment.start,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Container(
              margin: EdgeInsets.only(
                left: widget.message.isMe ? AppSizes.paddingM : AppSizes.paddingM,
                right: widget.message.isMe ? AppSizes.paddingM : AppSizes.paddingM,
              ),
              child: Column(
                crossAxisAlignment: widget.message.isMe
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.start,
                children: [
                  if (widget.isGroup &&
                      !widget.message.isMe &&
                      widget.message.senderName != null &&
                      widget.message.senderName!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(
                        left: 4,
                        bottom: 2,
                      ),
                      child: Text(
                        widget.message.senderName!,
                        style: TextStyle(
                          fontSize: AppSizes.fontXS,
                          fontWeight: FontWeight.w600,
                          color: Colors.black.withOpacity(0.7),
                        ),
                      ),
                    ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (widget.message.isMe &&
                          widget.message.status == MessageStatus.failed)
                        GestureDetector(
                          onTap: () {
                            try {
                              Get.find<ChatController>()
                                  .retrySendMessage(widget.message.id);
                            } catch (e) {
                              debugPrint('⚠️ Could not retry message: $e');
                            }
                          },
                          child: const Padding(
                            padding: EdgeInsets.only(right: 6),
                            child: Icon(
                              Icons.refresh_rounded,
                              size: 18,
                              color: Colors.red,
                            ),
                          ),
                        ),
                      // Forward/share arrow just OUTSIDE the message card —
                      // on the LEFT for sent messages, RIGHT (trailing) for
                      // received ones. First tap enters selection mode;
                      // further taps on other arrows add them — then the top
                      // bar's Forward button sends the batch. Lives inside
                      // this flex row so long bubbles can't overflow.
                      if (widget.message.isMe && _canForward)
                        _buildForwardIcon(),
                      // Use Flexible to prevent overflow
                      Flexible(
                        child: shouldWrapToContent
                            ? _buildContentWrappedBubble(hasLinks)
                            : _buildFullWidthBubble(hasLinks),
                      ),
                      if (!widget.message.isMe && _canForward)
                        _buildForwardIcon(),
                    ],
                  ),
                  // Emoji reaction pill overlapping the bubble's bottom edge
                  if (widget.message.reactions.isNotEmpty)
                    Transform.translate(
                      offset: const Offset(0, -6),
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: widget.message.isMe ? 0 : 8,
                          right: widget.message.isMe ? 8 : 0,
                        ),
                        child: _buildReactionsPill(),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Whether this message type can be forwarded at all.
  bool get _canForward =>
      !widget.message.isCall &&
      !widget.message.isViewOnce &&
      !widget.message.isDeletedForEveryone;

  /// The outside-card forward/share arrow (custom PNG, Material fallback).
  Widget _buildForwardIcon() {
    return Obx(() {
      var selected = false;
      if (Get.isRegistered<ChatController>()) {
        final cc = Get.find<ChatController>();
        selected = cc.selectedMessageIds.contains(widget.message.id);
      }
      return GestureDetector(
        onTap: _onForwardIconTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Image.asset(
            'assets/icons/forward_icon.png',
            width: 30,
            height: 30,
            color: selected ? AppColors.primary : null,
            colorBlendMode: selected ? BlendMode.srcIn : null,
            errorBuilder: (_, __, ___) => Icon(
              Icons.shortcut,
              size: 24,
              color: selected
                  ? AppColors.primary
                  : widget.message.isMe
                      ? Colors.black.withValues(alpha: 0.4)
                      : Colors.black.withValues(alpha: 0.5),
            ),
          ),
        ),
      );
    });
  }

  /// Forward-icon tap: not selecting → enter selection mode with this
  /// message; already selecting → toggle this message in/out of the batch.
  void _onForwardIconTap() {
    try {
      final cc = Get.find<ChatController>();
      if (cc.isSelectionMode) {
        cc.toggleMessageSelection(widget.message.id);
      } else {
        cc.startForwardSelection(widget.message.id);
      }
    } catch (e) {
      debugPrint('⚠️ Could not start forward selection: $e');
    }
  }

  /// Determine if message should wrap to content or use full width
  bool _shouldWrapToContent() {
    // Always wrap to content for non-text messages
    if (widget.message.isImage ||
        widget.message.isFile ||
        widget.message.content.startsWith('MEDIA:') ||
        widget.message.content.startsWith('IMAGE:') ||
        widget.message.content.startsWith('FILE:')) {
      return true;
    }

    // Wrap to content for short text messages
    final contentLength = widget.message.content.trim().length;
    return contentLength <= AppSizes.contentWrapThreshold;
  }

  /// Long-press opens ONLY the single-message options sheet (copy, reply,
  /// edit, delete, reactions). Multi-share is driven by the ↗ forward
  /// icon instead — it enters/toggles selection mode.
  void _onLongPress(bool hasLinks) {
    if (widget.message.isCall) {
      _showCallBackSheet();
      return;
    }
    _showMessageOptions(Get.context!, hasLinks);
  }

  /// Build bubble that wraps to content size
  Widget _buildContentWrappedBubble(bool hasLinks) {
    return GestureDetector(
      onLongPress: () => _onLongPress(hasLinks),
      child: AbsorbPointer(
        absorbing: widget.selectionMode,
        child: Container(
          constraints: BoxConstraints(
          minWidth: AppSizes.minMessageWidth,
          maxWidth: AppSizes.maxMessageWidth,
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSizes.paddingM,
          vertical: AppSizes.paddingS,
        ),
        decoration: BoxDecoration(
          color: widget.message.isMe
              ? AppColors.senderBubble
              : AppColors.receiverBubble,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(AppSizes.radiusL),
            topRight: const Radius.circular(AppSizes.radiusL),
            bottomLeft: Radius.circular(
              widget.message.isMe ? AppSizes.radiusL : AppSizes.radiusXS,
            ),
            bottomRight: Radius.circular(
              widget.message.isMe ? AppSizes.radiusXS : AppSizes.radiusL,
            ),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.message.isForwarded) _buildForwardedLabel(),
            _buildMessageContent(),
            if (hasLinks) _buildLinkPreview(),
            const SizedBox(height: 4),
            // Call cards and view-once tiles render their timestamp inline
            // (WhatsApp style) — the shared row is suppressed for them.
            if (!widget.message.isCall && !widget.message.isViewOnce)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.message.isExpiring) ...[
                    Icon(
                      Icons.timer_outlined,
                      size: 12,
                      color: widget.message.isMe
                          ? Colors.black.withValues(alpha: 0.4)
                          : Colors.black54,
                    ),
                    const SizedBox(width: 3),
                  ],
                  if (widget.message.isEdited &&
                      !widget.message.isDeletedForEveryone)
                    _buildEditedLabel(),
                  Text(
                    TimeUtils.formatMessageTime(widget.message.timestamp),
                    style: TextStyle(
                      color: widget.message.isMe
                          ? Colors.black.withOpacity(0.4)
                          : Colors.black,
                      fontSize: AppSizes.fontXS,
                    ),
                  ),
                  if (widget.message.isMe && !widget.message.isCall) ...[
                    const SizedBox(width: 4),
                    _buildStatusIcon(widget.message.status),
                  ],
                  // Reply icon (not on call cards — there's nothing to quote)
                  if (!widget.message.isCall &&
                      !widget.message.isDeletedForEveryone)
                    GestureDetector(
                      onTap: () {
                        try {
                          final chatController = Get.find<ChatController>();
                          chatController.startReply(widget.message);
                        } catch (e) {
                          debugPrint('⚠️ Could not start reply: $e');
                        }
                      },
                      child: Container(
                        padding: EdgeInsets.all(2),
                        child: Icon(
                          Icons.reply,
                          size: 16,
                          color: widget.message.isMe
                              ? Colors.black.withValues(alpha: 0.4)
                              : Colors.black.withValues(alpha: 0.6),
                        ),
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

  /// Build bubble that can use full width (for longer messages)
  Widget _buildFullWidthBubble(bool hasLinks) {
    return Flexible(
      child: GestureDetector(
        onLongPress: () => _onLongPress(hasLinks),
        child: AbsorbPointer(
          absorbing: widget.selectionMode,
          child: Container(
            constraints: BoxConstraints(maxWidth: AppSizes.maxMessageWidth),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSizes.paddingM,
              vertical: AppSizes.paddingS,
            ),
            decoration: BoxDecoration(
            color: widget.message.isMe
                ? AppColors.senderBubble
                : AppColors.receiverBubble,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(AppSizes.radiusL),
              topRight: const Radius.circular(AppSizes.radiusL),
              bottomLeft: Radius.circular(
                widget.message.isMe ? AppSizes.radiusL : AppSizes.radiusXS,
              ),
              bottomRight: Radius.circular(
                widget.message.isMe ? AppSizes.radiusXS : AppSizes.radiusL,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.message.isForwarded) _buildForwardedLabel(),
              _buildMessageContent(),
              if (hasLinks) _buildLinkPreview(),
              const SizedBox(height: 4),
              // Call cards and view-once tiles render their timestamp
              // inline (WhatsApp style) — the shared row is suppressed.
              if (!widget.message.isCall && !widget.message.isViewOnce)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.message.isExpiring) ...[
                      Icon(
                        Icons.timer_outlined,
                        size: 12,
                        color: widget.message.isMe
                            ? Colors.black.withValues(alpha: 0.4)
                            : Colors.black54,
                      ),
                      const SizedBox(width: 3),
                    ],
                    if (widget.message.isEdited &&
                        !widget.message.isDeletedForEveryone)
                      _buildEditedLabel(),
                    Text(
                      TimeUtils.formatMessageTime(widget.message.timestamp),
                      style: TextStyle(
                        color: widget.message.isMe
                            ? Colors.black.withOpacity(0.4)
                            : Colors.black,
                        fontSize: AppSizes.fontXS,
                      ),
                    ),
                    if (widget.message.isMe && !widget.message.isCall) ...[
                      const SizedBox(width: 4),
                      _buildStatusIcon(widget.message.status),
                    ],
                    // Reply icon (not on call cards — there's nothing to quote)
                    if (!widget.message.isCall &&
                        !widget.message.isDeletedForEveryone)
                      GestureDetector(
                        onTap: () {
                          try {
                            final chatController = Get.find<ChatController>();
                            chatController.startReply(widget.message);
                          } catch (e) {
                            debugPrint('⚠️ Could not start reply: $e');
                          }
                        },
                        child: Container(
                          padding: EdgeInsets.all(2),
                          child: Icon(
                            Icons.reply,
                            size: 16,
                            color: widget.message.isMe
                                ? Colors.black.withValues(alpha: 0.4)
                                : Colors.black.withValues(alpha: 0.6),
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          ),
          ),
        ),
      ),
    );
  }

  /// WhatsApp-style tombstone — muted italic text with a ban icon that
  /// replaces every content path (text/media/reply/reactions are already
  /// stripped from the entity).
  Widget _buildTombstone() {
    final muted = Colors.grey.shade600;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.block, size: 15, color: muted),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            widget.message.isMe
                ? 'You deleted this message'
                : 'This message was deleted',
            style: TextStyle(
              color: muted,
              fontSize: AppSizes.fontM,
              fontStyle: FontStyle.italic,
            ),
          ),
        ),
      ],
    );
  }

  /// Muted "Forwarded" label above the bubble content (WhatsApp style).
  Widget _buildForwardedLabel() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.shortcut,
            size: 13,
            color: widget.message.isMe
                ? Colors.black.withValues(alpha: 0.45)
                : Colors.black.withValues(alpha: 0.5),
          ),
          const SizedBox(width: 4),
          Text(
            'Forwarded',
            style: TextStyle(
              color: widget.message.isMe
                  ? Colors.black.withValues(alpha: 0.45)
                  : Colors.black.withValues(alpha: 0.5),
              fontSize: AppSizes.fontXS,
              fontStyle: FontStyle.italic,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  /// Muted "Edited" label that sits left of the timestamp (WhatsApp style).
  Widget _buildEditedLabel() {
    return Padding(
      padding: const EdgeInsets.only(right: 3),
      child: Text(
        'Edited',
        style: TextStyle(
          color: widget.message.isMe
              ? Colors.black.withValues(alpha: 0.4)
              : Colors.black.withValues(alpha: 0.45),
          fontSize: AppSizes.fontXS,
        ),
      ),
    );
  }

  Widget _buildMessageContent() {
    // Delete-for-everyone tombstone — no media, reply, link or reactions UI.
    if (widget.message.isDeletedForEveryone) {
      return _buildTombstone();
    }

    // Check if this is a call log card
    if (widget.message.isCall) {
      return _buildCallCard();
    }

    // Check if this is a file message
    final content = widget.message.content;
    if (widget.message.isFile || content.startsWith('FILE:')) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.message.replyTo != null) _buildQuotedBubble(),
          _buildFileContent(),
        ],
      );
    }

    // Check if this is an image message (type flag OR content prefix as fallback)
    if (widget.message.isImage ||
        content.startsWith('MEDIA:') ||
        content.startsWith('IMAGE:')) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Add quoted bubble if this is a reply
          if (widget.message.replyTo != null) _buildQuotedBubble(),
          widget.message.isViewOnce
              ? _buildViewOnceContent()
              : _buildImageContent(),
        ],
      );
    }

    // Check if this is an audio/voice message
    if (widget.message.isAudio || content.startsWith('AUDIO:')) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.message.replyTo != null) _buildQuotedBubble(),
          _buildAudioContent(),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Add quoted bubble if this is a reply
        if (widget.message.replyTo != null) _buildQuotedBubble(),
        Obx(() => _buildTextWithLinks(
              widget.message.content,
              style: TextStyle(
                color: Colors.black,
                fontSize: AppSizes.fontM,
                fontWeight: FontWeight.w500,
              ),
              maxLines: _isExpanded.value ? null : _maxLines,
              overflow: _isExpanded.value ? null : TextOverflow.ellipsis,
            )),
        Obx(() {
          if (!_showExpandButton.value) return const SizedBox.shrink();
          return Column(
            children: [
              // Only show if text is long enough
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerRight,
                child: GestureDetector(
                  onTap: () {
                    _isExpanded.value = !_isExpanded.value;
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    child: Text(
                      _isExpanded.value ? 'Show less' : 'See more',
                      style: TextStyle(
                        color: widget.message.isMe
                            ? Colors.blue.shade600
                            : Colors.blue.shade700,
                        fontSize: AppSizes.fontS,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        }),
      ],
    );
  }

  /// Build text with clickable links (WhatsApp-style)
  Widget _buildTextWithLinks(
    String text, {
    TextStyle? style,
    int? maxLines,
    TextOverflow? overflow,
  }) {
    final links = _extractLinks(text);

    if (links.isEmpty) {
      // No links, return normal text
      return Text(
        text,
        style: style,
        maxLines: maxLines,
        overflow: overflow,
      );
    }

    // Build rich text with clickable links
    final spans = <TextSpan>[];
    int lastEnd = 0;

    for (final match in UrlPreviewService.urlMatches(text)) {
      // Add text before the link
      if (match.start > lastEnd) {
        spans.add(TextSpan(
          text: text.substring(lastEnd, match.start),
          style: style,
        ));
      }

      // Add the clickable link
      var originalUrl = match.group(0)!;
      var launchUrl = originalUrl;

      // Add https:// if missing for proper URL launching
      if (!launchUrl.startsWith('http') && !launchUrl.startsWith('ftp')) {
        launchUrl = 'https://$launchUrl';
      }

      spans.add(TextSpan(
        text: originalUrl, // Show original text (without added https://)
        style: (style ?? const TextStyle()).copyWith(
          color: Colors.blue,
          decoration: TextDecoration.underline,
          decorationColor: Colors.blue,
        ),
        recognizer: TapGestureRecognizer()..onTap = () => _launchUrl(launchUrl),
      ));

      lastEnd = match.end;
    }

    // Add remaining text after the last link
    if (lastEnd < text.length) {
      spans.add(TextSpan(
        text: text.substring(lastEnd),
        style: style,
      ));
    }

    return RichText(
      text: TextSpan(children: spans),
      maxLines: maxLines,
      // overflow: overflow,
    );
  }

  /// Load URL preview for this message
  void _loadUrlPreview() async {
    // "Disable link previews" (Settings → Advanced) — render a plain
    // clickable URL; no metadata request ever leaves the device.
    try {
      if (Get.isRegistered<LocalStorageService>() &&
          Get.find<LocalStorageService>().disableLinkPreviews) {
        return;
      }
    } catch (_) {}

    final urls = _extractLinks(widget.message.content);
    if (urls.isEmpty) return;

    // Show loading state
    _isPreviewLoading.value = true;

    try {
      // Preview the first URL found
      final preview = await _urlPreviewService.previewUrl(urls.first);
      if (mounted) {
        _urlPreview.value = preview;
        _isPreviewLoading.value = false;
      }
    } catch (e) {
      debugPrint('⚠️ Error loading URL preview: $e');
      if (mounted) {
        _isPreviewLoading.value = false;
      }
    }
  }

  /// Build WhatsApp-style file/document bubble
  Widget _buildFileContent() {
    final fileName = widget.message.fileName ?? 'Document';
    final fileSize = widget.message.fileSize;
    final isUploading = widget.message.status == MessageStatus.sending;

    // Get file extension for icon color
    final ext =
        fileName.contains('.') ? fileName.split('.').last.toLowerCase() : '';
    final Color fileIconColor;
    switch (ext) {
      case 'pdf':
        fileIconColor = Colors.red;
        break;
      case 'doc':
      case 'docx':
        fileIconColor = Colors.blue;
        break;
      case 'xls':
      case 'xlsx':
        fileIconColor = Colors.green;
        break;
      case 'ppt':
      case 'pptx':
        fileIconColor = Colors.orange;
        break;
      case 'zip':
      case 'rar':
      case '7z':
        fileIconColor = Colors.amber.shade700;
        break;
      default:
        fileIconColor = Colors.blueGrey;
    }

    // Format file size
    String sizeText = '';
    if (fileSize != null) {
      if (fileSize < 1024) {
        sizeText = '$fileSize B';
      } else if (fileSize < 1024 * 1024) {
        sizeText = '${(fileSize / 1024).toStringAsFixed(1)} KB';
      } else {
        sizeText = '${(fileSize / (1024 * 1024)).toStringAsFixed(1)} MB';
      }
    }

    // Upload progress
    RxDouble? uploadProgress;
    if (isUploading) {
      try {
        final chatController = Get.find<ChatController>();
        uploadProgress = chatController.uploadProgressMap[widget.message.id];
      } catch (_) {}
    }

    return GestureDetector(
      onTap: isUploading ? null : _openFile,
      child: Container(
        width: 220,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: widget.message.isMe
              ? Colors.black.withValues(alpha: 0.05)
              : Colors.black.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            // File icon or progress
            if (isUploading && uploadProgress != null)
              Obx(() {
                final pct = uploadProgress!.value;
                return SizedBox(
                  width: 40,
                  height: 40,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      CircularProgressIndicator(
                        value: pct > 0 ? pct : null,
                        strokeWidth: 2.5,
                        color: fileIconColor,
                        backgroundColor: fileIconColor.withValues(alpha: 0.2),
                      ),
                      Icon(Icons.insert_drive_file,
                          color: fileIconColor, size: 18),
                    ],
                  ),
                );
              })
            else
              Obx(() {
                if (_isDownloadingFile.value) {
                  final pct = _fileDownloadProgress.value;
                  return SizedBox(
                    width: 40,
                    height: 40,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        CircularProgressIndicator(
                          value: pct > 0 ? pct : null,
                          strokeWidth: 2.5,
                          color: fileIconColor,
                          backgroundColor: fileIconColor.withValues(alpha: 0.2),
                        ),
                        Icon(Icons.download, color: fileIconColor, size: 16),
                      ],
                    ),
                  );
                }
                return Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: fileIconColor.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(Icons.insert_drive_file,
                      color: fileIconColor, size: 22),
                );
              }),
            const SizedBox(width: 10),
            // File name and size
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Colors.black87,
                    ),
                  ),
                  if (sizeText.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        sizeText,
                        style: TextStyle(
                          fontSize: 11,
                          color: Colors.grey[600],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Open the file for preview. Downloads and caches it first if needed
  /// (for the receiver), or opens the locally cached copy instantly
  /// (for the sender, or if already downloaded once).
  Future<void> _openFile() async {
    if (_isDownloadingFile.value) return;

    try {
      final cacheService = Get.find<ImageCacheService>();
      Uint8List? fileBytes =
          await cacheService.getCachedImageById(widget.message.id);

      if (fileBytes == null) {
        final content = widget.message.content;
        if (!content.startsWith('FILE:')) {
          Get.snackbar(
            'Unavailable',
            'This file is no longer available.',
            snackPosition: SnackPosition.TOP,
          );
          return;
        }

        final ref = MediaCrypto.extractRef(content);
        if (ref == null) {
          Get.snackbar(
            'Unavailable',
            'This file is no longer available.',
            snackPosition: SnackPosition.TOP,
          );
          return;
        }
        _isDownloadingFile.value = true;
        _fileDownloadProgress.value = 0.0;

        final encryptedBlob = await MediaUploadService.downloadImage(
          ref.token,
          onProgress: (progress) {
            _fileDownloadProgress.value = progress;
          },
        );

        if (encryptedBlob == null) {
          _isDownloadingFile.value = false;
          Get.snackbar(
            'Unavailable',
            'This file has expired or was already downloaded.',
            snackPosition: SnackPosition.TOP,
          );
          return;
        }

        final decrypted = await MediaCrypto.decryptForRef(encryptedBlob, ref);
        if (decrypted == null) {
          _isDownloadingFile.value = false;
          Get.snackbar(
            'Unavailable',
            'Could not decrypt this file.',
            snackPosition: SnackPosition.TOP,
          );
          return;
        }
        var decodedBytes = decrypted;

        if (widget.message.isCompressed == true) {
          decodedBytes = await compute(_gunzipBytes, decodedBytes);
        }

        fileBytes = decodedBytes;
        await cacheService.cacheImageById(widget.message.id, fileBytes);
        _isDownloadingFile.value = false;
      }

      if (fileBytes.isEmpty) {
        Get.snackbar(
          'Error',
          'Could not read the file contents.',
          snackPosition: SnackPosition.TOP,
        );
        return;
      }

      // Write to a temp file with the original name/extension so the OS
      // picks the right viewer app, then open it.
      final tempDir = await getTemporaryDirectory();
      final safeFileName = widget.message.fileName ?? 'document';
      final filePath = '${tempDir.path}/${widget.message.id}_$safeFileName';
      final tempFile = File(filePath);
      await tempFile.writeAsBytes(fileBytes);

      final result = await OpenFilex.open(filePath);
      if (result.type != ResultType.done) {
        debugPrint('⚠️ OpenFilex could not open file: ${result.message}');
        Get.snackbar(
          'Cannot Open File',
          'No app found to open this file type.',
          snackPosition: SnackPosition.TOP,
        );
      }
    } catch (e) {
      _isDownloadingFile.value = false;
      debugPrint('❌ Error opening file: $e');
      Get.snackbar(
        'Error',
        'Failed to open file. Please try again.',
        snackPosition: SnackPosition.TOP,
      );
    }
  }

  /// WhatsApp-style call log card (voice/video, missed/completed/etc.)
  Widget _buildCallCard() {
    final meta = _callCardMeta();
    final isVideo = meta['media'] == 'video';
    final isMissed = meta['status'] == 'missed' ||
        meta['status'] == 'declined' ||
        (meta['dir'] == 'out' && meta['status'] == 'cancelled');

    final String title;
    final kind = isVideo ? 'Video call' : 'Voice call';
    switch (meta['status']) {
      case 'missed':
        title = 'Missed $kind';
        break;
      case 'declined':
        title = 'Declined $kind';
        break;
      case 'cancelled':
      case 'failed':
        title = meta['dir'] == 'out' ? 'No answer' : 'Missed $kind';
        break;
      default:
        title = kind;
    }

    final String subtitle;
    final dur = meta['dur'] is int ? meta['dur'] as int : 0;
    if (dur > 0) {
      subtitle = _formatCallDuration(dur);
    } else if (meta['status'] == 'missed') {
      subtitle = 'Tap to call back';
    } else {
      subtitle = 'Not answered';
    }

    final iconColor = isMissed ? Colors.red.shade600 : const Color(0xFF128C7E);

    return GestureDetector(
      onTap: _showCallBackSheet,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // WhatsApp-style circular icon with a light tint backdrop
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: iconColor.withValues(alpha: 0.12),
              ),
              child: Icon(
                isMissed
                    ? (isVideo ? Icons.missed_video_call : Icons.phone_missed)
                    : (isVideo ? Icons.videocam : Icons.call),
                size: 20,
                color: iconColor,
              ),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.black,
                    fontSize: AppSizes.fontM,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: isMissed
                        ? iconColor
                        : Colors.black.withValues(alpha: 0.55),
                    fontSize: AppSizes.fontXS,
                  ),
                ),
              ],
            ),
            // Timestamp lives on the title row like WhatsApp — the outer
            // bubble suppresses its own timestamp row for call cards.
            const SizedBox(width: 18),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                TimeUtils.formatMessageTime(widget.message.timestamp),
                style: TextStyle(
                  color: Colors.black.withValues(alpha: 0.45),
                  fontSize: AppSizes.fontXS,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Parse the JSON payload stored in a call card's content field.
  Map<String, dynamic> _callCardMeta() {
    try {
      final decoded = jsonDecode(widget.message.content);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return const {};
  }

  String _formatCallDuration(int seconds) {
    if (seconds < 60) return '${seconds}s';
    final m = seconds ~/ 60;
    final s = seconds % 60;
    if (m < 60) return s > 0 ? '$m min $s sec' : '$m min';
    final h = m ~/ 60;
    return '$h hr ${m % 60} min';
  }

  /// WhatsApp-style bottom sheet with a call-back action button.
  void _showCallBackSheet() {
    final meta = _callCardMeta();
    String name = 'Unknown';
    String peerId = '';
    try {
      final chatController = Get.find<ChatController>();
      peerId = chatController.recipientDeviceId;
      if (chatController.displayName.value.isNotEmpty) {
        name = chatController.displayName.value;
      }
    } catch (_) {}
    if (peerId.isEmpty) return;

    Get.bottomSheet(
      Container(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 20),
              Text(
                name,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: Colors.black87,
                ),
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () async {
                    Get.back();
                    try {
                      final callController = Get.find<CallController>();
                      final success = await callController.startCall(
                        peerId,
                        isVideo: meta['media'] == 'video',
                      );
                      if (success) {
                        Get.toNamed('/call/outgoing');
                      }
                    } catch (e) {
                      debugPrint('❌ Failed to start call from card: $e');
                      Get.snackbar(
                        'Error',
                        'Could not start call',
                        snackPosition: SnackPosition.TOP,
                      );
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF00A884),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(24),
                    ),
                  ),
                  child: const Text(
                    'Call',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      isScrollControlled: true,
    );
  }

  Widget _buildAudioContent() {
    return AudioMessageBubble(
      key: ValueKey('${widget.message.id}:${widget.message.content}'),
      message: widget.message,
    );
  }

  /// WhatsApp-style view-once tile: "[1] Photo" until opened, dim "[1]
  /// Opened" afterwards. The media bytes are never pre-fetched — the
  /// recipient's tap is the only thing that downloads them.
  Widget _buildViewOnceContent() {
    final opened = widget.message.isViewOnceOpened;
    final canOpen = !widget.message.isMe && !opened;
    const accent = Color(0xFF25D366);
    final iconColor = opened ? Colors.grey[400]! : accent;
    final textColor = opened ? Colors.grey[500] : Colors.black87;

    return GestureDetector(
      onTap: canOpen ? _openViewOnce : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 34,
              height: 34,
              child: CustomPaint(
                painter: _ViewOnceRingPainter(
                  color: iconColor,
                  // Opened ring is rotated so the gap faces down —
                  // mirrors WhatsApp's "unwrapped" visual state.
                  gapAtTop: !opened,
                ),
                child: Center(
                  child: Text(
                    '1',
                    style: TextStyle(
                      color: iconColor,
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              opened ? 'Opened' : 'Photo',
              style: TextStyle(
                color: textColor,
                fontSize: 15,
                fontWeight: FontWeight.w500,
              ),
            ),
            // Timestamp + ticks inline on the same row like WhatsApp —
            // the outer bubble suppresses its own row for view-once.
            const SizedBox(width: 14),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    TimeUtils.formatMessageTime(widget.message.timestamp),
                    style: TextStyle(
                      color: Colors.black.withValues(alpha: 0.45),
                      fontSize: AppSizes.fontXS,
                    ),
                  ),
                  if (widget.message.isMe) ...[
                    const SizedBox(width: 4),
                    _buildStatusIcon(widget.message.status),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openViewOnce() {
    try {
      Get.find<ChatController>().openViewOncePhoto(widget.message);
    } catch (e) {
      debugPrint('❌ Cannot open view-once photo: $e');
    }
  }

  Widget _buildImageContent() {
    // Only trigger lazy load if image is not cached and not already loading.
    // Strict-mode gated media never auto-loads — it waits for a tap.
    if (_cachedImageData.value == null &&
        !_isLoadingImage.value &&
        !_strictMediaGated) {
      // Check if we should show loading state or load asynchronously
      try {
        final cacheService = Get.find<ImageCacheService>();
        // If image exists in cache, load it without showing loading state
        if (cacheService.isImageCachedById(widget.message.id)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _preloadImageData();
          });
        } else {
          // Image not cached, will show loading state
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _preloadImageData();
          });
        }
      } catch (e) {
        // Fallback to normal loading
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _preloadImageData();
        });
      }
    }

    return Obx(() {
      // Check if message is still being sent (uploading state)
      if (widget.message.status == MessageStatus.sending) {
        // Try to get upload progress from ChatController
        RxDouble? uploadProgress;
        try {
          final chatController = Get.find<ChatController>();
          uploadProgress = chatController.uploadProgressMap[widget.message.id];
        } catch (_) {}

        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 200,
            height: 200,
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Image preview (already cached for sender)
                if (_cachedImageData.value != null)
                  Image.memory(
                    _cachedImageData.value!,
                    width: 200,
                    height: 200,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                  )
                else
                  Container(
                    color: Colors.grey[300],
                    child: const Center(
                        child: Icon(Icons.image, color: Colors.grey)),
                  ),
                // Dark scrim
                Container(color: Colors.black.withOpacity(0.45)),
                // Progress ring + percentage (WhatsApp-style)
                Center(
                  child: uploadProgress != null
                      ? Obx(() {
                          final pct = uploadProgress!.value;
                          return Stack(
                            alignment: Alignment.center,
                            children: [
                              SizedBox(
                                width: 52,
                                height: 52,
                                child: CircularProgressIndicator(
                                  value: pct > 0 ? pct : null,
                                  strokeWidth: 3,
                                  color: Colors.white,
                                  backgroundColor:
                                      Colors.white.withOpacity(0.3),
                                ),
                              ),
                              if (pct > 0)
                                Text(
                                  '${(pct * 100).toInt()}%',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                            ],
                          );
                        })
                      : const SizedBox(
                          width: 52,
                          height: 52,
                          child: CircularProgressIndicator(
                            strokeWidth: 3,
                            color: Colors.white,
                          ),
                        ),
                ),
              ],
            ),
          ),
        );
      }

      // Loading state with progress
      if (_isLoadingImage.value) {
        return Container(
          width: 200,
          height: 200,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: Colors.grey[200],
          ),
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: 50,
                      height: 50,
                      child: CircularProgressIndicator(
                        strokeWidth: 3,
                        value: _downloadProgress.value > 0
                            ? _downloadProgress.value
                            : null,
                        valueColor:
                            const AlwaysStoppedAnimation<Color>(Colors.blue),
                      ),
                    ),
                    if (_downloadProgress.value > 0)
                      Text(
                        '${(_downloadProgress.value * 100).toStringAsFixed(0)}%',
                        style: const TextStyle(
                          color: Colors.blue,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  _downloadProgress.value > 0
                      ? 'Downloading ${(_downloadProgress.value * 100).toStringAsFixed(0)}%'
                      : 'Loading image...',
                  style: const TextStyle(
                    color: Colors.grey,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        );
      }

      // Normal image display for sent messages - use cached data if available
      final imageData = _cachedImageData.value;
      if (imageData != null) {
        return GestureDetector(
          onTap: () => _showFullScreenImage(imageData),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.memory(
              imageData,
              width: 200,
              height: 200,
              fit: BoxFit.cover,
              gaplessPlayback: true, // Prevent flashing during rebuilds
              errorBuilder: (context, error, stackTrace) {
                debugPrint('❌ Error loading cached image: $error');
                return Container(
                  width: 200,
                  height: 100,
                  color: Colors.grey[300],
                  child: const Center(
                    child: Icon(Icons.broken_image, color: Colors.grey),
                  ),
                );
              },
            ),
          ),
        );
      }

      // Expired state — image deleted from server and not in local cache
      if (_isExpired.value) {
        return Container(
          width: 200,
          height: 80,
          decoration: BoxDecoration(
            color: Colors.grey[200],
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.image_not_supported_outlined,
                  color: Colors.grey[500], size: 20),
              const SizedBox(width: 8),
              Text(
                'Image no longer available',
                style: TextStyle(color: Colors.grey[600], fontSize: 12),
              ),
            ],
          ),
        );
      }

      // Strict account settings — media from this sender never downloads
      // automatically; the user pulls it explicitly.
      if (_strictMediaGated) {
        return GestureDetector(
          onTap: _preloadImageData,
          child: Container(
            width: 200,
            height: 80,
            decoration: BoxDecoration(
              color: Colors.grey[200],
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.download_outlined,
                    color: Colors.grey[600], size: 20),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Tap to download media (Strict mode)',
                    style: TextStyle(color: Colors.grey[600], fontSize: 12),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        );
      }

      // Error state — tap to retry
      return GestureDetector(
        onTap: () {
          _isExpired.value = false;
          _preloadImageData();
        },
        child: Container(
          width: 200,
          height: 200,
          decoration: BoxDecoration(
            color: Colors.grey[200],
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.refresh, color: Colors.grey[600], size: 32),
              const SizedBox(height: 8),
              Text(
                'Tap to retry',
                style: TextStyle(
                  color: Colors.grey[600],
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      );
    });
  }

  Future<Uint8List?> _processImageData() async {
    try {
      final cacheService = Get.find<ImageCacheService>();

      // Check static memory cache first (fastest — no disk I/O, no hashing)
      final memCached = _memoryCache[widget.message.id];
      if (memCached != null) {
        return memCached;
      }

      // Check Hive disk cache by message ID (fast — no SHA256, off main thread)
      final cachedById =
          await cacheService.getCachedImageById(widget.message.id);
      if (cachedById != null) {
        _memoryCache[widget.message.id] = cachedById;
        return cachedById;
      }

      // --- New MEDIA: token path ---
      if (widget.message.content.startsWith('MEDIA:')) {
        final ref = MediaCrypto.extractRef(widget.message.content);
        if (ref == null) {
          debugPrint('❌ Malformed media ref: ${widget.message.id}');
          return null;
        }
        debugPrint('📥 Downloading media token: ${ref.token}');

        final encryptedBlob = await MediaUploadService.downloadImage(
          ref.token,
          onProgress: (progress) {
            _downloadProgress.value = progress;
          },
        );

        if (encryptedBlob == null) {
          // 410 Gone — server deleted after first download or TTL expired
          debugPrint('⚠️ Media expired or already downloaded: ${ref.token}');
          _isExpired.value = true;
          return null;
        }

        // AES-256-GCM (digest-verified) or legacy XOR for old blobs
        final imageBytes =
            await MediaCrypto.decryptForRef(encryptedBlob, ref) ??
                Uint8List(0);

        if (imageBytes.isEmpty) {
          debugPrint('❌ Decoded image is empty for token: ${ref.token}');
          return null;
        }

        // Cache so it never needs to be re-downloaded
        _memoryCache[widget.message.id] = imageBytes;
        await cacheService.cacheImageById(widget.message.id, imageBytes);
        debugPrint('✅ Media downloaded and cached: ${widget.message.id}');
        return imageBytes;
      }

      // --- Legacy IMAGE: base64 path (backward compat) ---
      final content = widget.message.content.startsWith('IMAGE:')
          ? widget.message.content.substring(6)
          : widget.message.content;

      if (content.length < 100) {
        debugPrint('❌ Content too short to be an image: ${widget.message.id}');
        return null;
      }

      final processedImage = await compute(_decodeBase64Image, content);

      if (processedImage.isEmpty) {
        debugPrint(
            '❌ Decoded image is empty for message: ${widget.message.id}');
        return null;
      }

      _memoryCache[widget.message.id] = processedImage;
      await cacheService.cacheImageById(widget.message.id, processedImage);
      return processedImage;
    } catch (e) {
      debugPrint('❌ Error processing image data: $e');
      return null;
    }
  }

  static Uint8List _decodeBase64Image(String base64String) {
    try {
      return base64Decode(base64String);
    } catch (_) {
      return Uint8List(0);
    }
  }

  void _showFullScreenImage(Uint8List imageBytes) {
    Get.dialog(
      Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: EdgeInsets.zero,
        child: Stack(
          children: [
            // Full screen image
            GestureDetector(
              onTap: () => Get.back(),
              child: Container(
                color: Colors.black,
                child: Center(
                  child: InteractiveViewer(
                    minScale: 0.5,
                    maxScale: 4.0,
                    child: Image.memory(imageBytes, fit: BoxFit.contain),
                  ),
                ),
              ),
            ),
            // Close button
            Positioned(
              top: 40,
              right: 16,
              child: Row(
                children: [
                  IconButton(
                    tooltip: 'Save to gallery',
                    icon: const Icon(Icons.download,
                        color: Colors.white, size: 28),
                    onPressed: () => _showDownloadWarning(imageBytes),
                  ),
                  IconButton(
                    icon:
                        const Icon(Icons.close, color: Colors.white, size: 30),
                    onPressed: () => Get.back(),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      barrierColor: Colors.black87,
    );
  }

  Future<void> _saveImageToGallery(Uint8List imageBytes) async {
    final saved = await ImageDownloadService.downloadImageToGallery(
      imageBytes,
      fileName: 'vant_chat_${widget.message.id}',
    );
    Get.snackbar(
      saved ? 'Saved' : 'Unable to save image',
      saved
          ? 'Image saved to the Vant Chat gallery folder'
          : 'Allow photo access in Settings and try again',
      snackPosition: SnackPosition.TOP,
      colorText: Colors.white,
      backgroundColor: saved ? Colors.green : Colors.red,
    );
  }

  Future<void> _showDownloadWarning(Uint8List imageBytes) async {
    final prefs = await SharedPreferences.getInstance();
    final hasSeenWarning = prefs.getBool('has_seen_download_warning') ?? false;

    if (hasSeenWarning) {
      await _saveImageToGallery(imageBytes);
      return;
    }

    final confirmed = await Get.dialog<bool>(
      AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        title: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 28),
            const SizedBox(width: 12),
            const Text('Download Warning'),
          ],
        ),
        content: const Text(
          'Photos shared in Vant are encrypted. If you download a photo to your device, it is no longer protected by Vant\'s encryption and other apps may be able to access it.\n\nWe strongly advise against downloading sensitive images.',
          style: TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back(result: false),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.primary,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            ),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Get.back(result: true),
            style: TextButton.styleFrom(
              foregroundColor: Colors.grey.shade600,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            ),
            child: const Text('Download Anyway'),
          ),
        ],
      ),
      barrierDismissible: true,
    );

    if (confirmed == true) {
      await prefs.setBool('has_seen_download_warning', true);
      await _saveImageToGallery(imageBytes);
    }
  }

  Widget _buildLinkPreview() {
    // Show enhanced URL preview if available
    return Obx(() {
      // Show loading state
      if (_isPreviewLoading.value) {
        return Container(
          margin: const EdgeInsets.only(top: 8),
          height: 100,
          decoration: BoxDecoration(
            color: widget.message.isMe ? Colors.white : Colors.grey.shade100,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: widget.message.isMe
                  ? Colors.grey.shade300
                  : Colors.grey.shade200,
            ),
          ),
          child: const Center(
            child: CircularProgressIndicator(),
          ),
        );
      }

      // Show enhanced preview if available
      if (_urlPreview.value != null) {
        return GestureDetector(
          onTap: () => _launchUrl(_urlPreview.value!.url),
          child: Container(
            margin: const EdgeInsets.only(top: 8),
            decoration: BoxDecoration(
              color: widget.message.isMe ? Colors.white : Colors.grey.shade50,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: widget.message.isMe
                    ? Colors.grey.shade300
                    : Colors.grey.shade200,
                width: 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_urlPreview.value!.imageUrl != null)
                  _buildPreviewImage(_urlPreview.value!.imageUrl!),
                _buildPreviewContent(_urlPreview.value!),
              ],
            ),
          ),
        );
      }

      // Fallback to simple link preview
      final links = _extractLinks(widget.message.content);
      if (links.isEmpty) return const SizedBox.shrink();

      final firstLink = links.first;
      return GestureDetector(
        onTap: () => _launchUrl(firstLink),
        child: Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: widget.message.isMe
                ? AppColors.primaryLight.withOpacity(0.1)
                : Colors.grey.shade100,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: widget.message.isMe
                  ? AppColors.primary.withOpacity(0.3)
                  : Colors.grey.shade300,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.link,
                    size: 16,
                    color: widget.message.isMe
                        ? AppColors.primary
                        : AppColors.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _getDomainFromUrl(firstLink),
                      style: TextStyle(
                        fontSize: AppSizes.fontS,
                        fontWeight: FontWeight.w600,
                        color: widget.message.isMe
                            ? AppColors.primary
                            : AppColors.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Icon(
                    Icons.open_in_new,
                    size: 14,
                    color: widget.message.isMe
                        ? AppColors.primary.withOpacity(0.7)
                        : AppColors.textSecondary,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                firstLink,
                style: TextStyle(
                  fontSize: AppSizes.fontXS,
                  color: widget.message.isMe
                      ? AppColors.textLight.withOpacity(0.8)
                      : AppColors.textSecondary,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      );
    });
  }

  Widget _buildPreviewImage(String imageUrl) {
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(11)),
      child: CachedNetworkImage(
        imageUrl: imageUrl,
        height: 150,
        width: double.infinity,
        fit: BoxFit.cover,
        placeholder: (context, url) => Container(
          height: 150,
          color: Colors.grey.shade200,
          child: const Center(
            child: CircularProgressIndicator(),
          ),
        ),
        errorWidget: (context, url, error) => Container(
          height: 150,
          color: Colors.grey.shade200,
          child: const Icon(
            Icons.broken_image,
            size: 40,
            color: Colors.grey,
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewContent(UrlPreview preview) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (preview.siteName != null) ...[
            Text(
              preview.siteName!,
              style: TextStyle(
                fontSize: 12,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w500,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 4),
          ],
          Text(
            preview.title,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: Colors.black87,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          if (preview.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              preview.description,
              style: TextStyle(
                fontSize: 12,
                color: Colors.grey.shade700,
                height: 1.3,
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          const SizedBox(height: 8),
          Text(
            _getDomainFromUrl(preview.url),
            style: TextStyle(
              fontSize: 11,
              color: Colors.blue.shade600,
              fontWeight: FontWeight.w500,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  bool _hasLinks(String text) =>
      UrlPreviewService.urlMatches(text).isNotEmpty;

  List<String> _extractLinks(String text) {
    final links = <String>[];

    for (final url in UrlPreviewService.findUrls(text)) {
      links.add(url);
      debugPrint('🔗 Extracted URL: $url');
    }
    debugPrint('🔗 Total URLs extracted: ${links.length}');

    return links;
  }

  String _getDomainFromUrl(String url) {
    try {
      final uri = Uri.parse(url);
      return uri.host;
    } catch (e) {
      return 'Link';
    }
  }

  static const List<String> _reactionEmojis = [
    '👍',
    '❤️',
    '😂',
    '😮',
    '😢',
    '🙏',
  ];

  /// Floating emoji strip shown atop the message-options sheet.
  Widget _buildReactionBar() {
    String myId = '';
    try {
      myId = Get.find<ChatController>().myDeviceId;
    } catch (_) {}
    final myEmoji = widget.message.reactions[myId];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.grey[100],
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: Colors.grey.shade300),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: _reactionEmojis.map((emoji) {
          final selected = myEmoji == emoji;
          return GestureDetector(
            onTap: () {
              Get.back();
              try {
                Get.find<ChatController>()
                    .toggleReaction(widget.message, emoji);
              } catch (e) {
                debugPrint('⚠️ Reaction failed: $e');
              }
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              decoration: selected
                  ? BoxDecoration(
                      color: AppColors.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(16),
                    )
                  : null,
              child: Text(
                emoji,
                style: TextStyle(fontSize: selected ? 28 : 24),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  /// Reaction summary pill — groups unique emojis with counts (`👍 2 ❤️ 1`).
  Widget _buildReactionsPill() {
    // Preserve first-seen order like WhatsApp
    final counts = <String, int>{};
    for (final emoji in widget.message.reactions.values) {
      counts[emoji] = (counts[emoji] ?? 0) + 1;
    }
    if (counts.isEmpty) return const SizedBox.shrink();

    return GestureDetector(
      onTap: _showReactorsSheet,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.grey.shade300),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.08),
              blurRadius: 3,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final entry in counts.entries) ...[
              Text(entry.key, style: const TextStyle(fontSize: 13)),
              if (entry.value > 1)
                Padding(
                  padding: const EdgeInsets.only(left: 2, right: 4),
                  child: Text(
                    '${entry.value}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Colors.grey[700],
                    ),
                  ),
                )
              else
                const SizedBox(width: 4),
            ],
          ],
        ),
      ),
    );
  }

  /// Who-reacted sheet: each reactor's name and emoji.
  void _showReactorsSheet() {
    String myId = '';
    String peerName = 'Unknown';
    try {
      final cc = Get.find<ChatController>();
      myId = cc.myDeviceId;
      if (cc.displayName.value.isNotEmpty) peerName = cc.displayName.value;
    } catch (_) {}
    Get.bottomSheet(
      Container(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.shade300,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 16),
            for (final e in widget.message.reactions.entries)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Text(e.value, style: const TextStyle(fontSize: 22)),
                title: Text(
                  e.key == myId ? 'You' : peerName,
                  style: const TextStyle(fontSize: 15),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Resolve the owning ChatController if the chat screen is mounted —
  /// delete/edit actions need it; reactions/reply tolerate its absence.
  ChatController? _tryFindChatController() {
    try {
      return Get.find<ChatController>();
    } catch (_) {
      return null;
    }
  }

  /// WhatsApp-style confirm for the irreversible "Delete for Everyone".
  void _confirmDeleteForEveryone(BuildContext context) {
    final controller = _tryFindChatController();
    if (controller == null) return;
    Get.dialog(
      AlertDialog(
        title: const Text('Delete message?'),
        content: const Text(
          'This message will be deleted for everyone in this chat.',
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Get.back();
              controller.deleteMessageForEveryone(widget.message.id);
            },
            child: const Text(
              'Delete for Everyone',
              style: TextStyle(color: Colors.red),
            ),
          ),
        ],
      ),
    );
  }

  void _showMessageOptions(BuildContext context, bool hasLinks) {
    final links = _extractLinks(widget.message.content);
    final isDeleted = widget.message.isDeletedForEveryone;
    final chatController = _tryFindChatController();
    final canEdit = !isDeleted &&
        chatController != null &&
        chatController.canEditMessage(widget.message);

    Get.bottomSheet(
      Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: const EdgeInsets.all(20),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Emoji reaction bar (WhatsApp-style)
              if (!isDeleted &&
                  !widget.message.isCall &&
                  widget.message.type != MessageType.system) ...[
                Center(child: _buildReactionBar()),
                const SizedBox(height: 16),
              ],

              // // Header
              // Text(
              //   'Message Options',
              //   style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              // ),
              // const SizedBox(height: 16),

              // // Message preview
              // Container(
              //   padding: const EdgeInsets.all(12),
              //   decoration: BoxDecoration(
              //     color: Colors.grey[100],
              //     borderRadius: BorderRadius.circular(8),
              //   ),
              //   child: Text(
              //     widget.message.content,
              //     style: const TextStyle(fontSize: 14),
              //     maxLines: 3,
              //     overflow: TextOverflow.ellipsis,
              //   ),
              // ),
              // const SizedBox(height: 20),

              // Reply button - not on call cards (nothing meaningful to quote)
              if (!isDeleted && !widget.message.isCall) ...[
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Get.back();
                      try {
                        final chatController = Get.find<ChatController>();
                        chatController.startReply(widget.message);
                      } catch (e) {
                        debugPrint('⚠️ Could not start reply: $e');
                        Get.snackbar(
                          'Error',
                          'Could not reply to message',
                          snackPosition: SnackPosition.TOP,
                          backgroundColor: Colors.red.shade100,
                        );
                      }
                    },
                    icon: const Icon(
                      Icons.reply,
                      size: 18,
                      color: Colors.white,
                    ),
                    label: const Text('Reply'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],

              // Action buttons — hidden once the message is tombstoned
              if (!isDeleted && hasLinks && links.isNotEmpty) ...[
                // Link actions only
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () {
                          Get.back();
                          _openLink(links.first);
                        },
                        icon: const Icon(Icons.open_in_new),
                        label: const Text('Open Link'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.blue,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () {
                          Get.back();
                          _copyLink(links.first);
                        },
                        icon: const Icon(Icons.copy),
                        label: const Text('Copy Link'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.green,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                      ),
                    ),
                  ],
                ),
              ] else if (!isDeleted) ...[
                // Text copy only (when no links)
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Get.back();
                      _copyText(widget.message.content);
                    },
                    icon: const Icon(
                      Icons.copy,
                      color: Colors.white,
                    ),
                    label: const Text('Copy Text'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.grey[600],
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),

              // Edit — own text messages inside the 15-minute window only
              if (canEdit) ...[
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Get.back();
                      chatController.startEdit(widget.message);
                    },
                    icon: const Icon(
                      Icons.edit_outlined,
                      size: 18,
                      color: Colors.white,
                    ),
                    label: const Text('Edit'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],

              // Delete for Everyone — own, non-deleted messages only
              if (widget.message.isMe && !isDeleted) ...[
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Get.back();
                      _confirmDeleteForEveryone(context);
                    },
                    icon: const Icon(
                      Icons.delete_forever_outlined,
                      size: 18,
                      color: Colors.white,
                    ),
                    label: const Text('Delete for Everyone'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.red.shade600,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],

              // Delete for Me — always available (including tombstones)
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Get.back();
                    chatController
                        ?.deleteMessageForMe(widget.message.id);
                  },
                  icon: const Icon(
                    Icons.delete_outline,
                    size: 18,
                    color: Colors.red,
                  ),
                  label: const Text('Delete for Me'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red.shade50,
                    foregroundColor: Colors.red.shade700,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    elevation: 0,
                  ),
                ),
              ),

              // Report message button
              if (!isDeleted && !widget.message.isMe) ...[
                const SizedBox(height: 4),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      Get.back();
                      ReportBottomSheet.show(
                        targetType: 'message',
                        targetId: widget.message.id,
                      );
                    },
                    icon: const Icon(
                      Icons.flag_outlined,
                      size: 18,
                      color: Colors.red,
                    ),
                    label: const Text('Report Message'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.red.shade50,
                      foregroundColor: Colors.red.shade700,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      elevation: 0,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      isScrollControlled: true,
    );
  }

  void _openLink(String url) async {
    try {
      final uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
        );
        debugPrint('✅ Launched URL: $url');
      } else {
        // Fallback: copy to clipboard and show dialog
        await Clipboard.setData(ClipboardData(text: url));
        Get.snackbar(
          'Cannot Open Link',
          'Link copied to clipboard. Please open it manually in your browser.',
          snackPosition: SnackPosition.TOP,
          duration: const Duration(seconds: 3),
          backgroundColor: Colors.orange.shade100,
          colorText: Colors.orange.shade800,
        );
        debugPrint('⚠️ Could not launch URL: $url');
      }
    } catch (e) {
      // Error handling: copy to clipboard and show dialog
      await Clipboard.setData(ClipboardData(text: url));
      Get.snackbar(
        'Error Opening Link',
        'Link copied to clipboard. Please open it manually in your browser.',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 3),
        backgroundColor: Colors.red.shade100,
        colorText: Colors.red.shade800,
      );
      debugPrint('❌ Error launching URL: $url - $e');
    }
  }

  /// Launch URL directly (for inline clickable links)
  Future<void> _launchUrl(String url) async {
    try {
      final uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
        );
        debugPrint('✅ Launched URL: $url');
      } else {
        // Fallback to copy method
        _openLink(url);
      }
    } catch (e) {
      // Fallback to copy method
      _openLink(url);
    }
  }

  void _copyLink(String url) {
    Clipboard.setData(ClipboardData(text: url));
    Get.snackbar(
      'Copied',
      'Link copied to clipboard',
      snackPosition: SnackPosition.TOP,
      duration: const Duration(seconds: 2),
    );
  }

  void _copyText(String text) {
    Clipboard.setData(ClipboardData(text: text));
    Get.snackbar(
      'Copied',
      'Text copied to clipboard',
      snackPosition: SnackPosition.TOP,
      duration: const Duration(seconds: 2),
    );
  }

  Widget _buildStatusIcon(MessageStatus status) {
    switch (status) {
      case MessageStatus.sending:
        return Icon(
          Icons.access_time,
          size: 14,
          color: AppColors.textPrimary.withValues(alpha: 0.7),
        );
      case MessageStatus.sent:
        return Icon(
          Icons.check,
          size: 14,
          color: AppColors.textPrimary.withValues(alpha: 0.7),
        );
      case MessageStatus.delivered:
        return Icon(
          Icons.done_all,
          size: 14,
          color: AppColors.textPrimary.withValues(alpha: 0.7),
        );
      case MessageStatus.read:
        return Icon(
          Icons.done_all,
          size: 14,
          color: Colors.blue, // Blue color for read messages (WhatsApp style)
        );
      case MessageStatus.failed:
        // WhatsApp-style red "!" badge — pairs with the resend button.
        return Container(
          width: 14,
          height: 14,
          decoration: const BoxDecoration(
            color: Colors.red,
            shape: BoxShape.circle,
          ),
          child: const Icon(
            Icons.priority_high,
            size: 10,
            color: Colors.white,
          ),
        );
    }
  }

  Widget _buildQuotedBubble() {
    if (widget.message.replyTo == null) return const SizedBox.shrink();

    return QuotedMessageBubble(
      replyTo: widget.message.replyTo!,
      onTap: () {
        // Get the chat controller and scroll to the original message
        final chatController = Get.find<ChatController>();
        chatController.scrollToMessage(widget.message.replyTo!.messageId);
      },
    );
  }
}

/// Gunzip-decompresses [bytes]. Runs in a background isolate via [compute].
Uint8List _gunzipBytes(Uint8List bytes) {
  try {
    return Uint8List.fromList(GZipCodec().decode(bytes));
  } catch (_) {
    return bytes;
  }
}

/// Draws the WhatsApp-style view-once ring: a circle outline with a small
/// gap (like an unwound wrapper). [gapAtTop] places the gap at 12 o'clock;
/// opened tiles flip it to the bottom for the "unwrapped" look.
class _ViewOnceRingPainter extends CustomPainter {
  final Color color;
  final bool gapAtTop;

  _ViewOnceRingPainter({required this.color, this.gapAtTop = true});

  @override
  void paint(Canvas canvas, Size size) {
    const gap = math.pi * 0.28; // ~50° opening
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;
    final rect = Offset.zero & size;
    final center = rect.center;
    final radius = (size.shortestSide / 2) - paint.strokeWidth;
    final top = -math.pi / 2;
    final start = gapAtTop ? top + gap / 2 : top + math.pi + gap / 2;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      start,
      math.pi * 2 - gap,
      false,
      paint,
    );
  }

  @override
  bool shouldRepaint(_ViewOnceRingPainter old) =>
      old.color != color || old.gapAtTop != gapAtTop;
}
