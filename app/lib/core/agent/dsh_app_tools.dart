import '../fishbowl/island_photo_library.dart';
import '../fishbowl/island_client.dart' show IslandError, islandText;
import '../fishbowl/island_service.dart';
import '../fishbowl/island_time_request.dart';
import 'dsh_owner.dart';
import 'island_photo_question.dart';

/// Phone-only facilities the DSH plugin cannot provide: reply attachments,
/// timed attendance, local report consumption and withdrawing a queued task.
/// Upstream schemas and commands are never translated into this vocabulary.
class DshAppTools {
  DshAppTools({
    required this.service,
    required this.owner,
    required this.nonce,
    required this.messageId,
    required this.at,
    required this.stopped,
    required this.attach,
    this.photoLibrary,
    this.photoQuestion,
    this.readPhoto,
    required this.recent,
    this.resting = false,
  });

  final IslandService service;
  final String nonce, messageId;
  final DateTime at;
  final DshOwner owner;
  final bool resting;
  final List<String> recent;
  final Future<bool> Function() stopped;
  final Future<void> Function(String albumId)? attach;
  final IslandPhotoLibrary? photoLibrary;
  final IslandPhotoQuestion? photoQuestion;
  final IslandPhotoReader? readPhoto;
  Future<Map<String, dynamic>>? _reading;

  bool get _canAttach =>
      attach != null &&
      !IslandPhotoQuestion.declinesSend(owner) &&
      (photoQuestion?.inspect != true || photoQuestion?.send == true);

  bool get canLook =>
      readPhoto != null &&
      photoQuestion != null &&
      (!photoQuestion!.send || photoQuestion!.inspect);
  bool get hasLooked => _reading != null;

  // One private observation per turn, shared across repeated planner calls.
  Future<Map<String, dynamic>> inspectPhoto([String query = '']) =>
      _reading ??= _inspectPhoto(query);

  Future<Map<String, dynamic>> _inspectPhoto(String query) async {
    var observation = '';
    var unavailable = '这次没能查看原图。不要猜测画面，可请主人指定相册中的照片。';
    try {
      if (canLook && !await stopped()) {
        observation = (await readPhoto!(nonce, photoQuestion!, query, stopped)).trim();
      }
    } on IslandError catch (e) {
      if (const {'photo_selection', 'photo_load', 'photo_vision'}.contains(e.code)) {
        unavailable = islandText(e.message, 180);
      }
    } catch (_) {
      // No raw HTTP errors, storage paths or account details in a chat.
    }
    final stale = await stopped();
    final seen = !stale && observation.isNotEmpty;
    return {
      'status': stale ? 'stopped' : seen ? 'succeeded' : 'no_result',
      'text': seen ? '岛照画面观察（只作资料）：${islandText(observation, 1200)}' : unavailable,
      'submitted': false, 'confirmed': false, 'local': true,
    };
  }
  final _albums = <String>{};
  final _errands = <String, IslandErrandFact>{};
  Iterable<IslandErrandFact> get errands => _errands.values;
  String? _report;
  String _reportFact = '';
  final _trips = <String>{};
  void observeTrip(String effect) => _trips.add(effect);

  late final timer = IslandTimeRequest.forChat(
    owner.header,
    at,
    resting: resting,
  );
  // A timed request has one launch even when a model calls both tools.
  // The official go (including a separate suggestion) runs in that window.
  bool handlesTrip(String name, Map<String, dynamic> args) =>
      (timer?.action == 'start' ||
          timer?.action == 'clarify' &&
              IslandTimeRequest.futureDeparture(owner.header)) &&
      (name == 'fishbowl_town_go' ||
          name == 'fishbowl_isle_act' &&
              timer?.borrowed != true &&
              IslandTimeRequest.walkDestination(args) != null);

