import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../core/constants/app_colors.dart';
import '../../core/constants/app_sizes.dart';
import '../../core/services/forward_service.dart';
import '../../core/services/local_storage_service.dart';
import '../../core/utils/string_utils.dart';
import '../../storage/models/chat_entity.dart';
import '../../widgets/vant_avatar.dart';
import '../chat/chat_message_model.dart';
import '../chat_list/chat_list_controller.dart';
import '../chat_list/chat_list_model.dart';

/// "Forward to..." picker — select up to [ForwardService.maxForwardTargets]
/// chats/groups, optionally type a note, then send.
class ForwardPickerScreen extends StatefulWidget {
  const ForwardPickerScreen({super.key, required this.messages});

  /// Messages being forwarded — sent to every selected target in
  /// chronological order.
  final List<ChatMessageModel> messages;

  @override
  State<ForwardPickerScreen> createState() => _ForwardPickerScreenState();
}

class _ForwardPickerScreenState extends State<ForwardPickerScreen> {
  final _searchController = TextEditingController();
  final _noteController = TextEditingController();
  final _selected = <String>{};
  String _query = '';
  bool _sending = false;

  @override
  void dispose() {
    _searchController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  List<ChatListModel> _candidates() {
    final chats = Get.find<ChatListController>().chats;
    final q = _query.trim().toLowerCase();
    return chats
        .where((c) =>
            q.isEmpty || c.userName.toLowerCase().contains(q))
        .toList();
  }

  void _toggle(String chatId) {
    setState(() {
      if (!_selected.remove(chatId)) {
        if (_selected.length >= ForwardService.maxForwardTargets) {
          Get.snackbar(
            'Limit reached',
            'You can forward to at most '
                '${ForwardService.maxForwardTargets} chats.',
            snackPosition: SnackPosition.TOP,
            duration: const Duration(seconds: 2),
          );
          return;
        }
        _selected.add(chatId);
      }
    });
  }

  Future<void> _send() async {
    if (_selected.isEmpty || _sending) return;
    setState(() => _sending = true);

    final storage = Get.find<LocalStorageService>();
    final targets = _selected
        .map((id) => storage.getChat(id))
        .whereType<ChatEntity>()
        .toList();

    final forwardService = Get.isRegistered<ForwardService>()
        ? Get.find<ForwardService>()
        : Get.put(ForwardService());

    final summary = await forwardService.forwardMessages(
      messages: widget.messages,
      targets: targets,
      note: _noteController.text,
    );

    if (!mounted) return;

    final targetCount = targets.length;
    if (summary.failedCount == 0) {
      Get.snackbar(
        'Forwarded',
        targetCount == 1
            ? 'Message forwarded to ${targets.first.userName}'
            : 'Forwarded to $targetCount chats',
        snackPosition: SnackPosition.TOP,
        duration: const Duration(seconds: 2),
      );
    } else {
      Get.snackbar(
        'Partially forwarded',
        '${summary.sentCount} sent, ${summary.failedCount} failed. '
            '${summary.failureHint ?? ''}'.trim(),
        snackPosition: SnackPosition.TOP,
        backgroundColor: Colors.orange.shade100,
        duration: const Duration(seconds: 3),
      );
    }
    Get.back();
  }

  @override
  Widget build(BuildContext context) {
    final candidates = _candidates();
    final messageCount = widget.messages.length;

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: AppColors.surface,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.close, color: Colors.black),
          onPressed: () => Get.back(),
        ),
        title: Text(
          messageCount == 1 ? 'Forward message to…' : 'Forward $messageCount messages to…',
          style: const TextStyle(
            color: Colors.black,
            fontSize: AppSizes.fontM,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSizes.paddingM,
              vertical: AppSizes.paddingS,
            ),
            child: TextField(
              controller: _searchController,
              onChanged: (v) => setState(() => _query = v),
              decoration: InputDecoration(
                hintText: 'Search',
                prefixIcon: const Icon(Icons.search, color: Colors.grey),
                filled: true,
                fillColor: Colors.grey.shade100,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none,
                ),
                contentPadding:
                    const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
              ),
            ),
          ),
          Expanded(
            child: candidates.isEmpty
                ? const Center(
                    child: Text('No chats found',
                        style: TextStyle(color: Colors.grey)),
                  )
                : ListView.builder(
                    itemCount: candidates.length,
                    itemBuilder: (context, i) {
                      final chat = candidates[i];
                      final isSelected = _selected.contains(chat.id);
                      final name = chat.userName.isNotEmpty
                          ? chat.userName
                          : StringUtils.generateFriendlyName(chat.id);
                      return ListTile(
                        onTap: () => _toggle(chat.id),
                        leading: Stack(
                          children: [
                            VantAvatar(
                              userId: chat.isGroup ? null : chat.id,
                              name: name,
                              avatarUrl: chat.avatarUrl,
                              size: 44,
                              isGroup: chat.isGroup,
                              borderRadius: 22,
                            ),
                            if (isSelected)
                              Positioned(
                                right: 0,
                                bottom: 0,
                                child: Container(
                                  decoration: const BoxDecoration(
                                    color: AppColors.primary,
                                    shape: BoxShape.circle,
                                  ),
                                  padding: const EdgeInsets.all(2),
                                  child: const Icon(
                                    Icons.check,
                                    size: 12,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        title: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.black,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: chat.isGroup
                            ? const Text('Group',
                                style: TextStyle(
                                    color: Colors.grey, fontSize: 12))
                            : null,
                        trailing: Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: isSelected
                                  ? AppColors.primary
                                  : Colors.grey.shade400,
                              width: 2,
                            ),
                            color: isSelected
                                ? AppColors.primary
                                : Colors.transparent,
                          ),
                          child: isSelected
                              ? const Icon(Icons.check,
                                  size: 14, color: Colors.white)
                              : null,
                        ),
                      );
                    },
                  ),
          ),
          const Divider(height: 1),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSizes.paddingM,
                vertical: AppSizes.paddingS,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _noteController,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: InputDecoration(
                        hintText: 'Add a message…',
                        filled: true,
                        fillColor: Colors.grey.shade100,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                            vertical: 10, horizontal: 16),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: _selected.isEmpty || _sending ? null : _send,
                    child: Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _selected.isEmpty
                            ? Colors.grey.shade300
                            : AppColors.primary,
                      ),
                      child: _sending
                          ? const Padding(
                              padding: EdgeInsets.all(12),
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.send, color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
