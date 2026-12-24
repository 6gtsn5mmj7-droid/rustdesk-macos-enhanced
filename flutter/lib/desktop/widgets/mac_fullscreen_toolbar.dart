part of 'remote_toolbar.dart';

// Each desktop_multi_window engine owns its own binary messenger. Only the
// selected tab may publish a toolbar, including when an engine is reused.
class MacFullscreenToolbar extends StatefulWidget {
  final RemoteToolbar toolbar;
  final bool blocked;
  final ValueChanged<bool> onTracking;
  final bool Function()? isSelected;
  final Future<void> Function()? disconnect;

  const MacFullscreenToolbar({
    super.key,
    required this.toolbar,
    required this.blocked,
    required this.onTracking,
    this.isSelected,
    this.disconnect,
  });

  @override
  State<MacFullscreenToolbar> createState() => _MacFullscreenToolbarState();
}

typedef _MacItem = Map<String, Object>;
typedef _MacCallback = void Function(Object? value);

// A menu's action indices are scoped to that opening. No peer data becomes
// an AppKit selector or a shortcut binding.
class _MacMenu {
  final callbacks = <_MacCallback>[];
  Future<void>? inputChange;

  _MacItem item(
    String name,
    VoidCallback? press, {
    bool? checked,
    String? icon,
    String? hint,
    _MacCallback? change,
  }) {
    final action = change ?? (press == null ? null : (_) => press());
    if (action != null) callbacks.add(action);
    return {
      'label': name,
      if (action != null) 'index': callbacks.length - 1,
      if (checked != null) 'checked': checked,
      if (icon != null) 'symbol': icon,
      if (hint != null) 'hint': hint,
    };
  }

  _MacItem sub(String title, List<_MacItem> children) {
    final active = children.where((row) => row['checked'] == true);
    return {
      'label': title,
      'items': children,
      if (active.length == 1) 'hint': active.single['label']!,
    };
  }

  String label(Widget text) {
    if (text is Text) return text.data ?? text.textSpan?.toPlainText() ?? '';
    if (text is Row) return text.children.map(label).join();
    if (text is Padding && text.child != null) return label(text.child!);
    return '';
  }

  List<_MacItem> toggles(List<TToggleMenu> list) => [
        for (final m in list)
          item(
            label(m.child),
            m.onChanged == null ? null : () => m.onChanged!(!m.value),
            checked: m.value,
          ),
      ];

  List<_MacItem> radios(List<TRadioMenu<String>> list) => [
        for (final m in list)
          item(
            label(m.child),
            m.onChanged == null ? null : () => m.onChanged!(m.value),
            checked: m.value == m.groupValue,
          ),
      ];
}

class _MacFullscreenToolbarState extends State<MacFullscreenToolbar> {
  static const _channel = MethodChannel('rustdesk/macos/fullscreen-toolbar');
  static int _sequence = 0;
  static int? _active;
  final _owner = ++_sequence;
  String? _published;
  bool _fallback = false;
  bool _closing = false;
  _MacMenu? _menu;
  int? _request;
  late final FFI ffi = widget.toolbar.ffi;
  late final String id = widget.toolbar.id;
  FfiModel get model => ffi.ffiModel;
  PeerInfo get pi => model.pi;
  late final _adjustor = ScreenAdjustor(
    id: id,
    ffi: ffi,
    cbExitFullscreen: () => stateGlobal.setFullscreen(false),
  );
  late final _alias = bind.mainGetPeerOptionSync(id: id, key: 'alias').trim();

  bool get _available =>
      mounted &&
      _active == _owner &&
      !ffi.closed &&
      (stateGlobal.fullscreen.isTrue || stateGlobal.hasMacWindowBar) &&
      (widget.isSelected?.call() ?? true) &&
      !_closing &&
      !(Get.isRegistered<FFI>() &&
          Get.find<FFI>().dialogManager.hasModalDialogs) &&
      !ffi.dialogManager.hasDialogs &&
      ModalRoute.of(context)?.isCurrent != false &&
      !widget.blocked &&
      !widget.toolbar.state.hide.value &&
      !ffi.inputModel.relativeMouseMode.value;

  @override
  void initState() {
    super.initState();
    _active = _owner;
    _channel.setMethodCallHandler(_handle);
    widget.toolbar.state.init(ffi.sessionId);
  }

