import 'dart:async';
import '../../core/ai/account_balances.dart';
import '../settings/account_access.dart';
import 'package:flutter/material.dart';
import '../../core/ai/first_channel_route.dart';
import '../../core/ai/m_plan_quota.dart';
import '../../core/database/app_database.dart';
import '../../core/diagnostics/daily_balance_spend.dart';
import '../../core/storage/secure_config.dart';

class BalanceWithSpend extends StatefulWidget {
  const BalanceWithSpend({super.key, required this.balance, this.database, this.secure, this.readQuota});
  final Future<String> balance;
  final AppDatabase? database;
  final SecureConfig? secure;
  final Future<MPlanQuota?> Function(String key)? readQuota;

  @override
  State<BalanceWithSpend> createState() => _BalanceWithSpendState();
}

class _BalanceWithSpendState extends State<BalanceWithSpend> {
  static const _viewKey = 'sidebar_balance_view_v1';
  // Both sidebar layouts can be closed and reopened while a tap is saving.
  // Serialize just these writes, without retaining a widget or an account.
  static final _pendingWrites = Expando<Future<void>>();
  AppDatabase get _db => widget.database ?? AppDatabase.instance;
  String label = '今日：读取中…';
  String detail = '正在读取账户余额记录';
  String? recordedBalance;
  Timer? timer;
  int _loadRevision = 0, _planRevision = 0;
  String? _fingerprint;
  BalanceSource? _preferred;
  BalanceSource get _view=>_preferred==BalanceSource.plan && _fingerprint==null
      ?BalanceSource.official:_preferred??BalanceSource.official;
  bool get _showPlan=>_view==BalanceSource.plan;
  AccountReading? _other;
  int _otherRevision=0;
  String _planText = 'M Plan 查询中…';

  SecureConfig get _secure => widget.secure ?? SecureConfig.instance;
  @override
  void initState() {
    super.initState();
    _update();
    timer = Timer.periodic(const Duration(seconds: 10), (_) => _update());
  }

  void _update() {
    unawaited(_loadBalance());
    unawaited(_loadPlan());
  }

  static Future<BalanceSource> _readPreference(AppDatabase db) async {
    try {
      await _pendingWrites[db];
      return BalanceSource.parse(await db.getSetting(_viewKey));
    } catch (_) {
      return BalanceSource.official;
    }
  }

  static Future<void> _writePreference(AppDatabase db, BalanceSource source) async {
    try {
      await _pendingWrites[db];
      await db.setSetting(_viewKey, source.id);
    } catch (_) {
      // The current view remains usable even if local storage is unavailable.
    }
  }

  Future<void> _loadBalance() async {
    final revision = ++_loadRevision;
    final secure = _secure;
    try {
      // display() persists its successful reading before resolving this future.
      await widget.balance;
      if (!mounted || revision != _loadRevision) return;
      final key = (await secure.readDeepSeekApiKey() ?? '').trim();
      final value = await DailyBalanceSpend.today(_db,
        DailyBalanceSpend.account(key));
      final currentKey = (await secure.readDeepSeekApiKey() ?? '').trim();
      if (!mounted || revision != _loadRevision || currentKey != key) return;
      setState(() {
        label = value.label; detail = value.detail; recordedBalance = value.balanceLabel;
      });
    } catch (_) {
      if (mounted && revision == _loadRevision) setState(() {
        label = '今日：待记录'; detail = '暂时无法读取账户余额记录，请稍后重试。';
        recordedBalance = null;
      });
    }
  }

  String _describe(MPlanQuota? quota) {
    if (quota == null || !quota.fresh) return 'M Plan 周额度暂时无法查询';
    if (quota.unlimited) return 'M Plan 无周额度限制';
    final value = quota.remainingPercent;
    if (value == null) return 'M Plan 周额度暂时无法查询';
    final percent = !quota.exhausted && value < 1 ? '<1'
        : value.toStringAsFixed(value == value.round() ? 0 : 1);
    String two(int n) => n.toString().padLeft(2, '0');
    final at = quota.resetsAt?.toLocal();
    final reset = at == null ? '' : ' · ${at.month}/${at.day} ${two(at.hour)}:${two(at.minute)} 重置';
    return 'M Plan 周剩余 $percent%$reset';
  }

