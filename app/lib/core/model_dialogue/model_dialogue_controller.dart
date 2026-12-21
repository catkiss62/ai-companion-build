import 'package:ai_companion_localfirst/core/presentation/inline_feedback.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import '../ai/deepseek_client.dart';
import '../ai/generation_cancellation.dart';
import '../database/brain_work_fence.dart';
import '../diagnostics/model_usage_telemetry.dart';
import 'model_dialogue_gateway.dart';
import 'model_dialogue_context.dart';
import 'model_dialogue_models.dart';
import 'model_dialogue_prompt.dart';
import 'model_dialogue_repository.dart';

class ModelDialogueController extends ChangeNotifier {
  ModelDialogueController({required this.roomId,required this.repository,
    Future<ModelDialogueConfiguration> Function()? configurationLoader,ModelDialogueGateway? gateway}) {
    loadConfiguration=configurationLoader??()=>ModelDialogueConfiguration.load(repository.db);
    this.gateway=gateway??ModelDialogueGateway(DeepSeekClient(
      abortWhen:() async => _disposed||_cancellation?.isCancelled==true||
        _ticket==null||!await repository.isCurrent(_ticket!),
      onUsage:(event)=>ModelUsageTelemetry.record(repository.db,event)));
  }
  final String roomId;
  final ModelDialogueRepository repository;
  late final Future<ModelDialogueConfiguration> Function() loadConfiguration;
  late final ModelDialogueGateway gateway;
  ModelDialogueRoom? room;
  bool addressIssue = false;
  Map<String, Object?>? _participants;
  int _read = 0;
  // Display refreshed model names without rewriting a historical room or
  // retaining credentials. A running request owns its frozen configuration.
  ModelDialogueRoom? get displayRoom {
    final current = room;
    if (current == null || current.ended || _participants == null) return current;
    return ModelDialogueRoom({...current.data, 'participants': _participants});
  }

  Future<void> refreshParticipants() async {
    if (busy || _disposed || room?.ended == true) return;
    final read = ++_read;
    try {
      final snapshot = (await loadConfiguration()).snapshot;
      if (busy || _disposed || read != _read) return;
      _participants = snapshot;
      _notify();
    } catch (_) {
      // A settings read failure cannot block access to historical records.
    }
  }
  List<ModelDialogueMessage> messages=const [];
  bool loading=true,busy=false;
  String preview='',speaking='',error='';
  late final _hint = InlineFeedback(_notify);
  String get notice => _hint.text ?? '';
  int attempt=0;
  bool _disposed=false;
  GenerationCancellationToken? _cancellation;
  ModelDialogueTicket? _ticket;
  Timer? _renewTimer,_previewTimer;

  void _notify(){if(!_disposed)notifyListeners();}
  Future<void> initialize() async {
    try {await repository.recoverOrphan(roomId);await reload();}
    catch(_){error='房间读取失败，请重新打开。';}
    loading=false;_notify();
  }
  Future<void> reload() async {
    room=await repository.roomById(roomId);
    messages=room==null?const []:await repository.messagesForRoom(roomId);
    if(room==null)error='这个对谈房间不存在或已删除。';
    _notify();
  }

