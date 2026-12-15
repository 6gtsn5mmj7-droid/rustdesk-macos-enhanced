import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/mac_display_plan.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';

bool legacyMacDisplayEnabled(String id) {
  final plan = MacDisplayPlan.decode(
      bind.mainGetPeerFlutterOptionSync(id: id, k: MacDisplayPlan.key));
  return plan == null
      ? bind.mainGetPeerFlutterOptionSync(id: id, k: 'better-display') != 'N'
      : plan.mode == MacScreenMode.preset;
}

Future<void> setLegacyMacDisplay(FFI ffi, bool on) async {
  final plan = MacDisplayPlan.decode(
      bind.mainGetPeerFlutterOptionSync(id: ffi.id, k: MacDisplayPlan.key));
  if (plan != null) {
    plan.mode = on ? MacScreenMode.preset : MacScreenMode.follow;
    await bind.sessionSetFlutterOption(
        sessionId: ffi.sessionId,
        k: MacDisplayPlan.key,
        v: plan.encode(const Size(1728, 1080)));
  }
  await bind.sessionSetFlutterOption(
      sessionId: ffi.sessionId, k: 'better-display', v: on ? 'Y' : 'N');
}

Future<void> showMacDisplaySettings(
  BuildContext context,
  String id, {
  FFI? ffi,
}) async {
  final saved = bind.mainGetPeerFlutterOptionSync(
    id: id,
    k: MacDisplayPlan.key,
  );
  final plan = MacDisplayPlan.decode(saved) ??
      MacDisplayPlan(
        mode: bind.mainGetPeerFlutterOptionSync(id: id, k: 'better-display') ==
                'N'
            ? MacScreenMode.follow
            : MacScreenMode.preset,
      );
  final screen = platformFFI.macFullscreenSize() ?? const Size(1728, 1080);
  if (!context.mounted || ffi?.closed == true) return;
  final result = await showDialog<String>(
    context: context,
    builder: (_) => MacDisplayDialog(
      plan: plan,
      screen: screen,
      canvas: ffi?.inputModel.imageWidgetSize,
      session: ffi?.ffiModel.macDisplays,
      video: ffi?.imageModel,
      display: ffi?.ffiModel.pi.currentDisplay,
      supportsVideo: ffi == null ||
          ffi.ffiModel.pi.platformAdditions['mac_hdr_video'] == true,
      supportsHDR: ffi == null ||
          ffi.ffiModel.pi.platformAdditions['mac_virtual_hdr_supported'] ==
              true,
    ),
  );
  if (result == null) return;
  if (ffi == null || ffi.closed) {
    bind.mainSetPeerFlutterOptionSync(id: id, k: MacDisplayPlan.key, v: result);
    return;
  }
  await bind.sessionSetFlutterOption(
    sessionId: ffi.sessionId,
    k: MacDisplayPlan.key,
    v: result,
  );
  if (!ffi.closed) {
    ffi.ffiModel.macDisplays.save(
      result,
      macDisplayArea(
          screen, plan.followWindow ? ffi.inputModel.imageWidgetSize : null),
    );
  }
}

class MacDisplayDialog extends StatefulWidget {
  final MacDisplayPlan plan;
  final Size screen;
  final Size? canvas;
  final MacDisplaySession? session;
  final bool supportsHDR;
  final bool supportsVideo;
  final ImageModel? video;
  final int? display;

  const MacDisplayDialog({
    super.key,
    required this.plan,
    required this.screen,
    this.canvas,
    this.session,
    this.supportsHDR = true,
    this.supportsVideo = true,
    this.video,
    this.display,
  });

  @override
  State<MacDisplayDialog> createState() => _MacDisplayDialogState();
}

class _MacDisplayDialogState extends State<MacDisplayDialog> {
  int index = 0;
  MacDisplayPlan get plan => widget.plan;
  MacScreenChoice get choice => plan.screens[index];
  Size get area =>
      macDisplayArea(widget.screen, plan.followWindow ? widget.canvas : null);
  ColorScheme get colors => Theme.of(context).colorScheme;
  TextStyle get hint => Theme.of(context).textTheme.bodySmall!.copyWith(
        fontSize: 12,
        height: 1.45,
        color: colors.onSurface.withAlpha(162),
      );
  TextStyle get label => Theme.of(context).textTheme.bodyMedium!.copyWith(
        fontSize: 14,
        fontWeight: FontWeight.w500,
        color: colors.primary,
      );