  Future<String> _planPreview() async {
    try{
      final plan=await FirstChannelPlan.read(_secure);
      if(!plan.active) return '未启用';
      final result=await (widget.readQuota?.call(plan.apiKey)??MPlanQuota.read(plan.apiKey));
      final current=await FirstChannelPlan.read(_secure);
      if(current.fingerprint!=plan.fingerprint || !current.active) return '账号已更换';
      return _describe(result);
    }catch(_){return 'M Plan 周额度暂时无法查询';}
  }

  Future<void> _loadOther(BalanceSource source,{Future<AccountReading>? pending}) async {
    final rev=++_otherRevision;
    final value=await (pending??AccountBalances.shared.read(source,_secure));
    if(mounted && rev==_otherRevision && _view==source) setState(()=>_other=value);
  }

  Future<void> _loadPlan() async {
    final revision = ++_planRevision;
    final secure = _secure;
    final preference = _preferred ?? await _readPreference(_db);
    if (!mounted || revision != _planRevision) return;
    final plan = await FirstChannelPlan.read(secure);
    if (!mounted || revision != _planRevision) return;
    final hash = plan.active ? plan.fingerprint : null;
    if (hash != _fingerprint || _preferred == null) {
      setState(() {
        _preferred = preference;
        _fingerprint = hash;
        _planText = 'M Plan 查询中…';
      });
    }
    if(_view==BalanceSource.jev || _view==BalanceSource.qwen){
      await _loadOther(_view);
      return;
    }
    if (!_showPlan || hash == null) return;
    MPlanQuota? quota;
    try {
      quota = await (widget.readQuota?.call(plan.apiKey) ?? MPlanQuota.read(plan.apiKey));
    } catch (_) { /* Display unknown; never turn an error into zero. */ }
    final current = await FirstChannelPlan.read(secure);
    if (!mounted || revision != _planRevision || !_showPlan) return;
    if (current.fingerprint != hash) {
      // Never show a late result for a replaced account.
      setState(() {
        _fingerprint = current.active ? current.fingerprint : null;
        _planText = 'M Plan 查询中…';
      });
      unawaited(_loadPlan());
      return;
    }
    setState(() => _planText = _describe(quota));
  }

  void _select(BalanceSource value,Future<String>? plan,Future<AccountReading>? reading){
    if(!mounted) return;
    final changed=value!=_view;
    setState((){
      _preferred=value;
      if(changed) _other=null;
      if(value==BalanceSource.plan && changed) _planText='M Plan 查询中…';
    });
    _pendingWrites[_db]=_writePreference(_db,value);
    final revision=++_planRevision;
    _otherRevision++;
    if(plan!=null){
      plan.then((text){
        if(mounted && revision==_planRevision && _showPlan) setState(()=>_planText=text);
      });
    }
    if(reading!=null) unawaited(_loadOther(value,pending:reading));
  }