  @override
  void dispose() {
    if (_active == _owner) {
      _active = null;
      _channel.setMethodCallHandler(null);
    }
    if (_menu != null) widget.onTracking(false);
    if (!_fallback) _send('remove', {'owner': _owner});
    super.dispose();
  }

  Future<void> _send(String method, _MacItem data) async {
    try {
      final ok = await _channel.invokeMethod<bool>(method, data);
      if (ok != true) throw StateError('No native window');
    } catch (e) {
      debugPrint('Cannot $method the Mac full-screen toolbar: $e');
      if (mounted && _active == _owner && method == 'update') {
        setState(() => _fallback = true);
      }
    }
  }

  bool get _canSwitch {
    final privacy = PrivacyModeState.find(id).value;
    return pi.displays.length > 1 &&
        (privacy.isEmpty || allowDisplaySwitchInPrivacyMode(pi, privacy));
  }

  bool get _showVoice =>
      bind.mainGetBuildinOption(key: kOptionHideToolbarVoiceCall) != 'Y';
  bool get _canRecord =>
      bind.mainGetLocalOption(key: kOptionHideRecordingButton) != 'Y' &&
      (ffi.recordingModel.start || model.permissions['recording'] != false);

  _MonitorMenu get _monitors => _MonitorMenu(
        id: id,
        ffi: ffi,
        edge: _ToolbarEdge.top,
        setRemoteState: widget.toolbar.setRemoteState,
      );

