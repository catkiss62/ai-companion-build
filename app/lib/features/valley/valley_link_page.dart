import 'package:flutter/material.dart';

import '../../core/database/app_database.dart';
import '../../core/desire/autonomous_play.dart';
import '../../core/valley/valley_decision_grant.dart';
import '../../core/valley/valley_fishing.dart';
import '../../core/valley/valley_notebook.dart';
import '../../core/valley/valley_play.dart';
import '../../core/valley/valley_sharing.dart';
import '../../core/valley/valley_vision.dart';
import 'valley_notebook_page.dart';

enum _VisionAction { allow, status, revoke, allowReplay, revokeReplay }

class ValleyLinkPage extends StatefulWidget {
  const ValleyLinkPage({super.key, this.link, this.play, this.sharing, this.decision, this.notebook, this.vision});
  final ValleyVision? vision;
  final ValleyDecisionGrant? decision;
  final ValleyNotebook? notebook;
  final ValleyFishingLink? link;
  final ValleyPlay? play;
  final ValleySharing? sharing;

  @override
  State<ValleyLinkPage> createState() => _ValleyLinkPageState();
}

class _ValleyLinkPageState extends State<ValleyLinkPage> with WidgetsBindingObserver {
  late final _link = widget.link ?? ValleyFishingLink.local(AppDatabase.instance);
  late final _vision = widget.vision ??
      (widget.link == null ? ValleyVision(AppDatabase.instance, link: _link) : null);
  bool? _visionGranted;
  bool? _replayGranted;
  String? _visionNotice;
  late final _notebook = widget.notebook ??
      (widget.link == null ? ValleyNotebook(AppDatabase.instance, link: _link) : null);
  late final _decision = widget.decision ?? (widget.link == null ? ValleyDecisionGrant(_link) : null);
  bool _deciding = false;
  bool? _npcEnabled = false;
  String? _npcNotice;
  String? _decisionNotice;
  late final _play = widget.play ?? (widget.link==null ? ValleyPlay(AppDatabase.instance) : null);
  late final _sharing = widget.sharing ??
      (widget.link == null ? ValleySharing(AppDatabase.instance) : null);
  ValleyShareMode _shareMode = ValleyShareMode.off;
  bool? _pictureConsent = false;
  String? _shareNotice;
  ValleyPlayState? _progress;
  bool _armed = false;
  String? _playNotice;
  String? _identity;
  FishingSnapshot? _snapshot;
  ValleyFactsSnapshot? _facts;
  String? _notice;
  bool _busy = true;
  bool _confirming = false;
  int _foreground = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadBinding();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden && state != AppLifecycleState.paused) return;
    // Access may change while the user is in the game. Don't refresh automatically.
    setState(() {
      _foreground++;
      _progress = null;
      _playNotice = null;
      _shareNotice = null;
      _decisionNotice = null;
      _npcNotice = null;
      _visionNotice = null;
      _snapshot = null;
      _facts = null;
      _notice = null;
    });
  }

  Future<void> _loadBinding() async {
    try {
      _identity = await _link.binding();
      _armed = await _play?.enabled() ?? false;
      _shareMode = await _sharing?.mode() ?? ValleyShareMode.off;
      _deciding = _identity != null && await _decision?.token() != null;
    } catch (_) {
      _notice = '无法读取本机绑定，请稍后重试。';
    }
    await _readLocalNpc();
    await _readLocalVision();
    await _readPictureConsent();
    if (mounted) setState(() => _busy = false);
  }

  Future<bool> _confirm(String label, int day) async {
    if (!mounted) return false;
    final epoch = _foreground;
    // Keep the read locked, but stop animating behind a consent dialog.
    setState(() => _confirming = true);
    try {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(_identity == null ? '绑定山谷居民？' : '更换绑定的居民？'),
          content: Text('确认绑定你在山谷中选定的存档和居民。\n'
              '游戏第 $day 天 · 授权编号 $label\n\n'
              '默认只能查最近一竿。如果你也在山谷授权生活记录，聊天问到时，小鲸鱼可将对应的游戏记录节选交给聊天模型。\n\n'
              '开启自动记忆整理后，主聊里的山谷话题可整理为本档笔记。授权居民决策后，第一通道可参考相关摘要，不带入整段主聊原文。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认绑定')),
          ],
        ),
      );
      if (!mounted || epoch != _foreground || accepted!=true) return false;
      if (_identity != null || _visionGranted == true) await _stopVision();
      if (_identity != null) {
        await _stopDecision();
        await _stopSharing();
      }
      if (_identity!=null && _play!=null) {
        final last=await _play.disable();
        _armed=false;
        _progress=null;
        if (last.busy) throw const FishingFailure('stopping');
      }
      return mounted;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _read({bool disconnect = false, String? topic}) async {
    if (_busy) return;
    final epoch = _foreground;
    bool active() => mounted && epoch == _foreground;
    Future<bool> current() async => active();
    setState(() {
      _busy = true;
      _snapshot = null;
      _facts = null;
      _notice = null;
    });
    try {
      if (disconnect) {
        await _stopVision();
        await _stopDecision();
        await _stopSharing();
        final last = await _play?.disable();
        _armed=false;
        _progress=null;
        if (last?.busy==true) {
          throw const FishingFailure('stopping');
        }
        await _link.disconnect();
        _identity = null;
        _notice = '已解除小鲸鱼端绑定。山谷里的存档和授权不受影响。';
      } else if (topic != null) {
        final result = await _link.inspectFacts(topic, currentTurn: current);
        if (active()) _facts = result;
      } else {
        final result = await _link.inspect(confirm: _confirm, currentTurn: current);
        if (active()) {
          _snapshot = result;
          _identity = result.identity;
        }
      }
    } on FishingFailure catch (e) {
      if (active() && e.code != 'cancelled') _notice = e.message;
    } catch (_) {
      _notice = '无法完成本次操作，请稍后重试。';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _stopVision() async {
    await _vision?.disable();
    await _forgetPictureConsent();
    _visionGranted = false;
    _replayGranted = false;
    _visionNotice = null;
  }

  Future<void> _manageVision(_VisionAction action) async {
    final vision = _vision;
    if (_busy || vision == null) return;
    final epoch = _foreground;
    final identity = _identity;
    bool here() => mounted && _foreground == epoch && _identity == identity;
    setState(() { _busy = true; _visionNotice = null; });
    try {
      if (action == _VisionAction.revokeReplay) {
        await vision.disableReplay();
        await _forgetPictureConsent();
        if (here()) _visionNotice = '已关闭本机回看。要清除山谷暂存的帧，请在山谷关闭保留经历回放。';
        return;
      }
      if (action == _VisionAction.revoke) {
        // Never require a response from the other app to revoke local consent.
        await _stopVision();
        return;
      }
      final binding = await _link.bindingEpoch();
      Future<bool> current() async => here() && identity != null && binding != null &&
          await _link.binding() == identity && await _link.bindingEpoch() == binding && here();
      if (!await current()) throw const FishingFailure('changed');
      if (action == _VisionAction.allowReplay) {
        final session = await vision.session(current);
        if (!mounted || !here()) return;
        setState(() => _confirming = true);
        final yes = await showDialog<bool>(context: context, builder: (dialog) => AlertDialog(
          title: const Text('允许回看这位居民的经历？'),
          scrollable: true,
          content: const Text('请先在山谷打开「保留经历回放」。山谷最多暂存 12 条，最长 72 小时。'
              '她可在你提问或自己游玩时查阅这份清单，按需选择一帧或多帧交给第一通道识别。'
              '每帧可能产生费用。识别摘要可供当前聊天或居民决策参考。不会自动发图。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog,false),child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialog,true),child: const Text('确认允许回看')),
          ],
        ));
        if (yes != true) return;
        if (!await current()) throw const FishingFailure('changed');
        await session.enableReplay();
        await _forgetPictureConsent();
        if (here()) _visionNotice = '已允许回看当前居民的经历。';
        return;
      }
      if (action == _VisionAction.status) {
        final session = await vision.session(current);
        final stage = await vision.lastStage();
        if (!await session.current() || !here()) throw const FishingFailure('changed');
        _visionNotice = stage == null ? '双方授权有效，暂无识图记录。' : '最近一次识图进度 · $stage';
        return;
      }
      // Access metadata only. This never transfers an image or invokes a model.
      final seen = await vision.access();
      if (seen.identity != identity || !await current()) throw const FishingFailure('changed');
      if (!mounted) return;
      setState(() => _confirming = true);
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          scrollable: true,
          title: const Text('允许小鲸鱼看这个存档的画面？'),
          content: Text('当前绑定 · ${seen.identity.substring(0, 8).toUpperCase()} · ${seen.gameTime}\n\n'
              '你问到时，或她在山谷游玩时，可按需查看保存点的俯视图、3D 风景和本人外观。她可以换个角度看，也可以再看细节。\n\n'
              '图片和关注点交给第一通道识别，可能多次消耗订阅额度或官方余额。使用订阅时，仅在确认额度用尽后，才可转到已配置的 DeepSeek 官方接口。识别摘要可供当前聊天模型或游戏决策参考。\n\n'
              '仅授权本机当前绑定。看图不会打开游戏界面或推进时间，也不会自动分享图片。关闭后，已发出的请求仍可能产生费用。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认授权识图')),
          ],
        ),
      );
      if (accepted != true) return;
      if (!await current()) throw const FishingFailure('changed');
      await vision.enable(seen, current);
      await _forgetPictureConsent();
      if (here()) _visionNotice = '已允许第一通道识别本档画面。';
    } catch (error) {
      if (here()) _visionNotice = action == _VisionAction.revoke
          ? '未能确认关闭，请重试。' : valleyVisionFailure(error);
    } finally {
      await _readLocalVision();
      if (mounted) setState(() { _busy = false; _confirming = false; });
    }
  }

  Future<void> _readLocalVision() async {
    try {
      _visionGranted = await _vision?.hasPermission();
    } catch (_) {
      _visionGranted = null;
    }
    try {
      _replayGranted = _visionGranted == true && await _vision?.hasReplayConsent() == true;
    } catch (_) {
      _replayGranted = null;
    }
  }

  Widget _visionPanel(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('山谷识图', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(switch (_visionGranted) {
          true => '本机有授权记录，取图前还要核对山谷的许可和当前存档。换档或重新授权后请再次确认。',
          false => '本机未授权。请先在山谷开启 AI 识图并授权保存点画面，再允许第一通道识别。',
          null => '暂时无法核对本机授权，可尝试关闭或重新授权。',
        }),
        if (_visionGranted == true) Text(switch (_replayGranted) {
          true => '本机已记录回看许可，使用前还要核对山谷授权。重新授权识图后需再次允许回看。',
          false => '本机尚未授权经历回看，已保存的当前画面可单独使用。',
          null => '暂时无法核对本机回看许可。',
        }),
        if (_visionNotice != null) Padding(
          padding: const EdgeInsets.only(top: 8), child: Text(_visionNotice!),
        ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 4, children: [
          if (_identity != null && _visionGranted == true)
            OutlinedButton(onPressed: _busy ? null : () => _manageVision(_VisionAction.status),
                child: const Text('核对识图状态')),
          if (_identity != null)
            OutlinedButton(onPressed: _busy ? null : () => _manageVision(_VisionAction.allow),
                child: Text(_visionGranted == false ? '允许山谷识图' : '重新授权识图')),
          if (_identity != null && _visionGranted == true)
            OutlinedButton(onPressed: _busy ? null : () => _manageVision(_VisionAction.allowReplay),
                child: Text(_replayGranted == true ? '重新授权回看' : '允许经历回看')),
          if (_visionGranted == true && _replayGranted != false)
            TextButton(onPressed: _busy ? null : () => _manageVision(_VisionAction.revokeReplay),
                child: const Text('关闭经历回看')),
          if (_visionGranted != false)
            TextButton(onPressed: _busy ? null : () => _manageVision(_VisionAction.revoke),
                child: const Text('关闭山谷识图')),
        ]),
      ]),
    ),
  );

  Future<void> _stopSharing() async {
    await _sharing?.disable();
    _shareMode = ValleyShareMode.off;
    await _readPictureConsent();
    _shareNotice = null;
  }

  Future<void> _stopDecision() async {
    await _decision?.disable();
    _deciding = false;
    _npcEnabled = false;
    _npcNotice = null;
    _decisionNotice = null;
  }

  Future<void> _toggleDecision() async {
    final grant = _decision;
    if (_busy || grant == null) return;
    final epoch = _foreground;
    final identity = _identity;
    bool here() => mounted && _foreground == epoch && identity != null && _identity == identity;
    setState(() { _busy = true; _decisionNotice = null; });
    try {
      if (_deciding) {
        await _stopDecision();
        return;
      }
      final binding = await _link.bindingEpoch();
      Future<bool> current() async => here() && binding != null && await _link.binding() == identity &&
          await _link.bindingEpoch() == binding && here();
      if (!await current()) throw const FishingFailure('changed');
      if (!mounted) return;
      setState(() => _confirming = true);
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: const Text('允许第一通道为这位居民做决定？'),
          content: const Text('手动推进和自主游玩时，山谷会把这位居民当前的游戏见闻、可用动作和执行结果交给小鲸鱼的第一通道。'
              '主 App 会带上小鲸鱼的简短身份和已采用的性格、相处方式，不携带主聊原文。'
              '可能多次调用模型，消耗订阅额度或官方余额。游戏内的操作由山谷执行。\n\n'
              '仅对本机当前绑定生效，不会开启自主游玩或分享。关闭后，已发出的请求仍可能产生费用。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认允许')),
          ],
        ),
      );
      if (accepted != true || !here()) return;
      await grant.enable(current);
      _deciding = true;
      await _readLocalNpc();
    } on FishingFailure catch (e) {
      if (here()) _decisionNotice = e.message;
    } catch (_) {
      if (here()) _decisionNotice = '未能更新游戏决策权限，请重试。';
    } finally {
      if (mounted) setState(() { _busy = false; _confirming = false; });
    }
  }

  Future<void> _readLocalNpc() async {
    try {
      _npcEnabled = _deciding && (await _decision?.npcEnabled() ?? false);
    } catch (_) {
      _npcEnabled = null;
    }
  }

  Future<void> _toggleNpc() async {
    final grant = _decision;
    final identity = _identity;
    if (_busy || grant == null || identity == null || !_deciding) return;
    final epoch = _foreground;
    bool here() => mounted && epoch == _foreground && _identity == identity;
    setState(() { _busy = true; _npcNotice = null; });
    try {
      if (_npcEnabled != false) {
        // Local withdrawal must not wait for the game or a provider.
        await grant.disableNpc();
        if (here()) _npcNotice = '已改用本地台词。已发出的请求仍可能计费。';
        return;
      }
      final token = await grant.token();
      Future<bool> current() async => here() && token != null &&
          await _link.binding() == identity && await grant.token() == token && here();
      if (!await current()) throw const FishingFailure('changed');
      if (!mounted) return;
      setState(() => _confirming = true);
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: const Text('允许镇民使用第一通道？'),
          content: const Text('仅在新版山谷里，这位居民和镇民正式交谈时，镇民可以用第一通道的低成本 Flash 模型回复。'
              '手动推进和自主游玩都适用。\n\n'
              '会发送镇民资料、镇内姓名、现场情况和两人的游戏交谈记录。不会带上小鲸鱼的人设、主聊、私人记忆或山谷记事本。\n\n'
              '每次相遇最多三轮正式交谈。生成回复和整理较早的交谈记录分开计量，三轮不等于三次请求。'
              '可能消耗订阅额度或官方余额。在主 App 关闭游戏决策或更换绑定后需要重新允许。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('允许镇民使用 Flash')),
          ],
        ),
      );
      if (accepted != true || !here()) return;
      if (!await current()) throw const FishingFailure('changed');
      await grant.enableNpc(current: current);
    } on FishingFailure catch (e) {
      if (here()) _npcNotice = e.message;
    } catch (_) {
      if (here()) _npcNotice = '未能确认镇民对话许可，请重新核对。';
    } finally {
      await _readLocalNpc();
      if (mounted) setState(() { _busy = false; _confirming = false; });
    }
  }

  Widget _decisionPanel(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('第一通道游戏决策', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(_deciding ? '本机已允许。山谷也需授权，主 App 无法接单时游戏会暂停。'
            : '本机未允许。新版山谷手动推进和自主游玩都需要这项权限，查询存档不需要。'),
        if (_decisionNotice != null) Text(_decisionNotice!),
        OutlinedButton(onPressed: _busy ? null : _toggleDecision,
            child: Text(_deciding ? '关闭游戏决策' : '允许游戏决策')),
        const Divider(),
        Text('镇民对话', style: Theme.of(context).textTheme.titleSmall),
        Text(switch (_npcEnabled) {
          true => '本机已允许。镇民可用 Flash 回复，交谈记录较长时可另行整理。两项分别计量，实际请求请查诊断报告。',
          false => '默认使用本地情境台词。允许游戏决策后，可单独为镇民开启 Flash 回复。每次相遇最多三轮正式交谈。',
          null => '暂时无法核对镇民对话许可，可以直接关闭。',
        }),
        if (_npcNotice != null) Text(_npcNotice!),
        if (_deciding)
          OutlinedButton(onPressed: _busy ? null : _toggleNpc,
              child: Text(_npcEnabled == false ? '允许镇民 AI 对话' : '关闭镇民 AI 对话')),
      ]),
    ),
  );

  Future<void> _toggleSharing() async {
    final sharing = _sharing;
    if (_busy || sharing == null) return;
    final epoch = _foreground;
    bool here() => mounted && epoch == _foreground;
    setState(() { _busy = true; _shareNotice = null; });
    try {
      if (_shareMode != ValleyShareMode.off) {
        await _stopSharing();
        return;
      }
      final identity = _identity;
      final binding = await _link.bindingEpoch();
      Future<bool> sameBinding() async => here() && identity != null && binding != null &&
          await _link.binding() == identity && await _link.bindingEpoch() == binding &&
          here() && _identity == identity;
      if (!await sameBinding()) throw const FishingFailure('changed');
      if (!mounted) return;
      var results = false;
      setState(() => _confirming = true);
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => StatefulBuilder(builder: (context, update) => AlertDialog(
          scrollable: true,
          title: const Text('允许主动分享山谷经历？'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('允许小鲸鱼在后台只读核对这位居民新保存的最近一竿，把新片段提供给私聊模型，由她决定要不要聊。不会启动游戏或开启自主游玩。'),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: results,
              onChanged: (value) => update(() => results = value == true),
              title: const Text('也允许分享日常结果'),
              subtitle: const Text('需在山谷授权生活记录。未授权时仅分享最近一竿。不会读取日记、聊天、日程或约定。'),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('允许分享')),
          ],
        )),
      );
      if (ok != true || !here()) return;
      setState(() => _confirming = false);
      if (!await sameBinding()) throw const FishingFailure('changed');
      _shareMode = await sharing.enable(includeResults: results, current: sameBinding);
      await _readPictureConsent();
      if (results && _shareMode == ValleyShareMode.fishing) {
        _shareNotice = '山谷未提供日常结果，当前只允许分享最近一竿。';
      }
    } on FishingFailure catch (e) {
      if (here()) _shareNotice = e.message;
    } catch (_) {
      if (here()) _shareNotice = '未能确认分享设置，请重新打开页面核对。';
    } finally {
      if (mounted) setState(() { _busy = false; _confirming = false; });
    }
  }

  // Read only the device switch here. Visiting settings should neither read
  // the replay catalogue nor wake a model, including when the game is offline.
  Future<void> _readPictureConsent() async {
    try {
      _pictureConsent = await _sharing?.hasPictureConsent() ?? false;
    } catch (_) {
      _pictureConsent = null;
    }
  }

  Future<void> _forgetPictureConsent() async {
    if (_pictureConsent == false) return;
    try {
      await _sharing?.disablePictures();
    } catch (_) {
      // The old permission no longer matches the vision or replay grant.
      // Leave the local removal action available if cleanup failed.
    }
    await _readPictureConsent();
    _shareNotice = null;
  }

  Future<void> _togglePictures() async {
    final sharing = _sharing;
    if (_busy || sharing == null) return;
    final epoch = _foreground;
    final identity = _identity;
    bool here() => mounted && epoch == _foreground && identity == _identity;
    setState(() { _busy = true; _shareNotice = null; });
    try {
      if (_pictureConsent != false) {
        await sharing.disablePictures();
        if (here()) _shareNotice = '已关闭主动配图。已发到聊天里的图片会保留。';
        return;
      }
      if (_shareMode != ValleyShareMode.results || identity == null) return;
      final binding = await _link.bindingEpoch();
      Future<bool> sameBinding() async => here() && binding != null &&
          await _link.binding() == identity && await _link.bindingEpoch() == binding && here();
      if (!await sameBinding()) throw const FishingFailure('changed');
      if (!mounted) return;
      setState(() => _confirming = true);
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          scrollable: true,
          title: const Text('允许小鲸鱼分享时配图？'),
          content: const Text('只对当前绑定的居民生效。她可以为 24 小时内的新经历选一张对应的回放重绘图，发到你们的私聊。她也可以只发文字，或不分享。\n\n'
              '第一通道按需选图和识图，可能产生费用。聊天模型可以参考识别摘要。\n\n'
              '发出的图片会作为聊天附件保存，按聊天附件的备份规则处理。关闭配图或清除山谷回放不会删除已发图片。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认允许配图')),
          ],
        ),
      );
      if (accepted != true || !here()) return;
      setState(() => _confirming = false);
      if (!await sameBinding()) throw const FishingFailure('changed');
      await sharing.enablePictures(current: sameBinding);
      if (here()) _shareNotice = '已允许小鲸鱼为本档新经历主动配图。';
    } catch (error) {
      if (here()) _shareNotice = _pictureConsent != false
          ? '未能确认关闭，请重试。' : valleyVisionFailure(error);
    } finally {
      await _readPictureConsent();
      if (mounted) setState(() { _busy = false; _confirming = false; });
    }
  }

  Widget _sharingPanel(BuildContext context) {
    final off = _shareMode == ValleyShareMode.off;
    return Card(
      margin: const EdgeInsets.only(top: 16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('主动分享', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(switch (_shareMode) {
            ValleyShareMode.off => '默认关闭。查询和自主游玩都不会自动开启分享。',
            ValleyShareMode.fishing => '本机允许分享新保存的最近一竿。',
            ValleyShareMode.results => '本机允许分享新保存的最近一竿和日常结果。',
          }),
          const SizedBox(height: 8),
          if (_identity != null || !off)
            OutlinedButton(
              onPressed: _busy ? null : _toggleSharing,
              child: Text(off ? '设置主动分享' : '关闭主动分享'),
            ),
          if (_pictureConsent != false || _shareMode == ValleyShareMode.results) ...[
            const Divider(),
            Text(switch (_pictureConsent) {
              true => '本机已记录配图许可。发送前还会核对存档、识图与回看授权。换档或重新授权后请关闭再允许配图。',
              false => '主动配图默认关闭。先允许山谷识图和经历回看，再单独允许分享回放重绘图。',
              null => '暂时无法核对本机配图许可，可尝试关闭。',
            }),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _busy ? null : _togglePictures,
              child: Text(_pictureConsent == false ? '允许主动配图' : '关闭主动配图'),
            ),
          ] else if (!off)
            const Text('想分享回放重绘图，请关闭主动分享后重新设置，勾选「也允许分享日常结果」。'),
          if (_shareNotice != null) Text(_shareNotice!),
        ]),
      ),
    );
  }

  Future<void> _control(String action) async {
    final play=_play;
    if (play==null || _busy) return;
    final epoch=_foreground;
    Future<bool> here() async => mounted && epoch==_foreground && ModalRoute.of(context)?.isCurrent==true;
    // A second binding to the same resident is a new authorization scope.
    // Pin it before confirmation, without requiring a live link for withdrawal.
    final identity = _identity;
    String? binding;
    Future<bool> sameBinding() async => await here() && identity != null &&
        _identity == identity && binding != null && await _link.binding() == identity &&
        await _link.bindingEpoch() == binding && await here();
    setState(() { _busy=true; _playNotice=null; _notice=null; _facts=null; _snapshot=null; });
    try {
      if (action=='enable') {
        binding = await _link.bindingEpoch();
        if (!await sameBinding()) throw const FishingFailure('changed');
        if (!mounted) return;
        setState(() => _confirming=true);
        final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
          scrollable:true,
          title:const Text('允许小鲸鱼自主游玩？'),
          content:const Text('小鲸鱼可以选择山谷、游戏厅或休息。选择山谷后，整座小镇最多推进至次晨。'
            '请允许山谷显示运行通知。绑定居民由第一通道决定行动，可能多次调用模型并产生费用。'
            '使用旧版山谷时还请核对原有在线设置。每日游戏日上限不能限制费用。'),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('取消')),
            FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('确认允许')),
          ],
        ));
        if (ok!=true || !await here()) return;
        if (!await sameBinding()) throw const FishingFailure('changed');
        if (!mounted) return;
        setState(()=>_confirming=false);
      }
      final result = switch(action) {
        'enable'=> await play.enable(current:sameBinding),
        'disable'=> await play.disable(),
        'pause'=> await play.pause(),
        'resume'=> await AutonomousPlay(AppDatabase.instance,game:play).resume(_progress!.epoch,here),
        _=> await play.status(),
      };
      final armed=await play.enabled();
      if (mounted) _armed=armed;
      if (!await here()) return;
      _progress=result;
      if (action=='disable') {
        _playNotice=result.busy ? '已关闭新任务，正在核对停止结果。请稍后刷新。' : '本机已关闭自主游玩。';
      } else if (action=='pause' && result.busy) {
        _playNotice=result.status=='unknown' ? '暂停结果未确认，请打开山谷检查。' : '已请求暂停。保存结果请稍后刷新核对。';
      }
    } on FishingFailure catch (e) {
      if (mounted) { _playNotice=e.message; _progress=null; }
    } catch (_) {
      if (mounted) { _playNotice='本次操作未确认，请刷新核对。'; _progress=null; }
    } finally {
      if (mounted) setState(() { _busy=false; _confirming=false; });
    }
  }

  Widget _playPanel(BuildContext context) {
    final state=_progress;
    final label=switch(state?.status) {
      'disabled'=>'请在山谷「小鲸鱼联动」单独授权。旧版入口在「控制台与费用」。',
      'starting'=>'已请求开始，尚未确认进度',
      'running'=>'游玩中。可打开新版山谷旁观。',
      'paused'=>'已暂停。续玩将沿用原任务。',
      'completed'=>'已经到达次晨并暂停',
      'unknown'=>'暂时无法确认，请稍后刷新或打开山谷检查。',
      'failed' when state?.handedOff == true => '你已接管。接管前的自主进度已保存，手动推进不占自主额度。',
      'failed' when state?.reason=='interrupted'=>'上次游玩中断，未确认安全保存点。请在山谷核对进度和费用。',
      'failed'=>'已停止，请打开山谷核实存档和授权。',
      'blocked'=>'当前无法续玩，请核对游戏厅占用、休息时间和存档。',
      'ready' when state?.reason=='notifications'=>'正在等待山谷通知权限。',
      'ready'=>'等待小鲸鱼自己选择',
      _=>_armed?'已在本机允许，刷新查看状态':'默认关闭，普通聊天和查记录都不会开启。',
    };
    final busy=state?.busy==true;
    return Card(
      margin:const EdgeInsets.only(top:20),
      child:Padding(padding:const EdgeInsets.all(16),child:Column(
        crossAxisAlignment:CrossAxisAlignment.start,
        children:[
          Text('自主游玩 · 测试',style:Theme.of(context).textTheme.titleMedium),
          const SizedBox(height:8),
          Text(label),
          if (state!=null && state.enabled) ...[
            Text('北京时间 ${state.date} · 已用 ${state.used} / ${state.limit<0?"不限":state.limit} 游戏日'),
            if (state.task.isNotEmpty)
              Text('游戏第 ${state.day} 天 · 本次推进 ${state.minutes} 分钟 · 游戏侧预留调用 ${state.calls} 次。实际请求见诊断报告。'),
            if (state.exhausted) const Text('今日可用天数已用完。'),
            if (state.reason=='notifications') const Text('请开启山谷的系统通知，再刷新进度。'),
            if (state.reason=='foreground' || state.reason=='busy') const Text('请先保存并返回山谷标题，再切回小鲸鱼。'),
          ],
          if (_playNotice!=null) Text(_playNotice!),
          const SizedBox(height:10),
          Wrap(spacing:8,runSpacing:4,children:[
            if (!_armed && !busy)
              FilledButton.tonal(onPressed:_busy?null:()=>_control('enable'),child:const Text('允许自主游玩')),
            if (_armed && busy)
              OutlinedButton(onPressed:_busy?null:()=>_control('pause'),child:const Text('暂停游玩')),
            if (_armed && state?.resumable==true)
              OutlinedButton(onPressed:_busy?null:()=>_control('resume'),child:const Text('续玩这一天')),
            if (_armed || busy)
              TextButton(onPressed:_busy?null:()=>_control('refresh'),child:const Text('刷新进度')),
            if (_armed)
              TextButton(onPressed:_busy?null:()=>_control('disable'),child:const Text('关闭自主游玩')),
          ]),
          const Text('在山谷「小鲸鱼联动」设置每天可玩的游戏日，旧版在「控制台与费用」。手动游玩结束后请保存并返回标题，给她留出自主开局的机会。'
            '一次最多玩到次晨，续玩同一任务不重复扣日，手动推进不占自主额度。'),
          if (_armed) const Text('新版山谷中，旁观和离开都不会接管。想让她稍后接着玩，请在这里暂停。'
            '在山谷中暂停或接管后，由你手动继续。'),
        ],
      )),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final snap = _snapshot;
    final facts = _facts;
    return Scaffold(
      appBar: AppBar(title: const Text('小鲸鱼山谷')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 28),
          children: [
            Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Icon(Icons.phishing_outlined, color: colors.primary),
                      const SizedBox(width: 10),
                      Expanded(child: Text('最近一竿', style: theme.textTheme.titleMedium)),
                    ]),
                    const SizedBox(height: 12),
                    Text(_identity == null ? '本机尚未绑定' :
                        '本机绑定 · ' + _identity!.substring(0, 8).toUpperCase(),
                        style: theme.textTheme.labelLarge?.copyWith(color: colors.primary)),
                    if (_busy && !_confirming) ...[
                      const SizedBox(height: 16),
                      const LinearProgressIndicator(),
                    ],
                    if (snap != null) ...[
                      const SizedBox(height: 12),
                      Text(snap.summary),
                      const SizedBox(height: 8),
                      Text('存档更新于 ' + snap.saved, style: theme.textTheme.bodySmall),
                    ],
                    if (_notice != null) ...[
                      const SizedBox(height: 12),
                      Text(_notice!),
                    ],
                    const SizedBox(height: 18),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _busy ? null : () => _read(),
                        icon: const Icon(Icons.sync_rounded),
                        label: Text(_identity == null ? '核对并绑定' : '核对最近一竿'),
                      ),
                    ),
                    if (_identity != null)
                      Center(child: TextButton(onPressed: _busy ? null : () => _read(disconnect: true),
                        child: const Text('解除本机绑定'))),
                  ],
                ),
              ),
            ),
            if (_identity != null) ...[
              const SizedBox(height: 20),
              Text('生活记录', style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              const Text('需在山谷另行授权。点一项查看已保存的节选，不调用模型。'),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8, runSpacing: 6,
                children: [
                  for (final entry in ValleyFactsSnapshot.labels.entries)
                    ActionChip(
                      label: Text(entry.value),
                      onPressed: _busy ? null : () => _read(topic: entry.key),
                    ),
                ],
              ),
              if (facts != null) ...[
                const SizedBox(height: 10),
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(ValleyFactsSnapshot.labels[facts.topic]!, style: theme.textTheme.titleSmall),
                        const SizedBox(height: 4),
                        Text('游戏 ${facts.gameTime} · 保存于 ${facts.saved}', style: theme.textTheme.bodySmall),
                        if (facts.facts.isEmpty) const Text('存档里没有可核对的相关记录。'),
                        for (final line in facts.facts)
                          Padding(padding: const EdgeInsets.only(top: 8), child: Text(line)),
                      ],
                    ),
                  ),
                ),
              ],
              if (_notebook != null)
                Card(
                  margin: const EdgeInsets.only(top: 16),
                  child: ListTile(
                    leading: const Icon(Icons.menu_book_outlined),
                    title: const Text('山谷记事本'),
                    subtitle: const Text('查看或删除本档的主聊笔记'),
                    trailing: const Icon(Icons.chevron_right),
                    enabled: !_busy,
                    onTap: _busy ? null : () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(builder: (_) => ValleyNotebookPage(
                        notebook: _notebook, identity: _identity!,
                      )),
                    ),
                  ),
                ),
            ],
            if (_vision != null && (_identity != null || _visionGranted == true)) _visionPanel(context),
            if (_identity != null && _decision != null) _decisionPanel(context),
            if (_identity!=null && _play!=null) _playPanel(context),
            if (_sharing != null && (_identity != null || _pictureConsent != false)) _sharingPanel(context),
            const SizedBox(height: 24),
            Text('怎样联动', style: theme.textTheme.titleMedium),
            const SizedBox(height: 10),
            const Text('新版山谷建镇后先暂停。绑定前可只读显示已采用的性格与相处方式简介。改名、换装或预览都不会开启联动。\n\n'
                '在山谷「设置 → 小鲸鱼联动」（旧版「存档设置」）选居民并授权，再回这里绑定。默认只查授权后保存的最近一竿。\n\n'
                '另选「最近一竿和生活记录」可查日程、约定、聊天、日记和日常结果。问到时，相关存档节选会发给聊天模型。查询不启动游戏。\n\n'
                '换档、回溯或重新授权后须核对。更改范围时先在山谷关闭联动。'),
          ],
        ),
      ),
    );
  }
}
