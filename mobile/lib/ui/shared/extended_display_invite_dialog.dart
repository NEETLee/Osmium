import 'package:flutter/material.dart';

import '../../services/signaling/signaling_client.dart';

Future<bool> showExtendedDisplayInviteDialog(
  BuildContext context,
  ExtendedDisplayInviteEvent invite, {
  required int width,
  required int height,
  required int refreshRate,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      final theme = Theme.of(dialogContext);
      return AlertDialog(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '无线扩展显示器',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(invite.hostDeviceName),
          ],
        ),
        content: Text(
          '${invite.hostDeviceName}请求将本设备作为 Windows 无线扩展显示器。\n\n'
          '屏幕规格：$width × $height @ ${refreshRate}Hz\n'
          '退出连接后，该虚拟显示器将自动从电脑移除。',
          style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认作为扩展屏'),
          ),
        ],
      );
    },
  );
  return result == true;
}