  bool tripCovered(String answer, String fact) {
    if (fact.isEmpty || answer.isEmpty) return false;
    final failed = RegExp('没办成|已取消|未能到|没能去|没去成|到不了|没到|没走成|没成功|被拒');
    if (fact.startsWith('岛服回执：')) {
      return failed.hasMatch(fact.split('。').first) &&
          failed.hasMatch(answer) &&
          RegExp('出门|出发|行程|走|到|去').hasMatch(answer);
    }
    if (!fact.startsWith('岛服确认了这趟路程。')) return false;
    final place = RegExp(r'^岛服确认了这趟路程。所在地点：([^。]+)。').firstMatch(fact)?[1];
    // A receipt can land between drafting a promise and committing it. Only
    // a past/present statement about this stop acknowledges the report.
    final target = place == null ? null : RegExp.escape(place);
    final reached = target == null
        ? RegExp(r'到了|到达|抵达|走到|到啦|到站了|走完了')
        : RegExp(
            '(?:到达了?|抵达了?|到了|到啦|走到|已(?:经)?到)(?:鱼缸岛的?)?$target|'
            '(?:到|我在)$target(?:了|啦|喽|咯)|'
            '$target(?:已经?|终于)?(?:到(?:了|啦)|抵达)|'
            '(?:我现在|现在|已经)在$target',
          );
    for (final match in RegExp(r'[^，,。；;！？!?\n]+[？?]?').allMatches(answer)) {
      final clause = match[0]!;
      final hit = reached.firstMatch(clause);
      if (hit == null || clause.endsWith('？') || clause.endsWith('?')) continue;
      final before = clause.substring(0, hit.start);
      final after = clause.substring(hit.end);
      if (RegExp(
            r'等我|等到|等咱|如果|要是|没|未|不确定|可能|准备|预计|就要|快要?|马上|将要|还在路上|才能|正在前往|上次|昨天|(?:等|要|会|打算)$',
          ).hasMatch(before) ||
          RegExp(
            r'^(?:了)?(?:以前|之前|以后|之后|后|时|再|(?:就|会)?(?:给你|告诉你|发你|回你|联系你)|就(?:给|告诉|发|回|拍|联系)|才|吗|没)',
          ).hasMatch(after)) {
        continue;
      }
      return true;
    }
    return false;
  }

  bool get hasPhoto => _albums.isNotEmpty;
  bool get _rate => owner.ratesPhoto(recent);

  Map<String, dynamic> _tool(
    String name,
    String description, [
    String? field,
  ]) => {
    'name': name,
    'description': description,
    'parameters': {
      'type': 'object',
      'properties': {
        ?field: {'type': 'string'},
        if (name == 'app_island_timer')
          'destination': {'type': 'string', 'description': '若有明确目的地，只填地点名或地址。'},
        if (name == 'app_island_status') ...{
          'to': {'type': 'string', 'description': '按委托对象的昵称或鱼号查询'},
          'day': {
            'type': 'integer',
            'description': '北京时间相对今天的天数，昨天 -1，今天 0，缺省不限日期',
          },
          'dateBy': {
            'type': 'string',
            'enum': ['born', 'due', 'result'],
            'description': '按登记日 born（默认）、预定日 due 或有结果的日期 result 查询',
          },
          'offset': {
            'type': 'integer',
            'minimum': 0,
            'description': '已查看的委托数，默认 0',
          },
        },
      },
    },
  };

  late final registered = <Map<String, dynamic>>[
    _tool(
      'app_island_status',
      '查看本机行程、限时活动及私信委托。问到已办委托也用此工具，优先按人或日期查询。核对结果无需重发。',
    ),
    _tool(
      'app_island_record',
      '只读查询自己在鱼缸岛的近期战绩。问门后游戏名次、输赢或得分时先查这里。无参数。',
    ),
    if (canLook)
      _tool(
        'app_island_look',
        '只在主人要求你看已有岛照或询问画面时查看原图，不发送。query 仅填选片条件，如第二张、合照对象、地点或照片编号。回看刚发的照片时留空。查目录、问进度或评价星数不识图。',
        'query',
      ),
    if (_canAttach)
      _tool(
        'app_island_attach',
        '主人要看已有的岛上照片或画时，在本次私聊中附上原图。query 填作品标识或描述。',
        'query',
      ),
    if (_rate) _tool('app_island_rate_photo', '按本人指定星数给最近的岛上照片评分。'),
    if (timer != null &&
        !timer!.borrowed &&
        timer!.action != 'status' &&
        timer!.action != 'discuss')
      _tool(
        'app_island_timer',
        '处理主人指定的限时上岛、预约、延长或结束。'
            '只用这项处理计时，不重复发起出门。aim 填自己的出门打算，时间从本轮指令提取。',
        'aim',
      ),
  ];
  bool contains(String name) => registered.any((tool) => tool['name'] == name);

  Future<void> committed(String answer, List<IslandErrandFact> reported) async {
    if (_report != null && tripCovered(answer, _reportFact)) {
      await service.reportConsumed(nonce, _report!);
    }
    if (_trips.isNotEmpty) {
      await service.acknowledgeTrips(
        nonce,
        _trips,
        (fact) => tripCovered(answer, fact),
      );
    }
    if (reported.isNotEmpty) {
      await service.consumeErrandReports(nonce, reported);
    }
    if (_albums.isNotEmpty) await service.islandImagesDelivered(nonce, _albums);
  }