  _MacItem _configuration() {
    final connected = ffi.chatModel.voiceCallStatus.value;
    final labels = <String, String>{
      if (stateGlobal.hasMacWindowBar) 'more': translate('More'),
      'control': translate('Control Actions'),
      if (bind.mainGetBuildinOption(key: kOptionHideToolbarDisplaySettings) !=
          'Y')
        'display': translate('Display Settings'),
      if (model.keyboard &&
          bind.mainGetBuildinOption(key: kOptionHideToolbarKeyboardSettings) !=
              'Y')
        'keyboard': translate('Keyboard Settings'),
      if (model.isPeerAndroid) 'mobile': translate('Mobile Actions'),
      if (_showVoice)
        'chat': translate('Chat')
      else
        'text': translate('Text chat'),
      if (connected == VoiceCallStatus.connected)
        'voice': translate('Voice call'),
      if (connected == VoiceCallStatus.waitingForResponse)
        'waiting': translate('Cancel call'),
      if (_canRecord)
        'record': translate(
          ffi.recordingModel.start
              ? 'Stop session recording'
              : 'Start session recording',
        ),
      'close': translate('Disconnect'),
    };
    final displays = <List<num>>[];
    if (_canSwitch) {
      if (mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMainToolbar)) {
        labels['cycle'] = _MonitorCycle(id, ffi).tooltip;
      }
      labels['select'] = translate('Select Monitor');
      if (pi.isSupportMultiDisplay) labels['all'] = translate('All monitors');
      for (final d in pi.displays) {
        displays.add([d.x, d.y, d.width / d.scale, d.height / d.scale]);
        labels['screen${displays.length - 1}'] = translate(
          '#{${displays.length}} monitor',
        );
      }
    }
    return {
      'owner': _owner,
      if (stateGlobal.hasMacWindowBar) 'session': ffi.sessionId.toString(),
      'title': _alias.isNotEmpty
          ? _alias
          : pi.hostname.isNotEmpty
              ? pi.hostname
              : translate('Remote desktop'),
      'labels': labels,
      // AppKit's captions share space with the session name. Keep the
      // detailed action and display count in the tooltip.
      'captions': {
        'display': translate('Display'),
        'keyboard': translate('Keyboard'),
        if (labels.containsKey('cycle')) 'cycle': translate('Switch display'),
        if (labels.containsKey('record') && !ffi.recordingModel.start)
          'record': translate('Recording'),
      },
      'blocked': widget.blocked,
      'permissions': Map.of(model.permissions),
      'viewOnly': model.viewOnly,
      'privacy': PrivacyModeState.find(id).value,
      if (model.isPeerWindows) 'blockInput': BlockInputState.find(id).value,
      'identities': [for (final d in pi.displays) d.macDisplayId],
      'hidden': !widget.toolbar.state.initialized.value ||
          widget.toolbar.state.hide.value,
      'recording': ffi.recordingModel.start,
      'current': CurrentDisplayState.find(id).value,
      'direct': displays.isNotEmpty && _monitors.showMonitorsToolbar,
      'screens': displays,
    };
  }

  @override
  Widget build(BuildContext context) {
    if (_fallback) return widget.toolbar;
    context.watch<FfiModel>();
    context.watch<RecordingModel>();
    return Obx(() {
      final config = _configuration();
      final snapshot = jsonEncode(config);
      if (_published != snapshot) {
        _published = snapshot;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _active == _owner && _published == snapshot) {
            _send('update', config);
          }
        });
      }
      // Nothing on the remote surface, including the top pixel.
      return const SizedBox.shrink();
    });
  }

  Future<dynamic> _handle(MethodCall call) async {
    final args = call.arguments as Map;
    if (!mounted || args['owner'] != _owner) return null;
    final request = args['request'] as int?;
    if (call.method == 'dismiss') {
      final inputChange = _menu?.inputChange;
      if (inputChange != null) await inputChange;
      if (!mounted) return null;
      if (_request == request) {
        _menu = null;
        _request = null;
        widget.onTracking(false);
      }
      return null;
    }
    if (!_available) return null;
    // Settings may have been edited in another window with no model event.
    // Do not dispatch from an outdated menu, but publish its replacement.
    if (_published != jsonEncode(_configuration())) {
      setState(() {});
      return null;
    }
    if (call.method == 'action') {
      if (_request == request && _menu != null) {
        final i = args['index'] as int;
        final list = _menu!.callbacks;
        if (i >= 0 && i < list.length) list[i](args['value']);
      }
      return null;
    }
    final command = args['command'] as String;
    if (call.method == 'button') {
      _button(command, fromPicker: args['picker'] == true);
      return null;
    }
    if (call.method != 'menu') return null;
    _request = request;
    final menu = _menu = _MacMenu();
    widget.onTracking(true);
    final items = command == 'more' && stateGlobal.hasMacWindowBar
        ? await _more((args['overflow'] as List).cast<String>(), menu)
        : await _items(command, menu);
    if (!_available || menu != _menu) return null;
    return items;
  }

  void _button(String action, {required bool fromPicker}) async {
    switch (action) {
      case 'close':
        _closing = true;
        try {
          if (widget.disconnect != null) {
            await widget.disconnect!();
            return;
          }
          if (!await showConnEndAuditDialogCloseCanceled(ffi: ffi) &&
              mounted &&
              !ffi.closed &&
              (widget.isSelected?.call() ?? true) &&
              _active == _owner) {
            closeConnection(id: id);
          }
        } finally {
          _closing = false;
        }
        break;
      case 'record':
        if (_canRecord) ffi.recordingModel.toggle();
        break;
      case 'text':
        _showChat();
        break;
      case 'waiting':
        if (ffi.chatModel.voiceCallStatus.value ==
            VoiceCallStatus.waitingForResponse) {
          bind.sessionCloseVoiceCall(sessionId: ffi.sessionId);
        }
        break;
      case 'mobile':
        if (model.isPeerAndroid) {
          ffi.dialogManager.setMobileActionsOverlayVisible(
            !ffi.dialogManager.mobileActionsOverlayVisible.value,
          );
        }
        break;
      case 'cycle':
        if (_canSwitch) _MonitorCycle(id, ffi).next();
        break;
      default:
        if (!_canSwitch) return;
        if (action == 'all' && pi.isSupportMultiDisplay) {
          _monitors.onPressed(kAllDisplayValue, pi, !fromPicker);
        } else if (action.startsWith('screen')) {
          final ix = int.tryParse(action.substring(6));
          if (ix != null && ix >= 0 && ix < pi.displays.length) {
            _monitors.onPressed(ix, pi, !fromPicker);
          }
        }
    }
  }

  void _showChat() {
    ffi.chatModel.changeCurrentKey(MessageKey(ffi.id, ChatModel.clientModeID));
    ffi.chatModel.toggleChatOverlay();
  }

  // Reuse the regular menus and the same permission checks in a narrow window.
  Future<List<_MacItem>> _more(List<String> commands, _MacMenu m) async {
    final labels = _configuration()['labels'] as Map<String, String>;
    final items = <_MacItem>[];
    for (final command in commands) {
      final label = labels[command];
      if (label == null || !_available || _menu != m) continue;
      if (const ['text', 'record', 'mobile', 'waiting', 'cycle']
          .contains(command)) {
        items.add(m.item(label, () => _button(command, fromPicker: false)));
      } else {
        final entries = await _items(command, m);
        if (entries.isNotEmpty) items.add(m.sub(label, entries));
      }
    }
    items.addAll([
      {},
      {'windowStyle': true},
    ]);
    return items;
  }

  Future<List<_MacItem>> _items(String command, _MacMenu m) async {
    switch (command) {
      case 'control':
        return _controls(m);
      case 'display':
        return _display(m);
      case 'keyboard':
        return _keyboard(m);
      case 'chat':
        return [
          m.item(translate('Text chat'), _showChat, icon: 'message'),
          if (_showVoice)
            m.item(
              translate('Voice call'),
              ffi.chatModel.voiceCallStatus.value == VoiceCallStatus.notStarted
                  ? () => bind.sessionRequestVoiceCall(sessionId: ffi.sessionId)
                  : null,
              icon: 'phone',
            ),
        ];
      case 'voice':
        final data = await AudioInput.getDevicesInfo(false, true);
        if (!_available ||
            ffi.chatModel.voiceCallStatus.value != VoiceCallStatus.connected) {
          return [];
        }
        final devices = data['devices'] as List<String>;
        return [
          for (final device in devices)
            m.item(
              device,
              () => AudioInput.setDevice(device, false, true),
              checked: device == data['current'],
            ),
          if (devices.isNotEmpty) {},
          m.item(
            translate('Stop voice call'),
            () => bind.sessionCloseVoiceCall(sessionId: ffi.sessionId),
            icon: 'phone.down',
          ),
        ];
      case 'select':
        if (!_canSwitch) return [];
        final multi = pi.isSupportMultiDisplay;
        final separate = multi &&
            bind.sessionGetDisplaysAsIndividualWindows(
                  sessionId: ffi.sessionId,
                ) ==
                'Y';
        return [
          {'picker': true},
          if (multi) ...[
            {},
            m.item(
              translate('Show displays as individual windows'),
              () => bind.sessionSetDisplaysAsIndividualWindows(
                sessionId: ffi.sessionId,
                value: separate ? 'N' : 'Y',
              ),
              checked: separate,
            ),
          ],
        ];
    }
    return [];
  }

  List<_MacItem> _controls(_MacMenu m) {
    const byAction = {
      kShortcutActionSendClipboardKeystrokes: 'doc.on.clipboard',
      kShortcutActionInsertLock: 'lock',
      kShortcutActionRestartRemote: 'arrow.counterclockwise.circle',
      kShortcutActionScreenshot: 'camera.viewfinder',
      kShortcutActionRefresh: 'arrow.clockwise',
      kShortcutActionSwitchSides: 'arrow.left.arrow.right',
      kShortcutActionSendCtrlAltDel: 'keyboard',
      kShortcutActionToggleBlockInput: 'hand.raised',
    };
    final symbols = {
      translate('Transfer file'): 'folder',
      translate('View camera'): 'video',
      '${translate("Terminal")} (beta)': 'terminal',
      translate('TCP tunneling'): 'network',
      translate('Note'): 'note.text',
      translate('OS Password'): 'key',
    };
    final result = <_MacItem>[];
    for (final entry in toolbarControls(context, id, ffi)) {
      if (entry.divider) {
        result.add({});
        continue;
      }
      final action = entry.actionId;
      final name = action == kShortcutActionToggleBlockInput
          ? translate(BlockInputState.find(id).value
              ? 'Unblock user input'
              : 'Block user input')
          : m.label(entry.child);
      if (name.isEmpty) continue;
      if (result.isNotEmpty &&
          (name == translate('Transfer file') ||
              action == kShortcutActionRefresh) &&
          result.last.isNotEmpty) {
        result.add({});
      }
      result.add(
        m.item(
          name,
          entry.onPressed,
          icon: byAction[action] ?? symbols[name],
          hint: action == null ? null : ShortcutDisplay.formatFor(action),
        ),
      );
      if (entry.trailingIcon != null && name == translate('OS Password')) {
        result.add(
          m.item(
            '${translate("Edit")} $name…',
            () => handleOsPasswordEditIcon(ffi.sessionId, ffi.dialogManager),
            icon: 'pencil',
          ),
        );
      }
    }
    return result;
  }

  Future<List<_MacItem>> _keyboard(_MacMenu m) async {
    if (!model.keyboard) return [];
    final sid = ffi.sessionId;
    final selected =
        await bind.sessionGetKeyboardMode(sessionId: sid) ?? kKeyLegacyMode;
    if (!_available) return [];
    final editable = !model.viewOnly;
    final kb = _KeyboardMenu(id: id, ffi: ffi);
    final result = <_MacItem>[];
    bool supports(String mode) =>
        bind.sessionIsKeyboardModeSupported(sessionId: sid, mode: mode);
    final only = isInputSourceFlutter
        ? (supports(kKeyMapMode) ? kKeyMapMode : kKeyLegacyMode)
        : null;
    void mode(String key, String title, String action) {
      if ((only != null && only != key) ||
          (pi.isWayland && key != kKeyMapMode) ||
          !supports(key)) {
        return;
      }
      result.add(
        m.item(
          title,
          editable ? () => ffi.shortcutModel.onTriggered(action) : null,
          checked: selected == key,
        ),
      );
    }

    mode(
      kKeyLegacyMode,
      translate('Legacy mode'),
      kShortcutActionKeyboardModeLegacy,
    );
    mode(kKeyMapMode, translate('Map mode'), kShortcutActionKeyboardModeMap);
    mode(
      kKeyTranslateMode,
      '${translate("Translate mode")} beta',
      kShortcutActionKeyboardModeTranslate,
    );
    // Switching to input source 1 starts a native grab. Release it while the
    // menu is tracking. Only the focused page may reacquire it on dismissal.
    Future<void> changeSource(String next) async {
      try {
        await stateGlobal.setInputSource(sid, next);
        bind.sessionEnterOrLeave(sessionId: sid, enter: false);
        if (!mounted || ffi.closed || _active != _owner) return;
        await model.checkDesktopKeyboardMode();
        if (!ffi.closed) await ffi.inputModel.updateKeyboardMode();
      } catch (e) {
        debugPrint('Cannot change the keyboard input source: $e');
      }
    }

    final sources = kb.inputSource();
    if (sources is Column) {
      result.add({});
      for (final input in sources.children.whereType<RdoMenuButton<String>>()) {
        result.add(
          m.item(
            m.label(input.child!),
            input.onChanged == null
                ? null
                : () => m.inputChange = changeSource(input.value),
            checked: input.value == input.groupValue,
          ),
        );
      }
    }
    final view = kb.viewMode() as CkbMenuButton;
    result.addAll([
      {},
      m.item(
        translate('View Mode'),
        view.onChanged == null ? null : () => view.onChanged!(!model.viewOnly),
        checked: model.viewOnly,
      ),
      if ([
        kPeerPlatformMacOS,
        kPeerPlatformLinux,
        kPeerPlatformWindows,
      ].contains(pi.platform))
        m.item(
          translate('Show my cursor'),
          () =>
              ffi.shortcutModel.onTriggered(kShortcutActionToggleShowMyCursor),
          checked: model.showMyCursor,
        ),
      {},
      ...m.toggles(toolbarKeyboardToggles(ffi)),
      {},
      m.item(
        '${translate("Trackpad speed")}…',
        editable ? () => trackpadSpeedDialog(sid, ffi) : null,
        icon: 'slider.horizontal.3',
      ),
    ]);
    for (final button in kb.mobileActions().whereType<MenuButton>()) {
      result.add(m.item(m.label(button.child!), button.onPressed));
    }
    return result;
  }

  Future<List<_MacItem>> _display(_MacMenu m) async {
    final sid = ffi.sessionId;
    final style = await toolbarViewStyle(context, id, ffi);
    if (!_available) return [];
    final current = style.first.groupValue;
    final result = <_MacItem>[];
    if (stateGlobal.hasMacWindowBar && !stateGlobal.fullscreen.value) {
      result.addAll([
        m.item(translate('Fullscreen'), () => stateGlobal.setFullscreen(true),
            icon: 'arrow.up.left.and.arrow.down.right'),
        {'windowStyle': true},
        {},
      ]);
    }
    if (current == kRemoteViewStyleOriginal &&
        await _adjustor.isWindowCanBeAdjusted()) {
      result.addAll([
        m.item(translate('Adjust Window'), () => _adjustor.doAdjustWindow()),
        {},
      ]);
    }
    result.addAll(m.radios(style));
    if (current == kRemoteViewStyleCustom) {
      final percent = await getSessionCustomScalePercent(sid);
      result.add({
        ...m.item(
          translate('Scale custom'),
          null,
          change: (value) async {
            final v = clampCustomScalePercent(value as int);
            await bind.sessionSetFlutterOption(
              sessionId: sid,
              k: kCustomScalePercentKey,
              v: v.toString(),
            );
            if (!ffi.closed) await ffi.canvasModel.updateViewStyle();
          },
        ),
        'range': [kScaleCustomMinPercent, percent, kScaleCustomMaxPercent],
        'unit': '%',
      });
    }
    result.add({});
    if (current == kRemoteViewStyleOriginal ||
        current == kRemoteViewStyleCustom) {
      final scroll = await bind.sessionGetScrollStyle(sessionId: sid);
      final enabled = ffi.canvasModel.imageOverflow.value;
      for (final e in {
        kRemoteScrollStyleAuto: 'ScrollAuto',
        kRemoteScrollStyleBar: 'Scrollbar',
        kRemoteScrollStyleEdge: 'ScrollEdge',
      }.entries) {
        result.add(
          m.item(
            translate(e.value),
            !enabled
                ? null
                : () async {
                    await bind.sessionSetScrollStyle(
                      sessionId: sid,
                      value: e.key,
                    );
                    if (!ffi.closed) ffi.canvasModel.updateScrollStyle();
                  },
            checked: e.key == scroll,
          ),
        );
      }
      if (scroll == kRemoteScrollStyleEdge) {
        final px = await bind.sessionGetEdgeScrollEdgeThickness(sessionId: sid);
        result.add({
          ...m.item(
            translate('ScrollEdge'),
            null,
            change: (value) async {
              await bind.sessionSetEdgeScrollEdgeThickness(
                sessionId: sid,
                value: value as int,
              );
              if (!ffi.closed) {
                ffi.canvasModel.updateEdgeScrollEdgeThickness(value);
              }
            },
          ),
          'range': [EdgeThicknessControl.kMin, px, EdgeThicknessControl.kMax],
          'unit': 'px',
        });
      }
      result.add({});
    }
    if (!_available) return [];
    final choices = await Future.wait([
      toolbarImageQuality(context, id, ffi),
      toolbarCodec(context, id, ffi),
    ]);
    if (!_available) return [];
    result.add(m.sub(translate('Image Quality'), m.radios(choices.first)));
    if (choices.last.isNotEmpty) {
      result.add(m.sub(translate('Codec'), m.radios(choices.last)));
    }
    final resolutionItems = _resolutions(m);
    if (resolutionItems.isNotEmpty) {
      result.add(m.sub(translate('Resolution'), resolutionItems));
    }
    if (pi.platformAdditions['mac_display_v1'] == true) {
      result.add(
        m.item('远程显示器…', () => showMacDisplaySettings(context, id, ffi: ffi)),
      );
    } else if (pi.platformAdditions['better_display'] == true) {
      final active = legacyMacDisplayEnabled(id);
      result.add(
        m.item(
          'BetterDisplay Pro',
          () => setLegacyMacDisplay(ffi, !active),
          checked: active,
        ),
      );
    }
    if (showVirtualDisplayMenu(ffi)) {
      result.add(m.sub(translate('Virtual display'), _virtualDisplays(m)));
    }
    final settings = await Future.wait([
      toolbarCursor(context, id, ffi),
      toolbarDisplayToggle(context, id, ffi),
    ]);
    if (!_available) return [];
    for (final list in settings) {
      if (list.isNotEmpty) result.addAll([{}, ...m.toggles(list)]);
    }
    final privacy = PrivacyModeState.find(id);
    if ((pi.features.privacyMode || privacy.isNotEmpty) &&
        (model.keyboard || privacy.isNotEmpty)) {
      final modes = m.toggles(toolbarPrivacyMode(privacy, context, id, ffi));
      if (modes.length > 1) {
        result.addAll([{}, m.sub(translate('Privacy mode'), modes)]);
      } else {
        result.addAll(modes);
      }
    }
    return result;
  }

  List<_MacItem> _resolutions(_MacMenu m) {
    final display = pi.tryGetDisplayIfNotAllDisplay();
    if (!model.keyboard ||
        display == null ||
        (model.macDisplays.active &&
            model.macDisplays.owns(display.macDisplayId)) ||
        (!model.isVirtualDisplayResolution && pi.resolutions.length < 2)) {
      return [];
    }
    final index = pi.currentDisplay;
    final displayId = display.macDisplayId;
    final scale = pi.macDisplayPoints ? 1.0 : display.scale;
    final w = ((model.rect?.width ?? 0) / scale).round();
    final h = ((model.rect?.height ?? 0) / scale).round();
    final custom = stateGlobal.getLastResolutionGroupValue(id, index) ==
        _kCustomResolutionValue;
    final entries = <_MacItem>[];
    void setSize(int width, int height, {bool custom = false}) {
      if (!_available ||
          !model.keyboard ||
          index != pi.currentDisplay ||
          displayId != pi.tryGetDisplayIfNotAllDisplay()?.macDisplayId ||
          width < 1 ||
          height < 1 ||
          (width == w && height == h)) {
        return;
      }
      stateGlobal.setLastResolutionGroupValue(
        id,
        index,
        custom ? _kCustomResolutionValue : '${width}x$height',
      );
      model.rememberMacDisplay(index, width: width, height: height);
      model.beginMacResize(index, width, height);
      bind.sessionChangeResolution(
        sessionId: ffi.sessionId,
        display: index,
        width: width,
        height: height,
      );
    }

    bool supports(int width, int height) =>
        pi.resolutions.any((r) => r.width == width && r.height == height);
    if (model.isOriginalResolutionSet &&
        !model.isOriginalResolution &&
        supports(display.originalWidth, display.originalHeight)) {
      entries.add(
        m.item(
          '${translate("resolution_original_tip")} ${display.originalWidth} × ${display.originalHeight}',
          () => setSize(display.originalWidth, display.originalHeight),
        ),
      );
    }
    final local = platformFFI.macFullscreenSize();
    if (local != null) {
      final lw = local.width.round(), lh = local.height.round();
      if ((w != lw || h != lh) &&
          (model.isVirtualDisplayResolution || supports(lw, lh))) {
        entries.add(
          m.item(
            '${translate("resolution_fit_local_tip")} $lw × $lh',
            () => setSize(lw, lh),
          ),
        );
      }
    }
    if (model.isVirtualDisplayResolution) {
      entries.add({
        ...m.item(
          translate('resolution_custom_tip'),
          null,
          checked: custom,
          change: (v) {
            if (v is List && v.length == 2) setSize(v[0], v[1], custom: true);
          },
        ),
        'editSize': [w, h, translate('OK'), translate('Cancel')],
      });
    }
    if (entries.isNotEmpty && pi.resolutions.isNotEmpty) entries.add({});
    for (final r in pi.resolutions) {
      entries.add(
        m.item(
          '${r.width} × ${r.height}',
          () => setSize(r.width, r.height),
          checked: !custom && w == r.width && h == r.height,
        ),
      );
    }
    return entries;
  }

  List<_MacItem> _virtualDisplays(_MacMenu m) {
    final locked = PrivacyModeState.find(id).isNotEmpty;
    void change(int i, bool on) {
      if (showVirtualDisplayMenu(ffi) &&
          PrivacyModeState.find(id).value.isEmpty) {
        bind.sessionToggleVirtualDisplay(
          sessionId: ffi.sessionId,
          index: i,
          on: on,
        );
      }
    }

    final items = <_MacItem>[];
    if (pi.isRustDeskIdd) {
      for (var i = 1; i <= kMaxVirtualDisplayCount; i++) {
        final active = pi.RustDeskVirtualDisplays.contains(i);
        items.add(
          m.item(
            '${translate("Virtual display")} $i',
            locked ? null : () => change(i, !active),
            checked: active,
          ),
        );
      }
    } else {
      final count = pi.amyuniVirtualDisplayCount;
      items.addAll([
        m.item(
          '−   ${translate("Virtual display")} ($count)',
          locked || count == 0 ? null : () => change(0, false),
        ),
        m.item(
          '+   ${translate("Virtual display")}',
          locked || count >= 4 ? null : () => change(0, true),
        ),
      ]);
    }
    return [
      ...items,
      {},
      m.item(
        translate('Plug out all'),
        locked || (pi.isAmyuniIdd && pi.amyuniVirtualDisplayCount == 0)
            ? null
            : () => change(kAllVirtualDisplay, false),
      ),
    ];
  }
}
