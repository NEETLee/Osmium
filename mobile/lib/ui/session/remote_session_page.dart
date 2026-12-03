import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/account_models.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/models/remote_session_profile.dart';
import '../../services/session/remote_chat_service.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../auth/captcha_webview_page.dart';
import 'widgets/session_signals.dart';
import 'widgets/session_view.dart';
import 'widgets/virtual_keyboard_overlay.dart';

class RemoteSessionPage extends ConsumerStatefulWidget {
  const RemoteSessionPage({super.key, required this.request});

  final SessionConnectRequest request;

  @override
  ConsumerState<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends ConsumerState<RemoteSessionPage> {
  late final RemoteSessionController _session;
  late final SessionSignals _signals;
  StreamSubscription<RemoteChatPopupEvent>? _chatPopupSub;
  bool _panelOpen = false;
  bool _chatOpen = false;
  KeyboardOverlayMode _keyboardMode = KeyboardOverlayMode.none;

  @override
  void initState() {
    super.initState();
    final app = ref.read(appControllerProvider);
    final deviceId = widget.request.targetDeviceId;
    final profile = app.sessionProfileFor(deviceId);
    _session = RemoteSessionController(
      engine: ref.read(osmiumEngineProvider),
      platformBridge: ref.read(platformBridgeProvider),
      signaling: ref.read(signalingClientProvider),
      initialSettings: profile.apply(app.settings),
      profile: profile,
      onProfileChanged: (p) => app.saveSessionProfile(deviceId, p),
      solveCaptcha: _solveCaptcha,
      refreshAuthToken: app.refreshLtokenForRemoteConnect,
      onDesktopWallpaperReceived: (deviceId, bytes) {
        app.saveDeviceWallpaper(deviceId, bytes);
      },
    );
    _signals = SessionSignals(_session);
    _session.chatService.addListener(_onChatServiceChanged);
    _chatPopupSub = _session.chatService.popupRequestedStream.listen((evt) {
      if (!mounted) return;
      if (evt.triggeredByPeer && _session.settings.enableRemoteChat) {
        if (!_chatOpen) {
          setState(() {
            _panelOpen = false;
            _keyboardMode = KeyboardOverlayMode.none;
            _chatOpen = true;
          });
        }
      }
    });

    scheduleMicrotask(_startConnect);
  }

  void _onChatServiceChanged() {
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _startConnect() async {
    final app = ref.read(appControllerProvider);
    app.recordConnectionHistory(
      deviceId: widget.request.targetDeviceId,
      deviceName: widget.request.targetDeviceName,
      savedAccessCode: widget.request.sameAccount
          ? ''
          : widget.request.accessCode,
      sameAccount: widget.request.sameAccount,
    );
    String ltoken = app.accountService.currentLtoken;
    final sess = app.accountService.session;
    if (app.accountService.isLoggedIn &&
        (ltoken.isEmpty ||
            sess == null ||
            sess.isLtokenExpiringSoon ||
            !app.signaling.isAccountAuthenticated)) {
      ltoken = (await app.refreshLtokenForRemoteConnect()) ??
          app.accountService.currentLtoken;
    } else {
      await app.accountService.ensureAuthenticated();
      ltoken = app.accountService.currentLtoken;
    }
    if (!mounted) return;
    await _session.connect(
      widget.request,
      ltoken: ltoken,
    );
  }

  Future<bool> _solveCaptcha(AccountChallengeInfo challenge) async {
    if (!mounted) return false;
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (_) => CaptchaWebViewPage(
          challenge: challenge,
          accountService: ref.read(accountServiceProvider),
        ),
      ),
    );
    return result != null;
  }

  @override
  void dispose() {
    unawaited(_chatPopupSub?.cancel());
    _session.chatService.removeListener(_onChatServiceChanged);
    _signals.dispose();
    _session.dispose();
    super.dispose();
  }

  Future<void> _exitSession() async {
    await _session.disconnect();
    if (mounted) Navigator.of(context).pop();
  }

  void _updateSettings(OsmiumSettings next) {
    final changed = RemoteSessionProfile.diff(_session.settings, next);
    _session.applySettings(next);
    if (changed.isEmpty) return;
    final app = ref.read(appControllerProvider);
    _session.profile.settings.addAll(changed);
    app.saveSessionProfile(widget.request.targetDeviceId, _session.profile);
    app.updateSettingsFromSession(changed);
    setState(() {});
  }

  void _toggleControlMode() {
    final cur = _session.settings;
    final nextMode = cur.controlMode == ControlMode.directTouch
        ? ControlMode.precisionMouse
        : ControlMode.directTouch;
    _updateSettings(cur.copyWith(controlMode: nextMode));
  }

  void _openPanel() {
    setState(() {
      _keyboardMode = KeyboardOverlayMode.none;
      _panelOpen = true;
    });
  }

  void _closePanel() {
    if (_panelOpen) setState(() => _panelOpen = false);
  }

  void _setKeyboardMode(KeyboardOverlayMode mode) {
    setState(() {
      if (mode != KeyboardOverlayMode.none) {
        _panelOpen = false;
        _chatOpen = false;
      }
      _keyboardMode = mode;
    });
  }

  void _openChat() {
    if (!_session.settings.enableRemoteChat) {
      _session.showToast('请在「我的」设置中开启远程聊天');
      return;
    }
    if (!_session.chatService.isChatSupportedByPeer) {
      _session.showToast('对方暂不支持远程聊天');
      return;
    }
    setState(() {
      _panelOpen = false;
      _keyboardMode = KeyboardOverlayMode.none;
      _chatOpen = true;
    });
    unawaited(_session.chatService.openChat());
  }

  void _closeChat() {
    if (_chatOpen) setState(() => _chatOpen = false);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(
      appControllerProvider.select((a) => a.settings.enableRemoteChat),
      (prev, next) {
        if (next != _session.settings.enableRemoteChat) {
          _session.applySettings(
            _session.settings.copyWith(enableRemoteChat: next),
          );
          if (!next && _chatOpen && mounted) {
            setState(() => _chatOpen = false);
          }
        }
      },
    );

    final settings = _session.settings;
    final chatSvc = _session.chatService;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_chatOpen) {
          _closeChat();
          return;
        }
        if (_panelOpen) {
          _closePanel();
          return;
        }
        if (_keyboardMode != KeyboardOverlayMode.none) {
          setState(() => _keyboardMode = KeyboardOverlayMode.none);
          return;
        }
        await _exitSession();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: SessionView(
          controller: _session,
          signals: _signals,
          settings: settings,
          panelOpen: _panelOpen,
          keyboardMode: _keyboardMode,
          chatOpen: _chatOpen,
          chatUnreadCount: chatSvc.unreadCount,
          chatSupported: chatSvc.isChatSupportedByPeer,
          onOpenPanel: _openPanel,
          onClosePanel: _closePanel,
          onOpenChat: _openChat,
          onCloseChat: _closeChat,
          onToggleControlMode: _toggleControlMode,
          onKeyboardModeChanged: _setKeyboardMode,
          onSettingsChanged: _updateSettings,
          onDisconnect: _exitSession,
          onRetry: _startConnect,
        ),
      ),
    );
  }
}
