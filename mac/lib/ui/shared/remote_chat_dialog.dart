import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons, CupertinoTextField;
import 'package:flutter/material.dart'
    show Colors, LinearProgressIndicator, SelectableText, showDialog;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:macos_glass/macos_glass.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../services/engine/platform_bridge.dart';
import '../../services/session/remote_chat_service.dart';
import '../theme/osmium_mac_theme.dart';
import '../widgets/osmium_card.dart';

bool _remoteChatDialogActive = false;

/// Opens the floating macOS RemoteChat dialog if not already open.
Future<void> showRemoteChatDialog(
  BuildContext context, {
  required RemoteChatService chatService,
  required PlatformBridge platformBridge,
}) async {
  if (_remoteChatDialogActive || chatService.isDialogOpen) return;
  if (!chatService.isSessionActive || !chatService.isEnabledLocally) return;
  _remoteChatDialogActive = true;
  try {
    await showMacosSheet<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => RemoteChatDialog(
        chatService: chatService,
        platformBridge: platformBridge,
        onClose: () => Navigator.of(ctx).pop(),
      ),
    );
  } finally {
    _remoteChatDialogActive = false;
  }
}

/// Floating macOS RemoteChat dialog (supports both Controller and Host roles).
class RemoteChatDialog extends StatefulWidget {
  const RemoteChatDialog({
    super.key,
    required this.chatService,
    required this.platformBridge,
    required this.onClose,
  });

  final RemoteChatService chatService;
  final PlatformBridge platformBridge;
  final VoidCallback onClose;

  @override
  State<RemoteChatDialog> createState() => _RemoteChatDialogState();
}

class _RemoteChatDialogState extends State<RemoteChatDialog> {
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();

  bool _recording = false;
  double _recordLevel = 0.0;
  int _recordDurationMs = 0;
  Timer? _recordPollTimer;
  bool _recordStopping = false;

  String? _playingMsgHex;
  Timer? _playPollTimer;

  String? _bannerNotice;
  bool _bannerIsError = false;
  Timer? _noticeTimer;
  int _lastMsgCount = 0;
  bool _autoClosing = false;

