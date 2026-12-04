import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/core/models/host_status.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/services/engine/osmium_engine.dart';
import 'package:osmium_mac/services/engine/platform_bridge.dart';
import 'package:osmium_mac/services/network/wake_on_lan_service.dart';
import 'package:osmium_mac/services/session/host_account_actions.dart';
import 'package:osmium_mac/services/session/host_session_controller.dart';
import 'package:osmium_mac/services/session/remote_session_controller.dart';
import 'package:osmium_mac/services/signaling/signaling_client.dart';
import 'package:osmium_mac/services/storage/settings_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Signaling extends SignalingClient {
  final incoming = StreamController<IncomingConnectEvent>.broadcast();
  final proofs = StreamController<(String, String, String)>.broadcast();
  final bridges = StreamController<BridgeReadyEvent>.broadcast();
  final relays = StreamController<RelayFallbackEvent>.broadcast();
  final extReplies =
      StreamController<ExtendedDisplayInviteReplyEvent>.broadcast();
  final sent = StreamController<Map<String, dynamic>>.broadcast();
  bool acceptsConnections = false;
  bool authenticated = false;

  @override
  bool get isAccountAuthenticated => authenticated;

  @override
  Stream<IncomingConnectEvent> get incomingConnectStream => incoming.stream;
  @override
  Stream<(String, String, String)> get hostAuthStream => proofs.stream;
  @override
  Stream<BridgeReadyEvent> get bridgeReadyStream => bridges.stream;
  @override
  Stream<RelayFallbackEvent> get relayFallbackStream => relays.stream;
  @override
  Stream<ExtendedDisplayInviteReplyEvent>
  get extendedDisplayInviteReplyStream => extReplies.stream;
  @override
  void setAllowRemote(bool enabled) => acceptsConnections = enabled;
  @override
  bool sendJson(Map<String, dynamic> payload) {
    sent.add(payload);
    return true;
  }

  @override
  void dispose() {
    unawaited(sent.close());
    unawaited(incoming.close());
    unawaited(proofs.close());
    unawaited(bridges.close());
    unawaited(relays.close());
    unawaited(extReplies.close());
    super.dispose();
  }
}

class _Engine extends OsmiumEngine {
  String? code;
  bool virtualDisplaySupported = true;
  final destroyedSlots = <int>[];
  int destroyAllCalls = 0;
  int currentHostStatus = 1;

  @override
  bool get isAvailable => true;
  @override
  bool get isVirtualDisplaySupported => virtualDisplaySupported;
  @override
  void destroyVirtualDisplay(int slotId) => destroyedSlots.add(slotId);
  @override
  void destroyAllVirtualDisplays() => destroyAllCalls++;
  @override
  int hostStatus(Pointer<Void> host) => currentHostStatus;
  @override
  void setTransportPunchHint({
    required Pointer<Void> transport,
    required int punchDelayMs,
    required bool samePublicNetwork,
  }) {}
  @override
  void setTransportKcpEnabled({
    required Pointer<Void> transport,
    required bool enabled,
  }) {}
  @override
  NativeKeyPair? generateKeyPair() => NativeKeyPair(
    handle: Pointer<Void>.fromAddress(1),
    publicKeySpkiDer: Uint8List.fromList([2]),
  );
  @override
  void destroyKeyPair(Pointer<Void>? handle) {}
  @override
  void destroyTransport(Pointer<Void>? transport) {}
  @override
  void setHostRole(Pointer<Void> transport) {}
  @override
  void setNatPunchConservative(bool enabled) {}
  @override
  void configureTransportCrypto({
    required Pointer<Void> transport,
    required Uint8List aesKey32,
    required bool enabled,
  }) {}
  @override
  Uint8List? deriveAudioKey(Uint8List aesKey32) => null;
  @override
  void cancelHostTransport(Pointer<Void>? transport) {}
  @override
  DerivedSessionMaterial? deriveSessionMaterial({
    required Pointer<Void> keyHandle,
    required Uint8List peerPubSpkiDer,
    required Uint8List sessionToken16,
    required Uint8List challengeNonce,
    required String accessCode,
    bool localIsHost = false,
  }) {
    expect(localIsHost, isTrue);
    expect(challengeNonce.length, 16);
    code ??= accessCode;
    return DerivedSessionMaterial(
      aesKey32: Uint8List(32),
      authTag32: Uint8List(32)..[0] = accessCode == 'FIXED1' ? 2 : 1,
    );
  }
}

