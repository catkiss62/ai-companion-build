import 'package:flutter/material.dart';
import '../../core/memory/recall_provider.dart';

class RecallSettingsPage extends StatefulWidget {
  const RecallSettingsPage({super.key});
  @override
  State<RecallSettingsPage> createState()=>_RecallSettingsState();
}

class _RecallSettingsState extends State<RecallSettingsPage> {
  bool enabled=false,events=true,dense=true,cloud=false,rerank=true;
  bool loading=true,ready=false,save=false;
  String? error;
  @override
  void initState(){
    super.initState();
    _read();
  }
  Future<void> _read() async {
    try{
      final s=await RecallSettings.read();
      enabled=s.enabled;events=s.events;dense=s.dense;cloud=s.cloud;rerank=s.rerank;
      try{await RecallSettings.connect();ready=true;}catch(_){}
    }catch(_){
      error='未能读取本机检索设置，请返回后重试。';
    }
    if(mounted) setState(()=>loading=false);
  }
  Future<void> _apply() async {
    if(save) return;
    setState(()=>save=true);
    try{
      if(enabled && cloud && (dense || rerank)){
        final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
          title:const Text('使用千问检索日常原话？'),
          content:const Text('会用千问识图的百炼北京密钥，把当前文字和普通聊天历史片段发给千问。首次向量化会逐批补建历史，检索单独计费。切回本地可停止后续上传。'),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('取消')),
            FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('同意并保存')),
          ]));
        if(!mounted || ok!=true) return;
      }
      await RecallSettings(enabled:enabled,events:events,dense:dense,
          cloud:cloud && (dense || rerank),rerank:rerank).save();
      if(mounted) Navigator.pop(context);
    }catch(_){
      if(mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('未能保存，请重试。')));
    }finally{
      if(mounted) setState(()=>save=false);
    }
  }
  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('日常原话检索')),
    body:SafeArea(child:loading?const Center(child:CircularProgressIndicator()):
      error!=null?Center(child:Text(error!)):ListView(padding:const EdgeInsets.all(18),children:[
        const Text('仅影响普通聊天。保留事实、摘要和原有查档功能。评测 2.2 的两套进度单独设置。'),
        SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('并行查找原话'),
          subtitle:const Text('从历史记录中选取至多三段，保留说话人和时间。'),
          value:enabled,onChanged:(v)=>setState(()=>enabled=v)),
        if(enabled)...[
          SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('关联当天事项'),
            subtitle:const Text('根据当时说的日期查找，不会创建提醒。'),
            value:events,onChanged:(v)=>setState(()=>events=v)),
          SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('语义检索'),
            subtitle:Text(dense?(cloud?'千问向量，失败时转本地':'本地 BGE 小模型'):'仅按词语和日期找候选'),
            value:dense,onChanged:(v)=>setState(()=>dense=v)),
          const Divider(),
          SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('优先千问 3.7'),
            subtitle:Text(ready?'已找到官方识图配置，尚未验证额度和模型权限。':
                '请先配置千问识图的百炼北京官方地址和密钥。'),
            value:cloud,onChanged:ready || cloud?(v)=>setState(()=>cloud=v):null),
          if(cloud) ...[
            SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('千问重排'),
              subtitle:const Text('最多重排 20 段候选，额外计费。'),
              value:rerank,onChanged:(v)=>setState(()=>rerank=v)),
            const Text('仅使用文字。开启云端向量后，会逐批发送以往普通对话建立索引。密钥或服务不可用时，使用本地检索。'),
          ],
        ],
        const SizedBox(height:22),
        FilledButton(onPressed:save?null:_apply,child:const Text('保存')),
      ])));
}