  /// One click is one participant turn. There is no unattended continuation.
  /// Return true once user text has been durably accepted, even if HTTP fails.
  Future<bool> advance({String userText=''}) async {
    if(_disposed||busy||loading||room==null||room!.ended)return false;
    ++_read;
    addressIssue=false;
    busy=true;preview='';speaking='';error='';_hint.replace(null);attempt=0;
    final cancellation=GenerationCancellationToken();_cancellation=cancellation;
    var accepted=false,leased=false;
    _notify();
    try {
      final config=await loadConfiguration();cancellation.throwIfCancelled();config.validate();
      final current=await repository.roomById(roomId);
      if(current==null||current.ended)throw StateError('room_not_ready');
      _participants = config.snapshot;
      // Reject an obsolete or ambiguous @ before recall or any HTTP call.
      // begin() repeats the same check before inserting the user message.
      ModelDialogueRoom({...current.data, 'participants': _participants}).speakerForText(userText);
      for(final speaker in modelDialogueSpeakers) {
        if(!config.forSpeaker(speaker).matches(current)) {
          _hint.replace('本轮使用当前模型设置；历史发言保留原模型来源。', temporary: true);
          _notify();
          break;
        }
      }
      leased=await repository.db.tryAcquireLocalLease('chat_turn_lease',holdFor:const Duration(minutes:3));
      cancellation.throwIfCancelled();
      if(!leased) {
        _hint.replace('其他聊天正在生成，请稍后再继续。', temporary: true);
        _notify();
        return false;
      }
      final fence=await repository.db.captureBrainWorkFence(leaseKey:'chat_turn_lease');
      cancellation.throwIfCancelled();if(fence==null)throw const BrainWorkInvalidated();
      final recent=messages.reversed.take(2).toList().reversed.map((m)=>
        m.text.length>1800?m.text.substring(0,1800):m.text).join('\n');
      final background=await ModelDialogueContext(repository.db).build(
        '${current.topic}\n$userText\n$recent');
      cancellation.throwIfCancelled();
      final ticket=await repository.begin(roomId:roomId,fence:fence,userText:userText,
        memoryContext:background,participants:config.snapshot);
      _ticket=ticket;accepted=true;
      room=ticket.room;messages=ticket.history;speaking=ticket.speaker;
      cancellation.throwIfCancelled();_notify();
      var renewing=false;
      _renewTimer=Timer.periodic(const Duration(seconds:35),(_) async {
        if(renewing||_disposed||cancellation.isCancelled)return;
        renewing=true;
        try {
          if(!await repository.db.renewLocalLease('chat_turn_lease',holdFor:const Duration(minutes:3),workFence:fence)) {
            cancellation.cancel();
          }
        } catch(_){cancellation.cancel();} finally {renewing=false;}
      });
      final output=await gateway.generate(endpoint:config.forSpeaker(ticket.speaker),
        messages:ModelDialoguePrompt.build(ticket.room,ticket.history,ticket.speaker),
        cancellation:cancellation,requestId:ticket.requestId,
        onAttempt:(value){if(!_disposed&&!cancellation.isCancelled){attempt=value;preview='';_notify();}},
        onPreview:(value){
          if(_disposed||cancellation.isCancelled)return;
          preview=value;
          _previewTimer??=Timer(const Duration(milliseconds:40),(){_previewTimer=null;_notify();});
        });
      cancellation.throwIfCancelled();
      final saved=await repository.commit(ticket,output,cancellation);
      cancellation.throwIfCancelled();
      if(!saved)throw const BrainWorkInvalidated();
    } on GenerationCancelledByUserException {
      if(notice.isEmpty)_hint.replace('已停止，未完成的模型输出未加入对谈。', temporary: true);
    } on GenerationSuspendedByRuntimeGateException {
      error='运行状态已变化，本次对谈已停止。重新打开房间后可继续。';
    } on BrainWorkInvalidated {
      error='数据或运行权限已变化，本次结果未写入。请重新打开房间。';
    } on ModelDialogueAddressError catch(e){addressIssue=true;error=e.message;}
      on ModelDialogueConfigurationError catch(e){error=e.message;}
      on ModelDialogueRequestFailure catch(e){error=e.toString();}
      on FormatException {error='输入过长或房间参数无效，请检查后再试。';}
      catch(_){error='本次对谈未完成，请重新打开房间后重试。';}
    finally {
      _renewTimer?.cancel();_renewTimer=null;
      _previewTimer?.cancel();_previewTimer=null;
      final ticket=_ticket;_ticket=null;
      if(ticket!=null) {try{await repository.cancelTicket(ticket);}catch(_) {}}
      if(leased) {try{await repository.db.releaseLocalLease('chat_turn_lease');}catch(_) {}}
      _cancellation=null;preview='';attempt=0;
      // Keep the turn exclusive until its committed history has been reloaded.
      // An already scheduled preview frame may rebuild while SQLite is still
      // reading; it must not expose an enabled Continue button with old data.
      if(!_disposed){try{await reload();}catch(_){error='房间暂时无法读取，请重新打开。';}}
      busy=false;_notify();
    }
    return accepted;
  }
  Future<void> pause() async {
    _cancellation?.cancel();
    _renewTimer?.cancel();
    final ticket=_ticket;
    if(ticket!=null){try{await repository.cancelTicket(ticket);}catch(_) {}}
    if(busy&&_cancellation!=null)_hint.replace('已停止，未完成的模型输出未加入对谈。', temporary: true);
    _notify();
  }
  Future<bool> end() async {
    await pause();
    try {
      final result=await repository.end(roomId);
      if(!result)error='当前正在备份或恢复，暂时无法结束房间。';
      await reload();return result;
    } catch(_) {error='当前状态暂时无法结束房间，请重新打开后再试。';_notify();return false;}
  }
  @override void dispose() {
    _disposed=true;_hint.dispose();_cancellation?.cancel();_renewTimer?.cancel();_previewTimer?.cancel();
    final ticket=_ticket;
    if(ticket!=null)unawaited(repository.cancelTicket(ticket).then((_) {}).catchError((_) {}));
    gateway.close();super.dispose();
  }
}