  static const modes = {
    MacScreenMode.follow: ['遵循被控端设置', '由远端显示助手按这台主控的自动切屏设置决定。'],
    MacScreenMode.physical: ['物理显示器', '优先使用在线的物理主屏，不改变屏幕连接。显示助手 15 起无需配对。'],
    MacScreenMode.preset: ['预设虚拟显示器', '使用远端为此主控配对的 BetterDisplay 虚拟屏，保留当前分辨率。'],
    MacScreenMode.dynamic: ['动态虚拟显示器', '按下面的设置创建临时桌面。Agent.14 起无需预先配对。'],
  };

  Widget row(String label, Widget value, {IconData? icon}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 18, color: colors.primary),
              const SizedBox(width: 9),
            ],
            Expanded(child: Text(label)),
            value,
          ],
        ),
      );

  Widget toggle(String label, bool value, ValueChanged<bool>? change) => row(
        label,
        Switch.adaptive(
          value: value,
          activeTrackColor: colors.primary,
          onChanged: change,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      );

  Widget dropdown<T>(T value, Map<T, String> values, ValueChanged<T> change) =>
      DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: value,
          isDense: true,
          borderRadius: BorderRadius.circular(10),
          style: label,
          items: values.entries
              .map(
                (e) => DropdownMenuItem<T>(value: e.key, child: Text(e.value)),
              )
              .toList(),
          onChanged: (v) {
            if (v != null) change(v);
          },
        ),
      );

  Future<void> customSize() async {
    final size = choice.size ?? choice.logical(area);
    final value = await showDialog<Size>(
      context: context,
      builder: (_) => _CustomSizeDialog(size: size),
    );
    if (mounted && value != null) setState(() => choice.size = value);
  }

  Widget sizePicker() {
    final value = choice.size;
    final entries = <Size>[Size.zero, ...macLandscapeSizes];
    if (value != null && !entries.contains(value)) entries.add(value);
    return DropdownButtonHideUnderline(
      child: DropdownButton<Size>(
        value: value ?? Size.zero,
        borderRadius: BorderRadius.circular(10),
        menuMaxHeight: 420,
        menuWidth: 260,
        itemHeight: null,
        isDense: true,
        style: label,
        selectedItemBuilder: (_) => [
          for (final s in entries)
            Text(s == Size.zero ? '跟随本机' : macSizeText(s)),
          const Text('自定尺寸…'),
        ],
        items: [
          for (final s in entries)
            DropdownMenuItem(
              value: s,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(s == Size.zero ? '跟随本机' : macSizeText(s)),
                  Text(
                    s == Size.zero
                        ? '按本机可用区域计算'
                        : '${s.aspectRatio == 1.6 ? '16∶10' : s.aspectRatio == 16 / 9 ? '16∶9' : '自定'} · ${macSizeText(MacScreenChoice(size: s, scale: choice.scale, retina: choice.retina).pixels(area))} 像素',
                    style: hint,
                  ),
                ],
              ),
            ),
          const DropdownMenuItem(value: Size(-1, -1), child: Text('自定尺寸…')),
        ],
        onChanged: (v) {
          if (v == null) return;
          if (v.width < 0) {
            customSize();
            return;
          }
          setState(() {
            choice.size = v == Size.zero ? null : v;
            if (choice.retina && v.width >= 2560) choice.hz = 30;
          });
        },
      ),
    );
  }

  List<Widget> videoOptions() {
    final model = widget.video;
    final display = widget.display;
    final active = widget.session;
    final supported = widget.supportsHDR && active?.hdrUnavailable != true;
    return [
      const Divider(height: 22),
      toggle(
        'HDR 视频传输',
        plan.hdrVideo,
        widget.supportsVideo || plan.hdrVideo
            ? (v) => setState(() => plan.hdrVideo = v)
            : null,
      ),
      if (model != null && display != null)
        ListenableBuilder(
          listenable: model,
          builder: (_, __) {
            final active = model.macHDR(display) != null;
            return Text(
              display < 0
                  ? '单独选择一块屏幕可查看传输状态。'
                  : active
                      ? '当前视频 · HDR · 10 位 HEVC · BT.2020 / PQ'
                      : '当前视频 · SDR',
              style: hint.copyWith(color: active ? colors.primary : null),
            );
          },
        ),
      if (plan.dynamicMode) ...[
        toggle(
          '虚拟屏 HDR（实验性）',
          plan.hdr,
          supported || plan.hdr ? (v) => setState(() => plan.hdr = v) : null,
        ),
        if (active != null && active.active)
          Text(active.hdrActive ? '当前虚拟屏已启用 HDR' : '当前虚拟屏使用 SDR',
              style: hint.copyWith(
                  color: active.hdrActive ? colors.primary : null)),
      ],
      Text(videoHint(supported), style: hint),
    ];
  }

  String videoHint(bool virtualHDR) {
    if (!widget.supportsVideo) {
      return '远端不支持 HDR 视频传输，需将两端升级到 Enhanced.11 或更新版本。';
    }
    if (plan.dynamicMode) {
      if (!virtualHDR) return '当前连接不支持虚拟屏 HDR，请升级远端显示助手后重连。';
      if (plan.hdrVideo && !plan.hdr) return '请同时开启虚拟屏 HDR，否则动态屏仍传输 SDR 画面。';
      if (!plan.hdrVideo && plan.hdr) return '仅开启远端虚拟屏的 HDR，视频仍按 SDR 传输。';
    }
    return '两端需 Apple 芯片、macOS 15 及以上和 Enhanced.11。开启硬件编解码，编码选自动或 H.265。录屏时使用 SDR。';
  }

  List<Widget> dynamicOptions() {
    final count = plan.screens.length;
    final logical = choice.logical(area), pixels = choice.pixels(area);
    return [
      const Divider(height: 22),
      row(
        '显示器数量',
        dropdown(count, {1: '1 块', 2: '2 块', 3: '3 块'}, (n) {
          setState(() {
            while (plan.screens.length < n) {
              plan.screens.add(MacScreenChoice());
            }
            plan.screens.length = n;
            if (index >= n) index = n - 1;
          });
        }),
        icon: Icons.dashboard_outlined,
      ),
      if (count > 1) ...[
        row(
          '排列',
          dropdown(
              plan.vertical,
              {
                false: '从左到右',
                true: '从上到下',
              },
              (v) => setState(() => plan.vertical = v)),
          icon: Icons.view_week_outlined,
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (var i = 0; i < count; i++)
              ChoiceChip(
                label: Text(i == 0 ? '虚拟主屏 1' : '虚拟屏 ${i + 1}'),
                selectedColor: colors.primary.withAlpha(48),
                showCheckmark: false,
                selected: index == i,
                onSelected: (_) => setState(() => index = i),
              ),
          ],
        ),
      ],
      const SizedBox(height: 9),
      DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: colors.onSurface.withAlpha(38)),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(15, 9, 14, 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              row('尺寸', sizePicker(), icon: Icons.aspect_ratio),
              const SizedBox(height: 6),
              row(
                '界面缩放',
                InkWell(
                  onTap: () => setState(() => choice.scale = 100),
                  child: Text(
                    choice.scale == 100 ? '100%（默认）' : '${choice.scale}% · 还原',
                    style: TextStyle(color: colors.primary),
                  ),
                ),
                icon: Icons.zoom_in,
              ),
              Row(
                children: [
                  Text('大', style: hint),
                  Expanded(
                    child: Slider(
                      min: 75,
                      max: 150,
                      divisions: 15,
                      value: choice.scale.toDouble(),
                      semanticFormatterCallback: (value) => '${value.round()}%',
                      onChanged: (value) =>
                          setState(() => choice.scale = value.round()),
                    ),
                  ),
                  Text('小', style: hint),
                ],
              ),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.primary.withAlpha(18),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  spacing: 10,
                  runSpacing: 4,
                  children: [
                    Text(
                      '逻辑  ${macSizeText(logical)}',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    Text('像素  ${macSizeText(pixels)}'),
                  ],
                ),
              ),
              toggle(
                'Retina 高清显示',
                choice.retina,
                (v) => setState(() => choice.retina = v),
              ),
              row(
                '刷新率',
                dropdown(
                    choice.hz,
                    {
                      30: '30 Hz',
                      60: '60 Hz',
                    },
                    (v) => setState(() => choice.hz = v)),
              ),
              if (pixels.width > 4096 || pixels.height > 2304)
                Text('高分辨率建议使用 30 Hz。视频帧率另由编码和网络决定。', style: hint),
            ],
          ),
        ),
      ),
      const SizedBox(height: 6),
      if (plan.usesLocal)
        Text('跟随本机按全屏可用区域计算，不扣除程序坞。开启窗口跟随后，连接时会按实际画面调整。', style: hint),
      if (plan.usesLocal)
        toggle(
          '跟随远程窗口尺寸',
          plan.followWindow,
          (v) => setState(() => plan.followWindow = v),
        ),
      toggle(
        '请求断开所有物理屏',
        plan.disconnect,
        (v) => setState(() => plan.disconnect = v),
      ),
      Text('虚拟屏就绪后断开远端所有在线物理屏。需要远端助手允许及 BetterDisplay 支持。', style: hint),
      if (count > 1) Text('多屏同时采集时，旧客户端接入可能将画质降至 1×。', style: hint),
      if (!plan.withinBudget(area))
        Text(
          '总像素超过 3200 万，请减小尺寸、减少屏幕或关闭部分 Retina。',
          style: TextStyle(color: colors.error),
        ),
    ];
  }

  String get footer {
    final session = widget.session;
    if (session == null) {
      return plan.dynamicMode && plan.hdr
          ? '下次连接时生效。虚拟屏 HDR 需要远端显示助手 Agent.14 或更新版本。'
          : '下次连接时生效，动态屏需要远端 Enhanced.8 和显示助手 Agent.12。';
    }
    if (session.canApply(plan)) {
      return widget.supportsHDR && !session.hdrUnavailable
          ? '本次会话可调整尺寸、缩放、Retina、HDR、刷新率和排列。'
          : '本次会话可调整尺寸、缩放、Retina、刷新率和排列。';
    }
    return '视频传输设置可立即应用，屏幕方案下次连接时生效。';
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final active = session != null && session.active;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, maxHeight: 810),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 18, 22, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.desktop_mac_outlined, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '远程显示器',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  if (active)
                    Text(
                      '${session.ids.length} 块动态屏 · 物理屏${session.disconnected ? '已断开' : '保留'}',
                      style: hint,
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      row(
                        '默认屏幕',
                        dropdown(
                          plan.mode,
                          modes.map((k, v) => MapEntry(k, v.first)),
                          (mode) => setState(() => plan.mode = mode),
                        ),
                        icon: Icons.monitor_outlined,
                      ),
                      const SizedBox(height: 6),
                      Text(modes[plan.mode]!.last, style: hint),
                      ...videoOptions(),
                      if (plan.dynamicMode) ...dynamicOptions(),
                    ],
                  ),
                ),
              ),
              const Divider(height: 22),
              Text(footer, style: hint),
              const SizedBox(height: 9),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: plan.withinBudget(area)
                        ? () => Navigator.pop(context, plan.encode(area))
                        : null,
                    child: Text(
                      session?.canApply(plan) == true ? '保存并应用' : '保存',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CustomSizeDialog extends StatefulWidget {
  final Size size;
  const _CustomSizeDialog({required this.size});
  @override
  State<_CustomSizeDialog> createState() => _CustomSizeDialogState();
}

class _CustomSizeDialogState extends State<_CustomSizeDialog> {
  late int w = widget.size.width.toInt(), h = widget.size.height.toInt();

  @override
  Widget build(BuildContext context) {
    final valid = w >= 640 &&
        w <= 3072 &&
        h >= 400 &&
        h <= 1920 &&
        w >= h &&
        w.isEven &&
        h.isEven;
    Widget field(String name, int initial, ValueChanged<int> change) =>
        Expanded(
          child: TextFormField(
            initialValue: initial.toString(),
            decoration: InputDecoration(labelText: name),
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(4),
            ],
            onChanged: (v) => setState(() => change(int.tryParse(v) ?? 0)),
          ),
        );
    return AlertDialog(
      title: const Text('自定横屏尺寸'),
      content: SizedBox(
        width: 310,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                field('宽', w, (v) => w = v),
                const SizedBox(width: 14),
                field('高', h, (v) => h = v),
              ],
            ),
            const SizedBox(height: 12),
            const Text('宽 640–3072，高 400–1920。请使用偶数，宽度不小于高度。'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: valid
              ? () => Navigator.pop(context, Size(w.toDouble(), h.toDouble()))
              : null,
          child: const Text('确定'),
        ),
      ],
    );
  }
}
