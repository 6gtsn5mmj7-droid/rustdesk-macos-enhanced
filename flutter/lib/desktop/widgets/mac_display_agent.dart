import 'dart:io';

import 'package:flutter/material.dart';

// Use only the control utility and installer packaged inside this application.
// The installed per-user job owns its settings, displays and recovery records.
Future<String> _manage(String action) async {
  final contents = File(Platform.resolvedExecutable).parent.parent;
  final helper = '${contents.path}/Helpers/rustdesk-display-agent';
  if (!await File(helper).exists()) return 'unsupported';
  if (action == 'install') {
    final installer =
        '${contents.path}/Resources/Install BetterDisplay Agent.command';
    final result = await Process.run(installer, const []);
    if (result.exitCode != 0) return 'installFailed';
    action = 'status';
  }
  final result = await Process.run(helper, ['--$action']);
  if (result.exitCode != 0) return action == 'start' ? 'startFailed' : 'busy';
  return (result.stdout as String).trim();
}

class MacDisplayAgentSettings extends StatefulWidget {
  const MacDisplayAgentSettings({super.key});

  @override
  State<MacDisplayAgentSettings> createState() =>
      _MacDisplayAgentSettingsState();
}

class _MacDisplayAgentSettingsState extends State<MacDisplayAgentSettings>
    with WidgetsBindingObserver {
  String status = '';
  bool working = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    refresh('status');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) refresh('status');
  }

  Future<void> refresh(String action) async {
    if (working) return;
    setState(() => working = true);
    String value;
    try {
      value = await _manage(action).timeout(const Duration(seconds: 30));
    } catch (error) {
      debugPrint('Display agent $action failed: $error');
      value = 'error';
    }
    if (!mounted) return;
    setState(() {
      status = value;
      working = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return MacDisplayAgentControls(
      status: status,
      onAction: working ? null : refresh,
    );
  }
}

class MacDisplayAgentControls extends StatelessWidget {
  final String status;
  final ValueChanged<String>? onAction;

  const MacDisplayAgentControls({
    super.key,
    required this.status,
    required this.onAction,
  });

  static const messages = {
    '': '正在检查显示助手…',
    'missing': '仅被控 Mac 需要安装。助手随 RustDesk 后台服务启停。默认允许有控制权限的主控申请虚拟屏并断开所有物理屏，可在助手菜单中关闭。',
    'upgrade': '更新显示助手以使用原生断屏和恢复。保留已有配对和开关，只有预设虚拟屏需要 BetterDisplay。',
    'waiting': '已安装，正在等待后台服务。请将 RustDesk 放入“应用程序”，在首页安装并启动后台服务。仅打开窗口不会启动助手。',
    'running': '正在运行。退出助手会保留远控服务，下次启动服务时助手会自动运行。',
    'disabled': '正在运行，显示联动已关闭。可在菜单栏的显示助手中开启。',
    'active': '远控正在使用虚拟屏。断开连接并恢复原屏后即可退出助手。',
    'recovering': '正在恢复原屏。请保持显示器连接，等待恢复完成后再退出。',
    'stopped': '已退出。可手动启动，或等下次启动 RustDesk 后台服务时自动运行。',
    'invalid': '无法读取配置，联动已暂停。打开配对设置可定位原文件。',
    'busy': '显示助手暂时没有响应，可能正在切换屏幕。请稍后刷新。',
    'repair': '找不到助手程序或启动项已损坏。可重新安装，配对和开关会保留。',
    'startFailed': '启动失败。请检查 macOS 的登录项与后台项目，或重新安装助手。',
    'installFailed': '安装未完成。请等待远控和屏幕恢复结束，检查后台项目后重试。',
    'unsupported': '应用包中未找到显示助手，请使用完整的 macOS 增强版。',
  };

  @override
  Widget build(BuildContext context) {
    final installed = const {
      'running',
      'disabled',
      'active',
      'recovering',
      'invalid',
    }.contains(status);
    final canQuit = installed && status != 'active' && status != 'recovering';
    VoidCallback? run(String action) =>
        onAction == null ? null : () => onAction!(action);
    return Padding(
      padding: const EdgeInsets.only(left: 15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(messages[status] ?? '无法确认助手状态，请稍后刷新。'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (status == 'missing' ||
                  status == 'upgrade' ||
                  status == 'repair' ||
                  status == 'startFailed' ||
                  status == 'installFailed')
                ElevatedButton(
                  onPressed: run('install'),
                  child: Text(
                    status == 'upgrade'
                        ? '更新显示助手'
                        : status == 'missing'
                        ? '安装显示助手'
                        : '重新安装',
                  ),
                ),
              if (status == 'stopped')
                ElevatedButton(
                  onPressed: run('start'),
                  child: const Text('启动显示助手'),
                ),
              if (installed) ...[
                ElevatedButton(
                  onPressed: run('settings'),
                  child: const Text('预设虚拟屏配对…'),
                ),
                OutlinedButton(
                  onPressed: canQuit ? run('quit') : null,
                  child: const Text('退出显示助手'),
                ),
              ],
              if (onAction == null)
                const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                IconButton(
                  onPressed: run('status'),
                  tooltip: '刷新助手状态',
                  icon: const Icon(Icons.refresh, size: 20),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