  @override
  void initState() {
    super.initState();
    widget.chatService.setDialogOpen(true);
    widget.chatService.addListener(_onChatUpdated);
    _lastMsgCount = widget.chatService.messages.length;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToBottom(jump: true);
    });
  }

  @override
  void dispose() {
    widget.chatService.removeListener(_onChatUpdated);
    widget.chatService.setDialogOpen(false);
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
    _inputFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onChatUpdated() {
    if (!mounted) return;
    if ((!widget.chatService.isSessionActive ||
            !widget.chatService.isEnabledLocally) &&
        !_autoClosing) {
      _autoClosing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onClose();
      });
      return;
    }
    final count = widget.chatService.messages.length;
    final grew = count > _lastMsgCount;
    _lastMsgCount = count;
    setState(() {});
    if (grew) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }
  }

  void _scrollToBottom({bool jump = false}) {
    if (!mounted || !_scrollCtrl.hasClients) return;
    final max = _scrollCtrl.position.maxScrollExtent;
    if (max <= 0) return;
    if (jump) {
      _scrollCtrl.jumpTo(max);
    } else {
      _scrollCtrl.animateTo(
        max,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _showNotice(String text, {bool isError = true}) {
    _noticeTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _bannerNotice = text;
      _bannerIsError = isError;
    });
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
    await _stopVoicePlayback();
    final started = await widget.platformBridge.chatStartVoiceRecord();
    if (!started) {
      if (mounted) _showNotice('无法启动录音，请检查系统麦克风权限');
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
    if (snap.durationMs >= 59800) {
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

  Future<void> _saveMessageAs(EphemeralChatMessage msg) async {
    try {
      final fileName = msg.fileName.isNotEmpty
          ? msg.fileName
          : 'osmium_file.bin';
      final savePath = await FilePicker.platform.saveFile(
        dialogTitle: '另存为',
        fileName: fileName,
      );
      if (savePath == null || savePath.isEmpty) return;

      final mem = msg.memoryData;
      if (mem != null && mem.isNotEmpty) {
        await File(savePath).writeAsBytes(mem, flush: true);
        if (mounted) _showNotice('已保存：$fileName', isError: false);
        return;
      }

      final srcPath = msg.ephemeralFilePath;
      if (srcPath == null || srcPath.isEmpty || !await File(srcPath).exists()) {
        if (mounted) _showNotice('临时文件已不可用');
        return;
      }
      await File(srcPath).copy(savePath);
      if (mounted) _showNotice('已保存：$fileName', isError: false);
    } catch (_) {
      if (mounted) _showNotice('保存文件失败');
    }
  }

  void _openImagePreview(EphemeralChatMessage msg) {
    final data = msg.memoryData;
    if (data == null || data.isEmpty) return;
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.88),
      builder: (ctx) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: () => Navigator.of(ctx).pop(),
              child: InteractiveViewer(
                minScale: 0.5,
                maxScale: 5.0,
                child: Center(
                  child: GestureDetector(
                    onTap: () {},
                    child: Image.memory(data, fit: BoxFit.contain),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 20,
            left: 20,
            right: 20,
            child: Row(
              children: [
                OsmiumButton(
                  secondary: true,
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      Icon(CupertinoIcons.xmark, size: 13),
                      Text('关闭预览'),
                    ],
                  ),
                ),
                const Spacer(),
                OsmiumButton(
                  onPressed: () async {
                    Navigator.of(ctx).pop();
                    await _saveMessageAs(msg);
                  },
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      Icon(CupertinoIcons.arrow_down_doc, size: 13),
                      Text('另存为…'),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  (Color, String) _statusPresentation() {
    final svc = widget.chatService;
    return switch (svc.connectionState) {
      RemoteChatConnectionState.connected => (
        OsmiumMacTheme.success,
        switch (svc.connectedRoute) {
          1 => '局域网',
          2 => 'IPv6',
          3 => 'P2P直连',
          _ => '已加密直连',
        },
      ),
      RemoteChatConnectionState.connecting => (
        OsmiumMacTheme.warning,
        '正在建立端对端直连…',
      ),
      RemoteChatConnectionState.peerDisabled => (
        const Color(0xFF8E8E93),
        '对方已关闭远程聊天',
      ),
      RemoteChatConnectionState.unsupported => (
        const Color(0xFF8E8E93),
        '对方暂不支持远程聊天',
      ),
      RemoteChatConnectionState.failed => (
        OsmiumMacTheme.danger,
        switch (svc.statusDetail) {
          'ACCEPT_TIMEOUT' => '对方未响应，可点击重连',
          'PUNCH_FAILED' => 'P2P 直连失败，可点击重连',
          'SIGNALING_OFFLINE' => '信令未连接',
          'BIND_FAILED' => '本地网络初始化失败',
          _ => '连接已断开，可点击重连',
        },
      ),
      RemoteChatConnectionState.idle => (const Color(0xFF8E8E93), '未连接'),
    };
  }

  KeyEventResult _handleInputKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final composing = _inputCtrl.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    unawaited(_sendText());
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final dialogWidth = math.min(520.0, math.max(360.0, size.width - 48));
    final dialogHeight = math.min(640.0, math.max(400.0, size.height - 64));

    return Center(
      child: SizedBox(
        width: dialogWidth,
        height: dialogHeight,
        child: MacosSheet(
          insetPadding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Column(
              children: [
                _buildHeader(context),
                _buildPrivacyStrip(context),
                if (_bannerNotice != null)
                  _buildNoticeStrip(
                    context,
                    _bannerNotice!,
                    isError: _bannerIsError,
                  ),
                Expanded(child: _buildMessageList(context)),
                _buildComposerArea(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final svc = widget.chatService;
    final isDark = OsmiumMacTheme.isDark(context);
    final brand = OsmiumMacTheme.brand(context);
    final secondary = OsmiumMacTheme.secondaryText(context);
    final divider = OsmiumMacTheme.divider(context);

    final peer = svc.peerName.isNotEmpty
        ? svc.peerName
        : (svc.isLocalHost ? '控制端' : '被控端');
    final initial = peer.runes.isNotEmpty
        ? String.fromCharCode(peer.runes.first).toUpperCase()
        : 'O';
    final roleLabel = svc.isLocalHost ? '控制端' : '被控端';
    final (dotColor, statusText) = _statusPresentation();
    final showReconnect =
        svc.canOpenChat &&
        (svc.connectionState == RemoteChatConnectionState.idle ||
            svc.connectionState == RemoteChatConnectionState.failed ||
            svc.connectionState == RemoteChatConnectionState.peerDisabled);

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: divider)),
      ),
      child: Row(
        spacing: 10,
        children: [
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: brand.withValues(alpha: isDark ? 0.22 : 0.14),
              shape: BoxShape.circle,
            ),
            child: Text(
              initial,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: brand,
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                Row(
                  spacing: 6,
                  children: [
                    Flexible(
                      child: Text(
                        peer,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? const Color(0x1AFFFFFF)
                            : const Color(0x12000000),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        roleLabel,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: secondary,
                        ),
                      ),
                    ),
                  ],
                ),
                Row(
                  spacing: 5,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    Flexible(
                      child: Text(
                        statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: secondary),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (showReconnect)
            OsmiumButton(
              secondary: true,
              controlSize: ControlSize.small,
              onPressed: () {
                unawaited(svc.openChat(forceReconnect: true));
              },
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [Icon(CupertinoIcons.refresh, size: 12), Text('重连')],
              ),
            ),
          MacosTooltip(
            message: '关闭聊天',
            child: MacosIconButton(
              icon: const MacosIcon(CupertinoIcons.xmark, size: 14),
              onPressed: widget.onClose,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrivacyStrip(BuildContext context) {
    final brand = OsmiumMacTheme.brand(context);
    final isDark = OsmiumMacTheme.isDark(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      color: brand.withValues(alpha: isDark ? 0.14 : 0.08),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 6,
        children: [
          Icon(CupertinoIcons.lock_shield, size: 13, color: brand),
          Flexible(
            child: Text(
              '端对端加密 · 阅后即焚 · 会话结束自动销毁',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: brand,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoticeStrip(
    BuildContext context,
    String text, {
    required bool isError,
  }) {
    final color = isError ? OsmiumMacTheme.danger : OsmiumMacTheme.success;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      color: color.withValues(alpha: 0.14),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: color,
        ),
      ),
    );
  }

  Widget _buildMessageList(BuildContext context) {
    final svc = widget.chatService;
    final msgs = svc.messages;
    final secondary = OsmiumMacTheme.secondaryText(context);
    final tertiary = OsmiumMacTheme.tertiaryText(context);

    if (msgs.isEmpty) {
      final state = svc.connectionState;
      final hint = switch (state) {
        RemoteChatConnectionState.connecting => '正在与对方建立独立的 P2P 加密聊天通道…',
        RemoteChatConnectionState.peerDisabled => '对方在设置中关闭了远程聊天功能',
        RemoteChatConnectionState.unsupported => '对方客户端版本暂不支持远程聊天',
        RemoteChatConnectionState.failed => 'P2P 聊天通道未连通，可点击右上角重连按钮重试',
        _ => '支持发送文字、语音、图片与文件\n所有记录仅存于内存或临时区，断开即焚',
      };
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 10,
            children: [
              Icon(CupertinoIcons.chat_bubble_2, size: 36, color: tertiary),
              Text(
                hint,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, height: 1.5, color: secondary),
              ),
              if (state == RemoteChatConnectionState.failed && svc.canOpenChat)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: OsmiumButton(
                    secondary: true,
                    onPressed: () {
                      unawaited(svc.openChat(forceReconnect: true));
                    },
                    child: const Text('重新连接'),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      controller: _scrollCtrl,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      itemCount: msgs.length,
      itemBuilder: (context, index) => _buildMessageRow(context, msgs[index]),
    );
  }

  Widget _buildMessageRow(BuildContext context, EphemeralChatMessage msg) {
    final isDark = OsmiumMacTheme.isDark(context);
    final brand = OsmiumMacTheme.brand(context);
    final secondary = OsmiumMacTheme.secondaryText(context);
    final outgoing = msg.isOutgoing;

    final bubbleFill = outgoing
        ? (isDark ? const Color(0xFF0A5AC2) : OsmiumMacTheme.brandLight)
        : (isDark ? const Color(0x1CFFFFFF) : const Color(0x10000000));
    final bubbleStroke = outgoing
        ? brand.withValues(alpha: 0.35)
        : OsmiumMacTheme.cardStroke(context);
    final bubbleFg = outgoing
        ? const Color(0xFFFFFFFF)
        : (MacosTheme.of(context).typography.body.color ??
              const Color(0xFF000000));
    final bubbleSubFg = outgoing ? const Color(0xCCFFFFFF) : secondary;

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
        spacing: 3,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 340),
            child: Container(
              padding: msg.kind == ChatMessageKind.image
                  ? const EdgeInsets.all(6)
                  : const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: bubbleFill,
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(12),
                  topRight: const Radius.circular(12),
                  bottomLeft: Radius.circular(outgoing ? 12 : 4),
                  bottomRight: Radius.circular(outgoing ? 4 : 12),
                ),
                border: Border.all(color: bubbleStroke, width: 0.75),
              ),
              child: _buildMessageContent(
                context,
                msg,
                fg: bubbleFg,
                subFg: bubbleSubFg,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              statusStr.isNotEmpty ? '$timeStr · $statusStr' : timeStr,
              style: TextStyle(
                fontSize: 10.5,
                color: secondary,
                fontFeatures: OsmiumMacTheme.tabular,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageContent(
    BuildContext context,
    EphemeralChatMessage msg, {
    required Color fg,
    required Color subFg,
  }) {
    switch (msg.kind) {
      case ChatMessageKind.text:
      case ChatMessageKind.systemNotice:
        return SelectableText(
          msg.text,
          style: TextStyle(fontSize: 13.5, height: 1.4, color: fg),
        );

      case ChatMessageKind.voice:
        final playing = _playingMsgHex == msg.idHex;
        final seconds = math.max(1, (msg.durationMs / 1000.0).round());
        final playable = msg.memoryData != null && msg.memoryData!.length >= 44;
        return MouseRegion(
          cursor: playable
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: playable ? () => unawaited(_togglePlayVoice(msg)) : null,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 10,
              children: [
                Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: fg.withValues(alpha: 0.16),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    playing
                        ? CupertinoIcons.stop_fill
                        : CupertinoIcons.play_fill,
                    size: 13,
                    color: fg,
                  ),
                ),
                SizedBox(
                  width: (54 + seconds * 2.2).clamp(64.0, 150.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: List.generate(10, (i) {
                      final barH = playing
                          ? (6.0 + ((i * 5 + seconds) % 4) * 3.5)
                          : (5.0 + ((i * 3) % 4) * 3.0);
                      return Container(
                        width: 2.5,
                        height: barH,
                        decoration: BoxDecoration(
                          color: fg.withValues(alpha: playing ? 0.92 : 0.65),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      );
                    }),
                  ),
                ),
                Text(
                  '$seconds"',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                    fontFeatures: OsmiumMacTheme.tabular,
                  ),
                ),
              ],
            ),
          ),
        );

      case ChatMessageKind.image:
        final bytes = msg.memoryData;
        final done =
            msg.state == ChatMessageTransferState.completed ||
            msg.state == ChatMessageTransferState.delivered;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            if (bytes != null && bytes.isNotEmpty)
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () => _openImagePreview(msg),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: 260,
                        maxHeight: 220,
                      ),
                      child: Image.memory(
                        bytes,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      ),
                    ),
                  ),
                ),
              )
            else
              Container(
                width: 190,
                height: 110,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: fg.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    Icon(CupertinoIcons.photo, size: 24, color: subFg),
                    Text(
                      msg.state == ChatMessageTransferState.receiving
                          ? '接收图片中 ${(msg.progressFraction * 100).round()}%'
                          : msg.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: subFg),
                    ),
                  ],
                ),
              ),
            if (msg.state == ChatMessageTransferState.sending ||
                msg.state == ChatMessageTransferState.receiving)
              SizedBox(
                width: 200,
                child: LinearProgressIndicator(
                  value: msg.progressFraction,
                  minHeight: 3,
                  backgroundColor: fg.withValues(alpha: 0.18),
                  valueColor: AlwaysStoppedAnimation<Color>(fg),
                ),
              ),
            if (done && bytes != null && bytes.isNotEmpty)
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  Text(
                    _formatBytes(msg.totalBytes),
                    style: TextStyle(fontSize: 11, color: subFg),
                  ),
                  _InlineActionLink(
                    label: '另存为',
                    color: fg,
                    onTap: () => unawaited(_saveMessageAs(msg)),
                  ),
                ],
              ),
          ],
        );

      case ChatMessageKind.video:
      case ChatMessageKind.file:
        final isVideo = msg.kind == ChatMessageKind.video;
        final inFlight =
            msg.state == ChatMessageTransferState.sending ||
            msg.state == ChatMessageTransferState.receiving;
        final done =
            msg.state == ChatMessageTransferState.completed ||
            msg.state == ChatMessageTransferState.delivered;
        final canSave =
            done &&
            ((msg.memoryData != null && msg.memoryData!.isNotEmpty) ||
                (msg.ephemeralFilePath != null &&
                    msg.ephemeralFilePath!.isNotEmpty));

        return SizedBox(
          width: 260,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              Row(
                spacing: 10,
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: fg.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      isVideo ? CupertinoIcons.film : CupertinoIcons.doc_fill,
                      size: 18,
                      color: fg,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2,
                      children: [
                        Text(
                          msg.fileName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: fg,
                          ),
                        ),
                        Text(
                          inFlight
                              ? '${_formatBytes(msg.transferredBytes)} / ${_formatBytes(msg.totalBytes)}'
                              : _formatBytes(msg.totalBytes),
                          style: TextStyle(
                            fontSize: 11,
                            color: subFg,
                            fontFeatures: OsmiumMacTheme.tabular,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (inFlight) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: msg.progressFraction,
                    minHeight: 4,
                    backgroundColor: fg.withValues(alpha: 0.2),
                    valueColor: AlwaysStoppedAnimation<Color>(fg),
                  ),
                ),
                if (msg.isOutgoing &&
                    msg.state == ChatMessageTransferState.sending)
                  Align(
                    alignment: Alignment.centerRight,
                    child: _InlineActionLink(
                      label: '取消传输',
                      color: fg,
                      onTap: () =>
                          widget.chatService.cancelOutgoingTransfer(msg.idHex),
                    ),
                  ),
              ] else if (canSave)
                Align(
                  alignment: Alignment.centerRight,
                  child: _InlineActionLink(
                    label: '另存为…',
                    color: fg,
                    onTap: () => unawaited(_saveMessageAs(msg)),
                  ),
                ),
            ],
          ),
        );
    }
  }

  Widget _buildComposerArea(BuildContext context) {
    final divider = OsmiumMacTheme.divider(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: divider)),
      ),
      child: _recording
          ? _buildVoiceRecordingBar(context)
          : _buildTextComposer(context),
    );
  }

  Widget _buildVoiceRecordingBar(BuildContext context) {
    final secs = (_recordDurationMs / 1000).floor().clamp(0, 60);
    final mm = (secs ~/ 60).toString().padLeft(2, '0');
    final ss = (secs % 60).toString().padLeft(2, '0');
    final secondary = OsmiumMacTheme.secondaryText(context);
    final isDark = OsmiumMacTheme.isDark(context);

    return Row(
      spacing: 10,
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: const BoxDecoration(
            color: OsmiumMacTheme.danger,
            shape: BoxShape.circle,
          ),
        ),
        Text(
          '$mm:$ss / 01:00',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: secondary,
            fontFeatures: OsmiumMacTheme.tabular,
          ),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Container(
              height: 8,
              color: isDark ? const Color(0x1EFFFFFF) : const Color(0x14000000),
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: _recordLevel.clamp(0.06, 1.0),
                child: Container(
                  decoration: BoxDecoration(
                    color: OsmiumMacTheme.danger,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ),
          ),
        ),
        OsmiumButton(
          secondary: true,
          controlSize: ControlSize.small,
          onPressed: () => unawaited(_cancelVoiceRecording()),
          child: const Text('取消'),
        ),
        OsmiumButton(
          controlSize: ControlSize.small,
          onPressed: () => unawaited(_finishAndSendVoice()),
          child: const Text('发送语音'),
        ),
      ],
    );
  }

  Widget _buildTextComposer(BuildContext context) {
    final t = GlassTheme.of(context);
    final connected =
        widget.chatService.connectionState ==
        RemoteChatConnectionState.connected;

    return Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        Row(
          spacing: 4,
          children: [
            MacosTooltip(
              message: '发送图片',
              child: MacosIconButton(
                icon: const MacosIcon(CupertinoIcons.photo, size: 16),
                onPressed: connected
                    ? () => unawaited(_pickAndSendImage())
                    : null,
              ),
            ),
            MacosTooltip(
              message: '发送文件或视频',
              child: MacosIconButton(
                icon: const MacosIcon(CupertinoIcons.paperclip, size: 16),
                onPressed: connected
                    ? () => unawaited(_pickAndSendFile())
                    : null,
              ),
            ),
            MacosTooltip(
              message: '录制语音消息',
              child: MacosIconButton(
                icon: const MacosIcon(CupertinoIcons.mic, size: 16),
                onPressed: connected
                    ? () => unawaited(_startVoiceRecording())
                    : null,
              ),
            ),
            const Spacer(),
            Text(
              'Enter 发送 · Shift+Enter 换行',
              style: TextStyle(
                fontSize: 11,
                color: OsmiumMacTheme.tertiaryText(context),
              ),
            ),
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          spacing: 8,
          children: [
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: t.fieldFill,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: t.fieldBorder, width: 0.8),
                ),
                child: Focus(
                  onKeyEvent: _handleInputKey,
                  child: CupertinoTextField(
                    controller: _inputCtrl,
                    focusNode: _inputFocus,
                    enabled: connected,
                    minLines: 1,
                    maxLines: 4,
                    placeholder: connected ? '输入消息…' : '等待端对端连接建立…',
                    cursorColor: t.accent,
                    style: t.body,
                    placeholderStyle: t.body.copyWith(color: t.tertiaryLabel),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: const BoxDecoration(),
                  ),
                ),
              ),
            ),
            OsmiumButton(
              onPressed: connected ? () => unawaited(_sendText()) : null,
              child: const Text('发送'),
            ),
          ],
        ),
      ],
    );
  }

  static String _statusLabel(EphemeralChatMessage msg) => switch (msg.state) {
    ChatMessageTransferState.sending => '发送中…',
    ChatMessageTransferState.receiving => '接收中…',
    ChatMessageTransferState.delivered => '已送达',
    ChatMessageTransferState.completed => msg.isOutgoing ? '已发送' : '',
    ChatMessageTransferState.failed => '发送失败',
    ChatMessageTransferState.canceled => '已取消',
  };

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class _InlineActionLink extends StatelessWidget {
  const _InlineActionLink({
    required this.label,
    required this.color,
    required this.onTap,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ),
      ),
    );
  }
}
