part of 'remote_page.dart';

// The user may switch tabs while the end-of-session note is submitted. The
// toolbar can be gone by then, and a new connection may have the same peer ID.
Future<void> _closeMacWindowTab(
    DesktopTabController controller, RemotePage page, FFI ffi) async {
  if (!await showConnEndAuditDialogCloseCanceled(ffi: ffi) &&
      !ffi.closed &&
      identical(controller.widget(page.id), page)) {
    controller.closeBy(page.id);
  }
}

/// Each remote window owns one messenger. Keep tab management available while
/// the selected peer is still logging in, or has hidden its session controls.
class MacWindowTabs extends StatefulWidget {
  static const _channel = MethodChannel('rustdesk/macos/window-tabs');
  static _MacWindowTabsState? _current;

  static Future<bool> prepare() async {
    try {
      final inset = await _channel.invokeMethod<num>('attach');
      if (inset == null || inset <= 0) return false;
      stateGlobal.macWindowBarHeight.value = inset.toDouble();
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'inset') {
          final value = (call.arguments as num).toDouble();
          if (value > 0) stateGlobal.macWindowBarHeight.value = value;
        } else if (call.method == 'recoverFullscreen') {
          stateGlobal.setFullscreen(call.arguments as bool, procWnd: false);
        } else if (call.method == 'tab') {
          await _current?.handle(call.arguments as Map);
        }
      });
      return true;
    } catch (e) {
      debugPrint('macOS window toolbar unavailable: $e');
      return false;
    }
  }

  final DesktopTabController controller;
  final FFI ffi;
  const MacWindowTabs({super.key, required this.controller, required this.ffi});

  @override
  State<MacWindowTabs> createState() => _MacWindowTabsState();
}

class _MacWindowTabsState extends State<MacWindowTabs> {
  String? _published;
  DesktopTabState get tabs => widget.controller.state.value;
  String get selection => widget.ffi.sessionId.toString();

  bool get _selected =>
      mounted &&
      MacWindowTabs._current == this &&
      !widget.ffi.closed &&
      tabs.selected >= 0 &&
      tabs.selected < tabs.tabs.length &&
      tabs.selectedTabInfo.key == widget.ffi.id;

  @override
  void initState() {
    super.initState();
    MacWindowTabs._current = this;
  }

  @override
  void dispose() {
    if (MacWindowTabs._current == this) {
      MacWindowTabs._current = null;
      if (tabs.tabs.isEmpty) {
        MacWindowTabs._channel.invokeMethod<void>('clear', selection);
      }
    }
    super.dispose();
  }

  FFI? _session(RemotePage page) {
    if (page.id == widget.ffi.id) return widget.ffi;
    final state = page._lastState.value;
    return state != null && state.mounted && !page.ffi.closed ? page.ffi : null;
  }