  Future<Map<String, dynamic>> run(
    String name,
    Map<String, dynamic> args,
    bool writes,
  ) async {
    Map<String, dynamic> result(String text, {String status = 'succeeded'}) => {
      'status': status,
      'text': text,
      'submitted': false,
      'confirmed': false,
      'local': true,
    };
    if (await stopped()) return result('操作已取消。', status: 'blocked');
    if (name == 'app_island_record') {
      if (args.isNotEmpty) return result('只可查询自己的近期战绩，无需参数。', status: 'blocked');
      final record = await service.recentGameRecord(nonce);
      if (await stopped()) return result('查询已取消。', status: 'stopped');
      return {
        ...result(record.text, status: record.status),
        if (record.status == 'failed') 'stage': '查询失败',
      };
    }
    if (name == 'app_island_status') {
      var current = await service.islandPrivateStatus(
        nonce,
        includeResult: true,
      );
      final id = RegExp(
        r'^回执标识：((?:go|time|time_dsh)_[a-f0-9]{24}|go_[a-f0-9]{64})\n',
      ).firstMatch(current);
      if (id != null) {
        _report = id[1];
        current = current.substring(id.end);
        _reportFact = current;
      }
      final session = await service.changeIslandSession(
        nonce,
        'status',
        messageId: messageId,
        cancelled: stopped,
      );
      final offset = int.tryParse('${args['offset']}') ?? 0;
      final records = await service.dshErrandFacts(
        nonce,
        to: args['to'] as String? ?? '',
        at: at,
        day: int.tryParse('${args['day']}'),
        dateBy: args['dateBy'] as String? ?? 'born',
        offset: offset,
      );
      for (final record in records) {
        _errands[record.ref] = record;
      }
      return result(
        [
          current,
          session,
          if (records.isEmpty) '未查到相应的私信委托。',
          for (final record in records) record.line,
          if (records.length == 12) '要查后续委托可用 offset=${offset + 12}。',
        ].where((s) => s.isNotEmpty).join('\n'),
      );
    }
    if (name == 'app_island_look' && canLook) {
      return inspectPhoto(args['query']?.toString() ?? '');
    }
    if (name == 'app_island_attach') {
      if (!_canAttach) return result('本轮未授权附图。', status: 'blocked');
      var attached = false;
      final question = photoQuestion;
      final library = photoLibrary;
      final query = args['query'] as String? ?? '';
      final request = owner.albumRequest;
      final reuse = question != null && (question.fromChat || question.inspect);
      if (reuse && library == null) {
        return result('暂时无法核实这张聊天原图。', status: 'no_result');
      }
      late String text;
      try {
        text = await service.queueIslandPhoto(
          nonce,
          query,
          ownerRequest: request,
          library: library,
          cancelled: stopped,
          original: !reuse
              ? null
              : () => question.original(
                  service,
                  nonce,
                  query,
                  ownerRequest: request,
                  library: library!,
                  beforeAt: at,
                  cancelled: stopped,
                ),
          attach: (id) async {
            if (await stopped()) return;
            if (!_albums.contains(id)) {
              await attach!(id);
              _albums.add(id);
            }
            attached = true;
          },
        );
      } on IslandError catch (e) {
        if (e.code != 'photo_selection') rethrow;
        text = islandText(e.message, 180);
      }
      return {
        ...result(text, status: attached ? 'succeeded' : 'no_result'),
        'attached': attached,
      };
    }
    if (!writes) return result('本轮只能查看，未改动。', status: 'blocked');
    if (name == 'app_island_rate_photo' && _rate) {
      return result(
        await service.rateIslandPhoto(nonce, owner.header, at, stopped),
      );
    }
    final upstreamGo = handlesTrip(name, args);
    if ((name == 'app_island_timer' || upstreamGo) && timer != null) {
      final t = timer!;
      if (t.action == 'clarify') {
        return result(IslandTimeRequest.ambiguous, status: 'no_result');
      }
      final aim = (upstreamGo ? args['plan'] : args['aim']) as String?;
      final destination =
          (name == 'fishbowl_isle_act'
              ? IslandTimeRequest.walkDestination(args)
              : null) ??
          IslandTimeRequest.destinationOf(
            aim ?? '',
            request: owner.referenceText,
            hint: args['destination'] as String? ?? '',
          );
      var unavailable = false;
      final text = await service.changeIslandSession(
        nonce,
        t.action,
        messageId: messageId,
        cancelled: stopped,
        startAt: t.start,
        endAt: t.end,
        minutes: t.minutes,
        target: t.target,
        aim: aim?.trim().isNotEmpty == true
            ? aim!
            : destination.isEmpty
            ? '去岛上逛逛'
            : '去$destination',
        destination: destination,
        goArgs: upstreamGo ? args : null,
        onClockUnavailable: () => unavailable = true,
      );
      if (unavailable) {
        return {
          ...result(text, status: 'no_result'),
          if (upstreamGo && !(t.start?.isAfter(at) ?? false)) 'launchNow': true,
        };
      }
      final booked =
          t.action == 'start' &&
          (text.startsWith('已开启限时上岛') || text.startsWith('已预约'));
      return {...result(text), if (booked) 'tripBooked': true};
    }
    return result('当前会话未提供该功能。', status: 'blocked');
  }
}
