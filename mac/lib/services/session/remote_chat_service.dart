import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../engine/osmium_engine.dart';
import '../signaling/signaling_client.dart';

/// Pure-Dart incremental SHA-256 digest (FIPS 180-4) for streaming verification
/// of files up to 512 MiB without holding full payloads in RAM.
class Sha256Sink {
  Sha256Sink() : _h = Uint32List.fromList(_initH);

  static final Uint32List _initH = _computeRootFractions(8, 2);
  static final Uint32List _roundK = _computeRootFractions(64, 3);

  static Uint32List _computeRootFractions(int count, int rootDegree) {
    final result = Uint32List(count);
    var found = 0;
    var candidate = 2;
    while (found < count) {
      var isPrime = true;
      for (var d = 2; d * d <= candidate; d++) {
        if (candidate % d == 0) {
          isPrime = false;
          break;
        }
      }
      if (isPrime) {
        final root = rootDegree == 2
            ? math.sqrt(candidate.toDouble())
            : math.pow(candidate.toDouble(), 1.0 / 3.0).toDouble();
        final frac = root - root.floorToDouble();
        result[found] = (frac * 4294967296.0).floor() & 0xFFFFFFFF;
        found++;
      }
      candidate++;
    }
    return result;
  }

  final Uint32List _h;
  final Uint8List _block = Uint8List(64);
  final Uint32List _w = Uint32List(64);
  int _blockPos = 0;
  int _totalBytes = 0;
  bool _finalized = false;

  static int _rotr(int x, int n) =>
      ((x & 0xFFFFFFFF) >>> n) | ((x << (32 - n)) & 0xFFFFFFFF);

  void add(Uint8List data, [int start = 0, int? end]) {
    if (_finalized) {
      throw StateError('Sha256Sink already finalized');
    }
    final stop = end ?? data.length;
    var offset = start;
    while (offset < stop) {
      final take = math.min(64 - _blockPos, stop - offset);
      _block.setRange(_blockPos, _blockPos + take, data, offset);
      _blockPos += take;
      offset += take;
      _totalBytes += take;
      if (_blockPos == 64) {
        _compress(_block);
        _blockPos = 0;
      }
    }
  }

  Uint8List finalize() {
    if (_finalized) {
      throw StateError('Sha256Sink already finalized');
    }
    _finalized = true;
    final totalBits = _totalBytes * 8;

    _block[_blockPos++] = 0x80;
    if (_blockPos > 56) {
      _block.fillRange(_blockPos, 64, 0);
      _compress(_block);
      _blockPos = 0;
    }
    _block.fillRange(_blockPos, 56, 0);

    final bd = ByteData.sublistView(_block);
    final hi = (totalBits ~/ 4294967296) & 0xFFFFFFFF;
    final lo = totalBits & 0xFFFFFFFF;
    bd.setUint32(56, hi, Endian.big);
    bd.setUint32(60, lo, Endian.big);
    _compress(_block);

    final out = Uint8List(32);
    final outBd = ByteData.sublistView(out);
    for (var i = 0; i < 8; i++) {
      outBd.setUint32(i * 4, _h[i], Endian.big);
    }
    return out;
  }

  void _compress(Uint8List chunk) {
    final bd = ByteData.sublistView(chunk);
    for (var i = 0; i < 16; i++) {
      _w[i] = bd.getUint32(i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 =
          _rotr(_w[i - 15], 7) ^ _rotr(_w[i - 15], 18) ^ (_w[i - 15] >>> 3);
      final s1 =
          _rotr(_w[i - 2], 17) ^ _rotr(_w[i - 2], 19) ^ (_w[i - 2] >>> 10);
      _w[i] = (_w[i - 16] + s0 + _w[i - 7] + s1) & 0xFFFFFFFF;
    }

    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];

    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
      final t1 = (h + s1 + ch + _roundK[i] + _w[i]) & 0xFFFFFFFF;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & 0xFFFFFFFF;

      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xFFFFFFFF;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xFFFFFFFF;
    }

    _h[0] = (_h[0] + a) & 0xFFFFFFFF;
    _h[1] = (_h[1] + b) & 0xFFFFFFFF;
    _h[2] = (_h[2] + c) & 0xFFFFFFFF;
    _h[3] = (_h[3] + d) & 0xFFFFFFFF;
    _h[4] = (_h[4] + e) & 0xFFFFFFFF;
    _h[5] = (_h[5] + f) & 0xFFFFFFFF;
    _h[6] = (_h[6] + g) & 0xFFFFFFFF;
    _h[7] = (_h[7] + h) & 0xFFFFFFFF;
  }
}

Uint8List sha256Bytes(Uint8List data) {
  final sink = Sha256Sink();
  sink.add(data);
  return sink.finalize();
}

bool constantTimeEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

enum RemoteChatConnectionState {
  idle,
  connecting,
  connected,
  failed,
  peerDisabled,
  unsupported,
}

enum ChatMessageKind {
  text(1),
  voice(2),
  image(3),
  video(4),
  file(5),
  systemNotice(6);

  const ChatMessageKind(this.wireValue);
  final int wireValue;

  static ChatMessageKind? fromWire(int v) {
    for (final k in ChatMessageKind.values) {
      if (k.wireValue == v) return k;
    }
    return null;
  }
}

enum ChatMessageTransferState {
  sending,
  receiving,
  completed,
  delivered,
  failed,
  canceled,
}

class EphemeralChatMessage {
  EphemeralChatMessage({
    required this.idBytes,
    required this.isOutgoing,
    required this.kind,
    required this.timestampUtc,
    this.senderName = '',
    this.text = '',
    this.fileName = '',
    this.mimeType = '',
    this.totalBytes = 0,
    this.transferredBytes = 0,
    this.durationMs = 0,
    this.memoryData,
    this.ephemeralFilePath,
    required this.state,
    this.errorText,
  }) : idHex = RemoteChatProtocol.msgIdToHex(idBytes);

  final Uint8List idBytes;
  final String idHex;
  final bool isOutgoing;
  final ChatMessageKind kind;
  final DateTime timestampUtc;
  final String senderName;
  String text;
  String fileName;
  String mimeType;
  int totalBytes;
  int transferredBytes;
  int durationMs;
  Uint8List? memoryData;
  String? ephemeralFilePath;
  ChatMessageTransferState state;
  String? errorText;

  double get progressFraction {
    if (totalBytes > 0) {
      return (transferredBytes / totalBytes).clamp(0.0, 1.0);
    }
    return (state == ChatMessageTransferState.completed ||
            state == ChatMessageTransferState.delivered)
        ? 1.0
        : 0.0;
  }

  void scrubMemory() {
    final mem = memoryData;
    if (mem != null) {
      mem.fillRange(0, mem.length, 0);
      memoryData = null;
    }
    text = '';
    ephemeralFilePath = null;
  }
}

class RemoteChatPopupEvent {
  const RemoteChatPopupEvent({
    required this.triggeredByPeer,
    required this.peerName,
    required this.isLocalHost,
  });

  final bool triggeredByPeer;
  final String peerName;
  final bool isLocalHost;
}

class RemoteChatContext {
  RemoteChatContext({
    required this.sessionId,
    required this.peerDeviceId,
    required this.peerName,
    required this.isLocalHost,
    required this.chatSupported,
    required this.samePublicNetwork,
    required this.stunHost,
    required this.stunPort,
    required Uint8List chatSessionToken16,
    required Uint8List chatAesKey32,
  }) : chatSessionToken16 = Uint8List.fromList(chatSessionToken16),
       chatAesKey32 = Uint8List.fromList(chatAesKey32);

  final String sessionId;
  final String peerDeviceId;
  final String peerName;
  final bool isLocalHost;
  final bool chatSupported;
  final bool samePublicNetwork;
  final String stunHost;
  final int stunPort;
  final Uint8List chatSessionToken16;
  final Uint8List chatAesKey32;

  void zeroKeys() {
    chatSessionToken16.fillRange(0, chatSessionToken16.length, 0);
    chatAesKey32.fillRange(0, chatAesKey32.length, 0);
  }
}

/// Wire framing helpers matching Windows `RemoteChatService.cs` byte-for-byte.
class RemoteChatProtocol {
  static const int packetTypePing = 0x12;
  static const int packetTypePong = 0x13;
  static const int packetTypeChatData = 0x44;

  static const int frameOpenWindowNotice = 1;
  static const int frameTextMessage = 2;
  static const int frameMediaStart = 3;
  static const int frameMediaChunk = 4;
  static const int frameMediaEnd = 5;
  static const int frameMediaCancel = 6;
  static const int frameDeliveryAck = 7;

