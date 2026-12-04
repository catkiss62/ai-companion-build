import 'dart:async';
import '../../core/agent/work_quiz.dart';
import '../../core/agent/work_image_reference.dart';

import 'package:flutter/foundation.dart';
import '../../core/agent/work_error.dart';
import '../../core/agent/work_text_reference.dart';

import '../../core/agent/commission_session.dart';
import '../../core/agent/commission_thread.dart';
import '../../core/agent/commission_history_search.dart';
import '../../core/agent/work_turn_details.dart';
import '../../core/agent/commission_workspace.dart';
import '../../core/ai/deepseek_client.dart';
import '../../core/ai/generation_cancellation.dart';
import '../../core/database/app_database.dart';
import '../../core/diagnostics/model_usage_telemetry.dart';
import '../../core/storage/secure_config.dart';

enum WorkPhase { idle, planning, tool, composing }

class WorkConversation extends ChangeNotifier {
  WorkConversation(this.db, this.config, this.chatBusy);
  final AppDatabase db;
  final SecureConfig config;
  final bool Function() chatBusy;
  late final _client = DeepSeekClient(
    abortWhen: () async => !await db.brainWorkAllowed(),
    onUsage: (event) async {
      if (_details.addUsage(event)) _update();
      await ModelUsageTelemetry.record(db, event);
    },
  );
  final _historySearch = CommissionHistorySearch();
  GenerationCancellationToken? _token;
  bool _disposed = false;
  CommissionWorkspace? _workspace;
  String? _file;
  WorkTextReference? _reference;
  WorkImageReference? _image;
  String? _turnImageName;
  String? get imageName => _image?.name;
  Future<void> chooseImage() async {
    if (busy || choosingReference) return;
    final view = _viewGeneration;
    choosingReference = true;
    _update();
    try {
      final picked = await WorkImageReference.choose();
      if (!_disposed && view == _viewGeneration && !busy && picked != null) _image = picked;
    } finally {
      choosingReference = false;
      _update();
    }
  }
  void removeImage() {
    if(busy || choosingReference) return;
    _image = null;
    _update();
  }

  Map<String, Object?>? _turnReference;
  String? draft;
  WorkTextSnapshot? draftBase;
  bool applying = false;
  Future<void> applyDraft(String proposed, WorkTextSnapshot base) async {
    final selected = _reference;
    if (busy || choosingReference || applying || selected == null ||
        draft != proposed || !identical(draftBase, base)) throw StateError('修改稿已失效');
    applying = true;
    _update();
    try {
      final workspace = _workspace, file = _file;
      await selected.apply(base.digest, proposed);
      draft = null;
      draftBase = null;
      _details.receipts.add({'tool': 'work_file_applied', 'target': base.name,
        'state': 'done', 'display': '已写回并重新读取核对'});
      if (workspace != null && file != null) {
        try {
          final turns = await workspace.conversation(file);
          final row = turns.where((r)=>r['id']==_details.executionId).firstOrNull;
          if (row != null) {
            row['receipts'] = _details.receipts;
            row['applied_file'] = base.name;
            await workspace.mergeTurns("会话-${row['threadId'] ?? row['id']}.json", [row]);
          }
        } catch (_) {
          status = '文件已写回，工作记录未能更新';
        }
      }
    } finally {
      applying = false;
      _update();
    }
  }
  String? get referenceName => _reference?.name;
  int _viewGeneration = 0;
  bool choosingReference = false;

  Future<void> chooseReference() async {
    if (busy || choosingReference) return;
    final view = _viewGeneration;
    choosingReference = true;
    _update();
    try {
      final selected = await WorkTextReference.choose();
      if (selected == null) return;
      if (_disposed || view != _viewGeneration || busy) {
        await selected.forget();
        return;
      }
      draft = null;
      draftBase = null;
      _reference = selected;
    } finally {
      choosingReference = false;
      _update();
    }
  }

  void removeReference() {
    final selected = _reference;
    _reference = null;
    draft = null;
    draftBase = null;
    if (selected != null) unawaited(selected.forget());
    _update();
  }
  WorkTurnDetails _details = WorkTurnDetails();
  String? _failure;
  Map<String,Object?> _record = {};
  final _supplements = <String>[];
  bool _lookup = false;
  bool get running => _token != null;
  bool get canSupplement => running && !_lookup;
  String get queuedText => _supplements.join('\n');
  void supplement(String text) {
    if (!canSupplement || text.trim().isEmpty) return;
    _supplements.add(text.trim());
    status = '已收到补充，正在调整任务';
    _token!.cancel();
    _update();
  }
  Map<String, dynamic> get currentTurn => {
    ..._record,
    if (_failure != null) 'failureReason': _failure,
    'id': _details.executionId,
    if (_turnReference != null) 'text_reference': _turnReference,
    if (_turnImageName != null) 'image_reference': {'name': _turnImageName},
    'goal': goal,
    'answer': answer,
    'steps': steps,
    'status': status,
    ..._details.snapshot(),
  };
  Future<String> readHtml(String name, {String? expectedDigest}) async {
    final workspace = _workspace;
    if (workspace == null) throw StateError('工作区不可用');
    return workspace.readHtml(name, expectedDigest: expectedDigest);
  }