  Map<String, Object> _tab(RemotePage page, FFI ffi) {
    final model = ffi.ffiModel;
    final pi = model.pi;
    final type = ConnectionTypeState.find(page.id);
    final fingerprint = FingerprintState.find(page.id).value;
    final waiting = ffi.dialogManager.macConnection.visible;
    final ready = pi.isSet.value && !waiting;
    final known = !waiting &&
        type.isValid() &&
        model.secure != null &&
        model.direct != null;
    final keyboard =
        ready && model.permissions['keyboard'] != false && !model.viewOnly;
    final restart = ready &&
        model.permissions['restart'] != false &&
        [
          kPeerPlatformLinux,
          kPeerPlatformWindows,
          kPeerPlatformMacOS,
        ].contains(pi.platform);
    return {
      'token': ffi.sessionId.toString(),
      'name': model.macSessionTitle(),
      if (known) ...{
        'secure': model.secure!,
        'route': getConnectionText(
          model.secure!,
          model.direct!,
          type.stream_type.value,
        ),
        'fingerprint': fingerprint,
      },
      'unread': UnreadChatCountState.find(page.id).value,
      'recording': ffi.recordingModel.start,
      'calling':
          ffi.chatModel.voiceCallStatus.value == VoiceCallStatus.connected,
      'locked': ffi.inputModel.relativeMouseMode.value,
      'hidden': page.toolbarState.hide.value,
      'actions': <String, String>{
        if (known && fingerprint.isNotEmpty)
          'copy': translate('Copy Fingerprint'),
        if (ready)
          'hide': translate(
            page.toolbarState.hide.value ? 'Show Toolbar' : 'Hide Toolbar',
          ),
        if (ready && tabs.tabs.length > 1)
          'move': translate('Move tab to new window'),
        if (restart) 'restart': translate('Restart remote device'),
        if (keyboard) 'lock': translate('Insert Lock'),
        if (keyboard && (pi.platform == kPeerPlatformLinux || pi.sasEnabled))
          'sas': translate('Insert Ctrl + Alt + Del'),
        'close': translate('Close'),
      },
    };
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final pages = <RemotePage, FFI>{};
      for (final tab in tabs.tabs) {
        final page = tab.page as RemotePage;
        final ffi = _session(page);
        if (ffi != null) pages[page] = ffi;
      }
      return AnimatedBuilder(
        animation: Listenable.merge([
          for (final ffi in pages.values) ...[
            ffi.ffiModel,
            ffi.recordingModel,
            ffi.dialogManager.macConnection
          ],
        ]),
        builder: (_, __) => Obx(() {
          if (tabs.tabs.isEmpty || !_selected) return const SizedBox.shrink();
          final info = <String, Object>{
            'selection': selection,
            'tabs': [
              for (final entry in pages.entries) _tab(entry.key, entry.value),
            ],
            'new': translate('New Connection'),
            'connection': translate('Connection'),
            'fingerprint': translate('Fingerprint'),
            'relative': translate('rel-mouse-exit-{Cmd+G}-tip'),
          };
          final encoded = jsonEncode(info);
          if (encoded != _published) {
            _published = encoded;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (_selected && encoded == _published) {
                MacWindowTabs._channel.invokeMethod<void>('tabs', info);
              }
            });
          }
          return const SizedBox.shrink();
        }),
      );
    });
  }

  Future<void> handle(Map args) async {
    if (!_selected ||
        args['selection'] != selection ||
        stateGlobal.fullscreen.value ||
        widget.ffi.inputModel.relativeMouseMode.value ||
        (Get.isRegistered<FFI>() &&
            Get.find<FFI>().dialogManager.hasModalDialogs)) {
      return;
    }
    final command = args['command'];
    if (command == 'new') {
      await rustDeskWinManager.call(
        WindowType.Main,
        kWindowMainWindowOnTop,
        '',
      );
      return;
    }
    // Never resolve an action by a visual index or a peer-supplied name.
    for (final tab in tabs.tabs) {
      final page = tab.page as RemotePage;
      final ffi = _session(page);
      if (ffi == null || ffi.sessionId.toString() != args['token']) continue;
      final controller = widget.controller;
      if (command == 'select') {
        controller.jumpToByKey(page.id);
        return;
      }
      if (widget.ffi.dialogManager.hasModalDialogs ||
          ffi.dialogManager.hasModalDialogs) {
        return;
      }
      final actions = _tab(page, ffi)['actions'] as Map;
      if (!actions.containsKey(command)) return;
      final sid = ffi.sessionId;
      switch (command) {
        case 'copy':
          onCopyFingerprint(FingerprintState.find(page.id).value);
          break;
        case 'hide':
          page.toolbarState.switchHide(sid);
          break;
        case 'move':
          await DesktopMultiWindow.invokeMethod(
            kMainWindowId,
            kWindowEventMoveTabToNewWindow,
            '${stateGlobal.windowId},${page.id},$sid,RemoteDesktop',
          );
          break;
        case 'restart':
          if (ffi != widget.ffi) controller.jumpToByKey(page.id);
          showRestartRemoteDevice(
            ffi.ffiModel.pi,
            page.id,
            sid,
            ffi.dialogManager,
          );
          break;
        case 'lock':
          bind.sessionLockScreen(sessionId: sid);
          break;
        case 'sas':
          bind.sessionCtrlAltDel(sessionId: sid);
          break;
        case 'close':
          if (ffi != widget.ffi &&
              allowAskForNoteAtEndOfConnection(ffi, true)) {
            controller.jumpToByKey(page.id);
          }
          await _closeMacWindowTab(controller, page, ffi);
          break;
      }
      return;
    }
  }
}