  Future<void> _choose(String official) async{
    final current=_view;
    final plan=_fingerprint==null?null:_planPreview();
    final results={for(final s in [BalanceSource.qwen,BalanceSource.jev])
      s:AccountBalances.shared.read(s,_secure,refresh:true)};
    final root=context;
    final action=await showDialog<String>(context:context,builder:(context){
      final theme=Theme.of(context);
      Widget row(BalanceSource s,Widget info)=>ListTile(
        key:ValueKey('account-${s.id}'),enabled:s!=BalanceSource.plan || plan!=null,
        selected:s==current,
        shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14)),
        selectedTileColor:theme.colorScheme.primaryContainer.withValues(alpha:.45),
        contentPadding:const EdgeInsets.symmetric(horizontal:12),
        title:Text(s.title),subtitle:info,
        trailing:s==current?const Icon(Icons.check_rounded):null,
        onTap:(){
          _select(s,s==BalanceSource.plan?plan:null,results[s]);
          Navigator.of(context).pop('picked');
        },
      );
      return AlertDialog(
        scrollable:true,insetPadding:const EdgeInsets.symmetric(horizontal:22,vertical:18),
        title:const Text('侧栏余额'),
        contentPadding:const EdgeInsets.fromLTRB(12,12,12,16),
        content:SizedBox(width:334,child:Column(mainAxisSize:MainAxisSize.min,children:[
          row(BalanceSource.plan,plan==null?const Text('未启用'):
            FutureBuilder<String>(future:plan,builder:(_,snap)=>
              Text((snap.data??'查询中…').replaceFirst('M Plan ','')))),
          row(BalanceSource.official,Text('${official.replaceFirst("DeepSeek 余额：","")} · $label')),
          for(final e in results.entries)
            row(e.key,FutureBuilder<AccountReading>(future:e.value,builder:(_,snap){
              final value=snap.data;
              return Text(value==null?'查询中…':'${value.display}${value.today==null?"":" · 今日密钥 ${value.today}"}');
            })),
          const Divider(),
          for(final image in [false,true])
            ListTile(key:ValueKey(image?'portal-image':'portal-relay'),
              contentPadding:const EdgeInsets.symmetric(horizontal:12),
              title:Text(image?'生图平台':'第二通道'),trailing:const Icon(Icons.open_in_new,size:20),
              onTap:()=>Navigator.of(context).pop(image?'image':'relay')),
        ])),
      );
    });
    if(!mounted || !root.mounted) return;
    if(action=='image' || action=='relay'){
      await openAccountPage(root,action=='image');
    }else if(action!='picked' && results.containsKey(_view)){
      unawaited(_loadOther(_view,pending:results[_view]));
    }
  }

  @override
  void didUpdateWidget(covariant BalanceWithSpend oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.balance, widget.balance) || oldWidget.secure != widget.secure ||
        oldWidget.database != widget.database) {
      recordedBalance = null;
      if (oldWidget.database != widget.database || oldWidget.secure != widget.secure) {
        _preferred = null;
        _other=null;
        _otherRevision++;
        _fingerprint = null;
      }
      _update();
    }
  }
  @override
  void dispose() { timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(future: widget.balance,
    builder: (_, snapshot) {
      if (_preferred == null) return const Text('查询中…');
      final official = snapshot.data != null &&
          (snapshot.data!.startsWith('DeepSeek 余额：¥') || snapshot.data!.startsWith('DeepSeek 余额：\$'))
          ? recordedBalance ?? snapshot.data! : snapshot.data ?? 'DeepSeek 余额：查询中…';
      return BalanceAmounts(children: [
        Semantics(button:true,hint:'选择侧栏余额或打开平台',
          child:InkWell(key:const ValueKey('balance-picker'),
            onTap:()=>_choose(official),
            child:Text(switch(_view){
                BalanceSource.official=>official,
                BalanceSource.plan=>_planText,
                BalanceSource.qwen=>'阿里云可用  ${_other?.display??"查询中…"}',
                BalanceSource.jev=>'JEV  ${_other?.display??"查询中…"}',
              }))),
        if(_view==BalanceSource.jev && _other?.today!=null)
          Text('今日密钥 ${_other!.today}'),
        if (_view==BalanceSource.official)
          InkWell(onTap: () => showDialog<void>(context: context, builder: (c) => AlertDialog(
            title: const Text('今日消耗'), content: SingleChildScrollView(child: Text(
              _fingerprint == null ? detail : '仅统计 DeepSeek 官方余额变化，M Plan 的周额度和积分另计。\n\n$detail')),
            actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('知道了'))])), child: Text(label)),
      ]);
    });
}

/// Keep the same inherited font, line height and tap insets on both sides.
/// Wrap as complete amounts when possible, with no fixed-height clipping.
class BalanceAmounts extends StatelessWidget {
  const BalanceAmounts({super.key,required this.children});
  final List<Widget> children;
  @override
  Widget build(BuildContext context)=>DefaultTextStyle.merge(
    style:const TextStyle(height:1.35),
    child:Wrap(spacing:12,runSpacing:4,crossAxisAlignment:WrapCrossAlignment.center,
      children:[for(final child in children)
        Padding(padding:const EdgeInsets.symmetric(vertical:4),child:child)]));
}
