
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/input/hid_key_map.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/gamepad_mapping.dart';
import '../../core/models/host_status.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/models/remote_session_profile.dart';
import '../engine/osmium_engine.dart';
import '../engine/platform_bridge.dart';
import 'gamepad_mouse.dart';
import '../signaling/signaling_client.dart';
import 'aux_channel.dart';
import 'community_relay_connection.dart';
import 'relay_packets.dart';
import 'remote_chat_service.dart';
import 'session_clipboard.dart';

enum SessionPhase {
  idle,
  requesting,
  authenticating,
  negotiatingTransport,
  connectingRelay,
  startingStream,
  streaming,
  ended,
  failed,
}

class SessionConnectRequest {
  const SessionConnectRequest({
    required this.targetDeviceId,
    required this.targetDeviceName,
    this.accessCode = '',
    this.sameAccount = false,
    this.viewOnly = false,
    this.extendedDisplay = false,
    this.extendedDisplayWidth = 0,
    this.extendedDisplayHeight = 0,
    this.extendedDisplayRefreshRate = 0,
    this.extendedDisplayInviteId = '',
  });

  final String targetDeviceId;
  final String targetDeviceName;
  final String accessCode;
  final bool sameAccount;
  final bool viewOnly;
  final bool extendedDisplay;
  final int extendedDisplayWidth;
  final int extendedDisplayHeight;
  final int extendedDisplayRefreshRate;
  final String extendedDisplayInviteId;
}

/// Runs one FFI call that owns a native transport. Production defers it to a
/// worker isolate; tests run it inline against a fake engine.
typedef TransportOpRunner = Future<T> Function<T>(
  int transportAddr,
  FutureOr<T> Function() op,
);

/// Runs a transport-independent FFI call (STUN gather / socket bind).
typedef EngineOpRunner = Future<T> Function<T>(FutureOr<T> Function() op);

Future<T> _defaultTransportOpRunner<T>(
  int transportAddr,
  FutureOr<T> Function() op,
) => Isolate.run(op);

Future<T> _defaultEngineOpRunner<T>(FutureOr<T> Function() op) =>
    Isolate.run(op);

// Isolate.run copies the closure's entire captured context. A closure created
// inside `_connect` drags along its completers and subscriptions, which are
// unsendable, so worker-isolate ops are built here and capture only arguments.
(int, String)? Function() _createTransportOp(
  OsmiumEngine Function() engineFactory,
  String? stunHost,
  int stunPort,
) => () {
  final created = engineFactory().createTransport(
    stunHost: stunHost,
    stunPort: stunPort,
  );
  if (created == null) return null;
  return (created.handle.address, created.candidatesJson);
};

(int, String)? Function() _createLocalTransportOp(
  OsmiumEngine Function() engineFactory,
) => () {
  final created = engineFactory().createLocalTransport();
  if (created == null) return null;
  return (created.handle.address, created.candidatesJson);
};

(bool, int, String) Function() _connectPeerOp(
  OsmiumEngine Function() engineFactory,
  int transportAddr,
  Uint8List sessionToken,
  String peerCandidatesJson,
  int timeoutMs,
) => () {
  final res = engineFactory().connectPeerP2P(
    transport: Pointer<Void>.fromAddress(transportAddr),
    sessionToken16: sessionToken,
    peerCandidatesJson: peerCandidatesJson,
    timeoutMs: timeoutMs,
  );
  return (res.success, res.route, res.endpoint);
};

(int, String) Function() _authenticateOp(
  OsmiumEngine Function() engineFactory,
  int transportAddr,
  Uint8List authTag,
  OsmiumSettings settings,
  int timeoutMs,
) =>
    () => engineFactory().authenticateClient(
      transport: Pointer<Void>.fromAddress(transportAddr),
      authTag32: authTag,
      settings: settings,
      timeoutMs: timeoutMs,
    );

/// Shows the security captcha for a connect challenge; resolves true once the
/// server marked it solved.
typedef ConnectCaptchaSolver = Future<bool> Function(
  AccountChallengeInfo challenge,
);

const String _accountRequiredText = '仅已登录且状态正常的账户可发起远程控制，被控无需登录';
const String _captchaRequiredText = '当日远控次数已达安全验证阈值，请先完成人机验证';

/// Mirrors Windows `P2PCoordinator.FormatReject` (zh-CN strings).
String formatConnectReject(ConnectRejectEvent rej) {
  switch (int.tryParse(rej.code.trim())) {
    case OsmiumErrorCode.accountAuthRequired:
      return _accountRequiredText;
    case OsmiumErrorCode.accountLocked:
      return '该账户当前处于安全锁定状态，请先解锁';
    case OsmiumErrorCode.blacklistedByHost:
      return '被控端账户已将您拉黑，无法发起远程控制';
    case OsmiumErrorCode.captchaRequired:
      return _captchaRequiredText;
    case OsmiumErrorCode.connectCooldown:
      final waitSeconds = max(1, (max(1000, rej.cooldownMs) / 1000).ceil());
      return '操作过于频繁，请等待$waitSeconds秒后再试';
    case OsmiumErrorCode.deviceOffline:
      return '目标设备当前不在线';
    case OsmiumErrorCode.remoteDisabled:
      return '目标设备已关闭允许远程控制';
    case OsmiumErrorCode.selfConnect:
      return '不能连接本机自身';
    case OsmiumErrorCode.rateLimited:
      return '请求过于频繁，请稍后再试';
  }

  // Host-originated string codes; the host sends English reasons.
  switch (rej.code.trim().toUpperCase()) {
    case 'REMOTE_DISABLED':
      return '目标设备已关闭允许远程控制';
    case 'ENCRYPTION_MISMATCH':
      return '加密传输设置不一致，需被控端与主控端同时开启或关闭';
    case 'INVALID_ACCESS_CODE':
      return '远控代码不正确，对方拒绝接入';
    case 'HOST_BUSY':
      return '目标设备正在被其他设备远程控制';
    case 'USER_DECLINED':
      return '对方已拒绝本次连接';
    case 'VIRTUAL_DISPLAY_DRIVER_UNAVAILABLE':
      return '主机端尚未安装虚拟扩展显示器驱动或未授予屏幕录制权限';
    case 'VIRTUAL_DISPLAY_PLUG_FAILED':
      return '主机端创建虚拟扩展显示器失败，请重试';
    case 'EXTENDED_DISPLAY_SAME_ACCOUNT_REQUIRED':
      return '无线扩展显示器仅支持同一账号下的设备使用';
    case 'EXTENDED_DISPLAY_UNSUPPORTED_PLATFORM':
      return '目标设备不支持无线扩展显示器功能';
    case 'HOST_START_FAILED':
      return '主机端启动扩展屏幕串流失败';
  }

  if (rej.reason.trim().isNotEmpty) return rej.reason.trim();
  return rej.code.trim().isEmpty ? '目标主机拒绝连接' : '连接被拒绝 - ${rej.code.trim()}';
}

class RemoteSessionController extends ChangeNotifier {
  RemoteSessionController({
    required this.engine,
    required this.platformBridge,
    required this.signaling,
    required OsmiumSettings initialSettings,
    this.chatService,
    RemoteSessionProfile? profile,
    this.onProfileChanged,
    this.solveCaptcha,
    this.refreshAuthToken,
    this.onDesktopWallpaperReceived,
    this.isSessionFocused,
    OsmiumEngine Function()? isolateEngineFactory,
    TransportOpRunner? transportOpRunner,
    EngineOpRunner? engineOpRunner,
  }) : _settings = initialSettings,
       profile = profile ?? RemoteSessionProfile(),
       _isolateEngineFactory = isolateEngineFactory ?? OsmiumEngine.new,
       _transportOpRunner = transportOpRunner ?? _defaultTransportOpRunner,
       _engineOpRunner = engineOpRunner ?? _defaultEngineOpRunner;

  final OsmiumEngine engine;
  final PlatformBridge platformBridge;
  final SignalingClient signaling;
  final RemoteChatService? chatService;

  final ConnectCaptchaSolver? solveCaptcha;
  final Future<String?> Function()? refreshAuthToken;
  final bool Function()? isSessionFocused;
  final void Function(String deviceId, Uint8List wallpaperBytes)?
  onDesktopWallpaperReceived;
  final OsmiumEngine Function() _isolateEngineFactory;
  final TransportOpRunner _transportOpRunner;
  final EngineOpRunner _engineOpRunner;

  OsmiumSettings _settings;
  OsmiumSettings get settings => _settings;

  /// Choices from earlier sessions with this host; updated as the user changes them.
  final RemoteSessionProfile profile;
  final void Function(RemoteSessionProfile profile)? onProfileChanged;
  bool _profileRestored = false;

  void _saveProfile() => onProfileChanged?.call(profile);

  SessionPhase _phase = SessionPhase.idle;
  SessionPhase get phase => _phase;

  String _statusText = '';
  String get statusText => _statusText;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  AccountChallengeInfo? _pendingCaptcha;
  AccountChallengeInfo? get pendingCaptcha => _pendingCaptcha;

  SessionConnectRequest? _request;
  SessionConnectRequest? get request => _request;
  bool get isExtendedDisplay =>
      _request?.extendedDisplay == true || _hostStatus.extendedDisplay;

  static ({int width, int height, int refreshRate})
  resolveNativeExtendedDisplaySpec() {
    try {
      final views = PlatformDispatcher.instance.views;
      if (views.isNotEmpty) {
        final view = views.first;
        final display = view.display;
        final dpr = display.devicePixelRatio > 0
            ? display.devicePixelRatio
            : (view.devicePixelRatio > 0 ? view.devicePixelRatio : 1.0);
        final rawSize =
            (display.size.width > 0 && display.size.height > 0)
                ? display.size
                : view.physicalSize;
        final logicalW = (rawSize.width / dpr).round();
        final logicalH = (rawSize.height / dpr).round();
        if (logicalW > 0 && logicalH > 0) {
          final w = logicalW.clamp(320, 3840) & ~1;
          final h = logicalH.clamp(320, 2160) & ~1;
          final hz = display.refreshRate > 0
              ? display.refreshRate.round().clamp(30, 144)
              : 60;
          return (width: w, height: h, refreshRate: hz);
        }
      }
    } catch (_) {}
    return (width: 1920, height: 1080, refreshRate: 60);
  }

  String _sessionId = '';
  String _hostName = '';
  String get hostName =>
      _hostName.isNotEmpty ? _hostName : (_request?.targetDeviceName ?? '');

  int? _textureId;
  int? get textureId => _textureId;

  int _surfaceHandleId = 0;

  SessionStatsSnapshot _stats = const SessionStatsSnapshot();
  SessionStatsSnapshot get stats => _stats;

  HostSessionStatusDto _hostStatus = const HostSessionStatusDto();
  HostSessionStatusDto get hostStatus => _hostStatus;

  HostTextFocus _textFocus = HostTextFocus.none;
  HostTextFocus get textFocus => _textFocus;
  bool _textFocusAnswered = false;
  Timer? _textFocusTimer;

  int _remoteCursorShape = 32512;
  int get remoteCursorShape => _remoteCursorShape;

  bool _audioMuted = false;
  bool _windowFocused = true;
  bool get audioMuted => _audioMuted;

  void setWindowFocused(bool focused) {
    if (_windowFocused == focused) return;
    _windowFocused = focused;
    if (!focused) _resetGamepadMouse();
    if (_settings.muteOnFocusLoss) _updateAudioMute();
  }

