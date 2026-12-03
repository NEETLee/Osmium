import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/services/engine/osmium_engine.dart';
import 'package:osmium_mac/services/session/remote_chat_service.dart';
import 'package:osmium_mac/services/signaling/signaling_client.dart';

String _hex(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

class _FakeSignaling extends SignalingClient {
  final chatIn = StreamController<ChatSignalEvent>.broadcast();
  final sent = <Map<String, dynamic>>[];

  @override
  Stream<ChatSignalEvent> get chatSignalStream => chatIn.stream;

  @override
  bool sendJson(Map<String, dynamic> payload) {
    sent.add(payload);
    return true;
  }

  @override
  void dispose() {
    unawaited(chatIn.close());
    super.dispose();
  }
}

void main() {
  group('Pure-Dart SHA-256 (FIPS 180-4 vectors)', () {
    test('empty input', () {
      expect(
        _hex(sha256Bytes(Uint8List(0))),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('abc', () {
      expect(
        _hex(sha256Bytes(Uint8List.fromList(utf8.encode('abc')))),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('448-bit / multi-block message', () {
      const msg = 'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq';
      expect(
        _hex(sha256Bytes(Uint8List.fromList(utf8.encode(msg)))),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test(
      'incremental streaming matches single-shot across odd chunk sizes',
      () {
        final data = Uint8List.fromList(
          List<int>.generate(100000, (i) => (i * 31 + 17) & 0xFF),
        );
        final single = sha256Bytes(data);

        final sink = Sha256Sink();
        var pos = 0;
        const sizes = [1, 7, 63, 64, 65, 128, 1023, 16384];
        var sIdx = 0;
        while (pos < data.length) {
          final step = sizes[sIdx % sizes.length];
          final end = (pos + step > data.length) ? data.length : pos + step;
          sink.add(data, pos, end);
          pos = end;
          sIdx++;
        }
        final streamed = sink.finalize();
        expect(constantTimeEquals(single, streamed), isTrue);
      },
    );
  });

  group('deriveChatSessionToken', () {
    test(
      'XORs byte 14 with 0x3A and byte 15 with 0x5C without mutating input',
      () {
        final base = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
        final snapshot = Uint8List.fromList(base);
        final derived = RemoteChatProtocol.deriveChatSessionToken(base);

        expect(base, equals(snapshot));
        for (var i = 0; i < 14; i++) {
          expect(derived[i], equals(base[i]));
        }
        expect(derived[14], equals(base[14] ^ 0x3A));
        expect(derived[15], equals(base[15] ^ 0x5C));
      },
    );
  });

  group(
    'RemoteChat wire framing (100% Windows RemoteChatService.cs compatibility)',
    () {
      final msgId = Uint8List.fromList(
        List<int>.generate(16, (i) => (0xA0 + i) & 0xFF),
      );

      test('FrameOpenWindowNotice (type 1, 1 byte)', () {
        final frame = RemoteChatProtocol.encodeOpenWindowNotice();
        expect(frame.length, 1);
        expect(frame[0], RemoteChatProtocol.frameOpenWindowNotice);
      });

      test('FrameTextMessage (type 2, exact little-endian offsets)', () {
        const unixMs = 1735689600123;
        const text = '你好 Osmium 🔐';
        final frame = RemoteChatProtocol.encodeTextMessage(
          msgId16: msgId,
          unixMs: unixMs,
          text: text,
        )!;

        final utf8Text = utf8.encode(text);
        expect(frame.length, 1 + 16 + 8 + utf8Text.length);
        expect(frame[0], 2);
        expect(frame.sublist(1, 17), equals(msgId));
        expect(
          ByteData.sublistView(frame).getInt64(17, Endian.little),
          equals(unixMs),
        );
        expect(frame.sublist(25), equals(utf8Text));

        final decoded = RemoteChatProtocol.decodeTextMessage(frame)!;
        expect(decoded.msgId, equals(msgId));
        expect(decoded.unixMs, equals(unixMs));
        expect(decoded.text, equals(text));
      });

      test('FrameMediaStart (type 3, exact little-endian offsets)', () {
        const unixMs = 1735689612345;
        const durationMs = 12345;
        const totalBytes = 9876543210;
        const fileName = '演示视频.mp4';
        const mimeType = 'video/mp4';

        final frame = RemoteChatProtocol.encodeMediaStart(
          msgId16: msgId,
          unixMs: unixMs,
          kind: ChatMessageKind.video,
          durationMs: durationMs,
          totalBytes: totalBytes,
          fileName: fileName,
          mimeType: mimeType,
        );

        final nameBytes = utf8.encode(fileName);
        final mimeBytes = utf8.encode(mimeType);
        final bd = ByteData.sublistView(frame);

        expect(frame[0], 3);
        expect(frame.sublist(1, 17), equals(msgId));
        expect(bd.getInt64(17, Endian.little), unixMs);
        expect(frame[25], 4); // Video = 4
        expect(bd.getInt32(26, Endian.little), durationMs);
        expect(bd.getInt64(30, Endian.little), totalBytes);
        expect(bd.getUint16(38, Endian.little), nameBytes.length);
        expect(frame.sublist(40, 40 + nameBytes.length), equals(nameBytes));
        final mimeOffset = 40 + nameBytes.length;
        expect(bd.getUint16(mimeOffset, Endian.little), mimeBytes.length);
        expect(
          frame.sublist(mimeOffset + 2, mimeOffset + 2 + mimeBytes.length),
          equals(mimeBytes),
        );
        expect(frame.length, mimeOffset + 2 + mimeBytes.length);

        final decoded = RemoteChatProtocol.decodeMediaStart(frame)!;
        expect(decoded.msgId, equals(msgId));
        expect(decoded.unixMs, unixMs);
        expect(decoded.kind, ChatMessageKind.video);
        expect(decoded.durationMs, durationMs);
        expect(decoded.totalBytes, totalBytes);
        expect(decoded.fileName, fileName);
        expect(decoded.mimeType, mimeType);
      });

      test('FrameMediaChunk (type 4, exact little-endian offsets)', () {
        final payload = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
        const chunkIdx = 0x01020304;
        final frame = RemoteChatProtocol.encodeMediaChunk(
          msgId16: msgId,
          chunkIndex: chunkIdx,
          data: payload,
        );

        expect(frame.length, 1 + 16 + 4 + payload.length);
        expect(frame[0], 4);
        expect(frame.sublist(1, 17), equals(msgId));
        expect(
          ByteData.sublistView(frame).getUint32(17, Endian.little),
          chunkIdx,
        );
        expect(frame.sublist(21), equals(payload));

        final decoded = RemoteChatProtocol.decodeMediaChunk(frame)!;
        expect(decoded.msgId, equals(msgId));
        expect(decoded.chunkIndex, chunkIdx);
        expect(decoded.data, equals(payload));
      });

      test('FrameMediaEnd (type 5, 49 bytes)', () {
        final digest = sha256Bytes(
          Uint8List.fromList(utf8.encode('voice-data')),
        );
        final frame = RemoteChatProtocol.encodeMediaEnd(
          msgId16: msgId,
          sha256_32: digest,
        );

        expect(frame.length, 49);
        expect(frame[0], 5);
        expect(frame.sublist(1, 17), equals(msgId));
        expect(frame.sublist(17, 49), equals(digest));

        final decoded = RemoteChatProtocol.decodeMediaEnd(frame)!;
        expect(decoded.msgId, equals(msgId));
        expect(decoded.sha256, equals(digest));
      });

      test('FrameMediaCancel (type 6, 17 bytes)', () {
        final frame = RemoteChatProtocol.encodeMediaCancel(msgId);
        expect(frame.length, 17);
        expect(frame[0], 6);
        expect(frame.sublist(1, 17), equals(msgId));
        expect(RemoteChatProtocol.decodeMediaCancel(frame), equals(msgId));
      });

      test('FrameDeliveryAck (type 7, 17 bytes)', () {
        final frame = RemoteChatProtocol.encodeDeliveryAck(msgId);
        expect(frame.length, 17);
        expect(frame[0], 7);
        expect(frame.sublist(1, 17), equals(msgId));
        expect(RemoteChatProtocol.decodeDeliveryAck(frame), equals(msgId));
      });
    },
  );

  group('OsmiumSettings.enableRemoteChat & RemoteChatService lifecycle', () {
    test('enableRemoteChat defaults to true and persists across JSON', () {
      const defaults = OsmiumSettings();
      expect(defaults.enableRemoteChat, isTrue);
      expect(OsmiumSettings.fromJson(const {}).enableRemoteChat, isTrue);

      final disabled = defaults.copyWith(enableRemoteChat: false);
      expect(disabled.enableRemoteChat, isFalse);
      final restored = OsmiumSettings.fromJson(disabled.toJson());
      expect(restored.enableRemoteChat, isFalse);
    });

    test('rejects incoming open when locally disabled and supports host/controller contexts', () async {
      final signaling = _FakeSignaling();
      final svc = RemoteChatService(
        engine: OsmiumEngine(),
        signaling: signaling,
        initialEnabledLocally: false,
        isConservativeNatPunch: () => false,
      );
      addTearDown(svc.dispose);
      addTearDown(signaling.dispose);

      final ctx = RemoteChatContext(
        sessionId: 'AABBCCDDEEFF00112233445566778899',
        peerDeviceId: '123456789',
        peerName: 'Windows PC',
        isLocalHost: true,
        chatSupported: true,
        samePublicNetwork: false,
        stunHost: 'stun.example',
        stunPort: 3478,
        chatSessionToken16: Uint8List(16)..fillRange(0, 16, 7),
        chatAesKey32: Uint8List(32)..fillRange(0, 32, 9),
      );
      svc.setContext(ctx);
      expect(svc.isSessionActive, isTrue);
      expect(svc.isLocalHost, isTrue);
      expect(svc.canOpenChat, isFalse);

      signaling.chatIn.add(
        const ChatSignalEvent(
          sessionId: 'AABBCCDDEEFF00112233445566778899',
          action: 'open',
          candidatesJson: '[]',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(signaling.sent, isNotEmpty);
      expect(signaling.sent.last['type'], 'chat_signal');
      expect(signaling.sent.last['action'], 'reject');
      expect(signaling.sent.last['reason'], 'PEER_DISABLED');

      // Non-matching sessionId should not clear active context.
      svc.clearContextForSession('00000000000000000000000000000000');
      expect(svc.isSessionActive, isTrue);

      // Matching sessionId clears context and zeroes key material.
      svc.clearContextForSession('aabbccddeeff00112233445566778899');
      expect(svc.isSessionActive, isFalse);
      expect(ctx.chatSessionToken16.every((b) => b == 0), isTrue);
      expect(ctx.chatAesKey32.every((b) => b == 0), isTrue);
    });
  });
}