  static const int chunkPayloadSize = 16 * 1024;
  static const int maxPacketBodyBytes = 64 * 1024;
  static const int maxTextChars = 16384;
  static const int maxTextUtf8Bytes = maxPacketBodyBytes - 32; // 65504
  static const int maxVoiceBytes = 4 * 1024 * 1024;
  static const int maxImageBytes = 24 * 1024 * 1024;
  static const int maxFileOrVideoBytes = 512 * 1024 * 1024;
  static const int maxMessagesPerSession = 500;
  static const int maxActiveIncomingMedia = 8;

  static final RegExp _safeExtensionRegex = RegExp(r'^\.[a-zA-Z0-9]{1,8}$');
  static const Set<String> _imageExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
  };
  static const Set<String> _videoExtensions = {
    '.mp4',
    '.mov',
    '.webm',
    '.mkv',
    '.avi',
    '.wmv',
    '.m4v',
  };

  static Uint8List deriveChatSessionToken(Uint8List sessionToken16) {
    final tok = Uint8List.fromList(sessionToken16);
    if (tok.length >= 16) {
      tok[15] ^= 0x5C;
      tok[14] ^= 0x3A;
    }
    return tok;
  }

  static Uint8List generateMsgId([math.Random? rng]) {
    final r = rng ?? math.Random.secure();
    return Uint8List.fromList(List<int>.generate(16, (_) => r.nextInt(256)));
  }

  static String msgIdToHex(Uint8List id16) {
    final sb = StringBuffer();
    for (final b in id16) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List encodeOpenWindowNotice() =>
      Uint8List.fromList(const <int>[frameOpenWindowNotice]);

  static Uint8List? encodeTextMessage({
    required Uint8List msgId16,
    required int unixMs,
    required String text,
  }) {
    if (msgId16.length != 16) return null;
    final clamped = text.length > maxTextChars
        ? text.substring(0, maxTextChars)
        : text;
    final textBytes = utf8.encode(clamped);
    if (textBytes.length > maxTextUtf8Bytes) return null;
    final out = Uint8List(1 + 16 + 8 + textBytes.length);
    out[0] = frameTextMessage;
    out.setRange(1, 17, msgId16);
    ByteData.sublistView(out).setInt64(17, unixMs, Endian.little);
    out.setRange(25, out.length, textBytes);
    return out;
  }

  static ({Uint8List msgId, int unixMs, String text})? decodeTextMessage(
    Uint8List frame,
  ) {
    if (frame.length < 25 || frame[0] != frameTextMessage) return null;
    final msgId = Uint8List.fromList(frame.sublist(1, 17));
    final unixMs = ByteData.sublistView(frame).getInt64(17, Endian.little);
    var text = utf8.decode(frame.sublist(25), allowMalformed: true);
    if (text.length > maxTextChars) {
      text = text.substring(0, maxTextChars);
    }
    return (msgId: msgId, unixMs: unixMs, text: text);
  }

  static Uint8List encodeMediaStart({
    required Uint8List msgId16,
    required int unixMs,
    required ChatMessageKind kind,
    required int durationMs,
    required int totalBytes,
    required String fileName,
    required String mimeType,
  }) {
    var nameBytes = utf8.encode(fileName);
    if (nameBytes.length > 512) nameBytes = nameBytes.sublist(0, 512);
    var mimeBytes = utf8.encode(mimeType);
    if (mimeBytes.length > 128) mimeBytes = mimeBytes.sublist(0, 128);

    final totalLen =
        1 + 16 + 8 + 1 + 4 + 8 + 2 + nameBytes.length + 2 + mimeBytes.length;
    final out = Uint8List(totalLen);
    final bd = ByteData.sublistView(out);
    var pos = 0;
    out[pos++] = frameMediaStart;
    out.setRange(pos, pos + 16, msgId16);
    pos += 16;
    bd.setInt64(pos, unixMs, Endian.little);
    pos += 8;
    out[pos++] = kind.wireValue;
    bd.setInt32(pos, durationMs, Endian.little);
    pos += 4;
    bd.setInt64(pos, totalBytes, Endian.little);
    pos += 8;
    bd.setUint16(pos, nameBytes.length, Endian.little);
    pos += 2;
    out.setRange(pos, pos + nameBytes.length, nameBytes);
    pos += nameBytes.length;
    bd.setUint16(pos, mimeBytes.length, Endian.little);
    pos += 2;
    out.setRange(pos, pos + mimeBytes.length, mimeBytes);
    return out;
  }

  static ({
    Uint8List msgId,
    int unixMs,
    ChatMessageKind kind,
    int durationMs,
    int totalBytes,
    String fileName,
    String mimeType,
  })?
  decodeMediaStart(Uint8List frame) {
    // 1 + 16 + 8 + 1 + 4 + 8 + 2 + 2 = 42 bytes minimum
    if (frame.length < 42 || frame[0] != frameMediaStart) return null;
    final bd = ByteData.sublistView(frame);
    var pos = 1;
    final msgId = Uint8List.fromList(frame.sublist(pos, pos + 16));
    pos += 16;
    final unixMs = bd.getInt64(pos, Endian.little);
    pos += 8;
    final kind = ChatMessageKind.fromWire(frame[pos++]);
    if (kind == null) return null;
    final durationMs = bd.getInt32(pos, Endian.little);
    pos += 4;
    final totalBytes = bd.getInt64(pos, Endian.little);
    pos += 8;

    final nameLen = bd.getUint16(pos, Endian.little);
    pos += 2;
    if (pos + nameLen + 2 > frame.length) return null;
    final fileName = utf8.decode(
      frame.sublist(pos, pos + nameLen),
      allowMalformed: true,
    );
    pos += nameLen;

    final mimeLen = bd.getUint16(pos, Endian.little);
    pos += 2;
    if (pos + mimeLen > frame.length) return null;
    final mimeType = utf8.decode(
      frame.sublist(pos, pos + mimeLen),
      allowMalformed: true,
    );

    return (
      msgId: msgId,
      unixMs: unixMs,
      kind: kind,
      durationMs: durationMs,
      totalBytes: totalBytes,
      fileName: fileName,
      mimeType: mimeType,
    );
  }

  static Uint8List encodeMediaChunk({
    required Uint8List msgId16,
    required int chunkIndex,
    required Uint8List data,
    int offset = 0,
    int? length,
  }) {
    final sliceLen = length ?? (data.length - offset);
    final out = Uint8List(1 + 16 + 4 + sliceLen);
    out[0] = frameMediaChunk;
    out.setRange(1, 17, msgId16);
    ByteData.sublistView(out).setUint32(17, chunkIndex, Endian.little);
    out.setRange(21, 21 + sliceLen, data, offset);
    return out;
  }

  static ({Uint8List msgId, int chunkIndex, Uint8List data})? decodeMediaChunk(
    Uint8List frame,
  ) {
    if (frame.length < 21 || frame[0] != frameMediaChunk) return null;
    final msgId = Uint8List.fromList(frame.sublist(1, 17));
    final chunkIndex = ByteData.sublistView(frame).getUint32(17, Endian.little);
    final data = Uint8List.fromList(frame.sublist(21));
    return (msgId: msgId, chunkIndex: chunkIndex, data: data);
  }

  static Uint8List encodeMediaEnd({
    required Uint8List msgId16,
    required Uint8List sha256_32,
  }) {
    final out = Uint8List(49);
    out[0] = frameMediaEnd;
    out.setRange(1, 17, msgId16);
    out.setRange(17, 49, sha256_32);
    return out;
  }

  static ({Uint8List msgId, Uint8List sha256})? decodeMediaEnd(
    Uint8List frame,
  ) {
    if (frame.length < 49 || frame[0] != frameMediaEnd) return null;
    return (
      msgId: Uint8List.fromList(frame.sublist(1, 17)),
      sha256: Uint8List.fromList(frame.sublist(17, 49)),
    );
  }

  static Uint8List encodeMediaCancel(Uint8List msgId16) {
    final out = Uint8List(17);
    out[0] = frameMediaCancel;
    out.setRange(1, 17, msgId16);
    return out;
  }

  static Uint8List? decodeMediaCancel(Uint8List frame) {
    if (frame.length < 17 || frame[0] != frameMediaCancel) return null;
    return Uint8List.fromList(frame.sublist(1, 17));
  }

  static Uint8List encodeDeliveryAck(Uint8List msgId16) {
    final out = Uint8List(17);
    out[0] = frameDeliveryAck;
    out.setRange(1, 17, msgId16);
    return out;
  }

  static Uint8List? decodeDeliveryAck(Uint8List frame) {
    if (frame.length < 17 || frame[0] != frameDeliveryAck) return null;
    return Uint8List.fromList(frame.sublist(1, 17));
  }

  static DateTime safeTimestamp(int unixMs) {
    if (unixMs > 946684800000 && unixMs < 4102444800000) {
      return DateTime.fromMillisecondsSinceEpoch(unixMs, isUtc: true);
    }
    return DateTime.now().toUtc();
  }

  static String fileExtension(String name) {
    final slash = math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
    final base = slash >= 0 ? name.substring(slash + 1) : name;
    final dot = base.lastIndexOf('.');
    if (dot <= 0 || dot >= base.length - 1) return '';
    return base.substring(dot);
  }

  static ChatMessageKind classifyFileKind(String extension, int fileSizeBytes) {
    final lower = extension.toLowerCase();
    if (_videoExtensions.contains(lower)) return ChatMessageKind.video;
    if (_imageExtensions.contains(lower) && fileSizeBytes <= maxImageBytes) {
      return ChatMessageKind.image;
    }
    return ChatMessageKind.file;
  }

  static String sanitizeDisplayFileName(String raw, ChatMessageKind kind) {
    final trimmed = raw.trim();
    final slash = math.max(trimmed.lastIndexOf('/'), trimmed.lastIndexOf('\\'));
    final baseName = slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
    const forbidden = '<>:"/\\|?*';
    final sb = StringBuffer();
    for (var i = 0; i < baseName.length; i++) {
      final code = baseName.codeUnitAt(i);
      final ch = baseName[i];
      if (code < 0x20 || code == 0x7F || forbidden.contains(ch)) continue;
      sb.write(ch);
      if (sb.length >= 180) break;
    }
    var cleaned = sb.toString();
    while (cleaned.startsWith('.') || cleaned.startsWith(' ')) {
      cleaned = cleaned.substring(1);
    }
    while (cleaned.endsWith('.') || cleaned.endsWith(' ')) {
      cleaned = cleaned.substring(0, cleaned.length - 1);
    }
    if (cleaned.isNotEmpty) return cleaned;
    return switch (kind) {
      ChatMessageKind.voice => 'voice.wav',
      ChatMessageKind.image => 'image.png',
      ChatMessageKind.video => 'video.mp4',
      _ => 'file.bin',
    };
  }

  static String sanitizeExtension(String? ext) {
    if (ext == null || ext.trim().isEmpty) return '.bin';
    final trimmed = ext.trim();
    return _safeExtensionRegex.hasMatch(trimmed)
        ? trimmed.toLowerCase()
        : '.bin';
  }

  static String guessMimeType(String ext) {
    return switch (ext.toLowerCase()) {
      '.png' => 'image/png',
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.webp' => 'image/webp',
      '.gif' => 'image/gif',
      '.bmp' => 'image/bmp',
      '.mp4' || '.m4v' => 'video/mp4',
      '.mov' => 'video/quicktime',
      '.webm' => 'video/webm',
      '.mkv' => 'video/x-matroska',
      '.avi' => 'video/x-msvideo',
      '.wmv' => 'video/x-ms-wmv',
      '.wav' => 'audio/wav',
      _ => 'application/octet-stream',
    };
  }
}

