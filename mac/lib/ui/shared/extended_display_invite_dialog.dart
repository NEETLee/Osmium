import 'package:flutter/widgets.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/device_identity.dart';
import '../../services/signaling/signaling_client.dart';

/// Confirmation dialog shown when a same-account host invites this Mac to act
/// as a wireless extended display.
Future<bool> showExtendedDisplayInviteDialog(
  BuildContext context,
  ExtendedDisplayInviteEvent invite,
) async {
  final hostName = invite.hostDeviceName.trim().isNotEmpty
      ? invite.hostDeviceName.trim()
      : DeviceIdentity.formatDeviceId(invite.hostDeviceId);
  final formattedId = DeviceIdentity.formatDeviceId(invite.hostDeviceId);

  final res = await showMacosAlertDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => MacosAlertDialog(
      appIcon: const Image(
        image: AssetImage('assets/images/osmium_logo.png'),
        width: 56,
        height: 56,
      ),
      title: const Text('收到无线扩展屏邀请'),
      message: Text(
        '同账号设备「$hostName」($formattedId) 邀请将此 Mac 作为无线扩展显示器。\n\n接受后将全屏或窗口显示该设备的扩展桌面，是否允许？',
        textAlign: TextAlign.center,
      ),
      primaryButton: PushButton(
        controlSize: ControlSize.large,
        onPressed: () => Navigator.of(ctx).pop(true),
        child: const Text('作为扩展屏连接'),
      ),
      secondaryButton: PushButton(
        controlSize: ControlSize.large,
        secondary: true,
        onPressed: () => Navigator.of(ctx).pop(false),
        child: const Text('拒绝'),
      ),
    ),
  );
  return res == true;
}
