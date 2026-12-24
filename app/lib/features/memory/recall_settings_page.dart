import 'package:flutter/material.dart';
import '../../core/memory/recall_provider.dart';

class RecallSettingsPage extends StatelessWidget {
  const RecallSettingsPage({super.key});
  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('日常原话检索')),
    body:SafeArea(child:ListView(padding:const EdgeInsets.all(18),
      children:const [RecallControls(closeOnSave:true)])));
}

/// The model page and the memory library edit the same device-only settings.
/// A benchmark tab never selects a provider for real conversations.
class RecallControls extends StatefulWidget {
  const RecallControls({super.key,this.closeOnSave=false});
  final bool closeOnSave;
  @override
  State<RecallControls> createState()=>_RecallControlsState();
}

class _RecallControlsState extends State<RecallControls> {
  String route='off';
  bool events=true,loading=true,busy=false;
  String? message;
  @override
  void initState(){super.initState();_read();}
  Future<void> _read() async{
    try{
      final s=await RecallSettings.read();
      route=!s.enabled?'off':s.cloud && s.dense?'qwen':s.hybrid?'hybrid':'local';
      events=s.events;
    }catch(_){message='读取本机配置失败，请重新选择。';}
    if(mounted) setState(()=>loading=false);
  }

  Future<void> _save() async{
    if(busy) return;
    setState((){busy=true;message=null;});
    final cloud=route=='qwen';
    final hybrid=route=='hybrid';
    try{
      if(cloud || hybrid){
        await RecallSettings.connect();
        if(!mounted) return;
        final accepted=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
          title:Text(hybrid?'允许千问重排候选原话？':'允许千问检索日常原话？'),
          content:Text(hybrid
              ? '本地检索后，将查询文字和候选原文发给千问重排，按重排计费。使用千问视觉中保存的百炼北京密钥。切回本地 BGE 可停止后续上传。'
              : '使用千问视觉里保存的百炼北京密钥。查询和普通聊天历史片段将发给千问，首次建索引会分批发送旧对话。向量失败时也可能上传本地候选原文重排。向量和重排单独计费，切回本地可停止后续上传。'),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('取消')),
            FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('同意并保存')),
          ]));
        if(!mounted || accepted!=true) return;
        await RecallSettings.connect();
      }
      await RecallSettings(enabled:route!='off',cloud:cloud,events:events,
        dense:true,rerank:cloud || hybrid,localRerank:hybrid).save();
      if(!mounted) return;
      if(widget.closeOnSave){Navigator.pop(context);}else{message='已保存日常召回设置';}
    }on RecallFailure catch(e){message=e.message;}
    catch(_){message='无法保存，请稍后重试。';}
    finally{if(mounted)setState(()=>busy=false);}
  }

  @override
  Widget build(BuildContext context){
    if(loading) return const LinearProgressIndicator();
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Wrap(spacing:8,runSpacing:4,children:[
        for(final entry in const {'off':'关闭','local':'本地 BGE','hybrid':'本地检索＋千问重排','qwen':'千问 3.7'}.entries)
          ChoiceChip(label:Text(entry.value),selected:route==entry.key,onSelected:busy?null:
            (v){if(v)setState((){route=entry.key;message=null;});}),
      ]),
      const SizedBox(height:8),
      Text(switch(route){
        'local'=>'原话检索使用本地向量与关键词。不会为检索向千问发送文字。',
        'hybrid'=>'用本地 BGE 和关键词检索，只把查询和候选原文发给千问重排。失败时沿用本地排序。请先保存千问视觉密钥。',
        'qwen'=>'千问向量失败时改用本地 BGE，时间允许时会将候选原文发给千问重排一次。重排失败则保留已有排序。请先保存千问视觉密钥。',
        _=>'关闭额外的原话检索，保留原有事实、摘要和查档工具。',
      },style:Theme.of(context).textTheme.bodySmall),
      if(route!='off')SwitchListTile(contentPadding:EdgeInsets.zero,
        title:const Text('关联当天事项'),subtitle:const Text('不会创建提醒或闹钟。'),
        value:events,onChanged:busy?null:(v)=>setState((){events=v;message=null;})),
      const SizedBox(height:10),
      FilledButton.tonal(onPressed:busy?null:_save,child:const Text('保存召回设置')),
      if(message!=null) Text(message!,style:Theme.of(context).textTheme.bodySmall),
    ]);
  }
}