// Top-level isolate helpers so no unsendable closures are captured.
(int, String)? _probeChatTransportOnIsolate(String stunHost, int stunPort) {
  final eng = OsmiumEngine();
  if (!eng.isAvailable) return null;
  if (stunHost.trim().isNotEmpty && stunPort > 0) {
    final created = eng.createTransport(
      stunHost: stunHost.trim(),
      stunPort: stunPort,
    );
    if (created != null && created.handle != nullptr) {
      return (
        created.handle.address,
        created.candidatesJson.isNotEmpty ? created.candidatesJson : '[]',
      );
    }
  }
  final local = eng.createLocalTransport();
  if (local != null && local.handle != nullptr) {
    return (
      local.handle.address,
      local.candidatesJson.isNotEmpty ? local.candidatesJson : '[]',
    );
  }
  return null;
}

class _ChatWorkerInit {
  const _ChatWorkerInit({
    required this.mainPort,
    required this.transportAddr,
    required this.isLocalHost,
    required this.conservativeNatPunch,
    required this.punchDelayMs,
    required this.samePublicNetwork,
    required this.chatSessionToken16,
    required this.chatAesKey32,
    required this.peerCandidatesJson,
  });

  final SendPort mainPort;
  final int transportAddr;
  final bool isLocalHost;
  final bool conservativeNatPunch;
  final int punchDelayMs;
  final bool samePublicNetwork;
  final Uint8List chatSessionToken16;
  final Uint8List chatAesKey32;
  final String peerCandidatesJson;
}

void _chatLinkWorkerEntry(_ChatWorkerInit init) {
  final eng = OsmiumEngine();
  final transport = Pointer<Void>.fromAddress(init.transportAddr);
  final token = Uint8List.fromList(init.chatSessionToken16);
  final aesKey = Uint8List.fromList(init.chatAesKey32);
  try {
    if (!eng.isAvailable || transport == nullptr) {
      init.mainPort.send(('punch_failed', 'ENGINE_UNAVAILABLE'));
      return;
    }

    eng.setNatPunchConservative(init.conservativeNatPunch);
    eng.setTransportPunchHint(
      transport: transport,
      punchDelayMs: init.punchDelayMs.clamp(0, 300),
      samePublicNetwork: init.samePublicNetwork,
    );
    // CRITICAL: Must set Host role BEFORE connectPeerP2P and setTransportKey
    // so AES-GCM directional subkeys match Windows PeerRole::Host vs Client.
    if (init.isLocalHost) {
      eng.setTransportHostRole(transport);
    }

    final peerCands = init.peerCandidatesJson.trim().isEmpty
        ? '[]'
        : init.peerCandidatesJson;
    final p2p = eng.connectPeerP2P(
      transport: transport,
      sessionToken16: token,
      peerCandidatesJson: peerCands,
      timeoutMs: 12000,
    );
    if (!p2p.success) {
      init.mainPort.send(('punch_failed', 'PUNCH_FAILED'));
      return;
    }

    eng.setTransportEncryption(transport, true);
    if (!eng.setTransportKey(transport, aesKey)) {
      init.mainPort.send(('punch_failed', 'KEY_FAILED'));
      return;
    }
    eng.setTransportKcpEnabled(transport: transport, enabled: true);

    token.fillRange(0, token.length, 0);
    aesKey.fillRange(0, aesKey.length, 0);

    init.mainPort.send(('connected', p2p.route, p2p.endpoint));

    while (true) {
      final rx = eng.receiveTransportPacket(
        transport,
        RemoteChatProtocol.maxPacketBodyBytes,
        150,
      );
      if (rx.status == 0) continue;
      if (rx.status < 0) {
        if (rx.status == -2) continue;
        break;
      }
      if (rx.packetType == RemoteChatProtocol.packetTypePing) {
        init.mainPort.send(('ping', null));
        continue;
      }
      if (rx.packetType == RemoteChatProtocol.packetTypePong) {
        continue;
      }
      if (rx.packetType == RemoteChatProtocol.packetTypeChatData &&
          rx.payload.isNotEmpty) {
        init.mainPort.send((
          'frame',
          TransferableTypedData.fromList([rx.payload]),
        ));
      }
    }
    init.mainPort.send(('rx_ended', null));
  } catch (_) {
    init.mainPort.send(('punch_failed', 'PUNCH_FAILED'));
  } finally {
    token.fillRange(0, token.length, 0);
    aesKey.fillRange(0, aesKey.length, 0);
  }
}

class _IncomingMediaState {
  _IncomingMediaState({required this.message, this.memoryBuffer, this.file});

  final EphemeralChatMessage message;
  final BytesBuilder? memoryBuffer;
  final RandomAccessFile? file;
  final Sha256Sink hasher = Sha256Sink();
  int nextChunkIndex = 0;
  int receivedBytes = 0;

  void closeSilent() {
    try {
      file?.closeSync();
    } catch (_) {}
  }
}

class _OutgoingCancelToken {
  bool canceled = false;
}

class _ActiveTransportLink {
  _ActiveTransportLink({
    required this.generation,
    required this.transport,
    required this.localCandidatesJson,
    required this.waitingForAccept,
  });

  final int generation;
  final Pointer<Void> transport;
  final String localCandidatesJson;
  bool waitingForAccept;
  bool punchingStarted = false;
  bool connected = false;
  bool closed = false;
  int route = 0;
  String activeEndpoint = '';
  Timer? acceptTimer;
  Timer? keepaliveTimer;
  Completer<void>? workerExited;
}

/// Ephemeral, end-to-end encrypted RemoteChat service 100% wire-compatible
/// with Windows `RemoteChatService.cs`, supporting both Controller and Host.
class RemoteChatService extends ChangeNotifier {
  RemoteChatService({
    required this.engine,
    required this.signaling,
    required bool initialEnabledLocally,
    required this._isConservativeNatPunch,
  }) : _enabledLocally = initialEnabledLocally {
    unawaited(_sweepOrphanedEphemeralDirectories());
    _chatSignalSub = signaling.chatSignalStream.listen(_onChatSignal);
  }

