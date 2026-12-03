import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../services/session/host_session_controller.dart';
import '../../services/signaling/signaling_client.dart';
import '../../state/app_controller.dart';
import '../shared/remote_chat_dialog.dart';
import '../shell/shell_scope.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/glass_focus.dart';
import '../widgets/osmium_card.dart';
import '../widgets/osmium_dialogs.dart';
import '../widgets/osmium_page.dart';
import 'device_hero.dart';

/// Mirrors the Windows RemoteHomePage: header, wallpaper hero with the host
/// dock, and the quick-launch shortcut box.
class LocalDevicePage extends ConsumerStatefulWidget {
  const LocalDevicePage({super.key});

  @override
  ConsumerState<LocalDevicePage> createState() => _LocalDevicePageState();
}

class _LocalDevicePageState extends ConsumerState<LocalDevicePage> {
  late final _wallpaper = ref
      .read(platformBridgeProvider)
      .desktopWallpaperPath();
  bool _invitingExtDisplay = false;

  Future<void> _showAddExtendedDisplayPicker(
    BuildContext context,
    AppController app,
  ) async {
    if (_invitingExtDisplay) return;
    if (!app.isLoggedIn) {
      OsmiumToast.show(context, '请先登录账户后再使用无线扩展显示器');
      return;
    }
    final candidates = app.accountDevices
        .where(
          (d) =>
              d.isOnline &&
              AppController.canBeExtendedDisplayClient(d) &&
              !app.host.isDeviceExtendedDisplayActive(d.deviceId),
        )
        .toList();
    if (candidates.isEmpty) {
      await showOsmiumAlert(
        context,
        title: '暂无可用扩展屏设备',
        message: '请确保同一账号下的手机、平板或另一台 Mac 已打开 Osmium 并处于在线状态。',
      );
      return;
    }

    final picked = await showMacosSheet<AccountDeviceDto>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => _ExtendedDisplayPickerSheet(candidates: candidates),
    );
    if (picked == null || !mounted) return;
    await _inviteDevice(app, picked);
  }

  Future<void> _inviteDevice(
    AppController app,
    AccountDeviceDto device,
  ) async {
    if (_invitingExtDisplay) return;
    setState(() => _invitingExtDisplay = true);
    OsmiumToast.show(context, '已向「${device.displayName}」发送扩展屏邀请，请在目标设备确认…');
    try {
      final res = await app.inviteDeviceAsExtendedDisplay(device);
      if (!mounted) return;
      if (res.ok) {
        if (res.code == 'ALREADY_CONNECTED') {
          OsmiumToast.show(context, '「${device.displayName}」已作为扩展屏连接');
        } else {
          OsmiumToast.show(context, '「${device.displayName}」已接受，正在建立扩展屏…');
        }
      } else {
        OsmiumToast.show(context, res.message);
      }
    } finally {
      if (mounted) setState(() => _invitingExtDisplay = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final host = app.host;
    final s = app.settings;
    final shell = ShellScope.of(context);
    void assist() => shell.navigate(ShellDestination.connect);
    void hostSettings() => shell.navigate(ShellDestination.hostSettings);

    return OsmiumPage(
      title: '本机',
      spacing: 18,
      children: [
        ListenableBuilder(
          listenable: host,
          builder: (context, _) => DeviceHeader(
            name: app.initialized ? app.identity.deviceName : '—',
            online: app.signalingState == SignalingConnectionState.connected,
            controlled: host.streaming,
            menu: [
              MacosPulldownMenuItem(title: const Text('打开远程协助'), onTap: assist),
              MacosPulldownMenuItem(
                title: const Text('采集与安全'),
                onTap: hostSettings,
              ),
              MacosPulldownMenuItem(
                title: const Text('重命名设备'),
                enabled: app.initialized,
                onTap: () async {
                  final name = await showOsmiumTextInput(
                    context,
                    title: '重命名设备',
                    initial: app.identity.deviceName,
                    maxLength: 32,
                  );
                  if (name != null) await app.renameSelf(name);
                },
              ),
              const MacosPulldownMenuDivider(),
              MacosPulldownMenuItem(
                title: Text(host.enabled ? '关闭允许远程协助' : '开启允许远程协助'),
                enabled: app.initialized && !host.changing,
                onTap: () => host.setEnabled(!host.enabled),
              ),
              MacosPulldownMenuItem(
                title: const Text('重新连接设备'),
                onTap: app.retrySignaling,
              ),
            ],
          ),
        ),
        ListenableBuilder(
          listenable: Listenable.merge([host, app.remoteChat]),
          builder: (context, _) {
            final request = host.controllerRequest;
            if (!host.streaming || request == null) {
              return const SizedBox.shrink();
            }
            final chat = app.remoteChat;
            final chatEnabled = app.settings.enableRemoteChat;
            final chatSupported =
                chat.isSessionActive && chat.isChatSupportedByPeer;
            final canOpenChat = chatEnabled && chatSupported;
            final unread = chat.unreadCount;
            final chatTooltip = !chatEnabled
                ? '已在设置中关闭远程聊天'
                : !chatSupported
                ? '对方客户端版本暂不支持远程聊天'
                : '打开端对端远程聊天';
            final canBlock =
                app.isLoggedIn &&
                (request.controllerUserId ?? '').isNotEmpty &&
                !app.isSameAccountController(request);
            return OsmiumCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2,
                      children: [
                        Text(
                          _headline(app, request),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        Text(
                          DeviceIdentity.formatDeviceId(request.clientId),
                          style: TextStyle(
                            fontSize: 13,
                            color: OsmiumMacTheme.secondaryText(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  MacosTooltip(
                    message: chatTooltip,
                    child: OsmiumButton(
                      secondary: true,
                      onPressed: canOpenChat
                          ? () {
                              unawaited(chat.openChat());
                              unawaited(
                                showRemoteChatDialog(
                                  context,
                                  chatService: chat,
                                  platformBridge: app.platformBridge,
                                ),
                              );
                            }
                          : null,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6,
                        children: [
                          const Icon(CupertinoIcons.chat_bubble_2, size: 14),
                          const Text('远程聊天'),
                          if (unread > 0)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: OsmiumMacTheme.danger,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                unread > 99 ? '99+' : '$unread',
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFFFFFFFF),
                                  fontFeatures: OsmiumMacTheme.tabular,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  OsmiumButton(
                    secondary: true,
                    onPressed: host.disconnect,
                    child: const Text('立即断开'),
                  ),
                  if (canBlock)
                    OsmiumButton(
                      secondary: true,
                      onPressed: app.blacklistHostController,
                      child: const Text('拉黑控制方'),
                    ),
                ],
              ),
            );
          },
        ),
        FutureBuilder(
          future: _wallpaper,
          builder: (context, wallpaper) => ListenableBuilder(
            listenable: host,
            builder: (context, _) => DeviceHero(
              wallpaper: wallpaper.data,
              overlayTitle: switch (host.controllerRequest) {
                final request? when host.streaming => _headline(app, request),
                _ when host.streaming => '本地被控中',
                _ => null,
              },
              overlaySince: host.streamingSince,
              actions: [
                s.hostAllowInputControl
                    ? DockAction(
                        CupertinoIcons.keyboard,
                        '键鼠可控',
                        () => app.updateSettings(
                          s.copyWith(hostAllowInputControl: false),
                        ),
                      )
                    : DockAction(
                        CupertinoIcons.eye,
                        '观看模式',
                        () => app.updateSettings(
                          s.copyWith(hostAllowInputControl: true),
                        ),
                      ),
                DockAction(
                  s.hostCaptureAudio
                      ? CupertinoIcons.speaker_2
                      : CupertinoIcons.speaker_slash,
                  s.hostCaptureAudio ? '声音开启' : '声音关闭',
                  () => app.updateSettings(
                    s.copyWith(hostCaptureAudio: !s.hostCaptureAudio),
                  ),
                ),
                DockAction(
                  CupertinoIcons.slider_horizontal_3,
                  '采集参数',
                  hostSettings,
                ),
                DockAction(
                  CupertinoIcons.bolt_horizontal_circle,
                  '远程协助',
                  assist,
                ),
              ],
              more: [
                MacosPulldownMenuItem(
                  title: const Text('切换接入确认弹窗'),
                  enabled: !host.streaming,
                  onTap: () async {
                    final on = !s.requireApprovalDialog;
                    await app.updateSettings(
                      s.copyWith(requireApprovalDialog: on),
                    );
                    if (context.mounted) {
                      OsmiumToast.show(context, on ? '已开启接入确认弹窗' : '已关闭接入确认弹窗');
                    }
                  },
                ),
                MacosPulldownMenuItem(
                  title: const Text('手柄映射'),
                  onTap: () => shell.navigate(ShellDestination.gamepad),
                ),
                const MacosPulldownMenuDivider(),
                MacosPulldownMenuItem(
                  title: const Text('设置'),
                  onTap: () => shell.navigate(ShellDestination.settings),
                ),
              ],
            ),
          ),
        ),
        ListenableBuilder(
          listenable: host,
          builder: (context, _) => _ExtendedDisplayCard(
            host: host,
            busy: _invitingExtDisplay,
            onAdd: () => _showAddExtendedDisplayPicker(context, app),
            onOpenDisplaySettings: () =>
                ref.read(platformBridgeProvider).openDisplaySettings(),
            onDisconnect: (sessionId) =>
                host.disconnectExtendedDisplay(sessionId),
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            const Text(
              '快速启动',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            _DashedShortcut(
              icon: CupertinoIcons.plus_circle,
              label: '开始远程协助',
              onTap: assist,
            ),
          ],
        ),
      ],
    );
  }
}

/// Windows `HostSessionActiveInfo` naming: device names within one account,
/// account names across accounts.
String _headline(AppController app, IncomingConnectEvent request) {
  String pick(String? value, String fallback) =>
      value == null || value.trim().isEmpty ? fallback : value.trim();
  final localName = app.identity.deviceName;
  final rawController = pick(request.controllerDeviceName, request.clientName);
  if (app.isSameAccountController(request)) {
    final who = pick(
      app.findAccountDevice(request.clientId)?.displayName,
      rawController,
    );
    return '$who正在远控$localName';
  }
  final who = pick(request.controllerUserName, request.clientName);
  return '$who正在远控${pick(app.account?.username, localName)}';
}

class _DashedShortcut extends StatelessWidget {
  const _DashedShortcut({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final secondary = OsmiumMacTheme.secondaryText(context);
    return Semantics(
      button: true,
      label: label,
      child: GlassFocus(
        onActivate: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: CustomPaint(
              painter: _DashedRRectPainter(secondary.withValues(alpha: 0.45)),
              child: SizedBox(
                height: 164,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 8,
                  children: [
                    MacosIcon(icon, size: 22, color: secondary),
                    Text(
                      label,
                      style: TextStyle(fontSize: 13, color: secondary),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Offset.zero & size,
          const Radius.circular(10),
        ).deflate(0.6),
      );
    for (final metric in outline.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 8) {
        canvas.drawPath(metric.extractPath(d, d + 5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRRectPainter old) => old.color != color;
}

class _ExtendedDisplayCard extends StatelessWidget {
  const _ExtendedDisplayCard({
    required this.host,
    required this.busy,
    required this.onAdd,
    required this.onOpenDisplaySettings,
    required this.onDisconnect,
  });

  final HostSessionController host;
  final bool busy;
  final VoidCallback onAdd;
  final VoidCallback onOpenDisplaySettings;
  final void Function(String sessionId) onDisconnect;

  @override
  Widget build(BuildContext context) {
    final active = host.activeExtendedDisplays;
    final supported = host.isVirtualDisplaySupported;
    final secondary = OsmiumMacTheme.secondaryText(context);
    final divider = OsmiumMacTheme.divider(context);

    return OsmiumCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Row(
            spacing: 10,
            children: [
              const MacosIcon(CupertinoIcons.rectangle_on_rectangle, size: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Row(
                      spacing: 8,
                      children: [
                        const Text(
                          '无线扩展显示器',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (active.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: OsmiumMacTheme.success.withValues(
                                alpha: 0.14,
                              ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '已连接 ${active.length} 块',
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: OsmiumMacTheme.success,
                              ),
                            ),
                          ),
                      ],
                    ),
                    Text(
                      supported
                          ? '将同账号的手机、平板或另一台 Mac 作为本机的无线扩展屏（最多 8 块）'
                          : '需要 macOS 12.3 及以上版本以创建虚拟扩展显示器',
                      style: TextStyle(fontSize: 12.5, color: secondary),
                    ),
                  ],
                ),
              ),
              OsmiumButton(
                secondary: true,
                onPressed: onOpenDisplaySettings,
                child: const Text('系统显示设置'),
              ),
              OsmiumButton(
                onPressed: supported && !busy ? onAdd : null,
                child: Text(busy ? '邀请中…' : '添加扩展屏'),
              ),
            ],
          ),
          if (active.isNotEmpty) ...[
            Container(height: 1, color: divider),
            for (final item in active)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: divider),
                ),
                child: Row(
                  spacing: 12,
                  children: [
                    const MacosIcon(CupertinoIcons.device_desktop, size: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 2,
                        children: [
                          Text(
                            item.clientDeviceName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${item.width} × ${item.height} · ${item.refreshRate} Hz · 虚拟屏 #${item.slotId}'
                            '${item.streaming ? '' : ' · 正在连接…'}',
                            style: TextStyle(fontSize: 12, color: secondary),
                          ),
                        ],
                      ),
                    ),
                    OsmiumButton(
                      secondary: true,
                      onPressed: () => onDisconnect(item.sessionId),
                      child: const Text('断开'),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _ExtendedDisplayPickerSheet extends StatefulWidget {
  const _ExtendedDisplayPickerSheet({required this.candidates});

  final List<AccountDeviceDto> candidates;

  @override
  State<_ExtendedDisplayPickerSheet> createState() =>
      _ExtendedDisplayPickerSheetState();
}

class _ExtendedDisplayPickerSheetState
    extends State<_ExtendedDisplayPickerSheet> {
  late String _selectedId = widget.candidates.first.deviceId;

  @override
  Widget build(BuildContext context) {
    final secondary = OsmiumMacTheme.secondaryText(context);
    final divider = OsmiumMacTheme.divider(context);
    final selected = widget.candidates.firstWhere(
      (d) => d.deviceId == _selectedId,
      orElse: () => widget.candidates.first,
    );
    return OsmiumSheet(
      title: '选择要作为扩展屏的设备',
      width: 440,
      actions: [
        PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        PushButton(
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(context).pop(selected),
          child: const Text('发送邀请'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          for (final dev in widget.candidates)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _selectedId = dev.deviceId),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: dev.deviceId == _selectedId
                        ? MacosTheme.of(context).primaryColor
                        : divider,
                    width: dev.deviceId == _selectedId ? 1.5 : 1,
                  ),
                ),
                child: Row(
                  spacing: 10,
                  children: [
                    MacosIcon(
                      dev.isComputerDevice
                          ? CupertinoIcons.desktopcomputer
                          : CupertinoIcons.device_phone_portrait,
                      size: 18,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 2,
                        children: [
                          Text(
                            dev.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${dev.osVersion} · ${DeviceIdentity.formatDeviceId(dev.deviceId)}',
                            style: TextStyle(fontSize: 12, color: secondary),
                          ),
                        ],
                      ),
                    ),
                    if (dev.deviceId == _selectedId)
                      MacosIcon(
                        CupertinoIcons.checkmark_circle_fill,
                        size: 16,
                        color: MacosTheme.of(context).primaryColor,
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