  void _updateAudioMute() => engine.setAudioMute(
    _sessionHandle,
    _audioMuted || (_settings.muteOnFocusLoss && !_windowFocused),
  );

  bool _virtualSpeaker = false;
  bool _speakerPreferenceApplied = false;
  bool get virtualSpeaker => _virtualSpeaker;
  bool get canToggleVirtualSpeaker =>
      !isExtendedDisplay &&
      !viewOnly &&
      hostStatus.inputAllowed &&
      (hostStatus.platform != 'macos' ||
          hostStatus.speakerMuteSupported ||
          virtualSpeaker);

  bool _micEnabled = false;
  bool get micEnabled => _micEnabled;
  bool get canUseMic =>
      !isExtendedDisplay &&
      !_viewOnly &&
      !viewOnlyLocked &&
      !_cancelling &&
      _sessionHandle != null &&
      (_hostStatus.platform != 'macos' || _hostStatus.micPlayback);
  bool get canSendFiles => !_viewOnly && _auxChannel?.canSendFile == true;

  bool _pointerCaptureActive = false;
  bool get pointerCaptureActive => _pointerCaptureActive;

  bool _viewOnly = false;
  bool get viewOnly => _viewOnly;

  /// The host granted this session view-only, so input can't be turned back on.
  bool get viewOnlyLocked =>
      _request?.viewOnly == true || !_hostStatus.inputAllowed;

  AuxTransferProgressEvent? _lastTransferProgress;
  AuxTransferProgressEvent? get lastTransferProgress => _lastTransferProgress;

  String? lastReceivedFile;
  String? _toastMessage;
  String? get toastMessage => _toastMessage;

  Pointer<Void>? _transportHandle;
  Pointer<Void>? _audioTransportHandle;
  Pointer<Void>? _sessionHandle;
  NativeKeyPair? _keyPair;

  CommunityRelayConnection? _videoCommunityRelay;
  CommunityRelayConnection? _audioCommunityRelay;
  final _relayBound = <int>{};
  WebSocket? _relayWs;
  Timer? _relayPumpTimer;
  Timer? _relaySilenceTimer;
  Timer? _relayPromotionTimer;
  bool _relayPromotionPending = false;
  bool get _isVideoOnRelay => _relayWs != null && !_relayPromotionPending;
  String _videoRelayLocation = '';
  String get videoRelayLocation => _videoRelayLocation;
  WebSocket? _audioRelayWs;
  Timer? _audioRelayPumpTimer;
  bool _audioTransportConnected = false;
  bool _audioTransportAttached = false;
  Timer? _eventPollTimer;
  Timer? _statsTimer;
  Timer? _firstFrameTimer;

  AuxTransferChannel? _auxChannel;
  StreamSubscription<NativeInputEvent>? _nativeInputSub;
  final _gamepads = <int, NativeGamepadEvent>{};
  final _startTaps = <int, Timer>{};
  late final _gamepadMouse = GamepadMouse(
    onActivate: (index) => _sendGamepad(index, _gamepads[index], neutral: true),
    move: sendRelativeMouse,
    button: (button, down) => engine.sendMouseButton(
      _sessionHandle,
      button: _settings.swapMouseButtons ? 3 - button : button,
      isDown: down,
    ),
    scroll: (dx, dy) {
      final sign = _settings.reverseScroll ? -1 : 1;
      sendMouseWheel(dx: dx * sign, dy: dy * sign);
    },
  );
  StreamSubscription<(String, String)>? _sessionEndSub;
  StreamSubscription<String>? _relayBitrateSub;
  StreamSubscription<String>? _sessionEstablishedSub;
  SessionClipboard? _clipboard;
  StreamSubscription<String>? _auxClipSub;
  StreamSubscription<Uint8List>? _auxImageSub;
  StreamSubscription<List<String>>? _auxFilesSub;
  StreamSubscription<Uint8List>? _auxWallpaperSub;
  StreamSubscription<AuxTransferProgressEvent>? _auxProgressSub;

  bool _disposed = false;
  bool _cancelling = false;
  bool _hasReceivedFirstFrame = false;
  bool get hasReceivedFirstFrame => _hasReceivedFirstFrame;

  // `bridge_ready` reached means the host already holds a session handle for
  // us, so a failure must be reported with session_end(failed:true) or the host
  // keeps the slot reserved and rejects the retry with HOST_BUSY.
  bool _bridgeReached = false;
  bool _signalingEndSent = false;
  bool _sessionConfirmed = false;
  bool _sessionEstablished = false;
  bool _reliableAuxTransport = false;
  int _relayAttempts = 0;

  // Every connect() run gets a generation. Stale runs may finish their awaits
  // but must never mutate session state or tear down a newer session.
  int _connectEpoch = 0;

  // Native transport addresses referenced by in-flight Isolate.run FFI calls.
  // Cleanup defers destroyTransport for these addresses so a cancel cannot free
  // a transport while connectPeerP2P/authenticateClient is still using it.
  final Set<int> _nativeOpsInFlight = <int>{};
  final Map<int, Pointer<Void>> _deferredTransportDestroy =
      <int, Pointer<Void>>{};

  bool _isStale(int epoch) =>
      _disposed || epoch != _connectEpoch || _cancelling;

  Future<T> _runTransportOp<T>(
    int transportAddr,
    FutureOr<T> Function() op,
  ) async {
    _nativeOpsInFlight.add(transportAddr);
    try {
      return await _transportOpRunner<T>(transportAddr, op);
    } finally {
      _nativeOpsInFlight.remove(transportAddr);
      final deferred = _deferredTransportDestroy.remove(transportAddr);
      if (deferred != null) {
        engine.destroyTransport(deferred);
      }
    }
  }

  void clearToast() {
    if (_toastMessage != null) {
      _toastMessage = null;
      notifyListeners();
    }
  }

  void _emitToast(String msg) {
    _toastMessage = msg;
    notifyListeners();
  }

  void _setPhase(SessionPhase next, String label) {
    if (_disposed) return;
    _phase = next;
    _statusText = label;
    notifyListeners();
  }

  Future<void> connect(SessionConnectRequest req, {required String ltoken}) =>
      _connect(req, ltoken: ltoken, captchaRetried: false, authRetried: false);

