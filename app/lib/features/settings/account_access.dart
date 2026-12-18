import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/ai/account_balances.dart';
import '../../core/storage/secure_config.dart';

/// Launch in the browser profile, never in a WebView with app-managed cookies.
Future<void> openAccountPage(BuildContext context, bool image) async {
  try{
    final url=AccountSettings.page(await AccountSettings.link(image));
    if(!context.mounted) return;
    if(url==null){
      await editAccountPage(context,image);
      return;
    }
    final ok=await const MethodChannel('ai_companion/billing_browser')
        .invokeMethod<bool>('open',url.toString());
    if(ok!=true) throw const FormatException();
  } catch(_){
    if(context.mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content:Text('无法打开，请检查网址和默认浏览器。')));
  }
}

Future<void> editAccountPage(BuildContext context,bool image) async{
  String current;
  try{current=await AccountSettings.link(image);}catch(_){current='';}
  if(!context.mounted) return;
  await showDialog<void>(context:context,builder:(_)=>_BillingDialog(
    image:image,initial:current));
}

class AccountLinkTile extends StatelessWidget {
  const AccountLinkTile({super.key,required this.image});
  final bool image;
  @override
  Widget build(BuildContext context)=>ListTile(
    contentPadding:EdgeInsets.zero,
    leading:const Icon(Icons.link),
    title:const Text('余额查询网址'),
    subtitle:const Text('使用浏览器登录状态，仅本机保存'),
    onTap:()=>editAccountPage(context,image),
    trailing:IconButton(tooltip:'打开余额页',icon:const Icon(Icons.open_in_new),
      onPressed:()=>openAccountPage(context,image)),
  );
}

class RamSettingsTile extends StatelessWidget {
  const RamSettingsTile({super.key});
  @override
  Widget build(BuildContext context)=>ListTile(
    contentPadding:EdgeInsets.zero,
    leading:const Icon(Icons.account_balance_wallet_outlined),
    title:const Text('阿里云余额查询'),
    subtitle:const Text('配置独立只读 RAM 密钥，仅本机保存'),
    trailing:const Icon(Icons.chevron_right),
    onTap:()=>showDialog<void>(context:context,builder:(_)=>const _BillingDialog()),
  );
}

class _BillingDialog extends StatefulWidget {
  const _BillingDialog({this.image,this.initial=''});
  final bool? image;
  final String initial;
  @override
  State<_BillingDialog> createState()=>_BillingState();
}

class _BillingState extends State<_BillingDialog> {
  late final _field=TextEditingController(text:widget.initial);
  final _secret=TextEditingController();
  bool _busy=false,_configured=false;
  String? _feedback;
  bool get ram=>widget.image==null;
  @override
  void initState(){
    super.initState();
    if(ram) _status();
  }
  Future<void> _status() async{
    try{
      final has=await AccountSettings.ram()!=null;
      if(mounted) setState(()=>_configured=has);
    }catch(_){if(mounted) setState(()=>_feedback='无法读取本机配置');}
  }
  @override
  void dispose(){_field.dispose();_secret.dispose();super.dispose();}

  Future<void> _apply({bool clear=false,bool test=false}) async{
    if(_busy) return;
    setState((){_busy=true;_feedback=null;});
    try{
      if(test){
        final r=await AccountBalances.shared.read(BalanceSource.qwen,SecureConfig.instance,refresh:true);
        if(mounted) setState(()=>_feedback=r.amount==null?r.display:'可用额度  ${r.display}');
        return;
      }
      if(!clear && (_field.text.trim().isEmpty || ram && _secret.text.trim().isEmpty)){
        setState(()=>_feedback='请填写完整后保存');return;
      }
      if(ram){
        await AccountSettings.saveRam(clear?'':_field.text,clear?'':_secret.text);
      }else{
        await AccountSettings.saveLink(widget.image!,clear?'':_field.text);
      }
      if(!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(clear?'已清除本机配置':'已保存到本机')));
    }on FormatException catch(e){
      if(mounted) setState(()=>_feedback=e.message);
    }catch(_){
      if(mounted) setState(()=>_feedback='未能保存，请重试。');
    }finally{
      if(mounted) setState(()=>_busy=false);
    }
  }
  @override
  Widget build(BuildContext context)=>AlertDialog(
    scrollable:true,
    title:Text(ram?'阿里云可用额度':widget.image!?'生图余额网址':'第二通道余额网址'),
    content:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text(ram?'仅使用专用 RAM 用户，授权 bss:DescribeBillingAccount。请勿使用主账号密钥或百炼模型 Key。密钥只保存在本机，不参与导出。':
        '粘贴登录后余额页的固定 HTTPS 地址。不要包含密码、登录票据或 API Key。网站可能要求重新登录。'),
      if(ram && _configured)
        TextButton(onPressed:_busy?null:()=>_apply(test:true),child:const Text('查询已保存账号')),
      const SizedBox(height:14),
      TextField(controller:_field,enabled:!_busy,obscureText:ram,
        autocorrect:false,enableSuggestions:false,
        keyboardType:ram?TextInputType.visiblePassword:TextInputType.url,
        decoration:InputDecoration(labelText:ram?'AccessKey ID':'余额页面地址',border:const OutlineInputBorder())),
      if(ram)...[
        const SizedBox(height:12),
        TextField(controller:_secret,enabled:!_busy,obscureText:true,autocorrect:false,
          enableSuggestions:false,decoration:const InputDecoration(
            labelText:'AccessKey Secret',border:OutlineInputBorder())),
      ],
      if(_feedback!=null) Padding(padding:const EdgeInsets.only(top:12),child:Text(_feedback!)),
      if(_busy)const LinearProgressIndicator(),
    ]),
    actions:[
      if(_configured || widget.initial.isNotEmpty)
        TextButton(onPressed:_busy?null:()=>_apply(clear:true),child:const Text('清除配置')),
      TextButton(onPressed:_busy?null:()=>Navigator.pop(context),child:const Text('取消')),
      FilledButton(onPressed:_busy?null:()=>_apply(),child:const Text('保存')),
    ],
  );
}