  final OsmiumEngine engine;
  final SignalingClient signaling;
  final bool Function() _isConservativeNatPunch;

  StreamSubscription<ChatSignalEvent>? _chatSignalSub;
  final StreamController<RemoteChatPopupEvent> _popupCtrl =
      StreamController<RemoteChatPopupEvent>.broadcast();
  Stream<RemoteChatPopupEvent> get popupRequestedStream => _popupCtrl.stream;

  RemoteChatContext? _context;
  _ActiveTransportLink? _link;
  String? _sessionTempDir;
  String? _ephemeralRootDir;
  int _generation = 0;

  bool _enabledLocally;
  bool _dialogOpen = false;
  int _unreadCount = 0;
  bool _disposed = false;

  RemoteChatConnectionState _connectionState = RemoteChatConnectionState.idle;
  String _statusDetail = '';
  int _connectedRoute = 0;

  final List<EphemeralChatMessage> _messages = <EphemeralChatMessage>[];
  final Map<String, EphemeralChatMessage> _messageById =
      <String, EphemeralChatMessage>{};
  final Map<String, _IncomingMediaState> _incomingMedia =
      <String, _IncomingMediaState>{};
  final Map<String, _OutgoingCancelToken> _outgoingCancels =
      <String, _OutgoingCancelToken>{};

  bool get isSessionActive => _context != null;
  String? get activeSessionId => _context?.sessionId;
  bool get isChatSupportedByPeer => _context?.chatSupported == true;
  bool get isEnabledLocally => _enabledLocally;
  bool get canOpenChat =>
      _context != null && _context!.chatSupported && _enabledLocally;
  RemoteChatConnectionState get connectionState => _connectionState;
  int get connectedRoute => _connectedRoute;
  String get statusDetail => _statusDetail;
  String get peerName => _context?.peerName ?? '';
  bool get isLocalHost => _context?.isLocalHost == true;
  int get unreadCount => _unreadCount;
  bool get isDialogOpen => _dialogOpen;
  List<EphemeralChatMessage> get messages => List.unmodifiable(_messages);

  void setDialogOpen(bool open) {
    if (_dialogOpen == open) return;
    _dialogOpen = open;
    if (open && _unreadCount > 0) {
      _unreadCount = 0;
      notifyListeners();
    }
  }

  void setLocalEnabled(bool enabled) {
    if (_enabledLocally == enabled) return;
    _enabledLocally = enabled;
    if (!enabled) {
      final ctx = _context;
      if (ctx != null && _link != null) {
        signaling.sendChatSignal(sessionId: ctx.sessionId, action: 'close');
      }
      _unreadCount = 0;
      _tearDownCurrentLink(
        _context == null
            ? RemoteChatConnectionState.idle
            : (_context!.chatSupported
                  ? RemoteChatConnectionState.idle
                  : RemoteChatConnectionState.unsupported),
        '',
      );
    } else {
      notifyListeners();
    }
  }

  /// Activates a new session context or destroys the current one when `null`.
  void setContext(RemoteChatContext? context) {
    if (context == null) {
      destroyCurrentSession();
      return;
    }
    if (_disposed) {
      context.zeroKeys();
      return;
    }
    final prev = _context;
    if (prev != null &&
        prev.sessionId.toUpperCase() != context.sessionId.toUpperCase()) {
      destroyCurrentSession();
    } else if (prev != null && !identical(prev, context)) {
      prev.zeroKeys();
    }
    _context = context;
    _connectionState = context.chatSupported
        ? RemoteChatConnectionState.idle
        : RemoteChatConnectionState.unsupported;
    _statusDetail = '';
    _connectedRoute = 0;
    _unreadCount = 0;
    notifyListeners();
  }

  /// Destroys the active chat session only if it belongs to [sessionId].
  void clearContextForSession(String sessionId) {
    if (sessionId.isEmpty) return;
    final ctx = _context;
    if (ctx != null && ctx.sessionId.toUpperCase() == sessionId.toUpperCase()) {
      destroyCurrentSession();
    }
  }

  Future<({bool ok, String reasonCode})> openChat({
    bool forceReconnect = false,
  }) async {
    final ctx = _context;
    if (ctx == null) return (ok: false, reasonCode: 'NO_SESSION');
    if (!_enabledLocally) return (ok: false, reasonCode: 'LOCAL_DISABLED');
    if (!ctx.chatSupported) {
      _setConnectionState(
        RemoteChatConnectionState.unsupported,
        0,
        'UNSUPPORTED_PLATFORM',
      );
      return (ok: false, reasonCode: 'UNSUPPORTED_PLATFORM');
    }

    _emitPopup(
      RemoteChatPopupEvent(
        triggeredByPeer: false,
        peerName: ctx.peerName,
        isLocalHost: ctx.isLocalHost,
      ),
    );

    final existing = _link;
    if (!forceReconnect && existing != null && !existing.closed) {
      if (existing.connected) {
        _sendRawChatFrame(
          existing,
          RemoteChatProtocol.encodeOpenWindowNotice(),
        );
        return (ok: true, reasonCode: 'OK');
      }
      if (existing.waitingForAccept || existing.punchingStarted) {
        return (ok: true, reasonCode: 'CONNECTING');
      }
    }

    unawaited(_initiateLocalOpen(ctx));
    return (ok: true, reasonCode: 'CONNECTING');
  }

  Future<void> _initiateLocalOpen(RemoteChatContext ctx) async {
    if (_disposed ||
        _context == null ||
        _context!.sessionId.toUpperCase() != ctx.sessionId.toUpperCase()) {
      return;
    }

    _tearDownLinkOnly();
    final gen = ++_generation;
    _setConnectionState(RemoteChatConnectionState.connecting, 0, '');

    final probed = await _probeChatTransport(ctx.stunHost, ctx.stunPort);
    if (probed == null) {
      if (_isCurrentGeneration(gen)) {
        _setConnectionState(RemoteChatConnectionState.failed, 0, 'BIND_FAILED');
      }
      return;
    }

    final transport = Pointer<Void>.fromAddress(probed.$1);
    if (_disposed ||
        _generation != gen ||
        _context == null ||
        _context!.sessionId.toUpperCase() != ctx.sessionId.toUpperCase()) {
      engine.destroyTransport(transport);
      return;
    }

    final link = _ActiveTransportLink(
      generation: gen,
      transport: transport,
      localCandidatesJson: probed.$2,
      waitingForAccept: true,
    );
    _link = link;

    final sent = signaling.sendChatSignal(
      sessionId: ctx.sessionId,
      action: 'open',
      candidatesJson: link.localCandidatesJson,
    );
    if (!sent) {
      if (_isCurrentGeneration(gen)) {
        _tearDownCurrentLink(
          RemoteChatConnectionState.failed,
          'SIGNALING_OFFLINE',
        );
      }
      return;
    }

    link.acceptTimer = Timer(const Duration(seconds: 15), () {
      if (_generation == gen &&
          identical(_link, link) &&
          link.waitingForAccept &&
          !link.punchingStarted) {
        _tearDownCurrentLink(
          RemoteChatConnectionState.failed,
          'ACCEPT_TIMEOUT',
        );
      }
    });
  }

  void _onChatSignal(ChatSignalEvent args) {
    unawaited(_handleChatSignal(args));
  }