  Future<void> _connect(
    SessionConnectRequest req, {
    required String ltoken,
    required bool captchaRetried,
    bool authRetried = false,
  }) async {
    if (_phase != SessionPhase.idle ||
        _transportHandle != null ||
        _audioTransportHandle != null ||
        _sessionHandle != null ||
        _relayWs != null ||
        _audioRelayWs != null ||
        _textureId != null) {
      await disconnect(notifySignaling: false, resetState: false);
    }

    final epoch = ++_connectEpoch;
    final relayOnly = _settings.relayOnly;
    _cancelling = false;
    _request = req;
    _hostName = req.targetDeviceName;
    _viewOnly = req.viewOnly;
    _hostStatus = const HostSessionStatusDto();
    _virtualSpeaker = false;
    _speakerPreferenceApplied = false;
    _errorMessage = null;
    _pendingCaptcha = null;
    _hasReceivedFirstFrame = false;
    _profileRestored = false;
    _bridgeReached = false;
    _signalingEndSent = false;
    _sessionConfirmed = false;
    _sessionEstablished = false;
    _reliableAuxTransport = false;
    _relayAttempts = 0;
    _audioTransportConnected = false;
    _audioTransportAttached = false;

    bool aborted() => _isStale(epoch);

    if (!engine.isAvailable) {
      _fail('原生引擎库加载失败');
      return;
    }
    if (_settings.codecPref == VideoCodecPref.av1 && !engine.supportsAv1) {
      _fail('此 Mac 不支持 AV1 硬件解码，请在设置中切换编码格式');
      return;
    }

    final ready = await signaling.ensureConnectedAndResponsive(
      timeout: const Duration(seconds: 7),
    );
    if (aborted()) return;
    if (!ready || signaling.state != SignalingConnectionState.connected) {
      _fail('信令服务未连接，请检查网络后重试');
      return;
    }

    if (ltoken.trim().isEmpty) {
      if (!authRetried && refreshAuthToken != null) {
        await _retryAfterAuthRefresh(req, captchaRetried, epoch);
        return;
      }
      _fail(_accountRequiredText);
      return;
    }

    // Generate 16-byte session token & uppercase hex sessionId (matches Osmium C# Convert.ToHexString)
    final rng = Random.secure();
    final sessionToken = Uint8List.fromList(
      List<int>.generate(16, (_) => rng.nextInt(256)),
    );
    final audioSessionToken = Uint8List.fromList(sessionToken);
    audioSessionToken[15] ^= 0xA5;
    final sid = sessionToken
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    _sessionId = sid;

    _setPhase(SessionPhase.requesting, '正在联络目标主机');

    // Step 1: Generate ephemeral ECDH P-256 keypair
    _keyPair = engine.generateKeyPair();
    if (_keyPair == null) {
      _fail('密钥生成失败');
      return;
    }

    // Set up signaling listeners scoped to this run's sessionId.
    final challengeComp = Completer<ConnectChallengeEvent>();
    final bridgeComp = Completer<BridgeReadyEvent>();
    final relayFallbackComp = Completer<RelayFallbackEvent>();
    final rejectComp = Completer<ConnectRejectEvent>();
    final wsLostComp = Completer<void>();

    final subs = <StreamSubscription<dynamic>>[
      signaling.stateStream.listen((s) {
        if (s != SignalingConnectionState.connected &&
            !wsLostComp.isCompleted) {
          wsLostComp.complete();
        }
      }),
      signaling.challengeStream.listen((e) {
        if (e.sessionId == sid && !challengeComp.isCompleted) {
          challengeComp.complete(e);
        }
      }),
      signaling.bridgeReadyStream.listen((e) {
        if (e.sessionId == sid && !bridgeComp.isCompleted) {
          bridgeComp.complete(e);
        }
      }),
      signaling.relayFallbackStream.listen((e) {
        if (e.sessionId == sid &&
            e.channel != 'audio' &&
            !relayFallbackComp.isCompleted) {
          relayFallbackComp.complete(e);
        }
      }),
      signaling.rejectStream.listen((e) {
        if (e.sessionId == sid && !rejectComp.isCompleted) {
          rejectComp.complete(e);
        }
      }),
    ];

    AccountChallengeInfo? captchaToSolve;
    bool authRetryNeeded = false;

    Future<T?> awaitOrReject<T>(
      Future<T> target,
      Duration timeout, {
      bool allowCaptchaRetry = false,
      bool allowAuthRetry = false,
    }) async {
      final result = await Future.any<Object?>([
        target,
        rejectComp.future,
        wsLostComp.future.then((_) => const _SignalingLostSentinel()),
        Future<Object?>.delayed(timeout, () => const _TimeoutSentinel()),
      ]);
      if (aborted()) return null;
      if (result is _SignalingLostSentinel) {
        _fail('信令连接已断开，请重试');
        return null;
      }
      if (result is ConnectRejectEvent) {
        final numericCode = int.tryParse(result.code.trim());
        if (allowAuthRetry &&
            !authRetried &&
            refreshAuthToken != null &&
            numericCode == OsmiumErrorCode.accountAuthRequired) {
          authRetryNeeded = true;
          return null;
        }
        final challenge = result.challenge;
        if (allowCaptchaRetry &&
            !captchaRetried &&
            challenge != null &&
            solveCaptcha != null &&
            numericCode == OsmiumErrorCode.captchaRequired) {
          captchaToSolve = challenge;
          return null;
        }
        _pendingCaptcha = challenge;
        _fail(formatConnectReject(result));
        return null;
      }
      if (result is _TimeoutSentinel) {
        _fail('连接超时，请确认目标设备在线');
        return null;
      }
      return result as T;
    }

    Timer? bridgeRetry;
    Future<(int, String)?>? preTransportFuture;
    Future<(int, String)?>? preAudioTransportFuture;
    Future<NativeSurfaceInfo?>? preSurfaceFuture;
    try {
      final engineFactory = _isolateEngineFactory;
      engine.setNatPunchConservative(_settings.conservativeNatPunch);
      final override = _settings.stunPortOverride;
      final (preStunHost, preStunPort) = signaling.stunEndpoint(
        relayOnly: relayOnly,
        portOverride: override,
      );

      final nativeExtSpec = req.extendedDisplay
          ? resolveNativeExtendedDisplaySpec()
          : null;
      final extWidth = req.extendedDisplay
          ? ((req.extendedDisplayWidth > 0
                    ? req.extendedDisplayWidth
                    : nativeExtSpec!.width)
                .clamp(320, 7680) &
              ~1)
          : 0;
      final extHeight = req.extendedDisplay
          ? ((req.extendedDisplayHeight > 0
                    ? req.extendedDisplayHeight
                    : nativeExtSpec!.height)
                .clamp(320, 4320) &
              ~1)
          : 0;
      final extRefreshHz = req.extendedDisplay
          ? (req.extendedDisplayRefreshRate > 0
                  ? req.extendedDisplayRefreshRate
                  : nativeExtSpec!.refreshRate)
              .clamp(30, 144)
          : 0;
      final effectiveSettings = req.extendedDisplay
          ? _settings.copyWith(
              desiredWidth: extWidth,
              desiredHeight: extHeight,
              desiredFps: extRefreshHz,
              enableAudio: false,
            )
          : _settings;

      preTransportFuture = _engineOpRunner<(int, String)?>(
        _createTransportOp(engineFactory, preStunHost, preStunPort),
      );
      if (!req.extendedDisplay) {
        preAudioTransportFuture = _engineOpRunner<(int, String)?>(
          _createTransportOp(engineFactory, preStunHost, preStunPort),
        );
      }

      final encrypted = signaling.encryptionRequired || _settings.enableEncryption;
      final reqSent = signaling.sendConnectRequest(
        sessionId: sid,
        targetDeviceId: req.targetDeviceId,
        clientPublicKeyBase64: _keyPair!.publicKeyBase64,
        enableEncryption: encrypted,
        ltoken: ltoken,
        sameAccountConnect: req.sameAccount || req.extendedDisplay,
        viewOnly: req.viewOnly,
        extendedDisplay: req.extendedDisplay,
        extendedDisplaySpec: req.extendedDisplay
            ? <String, dynamic>{
                'width': extWidth,
                'height': extHeight,
                'refreshRate': extRefreshHz,
                if (req.extendedDisplayInviteId.isNotEmpty)
                  'inviteId': req.extendedDisplayInviteId,
              }
            : null,
      );
      if (!reqSent) {
        _fail('信令连接已断开，请重试');
        return;
      }

      final challenge = await awaitOrReject(
        challengeComp.future,
        const Duration(seconds: 20),
        allowCaptchaRetry: true,
        allowAuthRetry: true,
      );
      if (aborted()) return;
      if (authRetryNeeded) {
        await _retryAfterAuthRefresh(req, captchaRetried, epoch);
        return;
      }
      final captcha = captchaToSolve;
      if (captcha != null) {
        await _retryAfterCaptcha(req, ltoken, captcha, authRetried, epoch);
        return;
      }
      if (challenge == null) return;
      if (challenge.hostName.isNotEmpty) {
        _hostName = challenge.hostName;
      }

      // Windows rejects any host/controller encryption mismatch before ECDH.
      if (challenge.enableEncryption != encrypted) {
        _fail('加密设置不一致：主机和控制器必须同时启用或关闭加密传输');
        return;
      }

      // Step 4: Derive ECDH + HKDF-SHA256 AES key & HMAC auth tag
      _setPhase(SessionPhase.authenticating, '正在验证安全密钥');
      final peerPubBytes = base64Decode(challenge.hostPublicKeyBase64);
      final nonceBytes = base64Decode(challenge.hostChallengeNonceBase64);
      final effectiveCode =
          (req.sameAccount &&
              (challenge.sameAccountAuthSecret?.isNotEmpty ?? false))
          ? challenge.sameAccountAuthSecret!
          : DeviceIdentity.normalizeAccessCode(req.accessCode);
      if (effectiveCode.trim().isEmpty) {
        _fail('访问码无效');
        return;
      }

      final material = engine.deriveSessionMaterial(
        keyHandle: _keyPair!.handle,
        peerPubSpkiDer: peerPubBytes,
        sessionToken16: sessionToken,
        challengeNonce: nonceBytes,
        accessCode: effectiveCode,
      );
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;

      if (material == null) {
        _fail('密钥协商失败');
        return;
      }

      // Step 5: Claim speculatively pre-gathered UDP transport & STUN candidates, then piggyback
      // directly inside connect_auth for a 2-RTT handshake (zero extra version/bridge RTTs).
      _setPhase(SessionPhase.negotiatingTransport, '正在探测网络直连');
      final stunHost = challenge.stunHost.isNotEmpty
          ? challenge.stunHost
          : signaling.advertisedStunHost;
      final stunPort = challenge.stunPort > 0
          ? challenge.stunPort
          : signaling.advertisedStunPort;

      Future<(int, String)?> claimProbe(Future<(int, String)?> probe) async {
        try {
          final res = relayOnly
              ? await probe
              : await probe.timeout(const Duration(milliseconds: 3500));
          if (res != null) return res;
        } on TimeoutException {
          unawaited(
            probe.then((late) {
              if (late != null) {
                engine.destroyTransport(Pointer<Void>.fromAddress(late.$1));
              }
            }),
          );
        }
        if (aborted()) return null;
        if (!relayOnly) {
          final local = await _engineOpRunner<(int, String)?>(
            _createLocalTransportOp(engineFactory),
          );
          if (local != null) return local;
        }
        return _engineOpRunner<(int, String)?>(
          _createTransportOp(engineFactory, null, 0),
        );
      }

      var transportRes = await claimProbe(preTransportFuture);
      preTransportFuture = null;

      if (!relayOnly &&
          override == 0 &&
          !aborted() &&
          transportRes != null &&
          !transportRes.$2.contains('"srflx"') &&
          (stunHost.toLowerCase() != preStunHost?.toLowerCase() ||
              stunPort != preStunPort)) {
        engine.destroyTransport(Pointer<Void>.fromAddress(transportRes.$1));
        transportRes = await claimProbe(
          _engineOpRunner<(int, String)?>(
            _createTransportOp(engineFactory, stunHost, stunPort),
          ),
        );
      }

      if (transportRes == null) {
        if (!aborted()) _fail('网络传输初始化失败');
        return;
      }
      final transportPtr = Pointer<Void>.fromAddress(transportRes.$1);
      if (aborted()) {
        engine.destroyTransport(transportPtr);
        return;
      }
      _transportHandle = transportPtr;
      final transportAddr = transportPtr.address;
      final localCandidatesJson = transportRes.$2;

      var localAudioCandidatesJson = '[]';
      if (preAudioTransportFuture != null) {
        final audioTransportRes = await claimProbe(preAudioTransportFuture);
        preAudioTransportFuture = null;
        if (audioTransportRes != null) {
          final audioPtr = Pointer<Void>.fromAddress(audioTransportRes.$1);
          if (aborted()) {
            engine.destroyTransport(audioPtr);
            return;
          }
          _audioTransportHandle = audioPtr;
          if (audioTransportRes.$2.isNotEmpty) {
            localAudioCandidatesJson = audioTransportRes.$2;
          }
        }
      }

      final authSent = signaling.sendConnectAuth(
        sessionId: sid,
        targetDeviceId: req.targetDeviceId,
        authTagBase64: material.authTagBase64,
        candidatesJson: relayOnly ? '[]' : localCandidatesJson,
        audioCandidatesJson: (relayOnly || req.extendedDisplay)
            ? '[]'
            : localAudioCandidatesJson,
      );
      if (!authSent) {
        _fail('信令连接已断开，请重试');
        return;
      }

      bridgeRetry = Timer.periodic(const Duration(seconds: 4), (_) {
        if (!aborted() && !bridgeComp.isCompleted) {
          signaling.sendBridgeCandidates(
            sessionId: sid,
            candidatesJson: relayOnly ? '[]' : localCandidatesJson,
            audioCandidatesJson: (relayOnly || req.extendedDisplay)
                ? '[]'
                : localAudioCandidatesJson,
            independentAudio: !req.extendedDisplay,
          );
        }
      });
      final bridge = await awaitOrReject(
        bridgeComp.future,
        const Duration(seconds: 18),
      );
      bridgeRetry.cancel();
      bridgeRetry = null;
      if (bridge == null || aborted()) return;
      _bridgeReached = true;

      engine.setTransportPunchHint(
        transport: transportPtr,
        punchDelayMs: bridge.punchDelayMs,
        samePublicNetwork: bridge.samePublicNetwork,
      );
      if (_audioTransportHandle != null) {
        engine.setTransportPunchHint(
          transport: _audioTransportHandle!,
          punchDelayMs: 0,
          samePublicNetwork: bridge.samePublicNetwork,
        );
      }

      // Launch independent audio channel punching / /relay-audio fallback IN PARALLEL
      // with video punching so audio adds zero latency and never affects video.
      final audioPtr = _audioTransportHandle;
      if (audioPtr != null) {
        final audioAesKey = engine.deriveAudioKey(material.aesKey32);
        if (audioAesKey != null) {
          engine.configureTransportCrypto(
            transport: audioPtr,
            aesKey32: audioAesKey,
            enabled: challenge.enableEncryption,
          );
          engine.setTransportKcpEnabled(transport: audioPtr, enabled: false);
          unawaited(
            _setupAudioTransportAsync(
              epoch: epoch,
              sessionId: sid,
              audioTransport: audioPtr,
              audioSessionToken: audioSessionToken,
              bridge: bridge,
              relayOnly: relayOnly,
              engineFactory: engineFactory,
            ),
          );
        }
      }

      final peerCandidates = bridge.candidatesJson.trim();
      final skipDirectVideo =
          relayOnly || peerCandidates.isEmpty || peerCandidates == '[]';
      const maxDirectAttempts = 2;
      var p2p = (false, 0, '');
      for (
        var attempt = 1;
        !skipDirectVideo && attempt <= maxDirectAttempts;
        attempt++
      ) {
        if (aborted()) return;
        _setPhase(
          SessionPhase.negotiatingTransport,
          attempt == 1
              ? '正在建立网络直连'
              : '直连通道重试中（第$attempt/$maxDirectAttempts次）...',
        );
        if (attempt > 1) {
          signaling.sendBridgeCandidates(
            sessionId: sid,
            candidatesJson: localCandidatesJson,
            audioCandidatesJson: req.extendedDisplay
                ? '[]'
                : localAudioCandidatesJson,
            independentAudio: !req.extendedDisplay,
          );
        }
        final attemptStartMs = DateTime.now().millisecondsSinceEpoch;
        p2p = await _runTransportOp(
          transportAddr,
          _connectPeerOp(
            engineFactory,
            transportAddr,
            sessionToken,
            peerCandidates,
            1800,
          ),
        );
        if (aborted()) return;
        if (p2p.$1) break;
        final elapsedMs =
            DateTime.now().millisecondsSinceEpoch - attemptStartMs;
        if (elapsedMs < 200 || relayFallbackComp.isCompleted) break;
      }

      if (aborted()) return;

      engine.configureTransportCrypto(
        transport: _transportHandle!,
        aesKey32: material.aesKey32,
        enabled: challenge.enableEncryption,
      );

      Future<bool> switchToRelay() async {
        _setPhase(
          SessionPhase.connectingRelay,
          skipDirectVideo ? '正在连接云端中继' : '正在切换云端高速中继',
        );
        RelayFallbackEvent? allocation;
        var relayToken = bridge.relayToken;
        if (!skipDirectVideo || relayToken.trim().isEmpty) {
          signaling.sendRelayFallback(sessionId: sid);
        }
        var relayPath = bridge.relayPath;
        if (relayToken.trim().isEmpty) {
          try {
            final rf = await signaling.waitForRelayAllocation(
              relayFallbackComp.future,
              sessionId: sid,
              channel: 'video',
              cancelled: aborted,
              showQueue: (queue) {
                if (!aborted()) {
                  _setPhase(SessionPhase.connectingRelay,
                    '中继满载，排队第 ${queue.position} 位，共 ${queue.total} 人');
                }
              },
            );
            allocation = rf;
            if (rf.relayToken.trim().isNotEmpty) relayToken = rf.relayToken;
            if (rf.relayPath.trim().isNotEmpty) relayPath = rf.relayPath;
          } catch (_) {}
        }
        if (aborted() || relayToken.trim().isEmpty) return false;

        _setPhase(SessionPhase.connectingRelay, '正在连接云端中继');
        final route = allocation;
        final bool relayOk;
        if (route != null && route.routeId.isNotEmpty) {
          _videoCommunityRelay?.close();
          final connection = _videoCommunityRelay = CommunityRelayConnection(
            signaling,
            (offer, cancelled, lost) => _connectCloudRelay(
              sessionId: sid,
              relayPath: offer.relayPath,
              relayToken: offer.relayToken,
              sessionToken: sessionToken,
              aborted: () => aborted() || cancelled(),
              connectionLost: lost,
              allocation: offer,
            ),
            () {
              _relayPumpTimer?.cancel();
              _relaySilenceTimer?.cancel();
              _videoRelayLocation = '';
              unawaited(_relayWs?.close());
            },
          );
          relayOk = await connection.start(route);
        } else {
          relayOk = await _connectCloudRelay(
            sessionId: sid,
            relayPath: relayPath,
            relayToken: relayToken,
            sessionToken: sessionToken,
            aborted: aborted,
          );
        }
        if (aborted() || !relayOk) return false;
        _relayAttempts++;
        engine.configureTransportP2pUpgrade(
          transport: _transportHandle!,
          enabled: !relayOnly,
          stunHost: relayOnly ? null : stunHost,
          stunPort: relayOnly ? 0 : stunPort,
        );
        _startRelayPromotionWatch(
          epoch,
          _transportHandle!,
          kcpEnabled: bridge.kcpEnabled,
        );
        return true;
      }

      var usedRelay = false;
      if (!p2p.$1) {
        if (!await switchToRelay()) {
          if (!aborted()) {
            _fail(skipDirectVideo ? '云端中继连接失败' : '直连与云端中继均失败');
          }
          return;
        }
        usedRelay = true;
      }

      _setPhase(SessionPhase.startingStream, '正在启动硬件低延迟解码');
      // Pre-create the Flutter texture in parallel with tunnel authentication
      // so zero MethodChannel latency sits between auth completion and first video frame.
      preSurfaceFuture = platformBridge.createSurface(
        width: effectiveSettings.desiredWidth,
        height: effectiveSettings.desiredHeight,
      );

      engine.setTransportKcpEnabled(
        transport: _transportHandle!,
        enabled: bridge.kcpEnabled && !usedRelay,
      );

      OsmiumSettings authSettingsFor(bool relay) {
        final limit = signaling.relayBitrateLimitKbps(sid);
        return relay && effectiveSettings.streamBitrateKbps > limit
            ? effectiveSettings.copyWith(
                autoBitrate: false,
                desiredBitrateKbps: limit,
              )
            : effectiveSettings;
      }
      Future<(int, String)> authenticate({required bool relay}) =>
          _runTransportOp(
            transportAddr,
            _authenticateOp(
              engineFactory,
              transportAddr,
              material.authTag32,
              authSettingsFor(relay),
              relay ? 10000 : (relayFallbackComp.isCompleted ? 2500 : 5000),
            ),
          );

      var authOutcome = await authenticate(relay: usedRelay);
      if (aborted()) return;

      if (authOutcome.$1 == 0 && !usedRelay && _relayAttempts == 0) {
        if (await switchToRelay()) {
          usedRelay = true;
          if (!aborted()) authOutcome = await authenticate(relay: true);
        }
      }
      if (aborted()) return;
      _reliableAuxTransport = usedRelay || bridge.kcpEnabled;

      if (authOutcome.$1 <= 0) {
        _fail(authOutcome.$2.isNotEmpty ? authOutcome.$2 : '流媒体鉴权失败');
        return;
      }

      // Step 12: Claim the pre-created Flutter texture & start native streaming session
      final surface = await preSurfaceFuture;
      preSurfaceFuture = null;
      if (surface == null || surface.textureId < 0 || aborted()) {
        if (surface != null) {
          unawaited(platformBridge.destroySurface());
        }
        if (!aborted()) _fail('视频渲染画布初始化失败');
        return;
      }

      _textureId = surface.textureId;
      _surfaceHandleId = surface.surfaceHandleId;

      _sessionHandle = engine.startSession(
        transport: _transportHandle!,
        surfaceHandleId: _surfaceHandleId,
        settings: effectiveSettings,
      );
      if (_sessionHandle == null) {
        _fail('解码会话启动失败');
        return;
      }
      if (aborted()) return;

      if (_audioTransportConnected &&
          !_audioTransportAttached &&
          _audioTransportHandle != null) {
        _audioTransportAttached = true;
        engine.attachAudioTransport(
          session: _sessionHandle,
          audioTransport: _audioTransportHandle,
        );
      }

      if (!req.extendedDisplay && chatService != null) {
        final chatAesKey = engine.deriveChatKey(material.aesKey32);
        if (chatAesKey != null) {
          final chatToken = RemoteChatProtocol.deriveChatSessionToken(
            sessionToken,
          );
          final chatStunHost = bridge.stunHost.isNotEmpty
              ? bridge.stunHost
              : stunHost;
          final chatStunPort = bridge.stunPort > 0 ? bridge.stunPort : stunPort;
          chatService!.setContext(
            RemoteChatContext(
              sessionId: sid,
              peerDeviceId: req.targetDeviceId,
              peerName: hostName.isNotEmpty ? hostName : req.targetDeviceName,
              isLocalHost: false,
              chatSupported: bridge.chatSupported,
              samePublicNetwork: bridge.samePublicNetwork,
              stunHost: chatStunHost,
              stunPort: chatStunPort,
              chatSessionToken16: chatToken,
              chatAesKey32: chatAesKey,
            ),
          );
          chatToken.fillRange(0, chatToken.length, 0);
          chatAesKey.fillRange(0, chatAesKey.length, 0);
        }
      }
      material.aesKey32.fillRange(0, material.aesKey32.length, 0);
      material.authTag32.fillRange(0, material.authTag32.length, 0);

      // Step 13: Wire Aux / events / stats / native inputs. `session_confirm`
      // is sent from the first-frame callback (red line: the host must not
      // consider the session agreed before it has pushed real video).
      _setupRuntimePipelines();
      _firstFrameTimer = Timer(const Duration(seconds: 15), () {
        if (!aborted() && !_hasReceivedFirstFrame) {
          _fail('未收到串流画面，请检查网络或切换视频编码后重试');
        }
      });

      _setPhase(
        SessionPhase.streaming,
        req.extendedDisplay ? '无线扩展显示器已连接' : '已连接',
      );
    } catch (e) {
      if (!aborted()) {
        _fail('连接异常: $e');
      }
    } finally {
      bridgeRetry?.cancel();
      if (preTransportFuture != null) {
        final orphanTransport = preTransportFuture;
        unawaited(
          orphanTransport
              .then((res) {
                if (res != null) {
                  engine.destroyTransport(Pointer<Void>.fromAddress(res.$1));
                }
              })
              .catchError((_) {}),
        );
      }
      if (preAudioTransportFuture != null) {
        final orphanAudioTransport = preAudioTransportFuture;
        unawaited(
          orphanAudioTransport
              .then((res) {
                if (res != null) {
                  engine.destroyTransport(Pointer<Void>.fromAddress(res.$1));
                }
              })
              .catchError((_) {}),
        );
      }
      if (preSurfaceFuture != null) {
        final orphanSurface = preSurfaceFuture;
        unawaited(
          orphanSurface
              .then((surf) {
                if (surf != null && _textureId == null) {
                  unawaited(platformBridge.destroySurface());
                }
              })
              .catchError((_) {}),
        );
      }
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  Future<void> _retryAfterAuthRefresh(
    SessionConnectRequest req,
    bool captchaRetried,
    int epoch,
  ) async {
    _setPhase(SessionPhase.requesting, '正在刷新登录状态');
    final freshLtoken = await refreshAuthToken!();
    if (_isStale(epoch)) return;
    if (freshLtoken == null || freshLtoken.trim().isEmpty) {
      _fail(_accountRequiredText);
      return;
    }
    await _connect(
      req,
      ltoken: freshLtoken,
      captchaRetried: captchaRetried,
      authRetried: true,
    );
  }

  Future<void> _retryAfterCaptcha(
    SessionConnectRequest req,
    String ltoken,
    AccountChallengeInfo challenge,
    bool authRetried,
    int epoch,
  ) async {
    _setPhase(SessionPhase.requesting, _captchaRequiredText);
    final solved = await solveCaptcha!(challenge);
    if (_isStale(epoch)) return;
    if (!solved) {
      _fail('已取消安全人机验证');
      return;
    }
    await _connect(
      req,
      ltoken: ltoken,
      captchaRetried: true,
      authRetried: authRetried,
    );
  }

  Uri _buildRelayUri({
    required String relayPath,
    required String sessionId,
    required String relayToken,
    String? routeId,
  }) => buildRelayUri(signaling.serverUrl, relayPath, sessionId, relayToken, routeId: routeId);

  Future<bool> _connectCloudRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List sessionToken,
    required bool Function() aborted,
    void Function()? connectionLost,
    RelayFallbackEvent? allocation,
  }) async {
    Uri? relayUri;
    try {
      relayUri = _buildRelayUri(
        relayPath: relayPath,
        sessionId: sessionId,
        relayToken: relayToken,
        routeId: allocation?.routeId,
      );

      final ws = await openRelaySocket(signaling.connectSocket(relayUri, headers: relayAdmissionHeaders(allocation, relayToken)));
      if (aborted() || _transportHandle == null) {
        await ws.close();
        return false;
      }
      final transport = _transportHandle!;
      final transportAddr = transport.address;
      _relayWs = ws;
      final inbound = await authenticateRelayNode(signaling, ws, allocation);
      if (aborted() || !identical(_relayWs, ws)) {
        await ws.close();
        return false;
      }

      if (!_relayBound.contains(transportAddr) &&
          !engine.enableRelay(
            transport: transport,
            sessionToken16: sessionToken,
            label: 'wss-relay',
          )) {
        if (identical(_relayWs, ws)) _relayWs = null;
        await ws.close();
        return false;
      }

      _relayBound.add(transportAddr);
      final peerReady = Completer<bool>();
      var mediaAllowed = allocation == null;
      void ended() {
        if (!peerReady.isCompleted) {
          peerReady.complete(false);
        } else {
          connectionLost?.call();
        }
      }

      var flowControl = false;
      var receivedBytes = 0;
      var lastAckBytes = 0;
      var lastAckMs = 0;
      final ackClock = Stopwatch()..start();
      var lastRxMs = ackClock.elapsedMilliseconds;
      inbound.listen(
        (dynamic data) {
          if (aborted() || !identical(_relayWs, ws)) return;
          lastRxMs = ackClock.elapsedMilliseconds;
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready' &&
                  (allocation == null || map['routeId'] == allocation.routeId)) {
                mediaAllowed = true;
                flowControl = map['flowControl'] == true;
                if (!peerReady.isCompleted) peerReady.complete(true);
              }
            } catch (_) {}
          } else if (mediaAllowed && data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              peerReady.complete(true);
            }
            if (!aborted() && _transportHandle?.address == transportAddr) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(transport, bytes);
              receivedBytes += bytes.length;
              final now = ackClock.elapsedMilliseconds;
              if (flowControl &&
                  ws.readyState == WebSocket.open &&
                  (lastAckBytes == 0 ||
                      now - lastAckMs >= 20 ||
                      receivedBytes - lastAckBytes >= 32 * 1024)) {
                ws.add('{"type":"relay_ack","bytes":$receivedBytes}');
                lastAckBytes = receivedBytes;
                lastAckMs = now;
              }
            }
          }
        },
        onError: (_) => ended(),
        onDone: ended,
        cancelOnError: true,
      );

      // Start relay outgoing pump immediately so authenticateClient packets flow
      _relayPumpTimer?.cancel();
      _relayPumpTimer = Timer.periodic(const Duration(milliseconds: 2), (_) {
        if (!mediaAllowed || aborted() || !identical(_relayWs, ws)) return;
        _flushRelayOutgoing(ws, transport);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!ready || aborted() || !identical(_relayWs, ws)) {
        if (!ready && !aborted()) {
          _logRelayFailure('peer_ready_timeout', relayUri, sessionId, null);
        }
        if (identical(_relayWs, ws)) {
          _relayPumpTimer?.cancel();
          _relayPumpTimer = null;
          _relaySilenceTimer?.cancel();
          _relaySilenceTimer = null;
          _relayWs = null;
        }
        await ws.close();
        return false;
      }
      _videoRelayLocation = allocation?.node?.location ?? '';
      if (allocation != null) {
        _relaySilenceTimer?.cancel();
        _relaySilenceTimer = Timer.periodic(
          const Duration(milliseconds: 500),
          (timer) {
            if (aborted() || !identical(_relayWs, ws)) {
              timer.cancel();
              return;
            }
            if (mediaAllowed &&
                ackClock.elapsedMilliseconds - lastRxMs >= 4000) {
              timer.cancel();
              debugPrint(
                '[OsmiumRelay] silent for >= 4s; requesting replacement route',
              );
              unawaited(ws.close());
              ended();
            }
          },
        );
      }
      return true;
    } catch (e) {
      _logRelayFailure('connect', relayUri, sessionId, e);
      return false;
    }
  }

  static void _logRelayFailure(
    String stage,
    Uri? relayUri,
    String sessionId,
    Object? err,
  ) {
    final node = relayUri == null
        ? 'unknown'
        : '${relayUri.scheme}://${relayUri.authority}${relayUri.path}';
    final rawErr = err?.toString() ?? '';
    final sanitizedErr = rawErr.replaceAll(
      RegExp("([?&]token=)[^&\\s\"']+", caseSensitive: false),
      r'$1<redacted>',
    );
    final httpMatch = RegExp(
      r'HTTP status code:\s*(\d{3})',
      caseSensitive: false,
    ).firstMatch(sanitizedErr);
    final sockCode = err is SocketException ? err.osError?.errorCode : null;
    final parts = <String>[
      'stage=$stage',
      'node=$node',
      if (sessionId.isNotEmpty) 'session=$sessionId',
      if (httpMatch != null) 'http=${httpMatch.group(1)}',
      if (sockCode != null) 'sockErr=$sockCode',
    ];
    debugPrint(
      '[OsmiumRelay] failed (${parts.join(', ')})'
      '${sanitizedErr.isNotEmpty ? ': $sanitizedErr' : ''}',
    );
  }

  void _flushRelayOutgoing(WebSocket ws, Pointer<Void> transport) {
    if (ws.readyState != WebSocket.open) return;
    final batch = pollRelayBatch(engine, transport);
    if (batch != null) {
      try {
        ws.add(batch);
      } catch (_) {}
    }
  }

  Future<void> _setupAudioTransportAsync({
    required int epoch,
    required String sessionId,
    required Pointer<Void> audioTransport,
    required Uint8List audioSessionToken,
    required BridgeReadyEvent bridge,
    required bool relayOnly,
    required OsmiumEngine Function() engineFactory,
  }) async {
    bool aborted() => _isStale(epoch);
    final audioAddr = audioTransport.address;
    final audioFallbackComp = Completer<RelayFallbackEvent>();
    final fbSub = signaling.relayFallbackStream.listen((e) {
      if (e.sessionId == sessionId &&
          e.channel == 'audio' &&
          !audioFallbackComp.isCompleted) {
        audioFallbackComp.complete(e);
      }
    });

    try {
      var audioConnected = false;
      final audioCandidates = bridge.audioCandidatesJson.trim();
      final skipDirectAudio =
          relayOnly || audioCandidates.isEmpty || audioCandidates == '[]';
      if (!skipDirectAudio) {
        for (var attempt = 1; attempt <= 2; attempt++) {
          if (aborted()) return;
          final res = await _runTransportOp(
            audioAddr,
            _connectPeerOp(
              engineFactory,
              audioAddr,
              audioSessionToken,
              audioCandidates,
              1800,
            ),
          );
          if (aborted()) return;
          if (res.$1) {
            audioConnected = true;
            break;
          }
          if (audioFallbackComp.isCompleted) break;
        }
      }

      if (!audioConnected && !aborted()) {
        RelayFallbackEvent? allocation;
        var arToken = bridge.audioRelayToken;
        if (!skipDirectAudio || arToken.trim().isEmpty) {
          signaling.sendRelayFallback(sessionId: sessionId, channel: 'audio');
        }
        var arPath = bridge.audioRelayPath.isNotEmpty
            ? bridge.audioRelayPath
            : '/relay-audio';
        if (arToken.trim().isEmpty) {
          try {
            final rf = await signaling.waitForRelayAllocation(
              audioFallbackComp.future,
              sessionId: sessionId,
              channel: 'audio',
              cancelled: aborted,
            );
            allocation = rf;
            if (rf.audioRelayToken.trim().isNotEmpty) {
              arToken = rf.audioRelayToken;
            }
            if (rf.audioRelayPath.trim().isNotEmpty) {
              arPath = rf.audioRelayPath;
            }
          } catch (_) {}
        }

        if (!aborted() && arToken.trim().isNotEmpty) {
          final route = allocation;
          if (route != null && route.routeId.isNotEmpty) {
            _audioCommunityRelay?.close();
            final connection = _audioCommunityRelay = CommunityRelayConnection(
              signaling,
              (offer, cancelled, lost) => _connectAudioCloudRelay(
                sessionId: sessionId,
                relayPath: offer.audioRelayPath,
                relayToken: offer.audioRelayToken,
                audioSessionToken: audioSessionToken,
                audioTransport: audioTransport,
                aborted: () => aborted() || cancelled(),
                connectionLost: lost,
              allocation: offer,
              ),
              () {
                _audioRelayPumpTimer?.cancel();
                unawaited(_audioRelayWs?.close());
              },
            );
            audioConnected = await connection.start(route);
          } else {
            audioConnected = await _connectAudioCloudRelay(
              sessionId: sessionId,
              relayPath: arPath,
              relayToken: arToken,
              audioSessionToken: audioSessionToken,
              audioTransport: audioTransport,
              aborted: aborted,
            );
          }
        }
      }

      if (audioConnected &&
          !aborted() &&
          _audioTransportHandle?.address == audioAddr) {
        _audioTransportConnected = true;
        final sess = _sessionHandle;
        if (sess != null && !_audioTransportAttached) {
          _audioTransportAttached = true;
          engine.attachAudioTransport(
            session: sess,
            audioTransport: audioTransport,
          );
        }
      }
    } catch (_) {
      // Independent audio failure NEVER terminates video session!
    } finally {
      await fbSub.cancel();
    }
  }

  Future<bool> _connectAudioCloudRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List audioSessionToken,
    required Pointer<Void> audioTransport,
    required bool Function() aborted,
    void Function()? connectionLost,
    RelayFallbackEvent? allocation,
  }) async {
    try {
      final relayUri = _buildRelayUri(
        relayPath: relayPath.isNotEmpty ? relayPath : '/relay-audio',
        sessionId: sessionId,
        relayToken: relayToken,
        routeId: allocation?.routeId,
      );

      final ws = await openRelaySocket(signaling.connectSocket(relayUri, headers: relayAdmissionHeaders(allocation, relayToken)));
      final audioAddr = audioTransport.address;
      if (aborted() || _audioTransportHandle?.address != audioAddr) {
        await ws.close();
        return false;
      }
      _audioRelayWs = ws;
      final inbound = await authenticateRelayNode(signaling, ws, allocation);
      if (aborted() || !identical(_audioRelayWs, ws)) {
        await ws.close();
        return false;
      }

      if (!_relayBound.contains(audioAddr) &&
          !engine.enableRelay(
            transport: audioTransport,
            sessionToken16: audioSessionToken,
            label: 'wss-audio-relay',
          )) {
        if (identical(_audioRelayWs, ws)) _audioRelayWs = null;
        await ws.close();
        return false;
      }

      _relayBound.add(audioAddr);
      final peerReady = Completer<bool>();
      var mediaAllowed = allocation == null;
      void ended() {
        if (!peerReady.isCompleted) {
          peerReady.complete(false);
        } else {
          connectionLost?.call();
        }
      }

      inbound.listen(
        (dynamic data) {
          if (aborted() || !identical(_audioRelayWs, ws)) return;
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready' &&
                  (allocation == null || map['routeId'] == allocation.routeId) && !peerReady.isCompleted) {
                mediaAllowed = true;
                peerReady.complete(true);
              }
            } catch (_) {}
          } else if (mediaAllowed && data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              peerReady.complete(true);
            }
            if (!aborted() && _audioTransportHandle?.address == audioAddr) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(audioTransport, bytes);
            }
          }
        },
        onError: (_) => ended(),
        onDone: ended,
        cancelOnError: true,
      );

      _audioRelayPumpTimer?.cancel();
      _audioRelayPumpTimer = Timer.periodic(const Duration(milliseconds: 5), (
        _,
      ) {
        if (!mediaAllowed || aborted() || !identical(_audioRelayWs, ws)) return;
        _flushRelayOutgoing(ws, audioTransport);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!ready || aborted() || !identical(_audioRelayWs, ws)) {
        if (identical(_audioRelayWs, ws)) {
          _audioRelayPumpTimer?.cancel();
          _audioRelayPumpTimer = null;
          _audioRelayWs = null;
        }
        await ws.close();
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _publishAuxSettings() {
    _auxChannel?.sendFeatureConfig(
      sharedClipboard: !_viewOnly && _settings.sharedClipboardEnabled,
      fileTransfer: !_viewOnly && _settings.fileTransferEnabled,
      direction: _settings.fileTransferDirection,
    );
  }

  void _setupRuntimePipelines() {
    _clipboard?.dispose();
    _auxChannel?.dispose();
    final aux = _auxChannel = AuxTransferChannel(
      sendRaw: (bytes) => engine.sendAuxData(_sessionHandle, bytes),
      reliableUnderlyingTransport: _reliableAuxTransport,
    );
    _publishAuxSettings();
    _clipboard = SessionClipboard(
      platform: platformBridge,
      channel: aux,
      canShare: () => _hasReceivedFirstFrame && !_viewOnly && !_cancelling,
      canWatch: () => isSessionFocused?.call() == true,
    );

    Future<void> receiveClipboard(Object value) async {
      if (!_viewOnly &&
          !_cancelling &&
          _settings.sharedClipboardEnabled &&
          await platformBridge.writeSessionClipboard(value) &&
          identical(_auxChannel, aux)) {
        _emitToast('已同步远端剪贴板');
      }
    }

    _auxClipSub = aux.clipboardTextStream.listen(receiveClipboard);
    _auxImageSub = aux.clipboardImageStream.listen(receiveClipboard);
    _auxFilesSub = aux.filesReceivedStream.listen((paths) {
      if (_viewOnly ||
          _cancelling ||
          !_settings.fileTransferEnabled ||
          _settings.fileTransferDirection ==
              FileTransferDirection.controllerToHost) {
        return;
      }
      unawaited(platformBridge.writeSessionClipboard(paths));
      lastReceivedFile = paths.firstOrNull;
      _emitToast('已接收${paths.length}个文件');
    });

    _auxWallpaperSub = _auxChannel!.desktopWallpaperStream.listen((bytes) {
      final targetId = _request?.targetDeviceId;
      if (targetId != null && targetId.isNotEmpty && bytes.isNotEmpty) {
        onDesktopWallpaperReceived?.call(targetId, bytes);
      }
    });

    _auxProgressSub = _auxChannel!.progressStream.listen((p) {
      _lastTransferProgress = p;
      notifyListeners();
    });

    _nativeInputSub?.cancel();
    if (_audioMuted || (_settings.muteOnFocusLoss && !_windowFocused)) {
      _updateAudioMute();
    }
    _nativeInputSub = platformBridge.events.listen(_handleNativeInput);
    if (_settings.captureSystemKeys && !_viewOnly) {
      unawaited(platformBridge.setSystemKeyCapture(true));
    }

    unawaited(_relayBitrateSub?.cancel());
    _relayBitrateSub = signaling.relayBitrateStream.listen((id) {
      if (_sessionId.toUpperCase() == id && _isVideoOnRelay) {
        applySettings(_settings, updateVideo: true);
      }
    });
    _sessionEndSub?.cancel();
    _sessionEndSub = signaling.sessionEndedStream.listen((evt) {
      if (evt.$1 == _sessionId && _phase == SessionPhase.streaming) {
        // Only the host's signaling dropped: a direct UDP session keeps streaming,
        // and the native transport times out on its own if the host is gone.
        if (evt.$2 == SignalingClient.peerOfflineReason && !_isVideoOnRelay) {
          return;
        }
        _handleRemoteEnded(evt.$2);
      }
    });

    _sessionEstablishedSub?.cancel();
    _sessionEstablishedSub = signaling.sessionEstablishedStream.listen((sid) {
      if (sid == _sessionId) {
        _sessionEstablished = true;
        notifyListeners();
      }
    });

    // Poll native events every 16ms
    _eventPollTimer?.cancel();
    _eventPollTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      final sess = _sessionHandle;
      if (sess == null) return;
      for (var i = 0; i < 32; i++) {
        final ev = engine.pollEvent(sess);
        if (ev == null) break;
        switch (ev.type) {
          case 1: // FirstFrameRendered
            if (!_hasReceivedFirstFrame) {
              _hasReceivedFirstFrame = true;
              _firstFrameTimer?.cancel();
              _confirmSessionAfterFirstFrame();
              _requestTextFocus();
              _syncMouseMode();
              notifyListeners();
            }
            break;
          case 2: // HostStatusJson
            try {
              final map =
                  jsonDecode(utf8.decode(ev.payload)) as Map<String, dynamic>;
              final next = HostSessionStatusDto.fromJson(map);
              final prev = _hostStatus;
              final actionChanged = next.lastAction.isNotEmpty &&
                  ((next.lastActionSeq > 0 &&
                          next.lastActionSeq != prev.lastActionSeq) ||
                      next.lastAction != prev.lastAction);
              final sizeChanged =
                  next.streamWidth != prev.streamWidth ||
                  next.streamHeight != prev.streamHeight;
              _hostStatus = next;
              if (actionChanged) {
                if (next.lastAction == 'VIRTUAL_SPEAKER_ROUTE_FAILED') {
                  _emitToast('被控端静音切换失败，请重试');
                } else if (next.lastAction == 'VIRTUAL_AUDIO_ATTACH_FAILED') {
                  _emitToast('被控端虚拟音频设备挂载失败，请重试');
                } else if (next.lastAction == 'AUDIO_DRIVER_UNAVAILABLE') {
                  _emitToast('被控端虚拟音频驱动未就绪，无法启用');
                }
              }
              if (!canUseMic && _micEnabled) _setMic(false);
              if (next.screenLocked && _pointerCaptureActive) {
                releaseHeldInput();
                unawaited(togglePointerCapture());
              }
              if (next.screenLocked != prev.screenLocked ||
                  next.inputAllowed != prev.inputAllowed) {
                _syncMouseMode();
              }
              if (!next.inputAllowed && !_viewOnly) {
                releaseHeldInput();
                _viewOnly = true;
                _publishAuxSettings();
                if (_pointerCaptureActive) unawaited(togglePointerCapture());
                if (_settings.captureSystemKeys) {
                  unawaited(platformBridge.setSystemKeyCapture(false));
                }
                for (final pad in _gamepads.keys) {
                  _sendGamepad(pad, null);
                }
              }
              _virtualSpeaker = next.virtualSpeakerActive;
              final wantSpeaker =
                  profile.virtualSpeaker ??
                  (_settings.enableAudio && _settings.muteHostSpeakers
                      ? true
                      : null);
              if (!_speakerPreferenceApplied &&
                  wantSpeaker != null &&
                  canToggleVirtualSpeaker) {
                _speakerPreferenceApplied = true;
                if (_virtualSpeaker != wantSpeaker) {
                  _setVirtualSpeaker(wantSpeaker);
                }
              }
              _restoreProfile();
              if (sizeChanged &&
                  next.streamWidth > 0 &&
                  next.streamHeight > 0) {
                platformBridge.resizeSurface(
                  width: next.streamWidth,
                  height: next.streamHeight,
                );
              }
              notifyListeners();
            } catch (_) {}
            break;
          case 3: // AuxData
            final previousFilePolicy = canSendFiles;
            _auxChannel?.handleIncomingPacket(ev.payload);
            if (previousFilePolicy != canSendFiles) notifyListeners();
            break;
          case 6: // HostTextFocus
            final next = HostTextFocus.fromBytes(ev.payload);
            if (next == null) break;
            _textFocusAnswered = true;
            if (next != _textFocus) {
              _textFocus = next;
              notifyListeners();
            }
            break;
          case 4: // SessionEnded
            final reason = utf8.decode(ev.payload, allowMalformed: true);
            _handleRemoteEnded(reason.isNotEmpty ? reason : '连接已断开');
            break;
          case 5: // RelayOutgoingPacket
            final ws = _relayWs;
            if (ws != null &&
                ws.readyState == WebSocket.open &&
                ev.payload.isNotEmpty) {
              final framed = Uint8List(2 + ev.payload.length);
              ByteData.sublistView(framed)
                  .setUint16(0, ev.payload.length, Endian.little);
              framed.setAll(2, ev.payload);
              try {
                ws.add(framed);
              } catch (_) {}
            }
            break;
          case 7: // RequestSurfaceRebind (native watchdog detected stale/missing surface)
            unawaited(_rebindSurfaceForRecovery());
            break;
          case 8: // HostCursorShape
            if (ev.flags != _remoteCursorShape) {
              _remoteCursorShape = ev.flags;
              notifyListeners();
            }
            break;
        }
      }
    });

    // Poll stats every 300ms
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (_sessionHandle == null || _disposed) return;
      final next = engine.getStats(_sessionHandle);
      if (next.firstFrameRendered && !_hasReceivedFirstFrame) {
        _hasReceivedFirstFrame = true;
        _firstFrameTimer?.cancel();
        _confirmSessionAfterFirstFrame();
        _requestTextFocus();
        _syncMouseMode();
      }
      _stats = next.transportRoute == 4 && _videoRelayLocation.isNotEmpty
          ? next.withRelayLocation(_videoRelayLocation)
          : next;
      notifyListeners();
    });
  }

  void _startRelayPromotionWatch(
    int epoch,
    Pointer<Void> transport, {
    required bool kcpEnabled,
  }) {
    _relayPromotionTimer?.cancel();
    _relayPromotionPending = false;
    _relayPromotionTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (_isStale(epoch) ||
          _transportHandle?.address != transport.address ||
          _relayPromotionPending) {
        if (_isStale(epoch) ||
            _transportHandle?.address != transport.address) {
          timer.cancel();
        }
        return;
      }
      final route = engine.getTransportRoute(transport);
      if (route >= 1 && route <= 3) {
        _relayPromotionPending = true;
        timer.cancel();
        _relaySilenceTimer?.cancel();
        _relaySilenceTimer = null;
        _videoRelayLocation = '';
        engine.setTransportKcpEnabled(transport: transport, enabled: kcpEnabled);
        _reliableAuxTransport = kcpEnabled;
        applySettings(_settings, updateVideo: true);
        unawaited(
          Future<void>.delayed(const Duration(seconds: 3), () {
            if (_isStale(epoch) ||
                _transportHandle?.address != transport.address) {
              return;
            }
            debugPrint(
              '[OsmiumRelay] native transport promoted to direct P2P (route=$route); releasing relay WebSocket',
            );
            _videoCommunityRelay?.close();
            _videoCommunityRelay = null;
            _relayPumpTimer?.cancel();
            _relayPumpTimer = null;
            final ws = _relayWs;
            _relayWs = null;
            if (ws != null) unawaited(ws.close());
            notifyListeners();
          }),
        );
      }
    });
  }

  void _handleNativeInput(NativeInputEvent event) {
    if (_sessionHandle == null) return;
    switch (event) {
      case NativeSurfaceChangedEvent(:final surfaceHandleId):
        _surfaceHandleId = surfaceHandleId;
        engine.updateSurface(_sessionHandle, surfaceHandleId);
        if (surfaceHandleId != 0) {
          engine.requestIdr(_sessionHandle);
        }
        break;
      case NativePointerDeltaEvent(:final dx, :final dy):
        if (!_viewOnly) {
          engine.sendMouseMove(_sessionHandle, absolute: false, x: dx, y: dy);
        }
        break;
      case NativePointerButtonEvent(:final button, :final isDown):
        if (!_viewOnly) {
          engine.sendMouseButton(
            _sessionHandle,
            button: button,
            isDown: isDown,
          );
        }
        break;
      case NativePointerWheelEvent(:final dx, :final dy):
        if (!_viewOnly) {
          engine.sendMouseWheel(_sessionHandle, dx: dx, dy: dy);
        }
        break;
      case NativePointerCaptureLostEvent():
        if (_pointerCaptureActive) {
          _pointerCaptureActive = false;
          releaseHeldInput();
          _syncMouseMode();
          notifyListeners();
        }
        break;
      case NativeSystemKeyEvent(:final usage, :final isDown):
        sendHidKey(usage, isDown);
        break;
      case NativeGamepadEvent():
        _handleGamepad(event);
        break;
    }
  }

  void _handleGamepad(NativeGamepadEvent event) {
    final index = event.controllerIndex;
    final previous = _gamepads[index];
    if (event.connected) {
      _gamepads[index] = event;
    } else {
      _gamepads.remove(index);
      _startTaps.remove(index)?.cancel();
    }
    if (_viewOnly || _cancelling) return;
    if (_settings.gamepadMouse &&
        _windowFocused &&
        (index == 0 || _settings.multiController)) {
      final input = _gamepadMouse.update(
        event,
        startWasDown: (previous?.buttonsMask ?? 0) & GamepadMouse.start != 0,
      );
      switch (input) {
        case GamepadMouseInput.mouse:
          return;
        case GamepadMouseInput.holdStart:
          _startTaps.remove(index)?.cancel();
          _sendGamepad(index, event, suppressStart: true);
          return;
        case GamepadMouseInput.tapStart:
          _startTaps[index] = Timer(const Duration(milliseconds: 32), () {
            _startTaps.remove(index);
            _sendGamepad(index, _gamepads[index]);
          });
        case GamepadMouseInput.gamepad:
          break;
      }
    }
    _sendGamepad(index, _gamepads[index]);
  }

  void _resetGamepadMouse() {
    _gamepadMouse.reset();
    final taps = _startTaps.keys.toList();
    for (final index in taps) {
      _startTaps.remove(index)?.cancel();
      _sendGamepad(index, _gamepads[index], neutral: true);
    }
  }

  void _sendGamepad(
    int index,
    NativeGamepadEvent? state, {
    bool suppressStart = false,
    bool neutral = false,
  }) {
    if (state != null && index != 0 && !_settings.multiController) return;
    var buttons = state?.buttonsMask ?? 0;
    if (suppressStart) buttons &= ~GamepadMouse.start;
    if (_startTaps.containsKey(index)) buttons |= GamepadMouse.start;
    final (
      mask,
      lx,
      ly,
      rx,
      ry,
      lt,
      rt,
    ) = GamepadMapping(_settings.bindingsForGamepad(state?.profile ?? ''))
        .apply(
          mask: neutral ? 0 : buttons,
          lx: neutral ? 0 : state?.leftThumbX ?? 0,
          ly: neutral ? 0 : state?.leftThumbY ?? 0,
          rx: neutral ? 0 : state?.rightThumbX ?? 0,
          ry: neutral ? 0 : state?.rightThumbY ?? 0,
          lt: neutral ? 0 : state?.leftTrigger ?? 0,
          rt: neutral ? 0 : state?.rightTrigger ?? 0,
        );
    // Windows sends SDL stick coordinates, where positive Y points down.
    engine.sendGamepad(
      _sessionHandle,
      controllerIndex: index,
      connected: state != null,
      buttonsMask: mask,
      leftTrigger: lt,
      rightTrigger: rt,
      leftThumbX: lx,
      leftThumbY: -ly,
      rightThumbX: rx,
      rightThumbY: -ry,
    );
  }

  /// Sent only after the first decoded frame, mirroring Windows
  /// `_clientStartedDelegate -> ConfirmClientSessionAsync`.
  /// Asks the host to report text focus, repeating until it answers: the
  /// request can be lost, and hosts that predate it never answer at all.
  void _requestTextFocus() {
    _textFocusTimer?.cancel();
    var tries = 1;
    engine.setTextFocusTracking(_sessionHandle, true);
    _textFocusTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (_disposed || _textFocusAnswered || tries >= 5) {
        timer.cancel();
        return;
      }
      tries++;
      engine.setTextFocusTracking(_sessionHandle, true);
    });
  }

  void _confirmSessionAfterFirstFrame() {
    if (_disposed || _sessionConfirmed) return;
    final sid = _sessionId;
    if (sid.isEmpty) return;
    _sessionConfirmed = true;
    signaling.sendSessionConfirm(sessionId: sid);

    // The signaling socket may still be reconnecting at that moment, so try
    // once more unless the server already reported mutual confirmation.
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed || _sessionEstablished || _sessionId != sid) return;
      if (_phase != SessionPhase.streaming) return;
      signaling.sendSessionConfirm(sessionId: sid);
    });
  }

  String _formatRemoteEndReason(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed == 'Host disconnected' ||
        trimmed.toLowerCase().contains('host ended')) {
      return '被控端已主动断开连接';
    }
    if (trimmed == 'HOST_CAPTURE_INIT_FAILED') {
      return '被控端屏幕采集初始化失败';
    }
    String codecArg(String s) {
      final idx = s.indexOf(':');
      if (idx < 0 || idx + 1 >= s.length) return '';
      final v = s.substring(idx + 1).trim();
      return v.toUpperCase() == 'AUTO' ? '' : v;
    }

    if (trimmed.startsWith('HOST_HW_ENCODER_UNAVAILABLE')) {
      final c = codecArg(trimmed);
      return c.isEmpty
          ? '被控端硬件编码不可用，请改用自动编码或检查显卡驱动'
          : '被控端不支持或无法启动 $c 硬件编码，请切换编码格式或改用自动编码';
    }
    if (trimmed.startsWith('HOST_ENCODER_UNSUPPORTED')) {
      final c = codecArg(trimmed);
      return c.isEmpty
          ? '被控端不支持当前编码配置'
          : '被控端不支持当前 $c 编码模式';
    }
    if (trimmed.startsWith('HOST_ENCODER_INIT_FAILED')) {
      final c = codecArg(trimmed);
      return c.isEmpty
          ? '被控端视频编码器初始化失败'
          : '被控端 $c 视频编码器初始化失败';
    }
    return trimmed;
  }

  void _handleRemoteEnded(String reason) {
    // The peer already ended the session; never answer with another end.
    _signalingEndSent = true;
    _cleanupNative(notifySignaling: false);
    final display = _formatRemoteEndReason(reason);
    _phase = SessionPhase.ended;
    _statusText = display;
    _errorMessage = display;
    notifyListeners();
  }

  void _fail(String message) {
    // Once the host created a session handle for us it keeps the slot until it
    // sees session_end; without `failed:true` the retry hits HOST_BUSY.
    if (_bridgeReached &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: message,
        failed: true,
      );
    }
    _cleanupNative(notifySignaling: false);
    _phase = SessionPhase.failed;
    _statusText = message;
    _errorMessage = message;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Input & Control Actions (called from UI)
  // ---------------------------------------------------------------------------

  void sendAbsoluteMouse(double normX, double normY) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseMove(
      _sessionHandle,
      absolute: true,
      x: normX.clamp(0.0, 1.0),
      y: normY.clamp(0.0, 1.0),
    );
  }

  void sendRelativeMouse(double dx, double dy) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseMove(_sessionHandle, absolute: false, x: dx, y: dy);
  }

  void sendMouseButton(int button, bool isDown) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseButton(_sessionHandle, button: button, isDown: isDown);
  }

  void sendMouseClick(int button) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseButton(_sessionHandle, button: button, isDown: true);
    Future.delayed(const Duration(milliseconds: 24), () {
      engine.sendMouseButton(_sessionHandle, button: button, isDown: false);
    });
  }

  void sendMouseWheel({int dx = 0, int dy = 0}) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseWheel(_sessionHandle, dx: dx, dy: dy);
  }

  int _touchSeq = 0;

  /// Native Windows touch; only for hosts reporting
  /// [HostSessionStatusDto.touchInput].
  void sendTouch(List<TouchContact> contacts) {
    if (_viewOnly || _sessionHandle == null) return;
    _touchSeq = (_touchSeq + 1) & 0xFFFF;
    engine.sendTouch(_sessionHandle, seq: _touchSeq, contacts: contacts);
  }

  void sendKey(WinKeySpec key, bool isDown) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendKey(
      _sessionHandle,
      vk: key.vk,
      scan: key.scan,
      isDown: isDown,
      isExtended: key.isExtended,
    );
  }

  /// Physical Mac key (USB HID usage) to the matching Windows key.
  void sendHidKey(int usage, bool isDown) {
    final spec = HidKeyMap.lookup(usage, command: _settings.commandKeyMapping);
    if (spec != null) sendKey(spec, isDown);
  }

  /// Releases everything the host may still think is held, e.g. after the
  /// window loses focus mid-chord.
  void releaseHeldInput() {
    _resetGamepadMouse();
    if (_sessionHandle == null) return;
    engine.releaseHeldInput(_sessionHandle, includeKeys: true);
  }

  void tapKey(WinKeySpec key) {
    sendKey(key, true);
    Future.delayed(const Duration(milliseconds: 25), () => sendKey(key, false));
  }

  void sendCombo(List<WinKeySpec> keys) {
    if (_viewOnly || _sessionHandle == null || keys.isEmpty) return;
    for (final k in keys) {
      sendKey(k, true);
    }
    Future.delayed(const Duration(milliseconds: 35), () {
      for (final k in keys.reversed) {
        sendKey(k, false);
      }
    });
  }

  void sendUnicodeText(String text) {
    if (_viewOnly || _sessionHandle == null || text.isEmpty) return;
    engine.sendUnicodeText(_sessionHandle, text);
  }

  void applySettings(OsmiumSettings next, {bool updateVideo = false}) {
    if (_settings.captureSystemKeys != next.captureSystemKeys &&
        _sessionHandle != null) {
      unawaited(
        platformBridge.setSystemKeyCapture(
          next.captureSystemKeys && !_viewOnly,
        ),
      );
    }
    final auxChanged =
        _settings.sharedClipboardEnabled != next.sharedClipboardEnabled ||
        _settings.fileTransferEnabled != next.fileTransferEnabled ||
        _settings.fileTransferDirection != next.fileTransferDirection;
    final multiControllerChanged =
        _settings.multiController != next.multiController;
    final focusMuteChanged = _settings.muteOnFocusLoss != next.muteOnFocusLoss;
    final absoluteMouseChanged =
        _settings.absoluteMouse != next.absoluteMouse;
    if (_settings.gamepadMouse != next.gamepadMouse ||
        multiControllerChanged ||
        _settings.swapMouseButtons != next.swapMouseButtons) {
      _resetGamepadMouse();
    }
    _settings = next;
    if (focusMuteChanged) _updateAudioMute();
    if (absoluteMouseChanged) _syncMouseMode();
    if (auxChanged) _publishAuxSettings();
    if (multiControllerChanged && !_viewOnly) {
      for (final pad in _gamepads.entries.where((entry) => entry.key != 0)) {
        _sendGamepad(pad.key, next.multiController ? pad.value : null);
      }
    }
    if (updateVideo && _sessionHandle != null) {
      engine.updateVideoParams(
        _sessionHandle,
        width: next.desiredWidth,
        height: next.desiredHeight,
        fps: next.desiredFps,
        bitrateKbps: _isVideoOnRelay
            ? next.streamBitrateKbps.clamp(1, signaling.relayBitrateLimitKbps(_sessionId))
            : next.streamBitrateKbps,
        hdr: next.enableHdr,
        yuv444: next.enableYuv444,
      );
    }
    notifyListeners();
  }

  void switchDisplay(int displayIndex) {
    if (_sessionHandle == null || isExtendedDisplay) return;
    engine.switchDisplay(_sessionHandle, displayIndex);
    profile.displayIndex = displayIndex;
    _saveProfile();
    _emitToast('正在切换显示器${displayIndex + 1}');
  }

  void toggleMute() {
    if (isExtendedDisplay) return;
    _audioMuted = !_audioMuted;
    profile.audioMuted = _audioMuted;
    _saveProfile();
    _updateAudioMute();
    notifyListeners();
  }

  void toggleVirtualSpeaker() {
    if (!canToggleVirtualSpeaker) return;
    _speakerPreferenceApplied = true;
    _setVirtualSpeaker(!_virtualSpeaker);
    profile.virtualSpeaker = _virtualSpeaker;
    _saveProfile();
    notifyListeners();
  }

  void _setVirtualSpeaker(bool enabled) {
    _virtualSpeaker = enabled;
    engine.setVirtualAudio(
      _sessionHandle,
      virtualSpeaker: enabled,
      virtualMic: _micEnabled,
    );
  }

  Future<void> toggleMicPassthrough() async {
    if (!canUseMic) return;
    final enabled = !_micEnabled;
    if (enabled) {
      final session = _sessionHandle;
      final granted = await platformBridge.requestMicrophonePermission();
      if (!canUseMic || _sessionHandle != session || _disposed) return;
      if (!granted) {
        _emitToast('请授予麦克风权限');
        return;
      }
    }
    _setMic(enabled);
    profile.micEnabled = enabled;
    _saveProfile();
    notifyListeners();
  }

  void _setMic(bool enabled) {
    _micEnabled = enabled;
    if (_hostStatus.platform != 'macos') {
      engine.setVirtualAudio(
        _sessionHandle,
        virtualSpeaker: _virtualSpeaker,
        virtualMic: enabled,
      );
    }
    engine.setMicCaptureEnabled(_sessionHandle, enabled);
  }

  bool get _shouldHideHostCursor =>
      !_pointerCaptureActive &&
      !_viewOnly &&
      _settings.absoluteMouse &&
      !_hostStatus.screenLocked;

  void _syncMouseMode() {
    final sess = _sessionHandle;
    if (sess == null) return;
    engine.setMouseMode(
      sess,
      mouseMode: _pointerCaptureActive ? 1 : 0,
      hideHostCursor: _shouldHideHostCursor,
    );
  }

  Future<void> togglePointerCapture() async {
    final next = !_pointerCaptureActive;
    final ok = await platformBridge.setPointerCapture(next);
    _pointerCaptureActive = ok;
    _syncMouseMode();
    notifyListeners();
  }

  /// Stops (or resumes) sending input while keeping the picture live.
  void toggleViewOnly() {
    if (viewOnlyLocked) return;
    _viewOnly = !_viewOnly;
    _publishAuxSettings();
    if (_viewOnly) {
      releaseHeldInput();
      if (_micEnabled) _setMic(false);
    }
    _syncMouseMode();
    if (_settings.captureSystemKeys) {
      unawaited(platformBridge.setSystemKeyCapture(!_viewOnly));
    }
    for (final pad in _gamepads.entries) {
      _sendGamepad(pad.key, _viewOnly ? null : pad.value);
    }
    notifyListeners();
  }

  bool get canTogglePrivacyScreen {
    if (isExtendedDisplay) return false;
    final status = hostStatus;
    return !viewOnly &&
        status.inputAllowed &&
        status.allowPrivacyScreen &&
        (!status.screenLocked || status.privacyScreenActive);
  }

  void togglePrivacyScreen() {
    if (!canTogglePrivacyScreen) return;
    final enable = !hostStatus.privacyScreenActive;
    profile.privacyScreen = enable;
    _saveProfile();
    // Wire SystemActionId values shared with the Windows host.
    sendSystemAction(enable ? 6 : 7);
  }

  /// Re-applies the last session's choices once video flows: the host's
  /// privacy screen needs an active capture.
  void _restoreProfile() {
    if (_profileRestored || !_hasReceivedFirstFrame || _sessionHandle == null) {
      return;
    }
    _profileRestored = true;
    if (isExtendedDisplay) return;
    final display = profile.displayIndex;
    if (display != null &&
        display != _hostStatus.activeDisplayIndex &&
        _hostStatus.displays.any((d) => d.index == display)) {
      switchDisplay(display);
    }
    if (profile.privacyScreen == true &&
        canTogglePrivacyScreen &&
        !_hostStatus.privacyScreenActive) {
      sendSystemAction(6);
    }
    if (profile.audioMuted == true && !_audioMuted) toggleMute();
    if (profile.micEnabled == true && !_micEnabled) {
      unawaited(toggleMicPassthrough());
    }
  }

  void sendSystemAction(int action) {
    if (isExtendedDisplay) return;
    engine.sendSystemAction(_sessionHandle, action);
  }

  Future<void> _rebindSurfaceForRecovery() async {
    if (_disposed || _sessionHandle == null) return;
    final handleId = await platformBridge.rebindSurface();
    if (_disposed || _sessionHandle == null || handleId == 0) return;
    _surfaceHandleId = handleId;
    engine.updateSurface(_sessionHandle, handleId);
  }

  void requestIdr() {
    if (_sessionHandle == null) return;
    if (_surfaceHandleId == 0) {
      unawaited(_rebindSurfaceForRecovery());
    }
    engine.requestIdr(_sessionHandle);
  }

  Future<void> pushLocalClipboard() async {
    if (_auxChannel?.canSendClipboard != true || _viewOnly) return;
    final clipboard = _clipboard;
    final sent = await clipboard?.push();
    if (identical(_clipboard, clipboard) && !_viewOnly) {
      _emitToast(sent == true ? '已发送到远端剪贴板' : '无可发送的剪贴板内容');
    }
  }

  Future<void> sendFiles(List<String> paths) async {
    if (canSendFiles && !_cancelling) await _auxChannel?.sendFiles(paths);
  }

  Future<void> disconnect({
    bool notifySignaling = true,
    bool resetState = true,
  }) async {
    _cancelling = true;
    await _cleanupNative(notifySignaling: notifySignaling);
    if (resetState && !_disposed) {
      _phase = SessionPhase.idle;
      _statusText = '';
      _errorMessage = null;
      notifyListeners();
    }
  }

  Future<void> _cleanupNative({required bool notifySignaling}) async {
    if (_sessionId.isNotEmpty) {
      chatService?.clearContextForSession(_sessionId);
    }
    _resetGamepadMouse();
    _clipboard?.dispose();
    _clipboard = null;
    if (_micEnabled) _setMic(false);
    _eventPollTimer?.cancel();
    _eventPollTimer = null;
    _textFocusTimer?.cancel();
    _textFocusTimer = null;
    _textFocusAnswered = false;
    _textFocus = HostTextFocus.none;
    _remoteCursorShape = 32512;
    _statsTimer?.cancel();
    _statsTimer = null;
    _firstFrameTimer?.cancel();
    _firstFrameTimer = null;
    _videoCommunityRelay?.close();
    _videoCommunityRelay = null;
    _audioCommunityRelay?.close();
    _audioCommunityRelay = null;
    _relayBound.clear();
    _relayPumpTimer?.cancel();
    _relayPumpTimer = null;
    _relaySilenceTimer?.cancel();
    _relaySilenceTimer = null;
    _relayPromotionTimer?.cancel();
    _relayPromotionTimer = null;
    _relayPromotionPending = false;
    _videoRelayLocation = '';
    _audioRelayPumpTimer?.cancel();
    _audioRelayPumpTimer = null;
    _audioTransportConnected = false;
    _audioTransportAttached = false;

    if (_nativeInputSub != null) {
      await platformBridge.setSystemKeyCapture(false);
    }
    await _nativeInputSub?.cancel();
    _nativeInputSub = null;
    _gamepads.clear();
    await _sessionEndSub?.cancel();
    _sessionEndSub = null;
    await _relayBitrateSub?.cancel();
    _relayBitrateSub = null;
    await _sessionEstablishedSub?.cancel();
    _sessionEstablishedSub = null;
    await _auxClipSub?.cancel();
    _auxClipSub = null;
    await _auxImageSub?.cancel();
    _auxImageSub = null;
    await _auxFilesSub?.cancel();
    _auxFilesSub = null;
    await _auxWallpaperSub?.cancel();
    _auxWallpaperSub = null;
    await _auxProgressSub?.cancel();
    _auxProgressSub = null;

    _auxChannel?.dispose();
    _auxChannel = null;

    if (notifySignaling &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: '用户主动断开',
      );
    }

    if (_pointerCaptureActive) {
      _pointerCaptureActive = false;
      await platformBridge.setPointerCapture(false);
    }

    if (_sessionHandle != null) {
      engine.stopSession(_sessionHandle);
      _sessionHandle = null;
    }

    try {
      await _relayWs?.close();
    } catch (_) {}
    _relayWs = null;

    try {
      await _audioRelayWs?.close();
    } catch (_) {}
    _audioRelayWs = null;

    final audioTransport = _audioTransportHandle;
    _audioTransportHandle = null;
    if (audioTransport != null) {
      if (_nativeOpsInFlight.contains(audioTransport.address)) {
        _deferredTransportDestroy[audioTransport.address] = audioTransport;
      } else {
        engine.destroyTransport(audioTransport);
      }
    }

    final transport = _transportHandle;
    _transportHandle = null;
    if (transport != null) {
      // An Isolate.run FFI call may still hold this transport. Defer the
      // destroy until it returns; _runTransportOp performs it from its finally.
      if (_nativeOpsInFlight.contains(transport.address)) {
        _deferredTransportDestroy[transport.address] = transport;
      } else {
        engine.destroyTransport(transport);
      }
    }

    if (_keyPair != null) {
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;
    }

    if (_textureId != null) {
      _textureId = null;
      _surfaceHandleId = 0;
      await platformBridge.destroySurface();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    disconnect(notifySignaling: true, resetState: false);
    super.dispose();
  }
}

class _TimeoutSentinel {
  const _TimeoutSentinel();
}

class _SignalingLostSentinel {
  const _SignalingLostSentinel();
}
