import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/account_models.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../services/announcement/announcement_service.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/signaling_client.dart';
import '../../services/update/android_update_service.dart';
import '../../state/app_controller.dart';
import '../auth/login_page.dart';
import '../auth/qr_login_confirm_page.dart';
import '../connect/connect_tab.dart';
import '../devices/devices_tab.dart';
import '../me/me_tab.dart';
import '../quick_launch/quick_launch_tab.dart';
import '../session/remote_session_page.dart';
import '../shared/announcement_dialog.dart';
import '../shared/extended_display_invite_dialog.dart';
import '../shared/update_dialog.dart';
import '../widgets/osmium_container_route.dart';
import '../widgets/osmium_dock_scope.dart';
import '../widgets/osmium_tab_switcher.dart';

const double _dockHeight = 52;
const double _dockBottomGap = 12;

class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell>
    with WidgetsBindingObserver {
  int _tabIndex = 0;
  final ValueNotifier<bool> _dockHidden = ValueNotifier(false);
  StreamSubscription<void>? _unreachableSub;
  StreamSubscription<String>? _deepLinkSub;
  StreamSubscription<List<ServerAnnouncement>>? _announcementsSub;
  StreamSubscription<ExtendedDisplayInviteEvent>? _extDisplayInviteSub;
  final List<ServerAnnouncement> _announcementQueue = [];
  final Set<String> _queuedAnnouncementIds = {};
  bool _showingAnnouncement = false;
  bool _showingExtDisplayInvite = false;
  bool _unreachableVisible = false;
  bool _handlingDeepLink = false;
  bool _remoteSessionOpen = false;
  bool _checkingForUpdate = false;
  AndroidUpdate? _pendingUpdate;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unreachableSub?.cancel();
    _deepLinkSub?.cancel();
    _announcementsSub?.cancel();
    _extDisplayInviteSub?.cancel();
    _dockHidden.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final app = ref.read(appControllerProvider);
    final bridge = ref.read(platformBridgeProvider);
    _unreachableSub = app.serverUnreachable.listen((_) {
      if (mounted) setState(() => _unreachableVisible = true);
    });
    _deepLinkSub = bridge.deepLinks.listen((link) {
      unawaited(_handleExternalDeepLink(link));
    });
    _announcementsSub = app.signaling.announcementsStream.listen((list) {
      unawaited(_enqueueAnnouncements(list));
    });
    _extDisplayInviteSub = app.signaling.extendedDisplayInviteStream.listen((
      invite,
    ) {
      unawaited(_handleExtendedDisplayInvite(invite));
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await app.initialize();
      if (!mounted) return;
      unawaited(_checkForUpdate());
      unawaited(_fetchStartupAnnouncements(app.signaling.serverUrl));
      final initialLink = await bridge.getInitialDeepLink();
      if (initialLink != null && mounted) {
        await _handleExternalDeepLink(initialLink);
      }
    });
  }

  Future<void> _fetchStartupAnnouncements(String signalingUrl) async {
    try {
      final list = await MobileAnnouncementService.fetchActive(
        signalingUrl: signalingUrl,
      );
      if (mounted && list.isNotEmpty) {
        await _enqueueAnnouncements(list);
      }
    } catch (_) {}
  }

  Future<void> _enqueueAnnouncements(List<ServerAnnouncement> items) async {
    if (!mounted || items.isEmpty) return;
    final dismissed = await MobileAnnouncementService.loadDismissedIds();
    if (!mounted) return;
    for (final item in items) {
      if (item.id.isEmpty || dismissed.contains(item.id)) continue;
      if (_queuedAnnouncementIds.add(item.id)) {
        _announcementQueue.add(item);
      }
    }
    unawaited(_drainAnnouncementQueue());
  }

  Future<void> _drainAnnouncementQueue() async {
    if (_showingAnnouncement || _remoteSessionOpen || !mounted) return;
    while (_announcementQueue.isNotEmpty && !_remoteSessionOpen && mounted) {
      final next = _announcementQueue.removeAt(0);
      _queuedAnnouncementIds.remove(next.id);
      final dismissed = await MobileAnnouncementService.loadDismissedIds();
      if (!mounted || dismissed.contains(next.id)) continue;
      _showingAnnouncement = true;
      try {
        final confirmed = await showServerAnnouncementDialog(context, next);
        if (confirmed) {
          await MobileAnnouncementService.markDismissed(next.id);
        }
      } finally {
        _showingAnnouncement = false;
      }
    }
  }

  Future<void> _handleExtendedDisplayInvite(
    ExtendedDisplayInviteEvent invite,
  ) async {
    if (!mounted) return;
    final app = ref.read(appControllerProvider);
    if (_remoteSessionOpen || _showingExtDisplayInvite) {
      app.signaling.sendExtendedDisplayInviteReply(
        inviteId: invite.inviteId,
        hostDeviceId: invite.hostDeviceId,
        accepted: false,
        reason: 'BUSY',
      );
      return;
    }

    _showingExtDisplayInvite = true;
    try {
      final spec = RemoteSessionController.resolveNativeExtendedDisplaySpec();
      final accepted = await showExtendedDisplayInviteDialog(
        context,
        invite,
        width: spec.width,
        height: spec.height,
        refreshRate: spec.refreshRate,
      );
      if (!mounted) return;

      if (!accepted) {
        app.signaling.sendExtendedDisplayInviteReply(
          inviteId: invite.inviteId,
          hostDeviceId: invite.hostDeviceId,
          accepted: false,
          reason: 'USER_DECLINED',
        );
        return;
      }

      app.signaling.sendExtendedDisplayInviteReply(
        inviteId: invite.inviteId,
        hostDeviceId: invite.hostDeviceId,
        accepted: true,
        displaySpec: {
          'width': spec.width,
          'height': spec.height,
          'refreshRate': spec.refreshRate,
          'inviteId': invite.inviteId,
        },
      );

      await _openSession(
        SessionConnectRequest(
          targetDeviceId: invite.hostDeviceId,
          targetDeviceName: invite.hostDeviceName,
          sameAccount: true,
          extendedDisplay: true,
          extendedDisplayWidth: spec.width,
          extendedDisplayHeight: spec.height,
          extendedDisplayRefreshRate: spec.refreshRate,
          extendedDisplayInviteId: invite.inviteId,
        ),
      );
    } finally {
      _showingExtDisplayInvite = false;
    }
  }

  Future<void> _handleExternalDeepLink(String rawLink) async {
    if (_handlingDeepLink || !mounted) return;
    _handlingDeepLink = true;
    try {
      final app = ref.read(appControllerProvider);
      if (!app.initialized) {
        await app.initialize();
      }
      if (!mounted) return;
      final parsed = QrParsedRequest.tryParseExternalDeepLink(
        rawLink,
        expectedBaseUrl: app.accountService.apiBaseUrl,
      );
      if (parsed == null) return;

      if (!app.isLoggedIn) {
        final loggedIn = await Navigator.of(context).push<bool>(
          MaterialPageRoute(builder: (_) => const LoginPage()),
        );
        if (loggedIn != true || !mounted || !app.isLoggedIn) return;
      }

      await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => QrLoginConfirmPage(request: parsed),
        ),
      );
    } finally {
      _handlingDeepLink = false;
    }
  }

  void _dismissUnreachable() {
    if (!_unreachableVisible) return;
    setState(() => _unreachableVisible = false);
  }

  void _retrySignaling() {
    _dismissUnreachable();
    ref.read(appControllerProvider).retrySignaling();
  }

  Future<void> _openSession(
    SessionConnectRequest request, {
    GlobalKey? sourceKey,
  }) async {
    if (_remoteSessionOpen) return;
    OsmiumHaptics.confirm();
    final route = OsmiumContainerRoute<void>(
      sourceKey: sourceKey,
      pageBuilder: (_) => RemoteSessionPage(request: request),
    );
    _remoteSessionOpen = true;
    try {
      await Navigator.of(context).push<void>(route);
      await route.completed;
    } finally {
      _remoteSessionOpen = false;
      if (mounted) {
        unawaited(_checkForUpdate());
        unawaited(_drainAnnouncementQueue());
      }
    }
  }

  Future<void> _checkForUpdate() async {
    if (_checkingForUpdate) return;
    _checkingForUpdate = true;
    try {
      final bridge = ref.read(platformBridgeProvider);
      final settings = ref.read(settingsRepositoryProvider);
      final installed = await bridge.getAppVersionCode();
      if (!mounted || installed == null) return;
      final update = await AndroidUpdateService.check(
        installed,
        baseUrl: ref.read(accountServiceProvider).apiBaseUrl,
      );
      final lastAnnounced = await settings.loadLastAnnouncedUpdate();
      if (mounted) {
        _pendingUpdate = update?.versionCode == lastAnnounced ? null : update;
      }
    } catch (_) {
      // Background update checks are best effort.
    } finally {
      _checkingForUpdate = false;
    }
    if (mounted) await _showPendingUpdate();
  }

  Future<void> _showPendingUpdate() async {
    final update = _pendingUpdate;
    if (!mounted ||
        update == null ||
        _remoteSessionOpen ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }

    final bridge = ref.read(platformBridgeProvider);
    final settings = ref.read(settingsRepositoryProvider);
    final download = update.apkUri;
    final dialog = showAndroidUpdateDialog(context, update);
    _pendingUpdate = null;
    try {
      await settings.saveLastAnnouncedUpdate(update.versionCode);
    } catch (_) {
      // A preference write failure does not prevent downloading the update.
    }
    if (await dialog &&
        download != null &&
        mounted &&
        !_remoteSessionOpen) {
      final opened = await bridge.openExternalUrl(download.toString());
      if (!opened && mounted && !_remoteSessionOpen) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('无法打开下载链接')));
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final app = ref.read(appControllerProvider);
    if (state == AppLifecycleState.resumed) {
      app.setAppLifecycleState(true);
      unawaited(app.onAppResumed());
      unawaited(_showPendingUpdate());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      app.setAppLifecycleState(false);
    }
  }

  void _selectTab(int index) {
    if (index == _tabIndex) return;
    OsmiumHaptics.selection();
    setState(() => _tabIndex = index);
    ref.read(appControllerProvider).setActiveTab(index);
  }

  void _openConnectTab() => _selectTab(2);
  void _openMeTab() => _selectTab(3);

  @override
  Widget build(BuildContext context) {
    if (ModalRoute.isCurrentOf(context) == true && _pendingUpdate != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_showPendingUpdate());
      });
    }
    final media = MediaQuery.of(context);
    final bottomPad = media.padding.bottom;
    final navBarReserve = bottomPad + _dockBottomGap + _dockHeight + 16;
    final keyboardOpen = media.viewInsets.bottom > 0;
    final colors = MiuixTheme.of(context).colors;

    // The server came back on its own while the alert was up.
    ref.listen(appControllerProvider.select((c) => c.signalingState), (
      _,
      next,
    ) {
      if (next == SignalingConnectionState.connected) _dismissUnreachable();
    });

    // Root scaffold: paints the solid page colour under the tab fade-through
    // (so a switch only fades page content, never dips to the black window)
    // and hosts root popups above the dock.
    return MiuixScaffold(
      content: (_) => OsmiumDockScope(
        hidden: _dockHidden,
        child: Stack(
          children: [
            OsmiumTabSwitcher(
              index: _tabIndex,
              children: [
                DevicesTab(
                  onConnect: _openSession,
                  onOpenConnect: _openConnectTab,
                  onOpenMe: _openMeTab,
                  bottomInset: navBarReserve,
                ),
                QuickLaunchTab(
                  onConnect: _openSession,
                  bottomInset: navBarReserve,
                ),
                ConnectTab(onConnect: _openSession, bottomInset: navBarReserve),
                MeTab(bottomInset: navBarReserve),
              ],
            ),
            Positioned(
              left: 20,
              right: 20,
              bottom: bottomPad + _dockBottomGap,
              child: ValueListenableBuilder<bool>(
                valueListenable: _dockHidden,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(_dockHeight / 2),
                      child: BackdropFilter(
                        filter: OsmiumGlass.filter(24),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(_dockHeight / 2),
                            border: Border.all(
                              color: OsmiumColors.glassBorder(
                                MiuixTheme.of(context).brightness ==
                                    Brightness.dark,
                              ),
                              width: 0.9,
                            ),
                          ),
                          child: MiuixGlassNavigationBar(
                            selectedIndex: _tabIndex,
                            height: _dockHeight,
                            alpha: 0.54,
                            shape: const MiuixGlassShape(
                              cornerRadius: _dockHeight / 2,
                              smoothing: 0.25,
                            ),
                            selectedColor: colors.primary,
                            indicatorColor: colors.primary.withValues(
                              alpha: 0.14,
                            ),
                            indicatorPressedColor: colors.primary.withValues(
                              alpha: 0.20,
                            ),
                            unselectedColor: colors.onSurface.withValues(
                              alpha: 0.56,
                            ),
                            onSelect: _selectTab,
                            items: const [
                              MiuixGlassNavigationItem(
                                icon: Icon(Icons.devices_rounded),
                                label: '设备',
                              ),
                              MiuixGlassNavigationItem(
                                icon: Icon(Icons.apps_rounded),
                                label: '启动',
                              ),
                              MiuixGlassNavigationItem(
                                icon: Icon(Icons.bolt_rounded),
                                label: '连接',
                              ),
                              MiuixGlassNavigationItem(
                                icon: Icon(Icons.person_rounded),
                                label: '我的',
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                builder: (context, hidden, child) {
                  final away = keyboardOpen || hidden;
                  return IgnorePointer(
                    ignoring: away,
                    child: AnimatedSlide(
                      offset: away ? const Offset(0, 1.45) : Offset.zero,
                      duration: OsmiumMotion.durationOr(
                        context,
                        const Duration(milliseconds: 240),
                      ),
                      curve: MiuixMotion.standardDecelerate,
                      child: AnimatedOpacity(
                        opacity: away ? 0 : 1,
                        duration: OsmiumMotion.durationOr(
                          context,
                          const Duration(milliseconds: 180),
                        ),
                        child: child,
                      ),
                    ),
                  );
                },
              ),
            ),
            MiuixOverlayDialog(
              show: _unreachableVisible,
              title: '无法连接服务器',
              onDismissRequest: _dismissUnreachable,
              content: Row(
                children: [
                  Expanded(
                    child: MiuixTextButton(
                      '取消',
                      onPressed: _dismissUnreachable,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: MiuixTextButton(
                      '重试',
                      onPressed: _retrySignaling,
                      colors: MiuixButtonDefaults.buttonColorsPrimary(context),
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
}