  Future<void> _handleChatSignal(ChatSignalEvent args) async {
    final ctx = _context;
    if (_disposed ||
        ctx == null ||
        ctx.sessionId.toUpperCase() != args.sessionId.toUpperCase()) {
      return;
    }

    final action = args.action.trim().toLowerCase();
    if (action == 'reject') {
      final upperReason = args.reason.toUpperCase();
      final nextState = upperReason == 'PEER_DISABLED'
          ? RemoteChatConnectionState.peerDisabled
          : upperReason == 'UNSUPPORTED_PLATFORM'
          ? RemoteChatConnectionState.unsupported
          : RemoteChatConnectionState.failed;
      _tearDownCurrentLink(nextState, args.reason);
      return;
    }

    if (action == 'close') {
      return;
    }

    if (!ctx.chatSupported) {
      signaling.sendChatSignal(
        sessionId: ctx.sessionId,
        action: 'reject',
        reason: 'UNSUPPORTED_PLATFORM',
      );
      return;
    }

    if (action == 'open') {
      if (!_enabledLocally) {
        signaling.sendChatSignal(
          sessionId: ctx.sessionId,
          action: 'reject',
          reason: 'PEER_DISABLED',
        );
        return;
      }

      _emitPopup(
        RemoteChatPopupEvent(
          triggeredByPeer: true,
          peerName: ctx.peerName,
          isLocalHost: ctx.isLocalHost,
        ),
      );

      final existing = _link;
      if (existing != null && !existing.closed && existing.connected) {
        _sendRawChatFrame(
          existing,
          RemoteChatProtocol.encodeOpenWindowNotice(),
        );
        return;
      }

      // Glare resolution: both sides opened simultaneously.
      if (existing != null &&
          !existing.closed &&
          existing.waitingForAccept &&
          !existing.punchingStarted) {
        existing.waitingForAccept = false;
        existing.acceptTimer?.cancel();
        existing.acceptTimer = null;
        signaling.sendChatSignal(
          sessionId: ctx.sessionId,
          action: 'accept',
          candidatesJson: existing.localCandidatesJson,
        );
        _beginHolePunch(
          ctx,
          existing,
          args.candidatesJson,
          args.samePublicNetwork,
          args.punchDelayMs,
        );
        return;
      }

      _tearDownLinkOnly();
      final gen = ++_generation;
      _setConnectionState(RemoteChatConnectionState.connecting, 0, '');

      final stunHost = args.stunHost.trim().isNotEmpty
          ? args.stunHost.trim()
          : ctx.stunHost;
      final stunPort = args.stunPort > 0 ? args.stunPort : ctx.stunPort;
      final probed = await _probeChatTransport(stunHost, stunPort);
      if (probed == null) {
        if (_isCurrentGeneration(gen)) {
          _setConnectionState(
            RemoteChatConnectionState.failed,
            0,
            'BIND_FAILED',
          );
        }
        return;
      }

      final transport = Pointer<Void>.fromAddress(probed.$1);
      if (_disposed ||
          _generation != gen ||
          _context == null ||
          _context!.sessionId.toUpperCase() != ctx.sessionId.toUpperCase()) {
        engine.destroyTransport(transport);
        return;
      }

      final link = _ActiveTransportLink(
        generation: gen,
        transport: transport,
        localCandidatesJson: probed.$2,
        waitingForAccept: false,
      );
      _link = link;

      final sent = signaling.sendChatSignal(
        sessionId: ctx.sessionId,
        action: 'accept',
        candidatesJson: link.localCandidatesJson,
      );
      if (!sent) {
        if (_isCurrentGeneration(gen)) {
          _tearDownCurrentLink(
            RemoteChatConnectionState.failed,
            'SIGNALING_OFFLINE',
          );
        }
        return;
      }

      _beginHolePunch(
        ctx,
        link,
        args.candidatesJson,
        args.samePublicNetwork,
        args.punchDelayMs,
      );
      return;
    }

    if (action == 'accept') {
      final link = _link;
      if (link == null ||
          link.closed ||
          link.punchingStarted ||
          link.connected) {
        return;
      }
      link.waitingForAccept = false;
      link.acceptTimer?.cancel();
      link.acceptTimer = null;
      _beginHolePunch(
        ctx,
        link,
        args.candidatesJson,
        args.samePublicNetwork,
        args.punchDelayMs,
      );
    }
  }

  Future<(int, String)?> _probeChatTransport(
    String stunHost,
    int stunPort,
  ) async {
    if (!engine.isAvailable) return null;
    try {
      return await Isolate.run(
        () => _probeChatTransportOnIsolate(stunHost, stunPort),
      );
    } catch (_) {
      return null;
    }
  }

  void _beginHolePunch(
    RemoteChatContext ctx,
    _ActiveTransportLink link,
    String peerCandidatesJson,
    bool samePublicNetwork,
    int punchDelayMs,
  ) {
    if (_disposed || !identical(_link, link) || link.punchingStarted) return;
    link.punchingStarted = true;

    final mainPort = ReceivePort();
    final exited = Completer<void>();
    link.workerExited = exited;

    mainPort.listen((dynamic message) {
      if (message == null) {
        mainPort.close();
        exited.complete();
        if (identical(_link, link)) {
          _tearDownCurrentLink(RemoteChatConnectionState.failed, 'LINK_CLOSED');
        }
        return;
      }
      if (_disposed || !identical(_link, link) || link.closed) return;
      if (message is (String, Object?, Object?)) {
        final tag = message.$1;
        if (tag == 'connected') {
          final route = message.$2 as int? ?? 0;
          final endpoint = message.$3 as String? ?? '';
          link.connected = true;
          link.route = route;
          link.activeEndpoint = endpoint;
          _startKeepalive(link);
          _setConnectionState(RemoteChatConnectionState.connected, route, '');
        }
        return;
      }
      if (message is! (String, Object?)) return;
      final (tag, data) = message;
      switch (tag) {
        case 'punch_failed':
          if (_isCurrentGeneration(link.generation)) {
            _tearDownCurrentLink(
              RemoteChatConnectionState.failed,
              (data as String?) ?? 'PUNCH_FAILED',
            );
          }
          break;
        case 'ping':
          if (link.connected && !link.closed) {
            engine.sendTransportPacket(
              link.transport,
              RemoteChatProtocol.packetTypePong,
              Uint8List(0),
            );
          }
          break;
        case 'frame':
          if (data is TransferableTypedData) {
            final bytes = data.materialize().asUint8List();
            _handleIncomingChatFrame(link, bytes);
          }
          break;
        case 'rx_ended':
          if (_isCurrentGeneration(link.generation) && link.connected) {
            _tearDownCurrentLink(
              RemoteChatConnectionState.failed,
              'LINK_CLOSED',
            );
          }
          break;
      }
    });

    final initMsg = _ChatWorkerInit(
      mainPort: mainPort.sendPort,
      transportAddr: link.transport.address,
      isLocalHost: ctx.isLocalHost,
      conservativeNatPunch: _isConservativeNatPunch(),
      punchDelayMs: punchDelayMs.clamp(0, 300),
      samePublicNetwork: samePublicNetwork || ctx.samePublicNetwork,
      chatSessionToken16: Uint8List.fromList(ctx.chatSessionToken16),
      chatAesKey32: Uint8List.fromList(ctx.chatAesKey32),
      peerCandidatesJson: peerCandidatesJson,
    );

    unawaited(
      Isolate.spawn(
        _chatLinkWorkerEntry,
        initMsg,
        onExit: mainPort.sendPort,
        debugName: 'OsmiumRemoteChatWorker',
      ).then<void>((_) {}).catchError((Object _) {
        mainPort.close();
        exited.complete();
        if (_isCurrentGeneration(link.generation)) {
          _tearDownCurrentLink(
            RemoteChatConnectionState.failed,
            'PUNCH_FAILED',
          );
        }
      }),
    );
  }

