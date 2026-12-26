import '../../core/presentation/section_icon.dart';
import '../../core/presentation/visible_page_refresh.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../integrations/qq_private/qq_private_config.dart';
import '../../core/storage/secure_config.dart';
import 'qq_groups_page.dart';
import 'qq_failures_page.dart';
import '../../core/database/app_database.dart';
import '../../integrations/qq_private/qq_options.dart';

class QqPrivateSettingsPage extends StatefulWidget {
  const QqPrivateSettingsPage({super.key});
  @override
  State<QqPrivateSettingsPage> createState() => _QqPrivateSettingsPageState();
}

class _QqPrivateSettingsPageState extends State<QqPrivateSettingsPage>
    with WidgetsBindingObserver, VisiblePageRefresh<QqPrivateSettingsPage> {
  static const _channel = MethodChannel('ai_companion/qq_private_control');
  final _appId = TextEditingController();
  final _secret = TextEditingController();
  QqPrivateConfig _config = const QqPrivateConfig();
  Map<Object?, Object?> _state = const {};
  bool _loading = true, _busy = false, _hideSecret = true;
  String _notice = '';
  String _replyChannel = 'first';
  int _stateRequest = 0;

  @override
  Duration get refreshInterval => const Duration(seconds: 2);

  @override
  Future<void> refreshVisiblePage() async {
    if (_busy) return;
    if (!_loading) return _refresh();
    final current = captureVisibleVisit();
    try {
      final config = await QqPrivateConfig.read();
      final provider = await SecureConfig.instance.readChatProvider();
      if (!current()) return;
      _replyChannel = config.replyChannel.isEmpty ? (provider.isGeminiRelay ? 'second' : 'first') : config.replyChannel;
      _config = config; _appId.text = config.appId; _secret.text = config.secret;
      await _refresh();
    } catch (_) { if (current()) setState(() => _notice = '配置读取失败，请退出后重试。');
    } finally { if (current()) setState(() => _loading = false); }
  }

  Future<void> _refresh() async {
    final current = captureVisibleVisit();
    if (!current()) return;
    final request = ++_stateRequest;
    try {
      final state = await _channel.invokeMapMethod<Object?, Object?>('snapshot');
      if (state == null || state['autoReconnect'] is! bool) {
        throw const FormatException('QQ connection preference unavailable');
      }
      if (!current() || request != _stateRequest) return;
      final config = await QqPrivateConfig.read();
      if (current() && request == _stateRequest) setState(() { _state = state; _config = config;
        if (config.replyChannel.isNotEmpty) _replyChannel = config.replyChannel; });
    } catch (_) { if (current() && request == _stateRequest) setState(() => _notice = '暂时无法读取后台连接状态，保留上次显示。'); }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    ++_stateRequest; // Invalidate polling that started before this user action.
    setState(() { _busy = true; _notice = ''; });
    try { await action(); await _refresh();
    } catch (_) { if (mounted) setState(() => _notice = '操作失败，请检查配置或稍后重试。');
    } finally { if (mounted) setState(() => _busy = false); }
  }

  Future<void> _stop({bool preservePreference=false,String reason='explicit_stop'}) async {await AppDatabase.instance.setSetting('qq_master_enabled_v2','0');await _channel.invokeMethod<void>('stop', {'preservePreference':preservePreference,'reason':reason});}

  Future<void> _start() => _run(() async { await _saveAndStart(); });

  Future<bool> _saveAndStart({bool? autoReconnect}) async {
    final id = _appId.text.trim(), secret = _secret.text.trim();
    if (!RegExp(r'^\d{3,32}$').hasMatch(id) || secret.isEmpty || secret.length > 4096) {
      setState(() => _notice = '请填写机器人 AppID 和 AppSecret。'); return false;
    }
    // Ordinary save/start leaves the native preference untouched, even if a
    // snapshot is unavailable. Only an explicit checkbox action writes it.
    await _stop(preservePreference:true);
    var config = await QqPrivateConfig.read();
    if (config.appId != id || config.secret != secret || config.namespace.isEmpty) {
      config = QqPrivateConfig(appId: id, secret: secret, namespace: QqPrivateConfig.randomId(), replyChannel: _replyChannel);
    }
    if (config.owner.isEmpty) {
      config = QqPrivateConfig(appId: id, secret: secret, namespace: config.namespace,
        pairCode: QqPrivateConfig.randomId(8),
        pairUntil: DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch, replyChannel: _replyChannel);
    }
    await config.withReplyChannel(_replyChannel).save();
    await (await QqOptions.read()).save();
    if(autoReconnect!=null) await _channel.invokeMethod<void>('setAutoReconnect',{'enabled':autoReconnect});
    await _channel.invokeMethod<void>('start');
    return true;
  }

  Future<void> _setAutoReconnect(bool value) => _run(() async {
    if(value && _state['enabled']!=true) {await _saveAndStart(autoReconnect:true);return;}
    await _channel.invokeMethod<void>('setAutoReconnect',{'enabled':value});
  });

  Future<void> _unbind() async {
    final accepted = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: const Text('重新绑定 QQ？'),
      content: const Text('连接将关闭。再次启动后需要新的绑定码，旧 QQ 短期会话不会带给新绑定用户。App 的记忆和聊天不受此操作影响。'),
      actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('重新绑定'))]));
    if (accepted != true || !mounted) return;
    await _run(() async {
      await _stop(reason:'unbind');
      final current = await QqPrivateConfig.read();
      await QqPrivateConfig(appId: current.appId, secret: current.secret,
        namespace: QqPrivateConfig.randomId(), replyChannel: _replyChannel).save();
    });
  }

  static const _labels = {
    'stopped': '已关闭', 'starting': '正在启动', 'connecting': '连接中', 'online': '已连接',
    'resume_checkpoint_unavailable':'暂时无法保存 QQ 会话续接位置',
    'reconnecting': '断线重连中', 'permission_error': '机器人权限不足，请检查腾讯平台配置',
    'recovering': '后台运行异常，正在自动恢复连接',
    'config_missing': '连接配置不完整，请填写后重新启动',
    'credentials_error': '机器人凭据或访问权限无效，请关闭连接后检查',
    'not_running': '后台服务未运行，请关闭连接后重新启动',
    'startup_failed': '启动失败，请检查配置后重新启动', 'idle': '等待消息', 'bound': '已完成绑定',
    'generating': '正在生成回复', 'reply_sent': 'QQ 已接收回复', 'reply_failed': '本轮未完成，详情见失败记录',
    'reply_retry_wait':'本轮暂未完成，有效期内会自动重试；过期可用新消息接续',
    'reply_recovery_wait':'正在等待回复恢复条件，稍后自动核对',
    'inbox_recovery_wait':'备份期间收到的消息暂未恢复，稍后自动核对',
    'send_uncertain': '投递结果不确定；请先在 QQ 确认，系统不会自动重发',
    'sent_archive_failed':'QQ已确认送达，本地记录未完整提交；不会重新发送',
    'sent_archive_pending':'QQ已确认送达，正在保存本地记录',
    'partially_sent':'部分消息已送达，后续未完成；不会重新发送已发内容',
    'generation_interrupted': '生成被中断；本轮不会自动重复请求',
    'context_invalidated': '存档、绑定或记忆已变化，本轮旧回复已停止；请重新发送',
    'using_third': '正在使用第三通道', 'using_first': '正在使用第一通道', 'using_second': '正在使用第二通道',
    'retrying_second': '正在重试第二通道', 'fallback_first': '第二通道失败，正在使用 DeepSeek 兜底',
    'message_expired': '消息超过处理时限，请重新发送', 'queue_full': '待处理消息较多，请稍后发送',
    'waiting_app_chat': '等 App 当前聊天完成后再处理', 'brain_paused': '本机未启用或正在迁移，已暂停',
    'group_discovered':'已发现群，请在群聊设置中开启', 'checking_group':'正在判断是否接话',
    'group_cooldown':'已看过本批消息，普通接话间隔内',
    'group_rate_limited':'已看过本批消息，达到群聊频率上限',
    'group_low_energy':'疲劳较高，本批暂时旁听',
    'watching':'已看过本批消息，继续旁听', 'resting':'正在休息，未收到有效的直接 @',
    'night_checking':'收到夜间 @，正在判断是否需要回应',
    'night_declined':'收到夜间 @，这次无需叫醒',
    'night_cooldown':'本群还在夜间回复的 30 分钟冷却内',
    'night_busy':'夜间回复正在处理，或消息状态已变化',
    'night_vision':'夜间被叫醒，正在查看关联图片',
    'night_replying':'夜间被叫醒，正在回复',
    'night_sent':'QQ 已接收夜间回复，本群进入 30 分钟冷却',
    'night_retry':'夜间回复未送达，等待重试',
    'night_failed':'夜间回复失败，未进入冷却',
    'night_uncertain':'夜间回复送达情况未知，不会自动重发',
    'address_rejected':'群聊称呼边界未通过，本批不发送', 'media_failed':'QQ图片发送失败',
    'illustrating':'正在生成 QQ 插画', 'illustration_failed':'QQ 插画未能生成，正在发送文字',
    'song_delivery_wait':'QQ 点歌投递等待检查', 'preparing_voice':'正在准备QQ语音', 'voice_failed':'语音未能准备，正在改用文字',
    'memory_failed':'QQ整理本轮失败，原文仍保留', 'archive_full':'QQ档案达到容量上限，请先导出或管理档案',
    'group_owner_bound':'已确认群内本人身份', 'binding_request_expired':'身份申请已过期或已使用',
    'legacy_history_failed':'旧版QQ短期记录未能导入，请保留原文件',
    'journal_error': 'QQ 本地投递记录异常，请关闭连接后重试',
  };

  @override
  void dispose() { _appId.dispose(); _secret.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final connected = _state['enabled'] == true;
    final paired = _config.owner.isNotEmpty;
    final codeValid = _config.pairCode.isNotEmpty && DateTime.now().millisecondsSinceEpoch < _config.pairUntil;
    return Scaffold(appBar: AppBar(title: const Text('QQ 接入')),
      body: _loading ? const Center(child: CircularProgressIndicator()) : ListView(
        padding: const EdgeInsets.all(16), children: [
          Row(children: [
            const SectionIcon(Icons.forum_outlined),
            const SizedBox(width: 12),
            Expanded(child: Text('QQ 陪伴连接', style: Theme.of(context).textTheme.titleLarge)),
          ]),
          const SizedBox(height: 8),
          const Text('本人私聊可读取已有记忆与近期App对话；QQ原文和整理笔记独立保存，App也可按需读取。支持图片观察及从App图库选择表情包。群聊需单独开启，仅使用本群与明确公开的资料，不改变主系统欲望或成长。'),
          OutlinedButton.icon(onPressed:()=>Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>const QqFailuresPage())),icon:const Icon(Icons.error_outline),label:const Text('最近20次错误')),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(initialValue: _replyChannel,
            key: ValueKey('qq-reply-$_replyChannel'),
            decoration: const InputDecoration(labelText: 'QQ 基础回复通道',
              helperText: '第三通道开启时优先第三通道，失败后使用这里的选择。', helperMaxLines: 2),
            items: const [DropdownMenuItem(value: 'first', child: Text('第一通道 · DeepSeek')),
              DropdownMenuItem(value: 'second', child: Text('第二通道 · 失败时 DeepSeek 兜底'))],
            onChanged: _busy ? null : (value) {
              if (value == null) return;
              unawaited(_run(() async {
                final current = await QqPrivateConfig.read();
                await current.withReplyChannel(value).save();
                if (mounted) setState(() => _replyChannel = value);
              }));
            }),
          const SizedBox(height: 8),
          const Text('只影响 QQ 回复，使用对应通道当前设置的模型与接口。第二通道失败会重试一次，再由第一通道兜底。'),
          const SizedBox(height: 12),
          Wrap(spacing:12,runSpacing:8,children:[
            OutlinedButton.icon(onPressed:()=>Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>const QqGroupsPage())),icon:const Icon(Icons.groups_outlined),label:const Text('群聊与公开资料')),
            OutlinedButton.icon(onPressed:()=>Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>const QqArchivesPage())),icon:const Icon(Icons.history),label:const Text('QQ档案')),
          ]),
          const SizedBox(height: 16),
          TextField(controller: _appId, enabled: !_busy && !connected,
            keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: '机器人 AppID')),
          const SizedBox(height: 12),
          TextField(controller: _secret, enabled: !_busy && !connected, obscureText: _hideSecret,
            autocorrect: false, enableSuggestions: false,
            decoration: InputDecoration(labelText: '机器人 AppSecret', suffixIcon: IconButton(
              onPressed: () => setState(() => _hideSecret = !_hideSecret),
              icon: Icon(_hideSecret ? Icons.visibility_off : Icons.visibility)))),
          const SizedBox(height: 16),
          Wrap(spacing: 12, runSpacing: 8, children: [
            FilledButton(onPressed: _busy ? null : connected ? () => _run(_stop) : _start,
              child: Text(connected ? '关闭连接' : '保存并启动')),
            OutlinedButton(onPressed: _busy ? null : _unbind, child: const Text('重新绑定')),
          ]),
          CheckboxListTile(contentPadding:EdgeInsets.zero,
            title:const Text('自动保持 QQ 连接'),
            subtitle:const Text('勾选后启动连接，并监测后台异常、自动重试。恢复本机存档后会按原设置续连；手动关闭连接会取消勾选；权限和凭据错误需先修正。'),
            value:_state['autoReconnect']==true,onChanged:_busy || _state['autoReconnect'] is! bool?null:(value)=>unawaited(_setAutoReconnect(value==true))),
          const SizedBox(height: 12),
          Text('连接：${_labels[_state['connection']] ?? '未连接'}'),
          Text('处理：${_labels[_state['task']] ?? '等待消息'}'),
          Text(paired ? '身份：已绑定你的私聊' : '身份：尚未绑定，当前不会读取私人记忆'),
          if (!paired && codeValid) ...[
            const SizedBox(height: 16),
            const Text('用你的 QQ 私聊机器人，发送下面这条命令完成绑定（十分钟有效）。不要把绑定码发到群里。'),
            SelectableText('/绑定 ${_config.pairCode}', style: const TextStyle(fontSize: 20)),
            TextButton.icon(onPressed: () => Clipboard.setData(ClipboardData(text: '/绑定 ${_config.pairCode}')),
              icon: const Icon(Icons.copy), label: const Text('复制绑定命令')),
          ],
          if (!paired && connected && !codeValid) const Text('绑定码已过期，请关闭连接后重新启动。'),
          const SizedBox(height: 16),
          const Text('接入步骤：在 QQ 开放平台创建或绑定机器人，选择 WebSocket，并将自己的 QQ 加入允许使用范围；填入上方凭据后启动，再私聊发送绑定命令。'),
          const SizedBox(height: 12),
          const Text('连接独立于悬浮球，可正常使用手机和 QQ。请允许 App 后台运行。自动保持连接可恢复意外中断；系统强制停止、关机或禁止后台运行时，仍需重新打开 App。'),
          if (_notice.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_notice)),
        ]));
  }
}