  Future<Uint8List> screenshot(String name,String digest) async {
    final workspace = _workspace;
    if(workspace==null) throw StateError('工作区不可用');
    return WorkQuiz.image(workspace,name,digest);
  }

  Future<String> readDocument(String name) async {
    final workspace = _workspace;
    if (workspace == null || !name.endsWith('.md')) throw StateError('文件不可用');
    return workspace.read(name);
  }

  List<Map<String, dynamic>> turns = [];
  List<String> steps = [];
  String goal = '', answer = '', status = '';
  bool get busy => _token != null || applying;
  WorkPhase phase = WorkPhase.idle;

  void _update() {
    if (!_disposed) notifyListeners();
  }

  void clear() {
    if (busy) return;
    _historySearch.clear();
    _viewGeneration++;
    _image = null;
    _turnImageName = null;
    _record = {};
    _turnReference = null;
    removeReference();
    _workspace = null;
    _file = null;
    turns = [];
    steps = [];
    goal = '';
    answer = '';
    status = '';
    _failure = null;
    _record = {};
    _update();
  }

  Future<void> open(CommissionWorkspace workspace, String file) async {
    if (busy) return;
    final rows = await workspace.conversation(file);
    if (_disposed || busy) return;
    clear();
    _workspace = workspace;
    _file = file;
    turns = rows;
    _update();
  }

  Future<void> send(
    String text, {
    bool lookup = false,
    String? revisedFrom,
    String? revisedTurnId,
    CommissionWorkspace? source,
  }) async {
    if (busy || choosingReference || text.trim().isEmpty && _image == null) return;
    draft = null;
    draftBase = null;
    final token = GenerationCancellationToken();
    _token = token;
    _lookup = lookup;
    phase = WorkPhase.planning;
    if (goal.isNotEmpty && !lookup) {
      turns = [...turns, currentTurn];
    }
    _record = {};
    _turnReference = null;
    _turnImageName = lookup ? null : _image?.name;
    if (lookup) {
      removeReference();
      turns = [];
      _file = null;
      _workspace = null;
    }
    _details = WorkTurnDetails();
    steps = [];
    goal = text.trim().isEmpty ? '看看这张图片，告诉我你看到了什么。' : text.trim();
    answer = '';
    status = '正在规划';
    _failure = null;
    _update();
    try {
      final workspace =
          source ?? await CommissionWorkspace.open();
      token.throwIfCancelled();
      if (_workspace != null && !_workspace!.sameLocation(workspace)) {
        turns = [];
        _file = null;
        _historySearch.clear();
      }
      _workspace = workspace;
      final snapshot = await _reference?.read();
      token.throwIfCancelled();
      _turnReference = snapshot?.receipt;
      String? proposal;
      answer = await CommissionSession.run(
        reference: snapshot,
        image: lookup ? null : _image,
        proposeEdit: snapshot == null ? null : (text) { proposal = text; },
        workspace: workspace,
        goal: goal,
        client: _client,
        config: config,
        db: db,
        details: _details,
        onDetails: _update,
        previousTask: _file,
        revisedFrom: revisedFrom,
        revisedTurnId: revisedTurnId,
        onRecord: (row) => _record = row,
        historySearch: _historySearch,
        recentContext: lookup,
        cancel: token,
        chatBusy: chatBusy,
        onRecordCreated: (name) => _file = name,
        onPhase: (value) {
          phase = switch (value) {
            CommissionPhase.tool => WorkPhase.tool,
            CommissionPhase.composing => WorkPhase.composing,
            CommissionPhase.planning => WorkPhase.planning,
          };
          _update();
        },
        progress: (message) {
          status = message;
          if (steps.isEmpty || steps.last != message) steps.add(message);
          _update();
        },
      );
      token.throwIfCancelled();
      if (_record['state'] != 'waiting_for_user') _image = null;
      if (_record['state'] != 'waiting_for_user' && proposal != null && !token.isCancelled) {
        draftBase = snapshot;
        draft = proposal;
      }
      status = CommissionThread.status({..._record, 'researchEnd': _details.researchEnd});
    } catch (e) {
      _failure = token.isCancelled ? null : workErrorReason(e);
      status = token.isCancelled ? '已停止' : '工作未完成 · $_failure';
    } finally {
      _details.finish();
      _token = null;
      phase = WorkPhase.idle;
      if (!_disposed && _supplements.isNotEmpty) {
        final next = queuedText;
        _supplements.clear();
        status = '已按新要求调整';
        final base = _record['orderGoal'] as String? ??
            (revisedFrom == null ? goal : '$revisedFrom\n用户补充：$goal');
        await send(next, source: _workspace ?? source, revisedFrom: base,
            revisedTurnId: _record['id'] as String?);
      } else {
        _update();
      }
    }
  }

  void stop() {
    _supplements.clear();
    _token?.cancel();
    _update();
  }

  @override
  void dispose() {
    _disposed = true;
    _image = null;
    removeReference();
    _historySearch.clear();
    stop();
    _client.close();
    super.dispose();
  }
}