  void _startKeepalive(_ActiveTransportLink link) {
    link.keepaliveTimer?.cancel();
    link.keepaliveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_disposed ||
          !identical(_link, link) ||
          !link.connected ||
          link.closed) {
        link.keepaliveTimer?.cancel();
        return;
      }
      engine.sendTransportPacket(
        link.transport,
        RemoteChatProtocol.packetTypePing,
        Uint8List(0),
      );
    });
  }

  void _handleIncomingChatFrame(_ActiveTransportLink link, Uint8List frame) {
    if (frame.isEmpty) return;
    final ctx = _context;
    if (ctx == null) return;

    switch (frame[0]) {
      case RemoteChatProtocol.frameOpenWindowNotice:
        if (_enabledLocally) {
          _emitPopup(
            RemoteChatPopupEvent(
              triggeredByPeer: true,
              peerName: ctx.peerName,
              isLocalHost: ctx.isLocalHost,
            ),
          );
        }
        break;

      case RemoteChatProtocol.frameTextMessage:
        final parsed = RemoteChatProtocol.decodeTextMessage(frame);
        if (parsed == null) return;
        final msg = EphemeralChatMessage(
          idBytes: parsed.msgId,
          isOutgoing: false,
          kind: ChatMessageKind.text,
          timestampUtc: RemoteChatProtocol.safeTimestamp(parsed.unixMs),
          senderName: ctx.peerName,
          text: parsed.text,
          state: ChatMessageTransferState.completed,
        );
        if (_addMessageIfNew(msg)) {
          _sendDeliveryAck(link, parsed.msgId);
          _onIncomingMessageActivity(ctx);
        }
        break;

      case RemoteChatProtocol.frameMediaStart:
        _handleIncomingMediaStart(ctx, frame);
        break;

      case RemoteChatProtocol.frameMediaChunk:
        _handleIncomingMediaChunk(frame);
        break;

      case RemoteChatProtocol.frameMediaEnd:
        _handleIncomingMediaEnd(link, ctx, frame);
        break;

      case RemoteChatProtocol.frameMediaCancel:
        final msgId = RemoteChatProtocol.decodeMediaCancel(frame);
        if (msgId == null) return;
        final hex = RemoteChatProtocol.msgIdToHex(msgId);
        final state = _incomingMedia.remove(hex);
        if (state != null) {
          final pathToRemove = state.message.ephemeralFilePath;
          state.closeSilent();
          _tryDeleteFileSilent(pathToRemove);
          state.message.ephemeralFilePath = null;
          state.message.state = ChatMessageTransferState.canceled;
          notifyListeners();
        }
        break;

      case RemoteChatProtocol.frameDeliveryAck:
        final msgId = RemoteChatProtocol.decodeDeliveryAck(frame);
        if (msgId == null) return;
        final hex = RemoteChatProtocol.msgIdToHex(msgId);
        final target = _messageById[hex];
        if (target != null && target.isOutgoing) {
          target.state = ChatMessageTransferState.delivered;
          notifyListeners();
        }
        break;
    }
  }

  void _handleIncomingMediaStart(RemoteChatContext ctx, Uint8List frame) {
    if (_incomingMedia.length >= RemoteChatProtocol.maxActiveIncomingMedia) {
      return;
    }
    final parsed = RemoteChatProtocol.decodeMediaStart(frame);
    if (parsed == null) return;

    final kind = parsed.kind;
    if (kind != ChatMessageKind.voice &&
        kind != ChatMessageKind.image &&
        kind != ChatMessageKind.video &&
        kind != ChatMessageKind.file) {
      return;
    }

    final maxAllowed = switch (kind) {
      ChatMessageKind.voice => RemoteChatProtocol.maxVoiceBytes,
      ChatMessageKind.image => RemoteChatProtocol.maxImageBytes,
      _ => RemoteChatProtocol.maxFileOrVideoBytes,
    };
    if (parsed.totalBytes <= 0 || parsed.totalBytes > maxAllowed) return;

    final msgHex = RemoteChatProtocol.msgIdToHex(parsed.msgId);
    if (_incomingMedia.containsKey(msgHex) ||
        _messageById.containsKey(msgHex)) {
      return;
    }

    final safeDisplayName = RemoteChatProtocol.sanitizeDisplayFileName(
      parsed.fileName,
      kind,
    );
    final keepInMemory =
        kind == ChatMessageKind.voice || kind == ChatMessageKind.image;

    BytesBuilder? mem;
    RandomAccessFile? file;
    String? tempPath;
    try {
      if (keepInMemory) {
        mem = BytesBuilder(copy: false);
      } else {
        final dir = _ensureSessionTempDirSync(ctx.sessionId);
        final safeExt = RemoteChatProtocol.sanitizeExtension(
          RemoteChatProtocol.fileExtension(safeDisplayName),
        );
        tempPath = '$dir${Platform.pathSeparator}$msgHex$safeExt';
        file = File(tempPath).openSync(mode: FileMode.writeOnly);
      }

      final mime = parsed.mimeType.length <= 128
          ? parsed.mimeType
          : parsed.mimeType.substring(0, 128);
      final msg = EphemeralChatMessage(
        idBytes: parsed.msgId,
        isOutgoing: false,
        kind: kind,
        timestampUtc: RemoteChatProtocol.safeTimestamp(parsed.unixMs),
        senderName: ctx.peerName,
        fileName: safeDisplayName,
        mimeType: mime,
        totalBytes: parsed.totalBytes,
        transferredBytes: 0,
        durationMs: parsed.durationMs.clamp(0, 120000),
        ephemeralFilePath: tempPath,
        state: ChatMessageTransferState.receiving,
      );

      _incomingMedia[msgHex] = _IncomingMediaState(
        message: msg,
        memoryBuffer: mem,
        file: file,
      );

      _addMessageIfNew(msg);
      _onIncomingMessageActivity(ctx);
    } catch (_) {
      try {
        file?.closeSync();
      } catch (_) {}
      _tryDeleteFileSilent(tempPath);
    }
  }

  void _handleIncomingMediaChunk(Uint8List frame) {
    final parsed = RemoteChatProtocol.decodeMediaChunk(frame);
    if (parsed == null) return;
    final hex = RemoteChatProtocol.msgIdToHex(parsed.msgId);
    final state = _incomingMedia[hex];
    if (state == null) return;
    if (parsed.chunkIndex != state.nextChunkIndex) return;
    if (state.receivedBytes + parsed.data.length > state.message.totalBytes) {
      return;
    }

    try {
      if (state.memoryBuffer != null) {
        state.memoryBuffer!.add(parsed.data);
      } else if (state.file != null) {
        state.file!.writeFromSync(parsed.data);
      }
      state.hasher.add(parsed.data);
      state.nextChunkIndex++;
      state.receivedBytes += parsed.data.length;
      state.message.transferredBytes = state.receivedBytes;

      if (state.receivedBytes == state.message.totalBytes ||
          (parsed.chunkIndex & 7) == 0) {
        notifyListeners();
      }
    } catch (_) {
      final removed = _incomingMedia.remove(hex);
      if (removed != null) {
        final p = removed.message.ephemeralFilePath;
        removed.closeSilent();
        _tryDeleteFileSilent(p);
        removed.message.ephemeralFilePath = null;
        removed.message.state = ChatMessageTransferState.failed;
        notifyListeners();
      }
    }
  }

  void _handleIncomingMediaEnd(
    _ActiveTransportLink link,
    RemoteChatContext ctx,
    Uint8List frame,
  ) {
    final parsed = RemoteChatProtocol.decodeMediaEnd(frame);
    if (parsed == null) return;
    final hex = RemoteChatProtocol.msgIdToHex(parsed.msgId);
    final state = _incomingMedia.remove(hex);
    if (state == null) return;

    var valid = false;
    try {
      state.file?.flushSync();
      final actualHash = state.hasher.finalize();
      valid =
          state.receivedBytes == state.message.totalBytes &&
          constantTimeEquals(actualHash, parsed.sha256);
      if (valid && state.memoryBuffer != null) {
        state.message.memoryData = state.memoryBuffer!.takeBytes();
      }
    } catch (_) {
      valid = false;
    } finally {
      state.closeSilent();
    }

    if (valid) {
      state.message.transferredBytes = state.message.totalBytes;
      state.message.state = ChatMessageTransferState.completed;
      _sendDeliveryAck(link, parsed.msgId);
      notifyListeners();
      _wakeWindowOnIncomingMessage(ctx);
    } else {
      _tryDeleteFileSilent(state.message.ephemeralFilePath);
      state.message.ephemeralFilePath = null;
      state.message.scrubMemory();
      state.message.state = ChatMessageTransferState.failed;
      notifyListeners();
    }
  }

  Future<bool> sendText(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return false;
    final clamped = trimmed.length > RemoteChatProtocol.maxTextChars
        ? trimmed.substring(0, RemoteChatProtocol.maxTextChars)
        : trimmed;

    final link = _link;
    if (link == null || !link.connected || link.closed) return false;

    final msgId = RemoteChatProtocol.generateMsgId();
    final now = DateTime.now().toUtc();
    final frame = RemoteChatProtocol.encodeTextMessage(
      msgId16: msgId,
      unixMs: now.millisecondsSinceEpoch,
      text: clamped,
    );
    if (frame == null) return false;

    final msg = EphemeralChatMessage(
      idBytes: msgId,
      isOutgoing: true,
      kind: ChatMessageKind.text,
      timestampUtc: now,
      text: clamped,
      state: ChatMessageTransferState.sending,
    );
    _addMessageIfNew(msg);

    final sent = await _sendFrameWithBackpressure(link, frame);
    msg.state = sent
        ? ChatMessageTransferState.completed
        : ChatMessageTransferState.failed;
    notifyListeners();
    return sent;
  }

  Future<bool> sendVoice(Uint8List wavBytes, int durationMs) async {
    if (wavBytes.length < 44 ||
        wavBytes.length > RemoteChatProtocol.maxVoiceBytes) {
      return false;
    }
    final link = _link;
    if (link == null || !link.connected || link.closed) return false;

    final localCopy = Uint8List.fromList(wavBytes);
    final msg = EphemeralChatMessage(
      idBytes: RemoteChatProtocol.generateMsgId(),
      isOutgoing: true,
      kind: ChatMessageKind.voice,
      timestampUtc: DateTime.now().toUtc(),
      fileName: 'voice.wav',
      mimeType: 'audio/wav',
      totalBytes: localCopy.length,
      transferredBytes: 0,
      durationMs: durationMs.clamp(500, 60000),
      memoryData: localCopy,
      state: ChatMessageTransferState.sending,
    );
    _addMessageIfNew(msg);
    return _sendMemoryMedia(link, msg, localCopy);
  }

  Future<bool> sendImageBytes(
    Uint8List imageBytes,
    String fileName,
    String mimeType,
  ) async {
    if (imageBytes.isEmpty ||
        imageBytes.length > RemoteChatProtocol.maxImageBytes) {
      return false;
    }
    final link = _link;
    if (link == null || !link.connected || link.closed) return false;

    final localCopy = Uint8List.fromList(imageBytes);
    final msg = EphemeralChatMessage(
      idBytes: RemoteChatProtocol.generateMsgId(),
      isOutgoing: true,
      kind: ChatMessageKind.image,
      timestampUtc: DateTime.now().toUtc(),
      fileName: RemoteChatProtocol.sanitizeDisplayFileName(
        fileName,
        ChatMessageKind.image,
      ),
      mimeType: mimeType,
      totalBytes: localCopy.length,
      transferredBytes: 0,
      memoryData: localCopy,
      state: ChatMessageTransferState.sending,
    );
    _addMessageIfNew(msg);
    return _sendMemoryMedia(link, msg, localCopy);
  }

  Future<({bool ok, String? errorCode})> sendLocalFile(
    String filePath, {
    ChatMessageKind? forcedKind,
  }) async {
    if (filePath.trim().isEmpty) {
      return (ok: false, errorCode: 'FILE_NOT_FOUND');
    }
    final file = File(filePath);
    if (!await file.exists()) return (ok: false, errorCode: 'FILE_NOT_FOUND');

    final link = _link;
    if (link == null || !link.connected || link.closed) {
      return (ok: false, errorCode: 'NOT_CONNECTED');
    }

    final fileLen = await file.length();
    if (fileLen <= 0) return (ok: false, errorCode: 'EMPTY_FILE');

    final slash = math.max(
      filePath.lastIndexOf('/'),
      filePath.lastIndexOf('\\'),
    );
    final baseName = slash >= 0 ? filePath.substring(slash + 1) : filePath;
    final ext = RemoteChatProtocol.fileExtension(baseName);
    final kind =
        forcedKind ?? RemoteChatProtocol.classifyFileKind(ext, fileLen);
    final maxAllowed = kind == ChatMessageKind.image
        ? RemoteChatProtocol.maxImageBytes
        : RemoteChatProtocol.maxFileOrVideoBytes;
    if (fileLen > maxAllowed) {
      return (ok: false, errorCode: 'FILE_TOO_LARGE');
    }

    if (kind == ChatMessageKind.image) {
      final bytes = await file.readAsBytes();
      final okImg = await sendImageBytes(
        bytes,
        baseName,
        RemoteChatProtocol.guessMimeType(ext),
      );
      bytes.fillRange(0, bytes.length, 0);
      return (ok: okImg, errorCode: okImg ? null : 'SEND_FAILED');
    }

    final msgId = RemoteChatProtocol.generateMsgId();
    final msg = EphemeralChatMessage(
      idBytes: msgId,
      isOutgoing: true,
      kind: kind,
      timestampUtc: DateTime.now().toUtc(),
      fileName: RemoteChatProtocol.sanitizeDisplayFileName(baseName, kind),
      mimeType: RemoteChatProtocol.guessMimeType(ext),
      totalBytes: fileLen,
      transferredBytes: 0,
      ephemeralFilePath: filePath,
      state: ChatMessageTransferState.sending,
    );
    _addMessageIfNew(msg);

    final cancelToken = _OutgoingCancelToken();
    _outgoingCancels[msg.idHex] = cancelToken;
    RandomAccessFile? raf;
    try {
      final startFrame = RemoteChatProtocol.encodeMediaStart(
        msgId16: msg.idBytes,
        unixMs: msg.timestampUtc.millisecondsSinceEpoch,
        kind: msg.kind,
        durationMs: msg.durationMs,
        totalBytes: msg.totalBytes,
        fileName: msg.fileName,
        mimeType: msg.mimeType,
      );
      if (!await _sendFrameWithBackpressure(
        link,
        startFrame,
        cancelToken: cancelToken,
      )) {
        if (cancelToken.canceled) {
          _sendCancelFrame(link, msgId);
          msg.state = ChatMessageTransferState.canceled;
          notifyListeners();
          return (ok: false, errorCode: 'CANCELED');
        }
        msg.state = ChatMessageTransferState.failed;
        notifyListeners();
        return (ok: false, errorCode: 'SEND_FAILED');
      }

      final hasher = Sha256Sink();
      raf = await file.open(mode: FileMode.read);
      final readBuf = Uint8List(RemoteChatProtocol.chunkPayloadSize);
      var chunkIdx = 0;
      var sentTotal = 0;

      while (sentTotal < msg.totalBytes) {
        if (cancelToken.canceled || link.closed || !link.connected) {
          _sendCancelFrame(link, msgId);
          msg.state = cancelToken.canceled
              ? ChatMessageTransferState.canceled
              : ChatMessageTransferState.failed;
          notifyListeners();
          return (
            ok: false,
            errorCode: cancelToken.canceled ? 'CANCELED' : 'SEND_FAILED',
          );
        }

        final toRead = math.min(readBuf.length, msg.totalBytes - sentTotal);
        final read = await raf.readInto(readBuf, 0, toRead);
        if (read <= 0) break;

        hasher.add(readBuf, 0, read);
        final chunkFrame = RemoteChatProtocol.encodeMediaChunk(
          msgId16: msgId,
          chunkIndex: chunkIdx,
          data: readBuf,
          offset: 0,
          length: read,
        );
        if (!await _sendFrameWithBackpressure(
          link,
          chunkFrame,
          cancelToken: cancelToken,
        )) {
          _sendCancelFrame(link, msgId);
          msg.state = cancelToken.canceled
              ? ChatMessageTransferState.canceled
              : ChatMessageTransferState.failed;
          notifyListeners();
          return (
            ok: false,
            errorCode: cancelToken.canceled ? 'CANCELED' : 'SEND_FAILED',
          );
        }

        chunkIdx++;
        sentTotal += read;
        msg.transferredBytes = sentTotal;
        if (sentTotal == msg.totalBytes || (chunkIdx & 7) == 0) {
          notifyListeners();
          await Future<void>.delayed(Duration.zero);
        }
      }

      if (sentTotal != msg.totalBytes) {
        _sendCancelFrame(link, msgId);
        msg.state = ChatMessageTransferState.failed;
        notifyListeners();
        return (ok: false, errorCode: 'READ_TRUNCATED');
      }

      final digest = hasher.finalize();
      final endFrame = RemoteChatProtocol.encodeMediaEnd(
        msgId16: msgId,
        sha256_32: digest,
      );
      final endOk = await _sendFrameWithBackpressure(
        link,
        endFrame,
        cancelToken: cancelToken,
      );
      msg.state = endOk
          ? ChatMessageTransferState.completed
          : ChatMessageTransferState.failed;
      notifyListeners();
      return (ok: endOk, errorCode: endOk ? null : 'SEND_FAILED');
    } catch (_) {
      _sendCancelFrame(link, msgId);
      msg.state = cancelToken.canceled
          ? ChatMessageTransferState.canceled
          : ChatMessageTransferState.failed;
      notifyListeners();
      return (
        ok: false,
        errorCode: cancelToken.canceled ? 'CANCELED' : 'SEND_FAILED',
      );
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
      _outgoingCancels.remove(msg.idHex);
    }
  }

  void cancelOutgoingTransfer(String messageIdHex) {
    final token = _outgoingCancels[messageIdHex];
    if (token != null) {
      token.canceled = true;
    }
  }

  Future<bool> _sendMemoryMedia(
    _ActiveTransportLink link,
    EphemeralChatMessage msg,
    Uint8List data,
  ) async {
    final cancelToken = _OutgoingCancelToken();
    _outgoingCancels[msg.idHex] = cancelToken;
    try {
      final startFrame = RemoteChatProtocol.encodeMediaStart(
        msgId16: msg.idBytes,
        unixMs: msg.timestampUtc.millisecondsSinceEpoch,
        kind: msg.kind,
        durationMs: msg.durationMs,
        totalBytes: msg.totalBytes,
        fileName: msg.fileName,
        mimeType: msg.mimeType,
      );
      if (!await _sendFrameWithBackpressure(
        link,
        startFrame,
        cancelToken: cancelToken,
      )) {
        msg.state = cancelToken.canceled
            ? ChatMessageTransferState.canceled
            : ChatMessageTransferState.failed;
        notifyListeners();
        return false;
      }

      final hasher = Sha256Sink();
      var offset = 0;
      var chunkIdx = 0;
      while (offset < data.length) {
        if (cancelToken.canceled || link.closed || !link.connected) {
          _sendCancelFrame(link, msg.idBytes);
          msg.state = cancelToken.canceled
              ? ChatMessageTransferState.canceled
              : ChatMessageTransferState.failed;
          notifyListeners();
          return false;
        }
        final len = math.min(
          RemoteChatProtocol.chunkPayloadSize,
          data.length - offset,
        );
        hasher.add(data, offset, offset + len);
        final chunkFrame = RemoteChatProtocol.encodeMediaChunk(
          msgId16: msg.idBytes,
          chunkIndex: chunkIdx,
          data: data,
          offset: offset,
          length: len,
        );
        if (!await _sendFrameWithBackpressure(
          link,
          chunkFrame,
          cancelToken: cancelToken,
        )) {
          _sendCancelFrame(link, msg.idBytes);
          msg.state = cancelToken.canceled
              ? ChatMessageTransferState.canceled
              : ChatMessageTransferState.failed;
          notifyListeners();
          return false;
        }
        chunkIdx++;
        offset += len;
        msg.transferredBytes = offset;
        if (offset == data.length || (chunkIdx & 7) == 0) {
          notifyListeners();
          await Future<void>.delayed(Duration.zero);
        }
      }

      final digest = hasher.finalize();
      final endFrame = RemoteChatProtocol.encodeMediaEnd(
        msgId16: msg.idBytes,
        sha256_32: digest,
      );
      final ok = await _sendFrameWithBackpressure(
        link,
        endFrame,
        cancelToken: cancelToken,
      );
      msg.state = ok
          ? ChatMessageTransferState.completed
          : ChatMessageTransferState.failed;
      notifyListeners();
      return ok;
    } catch (_) {
      _sendCancelFrame(link, msg.idBytes);
      msg.state = cancelToken.canceled
          ? ChatMessageTransferState.canceled
          : ChatMessageTransferState.failed;
      notifyListeners();
      return false;
    } finally {
      _outgoingCancels.remove(msg.idHex);
    }
  }

  Future<bool> _sendFrameWithBackpressure(
    _ActiveTransportLink link,
    Uint8List frame, {
    _OutgoingCancelToken? cancelToken,
  }) async {
    var waitBudgetMs = 0;
    while (!link.closed &&
        link.connected &&
        identical(_link, link) &&
        !(cancelToken?.canceled ?? false)) {
      final pending = engine.getTransportKcpWaitSnd(link.transport);
      if (pending < 96) break;
      if (waitBudgetMs >= 15000) return false;
      await Future<void>.delayed(const Duration(milliseconds: 8));
      waitBudgetMs += 8;
    }
    if (link.closed ||
        !link.connected ||
        !identical(_link, link) ||
        (cancelToken?.canceled ?? false)) {
      return false;
    }
    return _sendRawChatFrame(link, frame);
  }

  bool _sendRawChatFrame(_ActiveTransportLink link, Uint8List frame) {
    if (frame.isEmpty ||
        link.closed ||
        !link.connected ||
        !identical(_link, link)) {
      return false;
    }
    return engine.sendTransportPacket(
      link.transport,
      RemoteChatProtocol.packetTypeChatData,
      frame,
    );
  }

  void _sendDeliveryAck(_ActiveTransportLink link, Uint8List msgId16) {
    _sendRawChatFrame(link, RemoteChatProtocol.encodeDeliveryAck(msgId16));
  }

  void _sendCancelFrame(_ActiveTransportLink link, Uint8List msgId16) {
    _sendRawChatFrame(link, RemoteChatProtocol.encodeMediaCancel(msgId16));
  }

  bool _addMessageIfNew(EphemeralChatMessage msg) {
    if (_messageById.containsKey(msg.idHex)) return false;
    _messageById[msg.idHex] = msg;
    _messages.add(msg);
    if (_messages.length > RemoteChatProtocol.maxMessagesPerSession) {
      final evicted = _messages.removeAt(0);
      _messageById.remove(evicted.idHex);
      final oldFile = !evicted.isOutgoing ? evicted.ephemeralFilePath : null;
      evicted.scrubMemory();
      _tryDeleteFileSilent(oldFile);
    }
    notifyListeners();
    return true;
  }

  void _onIncomingMessageActivity(RemoteChatContext ctx) {
    if (!_dialogOpen) {
      _unreadCount++;
      notifyListeners();
    }
    _wakeWindowOnIncomingMessage(ctx);
  }

  void _wakeWindowOnIncomingMessage(RemoteChatContext ctx) {
    if (_enabledLocally) {
      _emitPopup(
        RemoteChatPopupEvent(
          triggeredByPeer: true,
          peerName: ctx.peerName,
          isLocalHost: ctx.isLocalHost,
        ),
      );
    }
  }

  void _emitPopup(RemoteChatPopupEvent event) {
    if (!_disposed && !_popupCtrl.isClosed) {
      _popupCtrl.add(event);
    }
  }

  bool _isCurrentGeneration(int gen) => !_disposed && _generation == gen;

  void _setConnectionState(
    RemoteChatConnectionState state,
    int route,
    String detail,
  ) {
    _connectionState = state;
    _connectedRoute = route;
    _statusDetail = detail;
    if (!_disposed) notifyListeners();
  }

  void _tearDownCurrentLink(
    RemoteChatConnectionState nextState,
    String detail,
  ) {
    _generation++;
    _tearDownLinkOnly();
    _setConnectionState(nextState, 0, detail);
  }

  void _tearDownLinkOnly() {
    final oldLink = _link;
    _link = null;
    if (oldLink != null) {
      _destroyTransportLink(oldLink);
    }
  }

  void _destroyTransportLink(_ActiveTransportLink link) {
    if (link.closed) return;
    link.closed = true;
    link.connected = false;
    link.acceptTimer?.cancel();
    link.acceptTimer = null;
    link.keepaliveTimer?.cancel();
    link.keepaliveTimer = null;

    engine.closeTransport(link.transport);

    final exited = link.workerExited;
    if (exited == null || exited.isCompleted) {
      engine.destroyTransport(link.transport);
      return;
    }

    // The worker can still be inside a native transport call after close.
    unawaited(
      exited.future.then((_) => engine.destroyTransport(link.transport)),
    );
  }

  void destroyCurrentSession() {
    _generation++;
    final oldCtx = _context;
    _context = null;
    oldCtx?.zeroKeys();

    final oldLink = _link;
    _link = null;

    final tempDirToDelete = _sessionTempDir;
    _sessionTempDir = null;

    _connectionState = RemoteChatConnectionState.idle;
    _connectedRoute = 0;
    _statusDetail = '';
    _unreadCount = 0;

    for (final token in _outgoingCancels.values) {
      token.canceled = true;
    }
    _outgoingCancels.clear();

    for (final state in _incomingMedia.values) {
      state.closeSilent();
    }
    _incomingMedia.clear();

    final toScrub = List<EphemeralChatMessage>.of(_messages);
    _messages.clear();
    _messageById.clear();

    if (oldLink != null) {
      _destroyTransportLink(oldLink);
    }

    for (final m in toScrub) {
      m.scrubMemory();
    }

    if (tempDirToDelete != null && tempDirToDelete.isNotEmpty) {
      unawaited(_deleteDirectoryWithRetry(tempDirToDelete));
    }

    if (!_disposed) {
      notifyListeners();
    }
  }

  String _ensureSessionTempDirSync(String sessionId) {
    if (_sessionTempDir != null && Directory(_sessionTempDir!).existsSync()) {
      return _sessionTempDir!;
    }
    final root =
        _ephemeralRootDir ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}OsmiumEphemeralChat';
    final safeSid = sessionId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final dirName = safeSid.isNotEmpty
        ? safeSid
        : RemoteChatProtocol.msgIdToHex(RemoteChatProtocol.generateMsgId());
    final dirPath = '$root${Platform.pathSeparator}$dirName';
    Directory(dirPath).createSync(recursive: true);
    _sessionTempDir = dirPath;
    return dirPath;
  }

  Future<void> _sweepOrphanedEphemeralDirectories() async {
    try {
      Directory tmp;
      try {
        tmp = await getTemporaryDirectory();
      } catch (_) {
        tmp = Directory.systemTemp;
      }
      final rootPath =
          '${tmp.path}${Platform.pathSeparator}OsmiumEphemeralChat';
      _ephemeralRootDir = rootPath;
      final rootDir = Directory(rootPath);
      if (!await rootDir.exists()) return;
      final activeDir = _sessionTempDir;
      if (activeDir == null) {
        await rootDir.delete(recursive: true);
        return;
      }
      await for (final entity in rootDir.list(followLinks: false)) {
        if (entity.path != activeDir) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<void> _deleteDirectoryWithRetry(String path) async {
    for (var i = 0; i < 8; i++) {
      try {
        final d = Directory(path);
        if (!await d.exists()) return;
        await d.delete(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 75));
      }
    }
  }

  static void _tryDeleteFileSilent(String? path) {
    if (path == null || path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_chatSignalSub?.cancel());
    _chatSignalSub = null;
    destroyCurrentSession();
    unawaited(_sweepOrphanedEphemeralDirectories());
    unawaited(_popupCtrl.close());
    super.dispose();
  }
}
