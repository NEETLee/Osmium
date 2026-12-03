import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/theme/osmium_theme.dart';
import '../../../services/engine/platform_bridge.dart';
import '../../../services/session/remote_chat_service.dart';

/// Modal sheet for end-to-end encrypted ephemeral RemoteChat during a session.
/// Adapts cleanly to both portrait phones and landscape phones/tablets.
class RemoteChatSheet extends StatefulWidget {
  const RemoteChatSheet({
    super.key,
    required this.chatService,
    required this.platformBridge,
    required this.onClose,
  });

  final RemoteChatService chatService;
  final PlatformBridge platformBridge;
  final VoidCallback onClose;

  @override
  State<RemoteChatSheet> createState() => _RemoteChatSheetState();
}

class _RemoteChatSheetState extends State<RemoteChatSheet> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();

  bool _recording = false;
  double _recordLevel = 0.0;
  int _recordDurationMs = 0;
  Timer? _recordPollTimer;
  bool _recordStopping = false;

  String? _playingMsgHex;
  Timer? _playPollTimer;

  String? _bannerNotice;
  Timer? _noticeTimer;
  int _lastMsgCount = 0;

  @override
  void initState() {
    super.initState();
    widget.chatService.setSheetOpen(true);
    widget.chatService.addListener(_onChatUpdated);
    _lastMsgCount = widget.chatService.messages.length;
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
  }

  @override
  void dispose() {
    widget.chatService.removeListener(_onChatUpdated);
    widget.chatService.setSheetOpen(false);
    _recordPollTimer?.cancel();
    _playPollTimer?.cancel();
    _noticeTimer?.cancel();
    if (_recording) {
      unawaited(widget.platformBridge.chatCancelVoiceRecord());
    }
    if (_playingMsgHex != null) {
      unawaited(widget.platformBridge.chatStopWavPlayback());
    }
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onChatUpdated() {
    if (!mounted) return;
    final count = widget.chatService.messages.length;
    final grew = count > _lastMsgCount;
    _lastMsgCount = count;
    setState(() {});
    if (grew) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }
  }

  void _scrollToBottom() {
    if (!mounted || !_scrollCtrl.hasClients) return;
    final max = _scrollCtrl.position.maxScrollExtent;
    if (max <= 0) return;
    _scrollCtrl.animateTo(
      max,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
  }

  void _showNotice(String text) {
    _noticeTimer?.cancel();
    if (!mounted) return;
    setState(() => _bannerNotice = text);
    _noticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _bannerNotice = null);
    });
  }

  Future<void> _sendText() async {
    final raw = _inputCtrl.text.trim();
    if (raw.isEmpty) return;
    if (widget.chatService.connectionState !=
        RemoteChatConnectionState.connected) {
      _showNotice('聊天直连尚未建立，请稍候或点击重连');
      return;
    }
    _inputCtrl.clear();
    final ok = await widget.chatService.sendText(raw);
    if (!ok && mounted) {
      _showNotice('消息发送失败');
    }
  }

  Future<void> _pickAndSendImage() async {
    if (widget.chatService.connectionState !=
        RemoteChatConnectionState.connected) {
      _showNotice('请等待聊天通道连接完成');
      return;
    }
    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: false,
      );
      final file = res?.files.singleOrNull;
      if (file == null) return;
      if (file.path != null && file.path!.isNotEmpty) {
        final outcome = await widget.chatService.sendLocalFile(
          file.path!,
          forcedKind: ChatMessageKind.image,
        );
        if (!outcome.ok && mounted) {
          _showNotice(_formatSendError(outcome.errorCode));
        }
      } else if (file.bytes != null && file.bytes!.isNotEmpty) {
        final ext = RemoteChatProtocol.fileExtension(file.name);
        final ok = await widget.chatService.sendImageBytes(
          file.bytes!,
          file.name,
          RemoteChatProtocol.guessMimeType(ext),
        );
        if (!ok && mounted) _showNotice('图片发送失败（最大支持 24 MB）');
      }
    } catch (_) {
      if (mounted) _showNotice('选择图片失败');
    }
  }

  Future<void> _pickAndSendFile() async {
    if (widget.chatService.connectionState !=
        RemoteChatConnectionState.connected) {
      _showNotice('请等待聊天通道连接完成');
      return;
    }
    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.any,
        withData: false,
      );
      final path = res?.files.singleOrNull?.path;
      if (path == null || path.isEmpty) return;
      final outcome = await widget.chatService.sendLocalFile(path);
      if (!outcome.ok && outcome.errorCode != 'CANCELED' && mounted) {
        _showNotice(_formatSendError(outcome.errorCode));
      }
    } catch (_) {
      if (mounted) _showNotice('选择文件失败');
    }
  }

  String _formatSendError(String? code) => switch (code) {
    'FILE_TOO_LARGE' => '文件体积超出限制（图片最大 24 MB，文件/视频最大 512 MB）',
    'EMPTY_FILE' => '不能发送空文件',
    'NOT_CONNECTED' => '聊天直连尚未建立',
    'FILE_NOT_FOUND' => '无法读取所选文件',
    _ => '发送失败，请重试',
  };

  Future<void> _startVoiceRecording() async {
    if (_recording) return;
    if (widget.chatService.connectionState !=
        RemoteChatConnectionState.connected) {
      _showNotice('请等待聊天通道连接完成');
      return;
    }
    final perm = await Permission.microphone.request();
    if (!perm.isGranted) {
      if (mounted) _showNotice('请授予麦克风权限以录制语音消息');
      return;
    }
    await _stopVoicePlayback();
    final started = await widget.platformBridge.chatStartVoiceRecord();
    if (!started) {
      if (mounted) _showNotice('启动麦克风录音失败');
      return;
    }
    if (!mounted) {
      unawaited(widget.platformBridge.chatCancelVoiceRecord());
      return;
    }
    setState(() {
      _recording = true;
      _recordLevel = 0.0;
      _recordDurationMs = 0;
    });
    _recordPollTimer?.cancel();
    _recordPollTimer = Timer.periodic(const Duration(milliseconds: 80), (_) {
      unawaited(_pollVoiceLevel());
    });
  }

  Future<void> _pollVoiceLevel() async {
    if (!_recording || _recordStopping || !mounted) return;
    final snap = await widget.platformBridge.chatGetVoiceRecordLevel();
    if (!mounted || !_recording) return;
    setState(() {
      _recordLevel = snap.level;
      _recordDurationMs = snap.durationMs;
    });
    if (!snap.recording && snap.durationMs >= 59500) {
      await _finishAndSendVoice();
    }
  }

  Future<void> _cancelVoiceRecording() async {
    if (!_recording) return;
    _recordPollTimer?.cancel();
    _recordPollTimer = null;
    setState(() {
      _recording = false;
      _recordLevel = 0.0;
      _recordDurationMs = 0;
    });
    await widget.platformBridge.chatCancelVoiceRecord();
  }

  Future<void> _finishAndSendVoice() async {
    if (!_recording || _recordStopping) return;
    _recordStopping = true;
    _recordPollTimer?.cancel();
    _recordPollTimer = null;
    try {
      final result = await widget.platformBridge.chatStopVoiceRecord();
      if (mounted) {
        setState(() {
          _recording = false;
          _recordLevel = 0.0;
          _recordDurationMs = 0;
        });
      }
      if (result == null) {
        if (mounted) _showNotice('录音时间过短，已取消');
        return;
      }
      final ok = await widget.chatService.sendVoice(
        result.bytes,
        result.durationMs,
      );
      if (!ok && mounted) {
        _showNotice('语音消息发送失败');
      }
    } finally {
      _recordStopping = false;
    }
  }

  Future<void> _togglePlayVoice(EphemeralChatMessage msg) async {
    if (_playingMsgHex == msg.idHex) {
      await _stopVoicePlayback();
      return;
    }
    final wav = msg.memoryData;
    if (wav == null || wav.length < 44) {
      _showNotice('语音数据不可用');
      return;
    }
    await _stopVoicePlayback();
    final ok = await widget.platformBridge.chatPlayWavBytes(wav);
    if (!ok) {
      if (mounted) _showNotice('语音播放失败');
      return;
    }
    if (!mounted) return;
    setState(() => _playingMsgHex = msg.idHex);
    _playPollTimer?.cancel();
    _playPollTimer = Timer.periodic(const Duration(milliseconds: 180), (
      _,
    ) async {
      final playing = await widget.platformBridge.chatIsWavPlaying();
      if (!playing && mounted) {
        _playPollTimer?.cancel();
        _playPollTimer = null;
        setState(() => _playingMsgHex = null);
      }
    });
  }

  Future<void> _stopVoicePlayback() async {
    _playPollTimer?.cancel();
    _playPollTimer = null;
    if (_playingMsgHex != null && mounted) {
      setState(() => _playingMsgHex = null);
    }
    await widget.platformBridge.chatStopWavPlayback();
  }

  Future<void> _saveMessageToDevice(EphemeralChatMessage msg) async {
    try {
      final fileName = msg.fileName.isNotEmpty
          ? msg.fileName
          : 'osmium_file.bin';
      if (msg.memoryData != null && msg.memoryData!.isNotEmpty) {
        final saved = await FilePicker.platform.saveFile(
          dialogTitle: '保存到设备',
          fileName: fileName,
          bytes: msg.memoryData,
        );
        if (mounted && saved != null && saved.isNotEmpty) {
          _showNotice('已保存：$fileName');
        }
        return;
      }

      final srcPath = msg.ephemeralFilePath;
      if (srcPath == null || srcPath.isEmpty || !await File(srcPath).exists()) {
        if (mounted) _showNotice('临时文件已不可用');
        return;
      }

      final fileLen = await File(srcPath).length();
      if (fileLen <= 24 * 1024 * 1024) {
        final bytes = await File(srcPath).readAsBytes();
        final saved = await FilePicker.platform.saveFile(
          dialogTitle: '保存到设备',
          fileName: fileName,
          bytes: bytes,
        );
        bytes.fillRange(0, bytes.length, 0);
        if (mounted && saved != null && saved.isNotEmpty) {
          _showNotice('已保存：$fileName');
        }
      } else {
        final dirPath = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '选择保存目录',
        );
        if (dirPath == null || dirPath.isEmpty) return;
        final dstPath = '$dirPath${Platform.pathSeparator}$fileName';
        await File(srcPath).copy(dstPath);
        if (mounted) _showNotice('已保存到：$dstPath');
      }
    } catch (_) {
      if (mounted) _showNotice('保存文件失败');
    }
  }

  void _openImagePreview(EphemeralChatMessage msg) {
    final data = msg.memoryData;
    if (data == null || data.isEmpty) return;
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.9),
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: SafeArea(
          child: Stack(
            children: [
              Positioned.fill(
                child: InteractiveViewer(
                  minScale: 0.6,
                  maxScale: 4.0,
                  child: Center(child: Image.memory(data, fit: BoxFit.contain)),
                ),
              ),
              Positioned(
                top: 12,
                left: 12,
                right: 12,
                child: Row(
                  children: [
                    IconButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(
                        Icons.close_rounded,
                        color: Colors.white,
                      ),
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black54,
                      ),
                    ),
                    const Spacer(),
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        Navigator.of(ctx).pop();
                        await _saveMessageToDevice(msg);
                      },
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text('保存图片'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  (Color, String) _statusPresentation() {
    final svc = widget.chatService;
    return switch (svc.connectionState) {
      RemoteChatConnectionState.connected => (
        const Color(0xFF34D399),
        switch (svc.connectedRoute) {
          1 => 'LAN 直连',
          2 => 'IPv6 直连',
          3 => 'P2P 直连',
          _ => '已加密直连',
        },
      ),
      RemoteChatConnectionState.connecting => (
        const Color(0xFFFBBF24),
        '正在建立端对端直连…',
      ),
      RemoteChatConnectionState.peerDisabled => (
        const Color(0xFF94A3B8),
        '对方已关闭远程聊天',
      ),
      RemoteChatConnectionState.unsupported => (
        const Color(0xFF94A3B8),
        '对方暂不支持远程聊天',
      ),
      RemoteChatConnectionState.failed => (
        const Color(0xFFF87171),
        switch (svc.statusDetail) {
          'ACCEPT_TIMEOUT' => '对方未响应，可点击重连',
          'PUNCH_FAILED' => 'P2P 直连失败，可点击重连',
          'SIGNALING_OFFLINE' => '信令未连接',
          'BIND_FAILED' => '本地网络初始化失败',
          _ => '连接已断开，可点击重连',
        },
      ),
      RemoteChatConnectionState.idle => (const Color(0xFF94A3B8), '未连接'),
    };
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final size = mq.size;
    final pad = mq.padding;
    final keyboardInset = mq.viewInsets.bottom;
    final isLandscape = size.width > size.height;

    final double sheetWidth = isLandscape
        ? (size.width * 0.56).clamp(360.0, 500.0)
        : size.width;
    final double sheetHeight = isLandscape
        ? size.height - pad.top - pad.bottom - 16
        : math.min(size.height * 0.86, size.height - pad.top - 24);

    final panel = Material(
      color: const Color(0xF5111622),
      borderRadius: isLandscape
          ? BorderRadius.circular(20)
          : const BorderRadius.vertical(top: Radius.circular(22)),
      clipBehavior: Clip.antiAlias,
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(
            color: OsmiumColors.sessionGlassBorder,
            width: 0.75,
          ),
          borderRadius: isLandscape
              ? BorderRadius.circular(20)
              : const BorderRadius.vertical(top: Radius.circular(22)),
        ),
        child: Column(
          children: [
            _buildHeader(),
            _buildPrivacyBanner(),
            if (_bannerNotice != null) _buildNoticeStrip(_bannerNotice!),
            Expanded(child: _buildMessageList()),
            _buildComposer(
              bottomSafePad: isLandscape ? 10 : math.max(pad.bottom, 10),
            ),
          ],
        ),
      ),
    );

    return Positioned.fill(
      child: Stack(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onClose,
            child: ColoredBox(color: Colors.black.withValues(alpha: 0.52)),
          ),
          AnimatedPadding(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.only(
              bottom: keyboardInset,
              top: isLandscape ? pad.top + 8 : 0,
              right: isLandscape ? pad.right + 10 : 0,
              left: isLandscape ? pad.left + 10 : 0,
            ),
            child: Align(
              alignment: isLandscape
                  ? Alignment.centerRight
                  : Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: sheetWidth,
                  maxHeight: math.max(
                    240.0,
                    sheetHeight - (isLandscape ? keyboardInset * 0.5 : 0),
                  ),
                ),
                child: SizedBox(
                  width: sheetWidth,
                  height: isLandscape ? sheetHeight : sheetHeight,
                  child: panel,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    final svc = widget.chatService;
    final peer = svc.peerName.isNotEmpty ? svc.peerName : '远端主机';
    final initial = peer.runes.isNotEmpty
        ? String.fromCharCode(peer.runes.first).toUpperCase()
        : 'O';
    final (dotColor, statusText) = _statusPresentation();
    final roleLabel = svc.isLocalHost ? '主控端' : '被控主机';

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
      decoration: const BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
      ),
      child: Row(
        children: [
          CircleAvatar(
            radius: 18,
            backgroundColor: OsmiumColors.accentOnGlass.withValues(alpha: 0.18),
            child: Text(
              initial,
              style: const TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: OsmiumColors.accentOnGlass,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        peer,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        roleLabel,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                          color: Colors.white.withValues(alpha: 0.78),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 11.5,
                          color: Colors.white.withValues(alpha: 0.7),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (svc.canOpenChat)
            IconButton(
              tooltip: '重连聊天',
              onPressed: () {
                unawaited(svc.openChat(forceReconnect: true));
              },
              icon: Icon(
                Icons.refresh_rounded,
                size: 20,
                color: Colors.white.withValues(alpha: 0.82),
              ),
            ),
          IconButton(
            tooltip: '关闭',
            onPressed: widget.onClose,
            icon: Icon(
              Icons.close_rounded,
              size: 21,
              color: Colors.white.withValues(alpha: 0.85),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrivacyBanner() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: OsmiumColors.accentOnGlass.withValues(alpha: 0.1),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.verified_user_outlined,
            size: 13.5,
            color: OsmiumColors.accentOnGlass.withValues(alpha: 0.9),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '端对端加密 · 阅后即焚 · 会话结束自动销毁',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: OsmiumColors.accentOnGlass.withValues(alpha: 0.92),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoticeStrip(String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: const Color(0x33F87171),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: const TextStyle(
          fontFamily: OsmiumTheme.fontFamily,
          fontSize: 12,
          color: Color(0xFFFCA5A5),
        ),
      ),
    );
  }

  Widget _buildMessageList() {
    final msgs = widget.chatService.messages;
    if (msgs.isEmpty) {
      final state = widget.chatService.connectionState;
      final hint = switch (state) {
        RemoteChatConnectionState.connecting => '正在与对方建立独立的 P2P 加密聊天通道…',
        RemoteChatConnectionState.peerDisabled => '对方在设置中关闭了远程聊天功能',
        RemoteChatConnectionState.unsupported => '对方客户端版本暂不支持远程聊天',
        RemoteChatConnectionState.failed => 'P2P 聊天通道未连通，可点击右上角重连按钮重试',
        _ => '支持发送文字、语音、图片与文件\n所有记录仅存于内存/临时区，断开即焚',
      };
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.chat_bubble_outline_rounded,
                size: 38,
                color: Colors.white.withValues(alpha: 0.25),
              ),
              const SizedBox(height: 10),
              Text(
                hint,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 13,
                  height: 1.5,
                  color: Colors.white.withValues(alpha: 0.56),
                ),
              ),
              if (state == RemoteChatConnectionState.failed &&
                  widget.chatService.canOpenChat) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: () {
                    unawaited(
                      widget.chatService.openChat(forceReconnect: true),
                    );
                  },
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: const Text('重新连接'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      controller: _scrollCtrl,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      itemCount: msgs.length,
      itemBuilder: (context, index) => _buildMessageBubble(msgs[index]),
    );
  }

  Widget _buildMessageBubble(EphemeralChatMessage msg) {
    final outgoing = msg.isOutgoing;
    final bubbleColor = outgoing
        ? const Color(0xFF1E56A0)
        : Colors.white.withValues(alpha: 0.1);
    final borderColor = outgoing
        ? const Color(0xFF3B82F6).withValues(alpha: 0.45)
        : Colors.white.withValues(alpha: 0.14);

    final localTime = msg.timestampUtc.toLocal();
    final timeStr =
        '${localTime.hour.toString().padLeft(2, '0')}:${localTime.minute.toString().padLeft(2, '0')}';
    final statusStr = _statusLabel(msg);

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: outgoing
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: Container(
              padding: msg.kind == ChatMessageKind.image
                  ? const EdgeInsets.all(6)
                  : const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: bubbleColor,
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(14),
                  topRight: const Radius.circular(14),
                  bottomLeft: Radius.circular(outgoing ? 14 : 4),
                  bottomRight: Radius.circular(outgoing ? 4 : 14),
                ),
                border: Border.all(color: borderColor, width: 0.75),
              ),
              child: _buildBubbleBody(msg),
            ),
          ),
          const SizedBox(height: 3),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              statusStr.isNotEmpty ? '$timeStr · $statusStr' : timeStr,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 10.5,
                color: msg.state == ChatMessageTransferState.failed
                    ? const Color(0xFFF87171)
                    : Colors.white.withValues(alpha: 0.45),
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _statusLabel(EphemeralChatMessage msg) => switch (msg.state) {
    ChatMessageTransferState.sending => '发送中',
    ChatMessageTransferState.receiving => '接收中',
    ChatMessageTransferState.completed => msg.isOutgoing ? '已发送' : '',
    ChatMessageTransferState.delivered => '已送达',
    ChatMessageTransferState.failed => '失败',
    ChatMessageTransferState.canceled => '已取消',
  };

  Widget _buildBubbleBody(EphemeralChatMessage msg) {
    switch (msg.kind) {
      case ChatMessageKind.text:
      case ChatMessageKind.systemNotice:
        return SelectableText(
          msg.text,
          style: const TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 14,
            height: 1.4,
            color: Colors.white,
          ),
        );

      case ChatMessageKind.voice:
        final sec = math.max(1, (msg.durationMs / 1000).round());
        final isPlaying = _playingMsgHex == msg.idHex;
        final ready =
            msg.memoryData != null &&
            msg.memoryData!.length >= 44 &&
            msg.state != ChatMessageTransferState.receiving;
        return InkWell(
          onTap: ready ? () => _togglePlayVoice(msg) : null,
          borderRadius: BorderRadius.circular(10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isPlaying
                    ? Icons.stop_circle_rounded
                    : Icons.play_circle_fill_rounded,
                size: 26,
                color: ready ? Colors.white : Colors.white38,
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: (54 + sec * 2.2).clamp(64.0, 148.0),
                height: 18,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: List.generate(12, (i) {
                    final amp = ((i * 7 + sec) % 5 + 2) / 7.0;
                    return Container(
                      width: 2.5,
                      height: 16 * amp,
                      decoration: BoxDecoration(
                        color: isPlaying
                            ? const Color(0xFF34D399)
                            : Colors.white.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    );
                  }),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '$sec"',
                style: const TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        );

      case ChatMessageKind.image:
        final bytes = msg.memoryData;
        if (bytes == null || bytes.isEmpty) {
          return _buildMediaProgressCard(msg, Icons.image_outlined);
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            GestureDetector(
              onTap: () => _openImagePreview(msg),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 220,
                    maxHeight: 220,
                  ),
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const Padding(
                      padding: EdgeInsets.all(16),
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: Colors.white54,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (msg.state == ChatMessageTransferState.sending ||
                msg.state == ChatMessageTransferState.receiving) ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: msg.progressFraction,
                minHeight: 3,
                backgroundColor: Colors.white24,
              ),
            ],
          ],
        );

      case ChatMessageKind.video:
      case ChatMessageKind.file:
        return _buildMediaProgressCard(
          msg,
          msg.kind == ChatMessageKind.video
              ? Icons.videocam_rounded
              : Icons.insert_drive_file_rounded,
        );
    }
  }

  Widget _buildMediaProgressCard(EphemeralChatMessage msg, IconData icon) {
    final inProgress =
        msg.state == ChatMessageTransferState.sending ||
        msg.state == ChatMessageTransferState.receiving;
    final canSave =
        !inProgress &&
        (msg.state == ChatMessageTransferState.completed ||
            msg.state == ChatMessageTransferState.delivered) &&
        ((msg.memoryData != null && msg.memoryData!.isNotEmpty) ||
            (msg.ephemeralFilePath != null &&
                msg.ephemeralFilePath!.isNotEmpty));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(icon, size: 20, color: Colors.white),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    msg.fileName.isNotEmpty ? msg.fileName : '文件',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    inProgress
                        ? '${_formatBytes(msg.transferredBytes)} / ${_formatBytes(msg.totalBytes)}'
                        : _formatBytes(msg.totalBytes),
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 11,
                      color: Colors.white.withValues(alpha: 0.68),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (inProgress) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: msg.progressFraction,
            minHeight: 3.5,
            backgroundColor: Colors.white24,
            valueColor: const AlwaysStoppedAnimation<Color>(
              OsmiumColors.accentOnGlass,
            ),
          ),
          if (msg.isOutgoing) ...[
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () =>
                    widget.chatService.cancelOutgoingTransfer(msg.idHex),
                child: const Text(
                  '取消传输',
                  style: TextStyle(fontSize: 11.5, color: Color(0xFFFCA5A5)),
                ),
              ),
            ),
          ],
        ] else if (canSave) ...[
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                foregroundColor: Colors.white,
              ),
              onPressed: () => _saveMessageToDevice(msg),
              icon: const Icon(Icons.download_rounded, size: 14),
              label: const Text('保存', style: TextStyle(fontSize: 12)),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildComposer({required double bottomSafePad}) {
    final connected =
        widget.chatService.connectionState ==
        RemoteChatConnectionState.connected;

    if (_recording) {
      final secs = (_recordDurationMs ~/ 1000).clamp(0, 60);
      final mm = (secs ~/ 60).toString().padLeft(2, '0');
      final ss = (secs % 60).toString().padLeft(2, '0');
      return Container(
        padding: EdgeInsets.fromLTRB(12, 10, 12, bottomSafePad),
        decoration: const BoxDecoration(
          color: Color(0xFF171E2E),
          border: Border(
            top: BorderSide(
              color: OsmiumColors.sessionGlassHairline,
              width: 0.75,
            ),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Container(
                  width: 9,
                  height: 9,
                  decoration: const BoxDecoration(
                    color: Color(0xFFEF4444),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '录音中  $mm:$ss / 01:00',
                  style: OsmiumTheme.monoStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: _recordLevel.clamp(0.05, 1.0),
                      minHeight: 7,
                      backgroundColor: Colors.white.withValues(alpha: 0.14),
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        Color(0xFF34D399),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _cancelVoiceRecording,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: BorderSide(
                        color: Colors.white.withValues(alpha: 0.24),
                      ),
                    ),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _finishAndSendVoice,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF2563EB),
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.send_rounded, size: 17),
                    label: const Text('发送语音'),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Container(
      padding: EdgeInsets.fromLTRB(8, 8, 8, bottomSafePad),
      decoration: const BoxDecoration(
        color: Color(0xFF171E2E),
        border: Border(
          top: BorderSide(
            color: OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            tooltip: '发送图片',
            onPressed: connected ? _pickAndSendImage : null,
            icon: Icon(
              Icons.image_outlined,
              size: 21,
              color: connected
                  ? Colors.white.withValues(alpha: 0.85)
                  : Colors.white24,
            ),
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
          ),
          IconButton(
            tooltip: '发送文件',
            onPressed: connected ? _pickAndSendFile : null,
            icon: Icon(
              Icons.attach_file_rounded,
              size: 21,
              color: connected
                  ? Colors.white.withValues(alpha: 0.85)
                  : Colors.white24,
            ),
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
          ),
          IconButton(
            tooltip: '录制语音',
            onPressed: connected ? _startVoiceRecording : null,
            icon: Icon(
              Icons.mic_none_rounded,
              size: 22,
              color: connected
                  ? Colors.white.withValues(alpha: 0.85)
                  : Colors.white24,
            ),
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: TextField(
              controller: _inputCtrl,
              enabled: connected,
              minLines: 1,
              maxLines: 3,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _sendText(),
              style: const TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 14,
                color: Colors.white,
              ),
              decoration: InputDecoration(
                hintText: connected ? '输入阅后即焚消息…' : '等待端对端连接…',
                hintStyle: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 13.5,
                  color: Colors.white.withValues(alpha: 0.4),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.08),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          IconButton.filled(
            tooltip: '发送',
            onPressed: connected ? _sendText : null,
            style: IconButton.styleFrom(
              backgroundColor: const Color(0xFF2563EB),
              disabledBackgroundColor: Colors.white12,
              foregroundColor: Colors.white,
            ),
            icon: const Icon(Icons.send_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