class _Permissions extends PlatformBridge {
  String? result = 'ready';
  final powerActions = <String>[];

  @override
  Future<String?> hostPermissions({bool request = false}) async => result;

  @override
  Future<void> performPowerAction(String action) async =>
      powerActions.add(action);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'legacy generic Mac name becomes the system name; manual names are kept',
    () async {
      SharedPreferences.setMockInitialValues({'osmium_device_name': 'Mac'});
      final repo = SettingsRepository();
      expect(
        (await repo.loadOrCreateIdentity(systemName: 'Studio Mac mini'))
            .deviceName,
        'Studio Mac mini',
      );
      await repo.saveDeviceName('Mac');
      expect(
        (await repo.loadOrCreateIdentity(systemName: 'Studio Mac mini'))
            .deviceName,
        'Mac',
      );
    },
  );

  test('wake profile requires enabled macOS womp', () {
    expect(
      WakeOnLanService.wakeForNetworkAccessEnabled(
        'Currently in use:\n womp 1\n sleep 10',
      ),
      isTrue,
    );
    expect(WakeOnLanService.wakeForNetworkAccessEnabled(' womp 0\n'), isFalse);
    expect(WakeOnLanService.wakeForNetworkAccessEnabled(' womp 10\n'), isFalse);
    expect(
      WakeOnLanService.wakeForNetworkAccessEnabled(' powernap 1\n'),
      isFalse,
    );
  });

  testWidgets('remote power checks account, target, freshness and replay', (
    tester,
  ) async {
    final signaling = _Signaling()..authenticated = true;
    final platform = _Permissions();
    var settings = const OsmiumSettings(hostAllowRemotePower: true);
    final host = HostSessionController(
      signaling,
      _Engine(),
      platform,
      () => settings,
    );
    final actions = HostAccountActions(
      signaling,
      platform,
      host,
      () => settings,
      () => 'owner',
      () => '123456789',
    );
    final command = <String, Object>{
      'type': 'power_command',
      'requesterUserId': 'owner',
      'targetDeviceId': '123456789',
      'commandId': 'one',
      'issuedAt': DateTime.now().millisecondsSinceEpoch,
      'action': 'restart',
      'delaySeconds': 1,
    };
    try {
      await actions.handle({...command, 'requesterUserId': 'another-user'});
      await actions.handle({...command, 'targetDeviceId': '987654321'});
      await actions.handle({
        ...command,
        'issuedAt': (command['issuedAt'] as int) - 61000,
      });
      signaling.authenticated = false;
      await actions.handle(command);
      signaling.authenticated = true;
      final disabled = actions.handle(command);
      settings = settings.copyWith(hostAllowRemotePower: false);
      await tester.pump(const Duration(seconds: 1));
      await disabled;
      expect(platform.powerActions, isEmpty);

      settings = settings.copyWith(hostAllowRemotePower: true);
      await actions.handle(command);
      final accepted = actions.handle({...command, 'commandId': 'two'});
      await tester.pump(const Duration(seconds: 1));
      await accepted;
      await actions.handle({...command, 'commandId': 'two'});
      expect(platform.powerActions, ['restart']);
    } finally {
      actions.dispose();
      host.dispose();
      signaling.dispose();
    }
  });

  for (final valid in [false, true]) {
    test(
      'host ${valid ? 'accepts the correct' : 'rejects an incorrect'} temporary code proof',
      () async {
        final signaling = _Signaling();
        final engine = _Engine();
        final permissions = _Permissions()..result = 'input';
        final host = HostSessionController(
          signaling,
          engine,
          permissions,
          () => const OsmiumSettings(),
          createTransport: (_, _) async => (10, '[]'),
          createLocalTransport: () async => (10, '[]'),
        );
        addTearDown(signaling.dispose);
        addTearDown(host.dispose);
        expect(host.enabled, isFalse);
        await host.setEnabled(true);
        expect(signaling.acceptsConnections, isFalse);
        expect(host.code, isEmpty);
        permissions.result = 'ready';
        await host.setEnabled(true);
        expect(signaling.acceptsConnections, isTrue);
        expect(host.code, matches(r'^[2-9A-HJ-NP-Z]{6}$'));

        const sid = 'ABABABABABABABABABABABABABABABAB';
        const peer = '123456789';
        final challenge = signaling.sent.stream.firstWhere(
          (m) => m['type'] == 'connect_challenge',
        );
        signaling.incoming.add(
          IncomingConnectEvent({
            'sessionId': sid,
            'clientDeviceId': peer,
            'clientPublicKey': base64Encode([1]),
          }),
        );
        expect((await challenge)['targetClientDeviceId'], peer);
        expect(engine.code, host.code);
        final response = signaling.sent.stream.first;
        final tag = base64Encode(Uint8List(32)..[0] = valid ? 1 : 99);
        signaling.proofs.add((sid, peer, tag));
        final message = await response;
        if (valid) {
          expect(message['type'], 'connect_auth_verified');
        } else {
          expect(message['type'], 'connect_reject');
          expect(message['code'], 'INVALID_ACCESS_CODE');
        }
        await host.setEnabled(false);
        expect(signaling.acceptsConnections, isFalse);
        expect(host.code, isEmpty);
      },
    );
  }

  Future<Map<String, dynamic>> handshake(
    OsmiumSettings settings, {
    String fixed = '',
    int tag = 1,
    bool sameAccount = false,
    Future<bool> Function(IncomingConnectEvent)? confirm,
  }) async {
    final signaling = _Signaling();
    final host =
        HostSessionController(
            signaling,
            _Engine(),
            _Permissions(),
            () => settings,
            createTransport: (_, _) async => (10, '[]'),
            createLocalTransport: () async => (10, '[]'),
          )
          ..fixedAccessCode = fixed
          ..confirmIncoming = confirm;
    addTearDown(signaling.dispose);
    addTearDown(host.dispose);
    await host.setEnabled(true);
    const sid = 'CDCDCDCDCDCDCDCDCDCDCDCDCDCDCDCD';
    const peer = '123456789';
    final first = signaling.sent.stream.first;
    signaling.incoming.add(
      IncomingConnectEvent({
        'sessionId': sid,
        'clientDeviceId': peer,
        'clientPublicKey': base64Encode([1]),
        if (sameAccount) ...{
          'sameAccountVerified': true,
          'sameAccountAuthSecret': 'secret',
        },
      }),
    );
    final message = await first;
    if (message['type'] != 'connect_challenge') return message;
    final response = signaling.sent.stream.first;
    signaling.proofs.add((sid, peer, base64Encode(Uint8List(32)..[0] = tag)));
    return response;
  }

  test('fixed code is accepted only while enabled', () async {
    const on = OsmiumSettings(useFixedAccessCode: true);
    expect(
      (await handshake(on, fixed: 'FIXED1', tag: 2))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(on, fixed: 'FIXED1', tag: 1))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(
        const OsmiumSettings(),
        fixed: 'FIXED1',
        tag: 2,
      ))['code'],
      'INVALID_ACCESS_CODE',
    );
  });

  test('approval dialog gates code peers but not the same account', () async {
    const ask = OsmiumSettings(requireApprovalDialog: true);
    var asked = 0;
    Future<bool> deny(IncomingConnectEvent _) async {
      asked++;
      return false;
    }

    final declined = await handshake(ask, confirm: deny);
    expect(declined['type'], 'connect_reject');
    expect(declined['code'], 'USER_DECLINED');
    expect(
      (await handshake(ask, confirm: (_) async => true))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(ask, confirm: deny, sameAccount: true))['type'],
      'connect_auth_verified',
    );
    expect(
      (await handshake(const OsmiumSettings(), confirm: deny))['type'],
      'connect_auth_verified',
    );
    expect(asked, 1);
  });

  test('extended display host rejects unverified or unsupported requests', () async {
    final signaling = _Signaling();
    final engine = _Engine();
    final host = HostSessionController(
      signaling,
      engine,
      _Permissions(),
      () => const OsmiumSettings(),
      createTransport: (_, _) async => (10, '[]'),
      createLocalTransport: () async => (10, '[]'),
    );
    addTearDown(signaling.dispose);
    addTearDown(host.dispose);

    const sid1 = '11111111111111111111111111111111';
    final reject1 = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'connect_reject',
    );
    signaling.incoming.add(
      IncomingConnectEvent({
        'sessionId': sid1,
        'clientDeviceId': '123456789',
        'clientPublicKey': base64Encode([1]),
        'extendedDisplay': true,
      }),
    );
    expect((await reject1)['code'], 'FORBIDDEN');

    engine.virtualDisplaySupported = false;
    const sid2 = '22222222222222222222222222222222';
    final reject2 = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'connect_reject',
    );
    signaling.incoming.add(
      IncomingConnectEvent({
        'sessionId': sid2,
        'clientDeviceId': '123456789',
        'clientPublicKey': base64Encode([1]),
        'extendedDisplay': true,
        'sameAccountVerified': true,
        'sameAccountAuthSecret': 'same-acct-secret',
      }),
    );
    expect((await reject2)['code'], 'VIRTUAL_DISPLAY_DRIVER_UNAVAILABLE');
  });

  test('extended display host streams independently of host.enabled and cleans up virtual display', () async {
    final signaling = _Signaling()..authenticated = true;
    final engine = _Engine();
    final createdSlots = <(int, int, int, int)>[];
    final stoppedHosts = <int>[];
    var relayUnavailable = false;
    final host = HostSessionController(
      signaling,
      engine,
      _Permissions(),
      () => const OsmiumSettings(),
      createTransport: (_, _) async => (20, '[{"type":"host"}]'),
      createLocalTransport: () async => (20, '[]'),
      punchPeer: (_, _, _) async {
        expect(relayUnavailable, isTrue);
        return true;
      },
      createVirtualDisplay: ({
        required int slotId,
        required int width,
        required int height,
        required int refreshHz,
        int physicalWidthMm = 0,
        int physicalHeightMm = 0,
      }) async {
        createdSlots.add((slotId, width, height, refreshHz));
        return VirtualDisplayCreateResult(
          displayId: 900 + slotId,
          actualWidth: width,
          actualHeight: height,
        );
      },
      startHostExtended: (addr, tag, viewOnly, showCursor, timeout, capture, displayId) async {
        expect(displayId, 901);
        expect(capture.maxWidth, 2560);
        expect(capture.maxHeight, 1440);
        return (1, 777);
      },
      stopHost: (addr) async => stoppedHosts.add(addr),
    );
    addTearDown(signaling.dispose);
    addTearDown(host.dispose);

    // Normal remote control is OFF, yet extended display still succeeds.
    expect(host.enabled, isFalse);

    const sid = '33333333333333333333333333333333';
    const peer = '555666777';
    final challenge = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'connect_challenge',
    );
    signaling.incoming.add(
      IncomingConnectEvent({
        'sessionId': sid,
        'clientDeviceId': peer,
        'clientName': 'iPad Pro',
        'clientPublicKey': base64Encode([1]),
        'extendedDisplay': true,
        'extendedDisplaySpec': {
          'width': 2561, // odd should clamp to even 2560
          'height': 1440,
          'refreshRate': 120,
        },
        'sameAccountVerified': true,
        'sameAccountAuthSecret': 'ext-secret',
      }),
    );
    expect((await challenge)['sessionId'], sid);

    final verified = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'connect_auth_verified',
    );
    signaling.proofs.add((sid, peer, base64Encode(Uint8List(32)..[0] = 1)));
    final verifiedMsg = await verified;
    expect(verifiedMsg['audioCandidates'], isEmpty);

    final confirmed = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'session_confirm',
    );
    final relayRequested = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'relay_fallback',
    );
    signaling.bridges.add(
      const BridgeReadyEvent(
        sessionId: sid,
        peerDeviceId: peer,
        candidatesJson: '[{"ip":"192.168.1.9","port":5000}]',
        stunHost: 'stun.test',
        stunPort: 3478,
        relayToken: '',
        relayPath: '/relay',
        kcpEnabled: true,
      ),
    );
    expect((await relayRequested)['sessionId'], sid);
    relayUnavailable = true;
    signaling.relays.add(
      const RelayFallbackEvent(
        sessionId: sid,
        relayToken: '',
        relayPath: '',
        unavailable: true,
      ),
    );
    await confirmed;

    expect(createdSlots, [(1, 2560, 1440, 120)]);
    expect(host.isDeviceExtendedDisplayActive(peer), isTrue);
    expect(host.activeExtendedDisplays.length, 1);
    expect(host.activeExtendedDisplays.first.streaming, isTrue);
    expect(host.activeExtendedDisplays.first.displayId, 901);

    final endSent = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'session_end',
    );
    host.disconnectExtendedDisplay(sid);
    expect((await endSent)['sessionId'], sid);

    // Wait briefly for finally cleanup to run.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(host.activeExtendedDisplays, isEmpty);
    expect(stoppedHosts, [777]);
    expect(engine.destroyedSlots, contains(1));
  });

  test('inviteDeviceAsExtendedDisplay sends invite and resolves accepted/declined', () async {
    final signaling = _Signaling()..authenticated = true;
    final host = HostSessionController(
      signaling,
      _Engine(),
      _Permissions(),
      () => const OsmiumSettings(),
    );
    addTearDown(signaling.dispose);
    addTearDown(host.dispose);

    final inviteSent = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'extended_display_invite',
    );
    final future = host.inviteDeviceAsExtendedDisplay(
      targetDeviceId: '888999000',
      localDeviceName: 'Studio Mac',
    );
    final msg = await inviteSent;
    expect(msg['targetDeviceId'], '888999000');
    expect(msg['hostDeviceName'], 'Studio Mac');
    signaling.extReplies.add(
      ExtendedDisplayInviteReplyEvent(
        inviteId: msg['inviteId'] as String,
        targetDeviceId: '888999000',
        accepted: true,
      ),
    );
    final res = await future;
    expect(res.ok, isTrue);
    expect(res.code, 'ACCEPTED');

    final inviteSent2 = signaling.sent.stream.firstWhere(
      (m) => m['type'] == 'extended_display_invite',
    );
    final future2 = host.inviteDeviceAsExtendedDisplay(
      targetDeviceId: '888999000',
      localDeviceName: 'Studio Mac',
    );
    final msg2 = await inviteSent2;
    signaling.extReplies.add(
      ExtendedDisplayInviteReplyEvent(
        inviteId: msg2['inviteId'] as String,
        targetDeviceId: '888999000',
        accepted: false,
        reason: 'USER_DECLINED',
      ),
    );
    final res2 = await future2;
    expect(res2.ok, isFalse);
    expect(res2.code, 'USER_DECLINED');
  });

  test('extended display signaling payloads, spec clamping, status & error formatting', () async {
    final spec = ExtendedDisplaySpec.fromJson({
      'width': 9999,
      'height': 101,
      'refreshHz': 300,
      'physicalWidthMm': 2000,
      'physicalHeightMm': -5,
      'inviteId': 'inv123',
    });
    expect(spec, isNotNull);
    expect(spec!.width, 7680);
    expect(spec.height, 320);
    expect(spec.refreshRate, 240);
    expect(spec.physicalWidthMm, 1500);
    expect(spec.physicalHeightMm, 0);
    expect(spec.inviteId, 'inv123');

    final status = HostSessionStatusDto.fromJson({'extendedDisplay': true});
    expect(status.extendedDisplay, isTrue);
    expect(const HostSessionStatusDto().extendedDisplay, isFalse);

    expect(
      formatConnectReject(
        const ConnectRejectEvent(
          sessionId: 'S',
          code: 'VIRTUAL_DISPLAY_DRIVER_UNAVAILABLE',
          reason: '',
        ),
      ),
      contains('虚拟扩展显示器'),
    );
    expect(
      formatConnectReject(
        const ConnectRejectEvent(
          sessionId: 'S',
          code: 'VIRTUAL_DISPLAY_PLUG_FAILED',
          reason: '',
        ),
      ),
      contains('创建虚拟扩展显示器失败'),
    );

    final signaling = _Signaling();
    addTearDown(signaling.dispose);
    final captured = <Map<String, dynamic>>[];
    final sub = signaling.sent.stream.listen(captured.add);
    addTearDown(sub.cancel);

    signaling.sendConnectRequest(
      sessionId: 'ABCD',
      targetDeviceId: '123456789',
      clientPublicKeyBase64: 'pk',
      enableEncryption: true,
      ltoken: 'lt',
      sameAccountConnect: true,
      viewOnly: false,
      extendedDisplay: true,
      extendedDisplaySpec: spec.toJson(),
    );
    signaling.sendChatSignal(
      sessionId: 'ABCD',
      action: 'open',
      candidatesJson: '[{"ip":"1.2.3.4"}]',
    );
    signaling.sendChatSignal(
      sessionId: 'ABCD',
      action: 'reject',
      reason: 'BUSY',
    );
    await Future<void>.delayed(Duration.zero);
    expect(captured.length, 3);
    expect(captured[0]['type'], 'connect_request');
    expect(captured[0]['extendedDisplay'], isTrue);
    expect((captured[0]['extendedDisplaySpec'] as Map)['width'], 7680);
    expect(captured[1]['type'], 'chat_signal');
    expect(captured[1]['action'], 'open');
    expect((captured[1]['candidates'] as List).length, 1);
    expect(captured[2]['type'], 'chat_signal');
    expect(captured[2]['action'], 'reject');
    expect(captured[2]['reason'], 'BUSY');
  });

  test('controller and host advertise remote chat in the bridge handshake', () async {
    final signaling = _Signaling();
    addTearDown(signaling.dispose);
    final captured = <Map<String, dynamic>>[];
    final sub = signaling.sent.stream.listen(captured.add);
    addTearDown(sub.cancel);

    signaling.sendConnectAuth(
      sessionId: 'ABCD',
      targetDeviceId: '123456789',
      authTagBase64: 'dGFn',
      candidatesJson: '[]',
    );
    signaling.sendConnectAuthVerified(
      sessionId: 'ABCD',
      targetClientDeviceId: '123456789',
      candidatesJson: '[]',
      independentAudio: false,
    );
    signaling.sendBridgeCandidates(
      sessionId: 'ABCD',
      candidatesJson: '[]',
      independentAudio: false,
    );
    await Future<void>.delayed(Duration.zero);

    expect(captured.map((message) => message['type']), [
      'connect_auth',
      'connect_auth_verified',
      'bridge_candidates',
    ]);
    for (final message in captured) {
      expect(message['transportCaps'], contains('chat-v1'));
    }
    expect(captured[1]['transportCaps'], isNot(contains('audio-sep-v2')));
    expect(captured[2]['transportCaps'], isNot(contains('audio-sep-v2')));
  });
}
