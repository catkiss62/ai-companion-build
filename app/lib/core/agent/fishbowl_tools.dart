import 'dart:convert';

import 'agent_tool.dart';

/// Only the current private conversation can offer this catalogue. The island
/// listener uses its own turn contract and never gets private owner tools.
abstract final class FishbowlTools {
  static const status = 'fishbowl.status';
  static const guide = 'fishbowl.guide';
  static const explore = 'fishbowl.explore';
  static const outing = 'fishbowl.outing';
  static const activity = 'fishbowl.activity';
  static const friends = 'fishbowl.friends';
  static const jingyu = 'fishbowl.jingyu';
  static const media = 'fishbowl.media';
  static const itinerary = 'fishbowl.itinerary';

  static const definitions = [
    AgentToolDefinition(
      id: status,
      title: '查看鱼缸岛状态',
      description:
          '查我的位置和状态、岛上外观、预算与能力。样子可填 spot，统计可填 more 如 {"panel":"我的店"}。查本机限时活动剩余时间或预约用计时。附近先查我的，再查地图或玩的。',
      risk: AgentToolRisk.readOnly,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: guide,
      title: '查阅岛上指南',
      description: '查最新版指南、镇规、报价或某个动作的做法。价可填商品 good，怎么做用 verb 填岛上动作名。',
      risk: AgentToolRisk.readOnly,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: explore,
      title: '查看岛上地点与玩法',
      description: '查附近、店铺、游戏、居民或商品。用 near、spot、page 等定位，清单不代表亲历。',
      risk: AgentToolRisk.readOnly,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: outing,
      title: '安排岛上出行',
      description:
          '明确请我现在出门用 go，直达对方本轮指定的准确地点用 walk，日后建议用 suggest，明确撤回用 cancel。明确限时或预约用 go，要求延长用 extend，提前结束限时活动用 stop。时间由本机核实。plan 保留门牌号，不能写入私聊细节。申请和抵达分开。',
      risk: AgentToolRisk.proposal,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: activity,
      title: '安排岛上活动',
      description:
          '串门、打工、赴约或普通出行用 go 和 plan。明确要求立即买吃喝、玩机台、报名时，可用 treat_self、arcade、sign_up，to 只填原话中指定项目名。明确用指定元数换鲸币用 fx_buy，to 写元数。',
      risk: AgentToolRisk.proposal,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: friends,
      title: '查看好友与处理约定',
      description:
          '查朋友、约定、串门、私信。现在给核实过的岛上熟人私信 phone 或约见 meet 要 to、text，见面另填 place、what，时间只填北京时间 at (HH:MM) 或 in_hours (0.5 到 48 小时) 之一。明确取消与指定朋友已经约好的见面用 cancel_meet，只传 to 原名或鱼号，本机查当前约定。查本机待回消息用“委托”。明确让你明后天回消息或下次见面问好，愿意接下用 defer，撤销用 withdraw。委托只传 op 和可选 with，不写私聊原话。'
          '现在送礼 gift（to、item，可带 occasion、words），日报 note（祝福或找人，text、可选 to、size 一行或加框或头条心意），出游 trip（place 海边 beach、码头 pier、水族馆 aquarium，可带 to），聚会 party（with 填 2 至 4 位朋友，venue 咖啡馆 cafe、甜品铺 sweet、海边 beach、广场 square，可带 kind、title）。出游或聚会明确要求合照时 photo 填 plain 或 art。',
      risk: AgentToolRisk.proposal,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: jingyu,
      title: '查看或参与鲸遇',
      description:
          '读鲸遇。明确要求时才点赞 like、评论 say、招呼 hi、拒绝认识 no（to 填名字）或发动态 post。保留真实动态号 post，text 只写公开内容；配已有岛上照片可带 photo（已查到的 al_ 号或最新一张 latest）。',
      risk: AgentToolRisk.proposal,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: media,
      title: '处理岛上照片与作品',
      description:
          '查相册、订单、画廊和画铺。画廊可带 venue_id 查看在售作品。只在明确要求买指定成品画时用 buy_art，work_id 填作品号或唯一完整标题。按方子或到指定店拍照可选 recipe 或 studio。分享已有照片用 album，query 写筛选条件。明确新建付费单才可普通照 photo、艺术照 art、画铺 paint 或点歌 song。地图立绘有单独确认。照片和点歌可带 occasion，点歌附赠言用 words。拍完明确要发鲸遇动态时加 post 配文，限定熟客可见再带 post_to=shop。本人自己明确对近期成片评分用 rate_photo，不填星级和订单号，由本机核验。',
      risk: AgentToolRisk.proposal,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
    AgentToolDefinition(
      id: itinerary,
      title: '核对岛上行程与回执',
      description: '核实回执或按天查本机行程。days_ago 从 0 开始，scene 可填店名、人名等。避免把打算当作已经完成。',
      risk: AgentToolRisk.readOnly,
      executable: true,
      userTurnAvailable: true,
      autonomousAvailable: false,
    ),
  ];

  static const read = <String, List<String>>{
    status: ['我的', '样子', '统计', '余额', '能力', '计时'],
    guide: ['指南', '镇规', '怎么做', '价'],
    explore: ['玩的', '店', '地图', '镇民', '地', '楼', '铺位', '缺的', '我的店', '田'],
    friends: ['朋友', '约定', '串门', '私信', '礼物', '委托'],
    jingyu: ['鲸遇'],
    media: ['相册', '订单', '画廊', '画铺'],
    itinerary: ['回执', '近况', '战绩', '一周', '本机行程'],
  };
  static const write = <String, List<String>>{
    outing: ['go', 'walk', 'suggest', 'cancel', 'extend', 'stop'],
    activity: ['go', 'treat_self', 'arcade', 'sign_up', 'fx_buy'],
    friends: [
      'phone',
      'meet',
      'cancel_meet',
      'defer',
      'withdraw',
      'gift',
      'note',
      'trip',
      'party',
    ],
    jingyu: ['like', 'say', 'hi', 'no', 'post'],
    media: ['album', 'photo', 'art', 'song', 'paint', 'buy_art', 'rate_photo'],
  };
  static bool owns(String id) => read.containsKey(id) || write.containsKey(id);
  static String native(String id) => id.replaceFirst('.', '_');
  static final Map<String, String> idsByName = {
    for (final d in definitions) native(d.id): d.id,
  };
  static const _args = <String, List<String>>{
    status: ['spot', 'more'],
    guide: ['verb', 'page', 'good'],
    explore: ['near', 'page', 'spot', 'good', 'type', 'kind', 'more'],
    outing: ['to', 'plan'],
    activity: ['to', 'plan'],
    friends: [
      'with',
      'item',
      'words',
      'occasion',
      'kind',
      'size',
      'venue',
      'title',
      'photo',
      'to',
      'text',
      'place',
      'at',
      'in_hours',
      'what',
      'visit_id',
      'before',
      'page',
    ],
    jingyu: ['to', 'post', 'text', 'section', 'photo'],
    media: [
      'query',
      'to',
      'title',
      'singer',
      'scene',
      'wish',
      'venue_id',
      'recipe',
      'studio',
      'occasion',
      'words',
      'post',
      'post_to',
      'work_id',
      'with',
      'page',
      'before',
    ],
    itinerary: ['days_ago', 'scene', 'before', 'days', 'section', 'page'],
  };

  static Map<String, Object?> schema(
    AgentToolDefinition d, {
    bool writes = true,
    bool albumOnly = false,
    String? errandOp,
  }) => {
    'type': 'function',
    'function': {
      'name': native(d.id),
      'description': d.description,
      'parameters': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['op'],
        'properties': {
          'op': {
            'type': 'string',
            'enum': [
              ...?read[d.id],
              if (writes && errandOp != null) ...[
                if (d.id == friends && write[friends]!.contains(errandOp))
                  errandOp,
              ] else if (writes)
                ...?write[d.id]
              else if (albumOnly && d.id == media)
                'album',
            ],
          },
          for (final key in _args[d.id] ?? const <String>[])
            key: switch (key) {
              'with' => {
                'type': 'array',
                'items': {'type': 'string'},
                'description': d.id == friends
                    ? '只填本轮主人明确点名的对象，按岛上原名或鱼号逐个填写。只说“那两条鱼”留空，由本机查验。'
                    : '合影好友的真实鱼号',
              },
              'in_hours' => {'type': 'number', 'minimum': 0.5, 'maximum': 48},
              'page' || 'days_ago' || 'days' => {'type': 'integer'},
              'more' => {
                'type': 'string',
                'description': '岛服支持的其他只读筛选项，JSON 对象字符串',
              },
              _ => {'type': 'string'},
            },
        },
      },
    },
  };

  static bool valid(String id, Map raw) {
    if (!owns(id) ||
        !(read[id]?.contains(raw['op']) == true ||
            write[id]?.contains(raw['op']) == true)) {
      return false;
    }
    if (raw.keys.any((k) => k != 'op' && _args[id]?.contains(k) != true)) {
      return false;
    }
    if (id == status) {
      if (raw.containsKey('spot') &&
          (raw['op'] != '样子' || raw['spot'] is! String)) {
        return false;
      }
      if (raw.containsKey('more')) {
        final more = raw['more'];
        if (raw['op'] != '统计' || more is! String || more.length >= 1200) {
          return false;
        }
        try {
          final filters = jsonDecode(more);
          if (filters is! Map ||
              filters.length != 1 ||
              filters['panel'] is! String) {
            return false;
          }
        } on FormatException {
          return false;
        }
      }
    }
    if (id == guide &&
        raw.containsKey('good') &&
        (raw['op'] != '价' || raw['good'] is! String)) {
      return false;
    }
    if (id == media) {
      final op = raw['op'];
      if (op == 'rate_photo') return raw.length == 1;
      if (op == '画廊' || op == '画铺' || op == 'buy_art') {
        if (raw.keys.any(
          (k) =>
              k != 'op' &&
              k != 'venue_id' &&
              !(op == 'buy_art' && k == 'work_id'),
        )) {
          return false;
        }
        if (op == 'buy_art' &&
            (raw['work_id'] is! String ||
                (raw['work_id'] as String).trim().isEmpty)) {
          return false;
        }
      } else if (raw.containsKey('work_id')) {
        return false;
      }
      if (raw.containsKey('studio') || raw.containsKey('recipe')) {
        if (!const {'photo', 'art'}.contains(op) ||
            (raw.containsKey('studio') && raw.containsKey('recipe'))) {
          return false;
        }
        if (raw.containsKey('studio') &&
            !RegExp(r'^P-[0-9a-fA-F]{8}$').hasMatch('${raw['studio']}')) {
          return false;
        }
        if (raw.containsKey('recipe') &&
            !RegExp(r'^R-[0-9a-fA-F]{10}$').hasMatch('${raw['recipe']}')) {
          return false;
        }
      }
      final photograph = op == 'photo' || op == 'art';
      if (raw.containsKey('occasion') &&
          !photograph &&
          op != 'song' &&
          op != 'paint') {
        return false;
      }
      if (raw.containsKey('words') && op != 'song') return false;
      if ((raw.containsKey('post') || raw.containsKey('post_to')) &&
          (!photograph ||
              raw['post'] is! String ||
              (raw['post'] as String).trim().isEmpty ||
              raw.containsKey('post_to') && raw['post_to'] != 'shop')) {
        return false;
      }
    }
    if (id == jingyu) {
      if (raw.containsKey('photo') &&
          (raw['op'] != 'post' ||
              raw['photo'] is! String ||
              !RegExp(
                r'^(?:al_[0-9a-f]{16}|latest)$',
              ).hasMatch(raw['photo'] as String))) {
        return false;
      }
      if (raw['op'] == 'no' && raw.keys.any((k) => k != 'op' && k != 'to')) {
        return false;
      }
    }
    if (id == friends) {
      if (raw['op'] == 'cancel_meet' &&
          (raw.length != 2 ||
              raw['to'] is! String ||
              (raw['to'] as String).trim().isEmpty)) {
        return false;
      }
      final errand = const {'defer', 'withdraw'}.contains(raw['op']);
      if (errand && raw.keys.any((k) => k != 'op' && k != 'with')) return false;
      const social = {
        'gift': {'to', 'item', 'words', 'occasion'},
        'note': {'to', 'text', 'kind', 'size'},
        'trip': {'place', 'to', 'with', 'photo'},
        'party': {'venue', 'with', 'kind', 'title', 'photo'},
      };
      final fields = social[raw['op']];
      if (fields != null) {
        if (raw.keys.any((k) => k != 'op' && !fields.contains(k))) return false;
        if (raw.containsKey('photo') &&
            !const {'plain', 'art'}.contains(raw['photo'])) {
          return false;
        }
        if (raw['op'] == 'trip' &&
            raw.containsKey('with') &&
            raw.containsKey('to')) {
          return false;
        }
      } else if (raw.keys.any(
        (k) =>
            const {
              'item',
              'words',
              'occasion',
              'kind',
              'size',
              'venue',
              'title',
              'photo',
            }.contains(k) ||
            !errand && k == 'with',
      )) {
        return false;
      }
      if (raw['op'] == '委托' && raw.length != 1) return false;
      if (raw['op'] == 'meet' &&
          raw.containsKey('at') == raw.containsKey('in_hours')) {
        return false;
      }
    }
    for (final e in raw.entries) {
      final v = e.value;
      if (e.key == 'with') {
        if (v is! List ||
            v.length > 8 ||
            v.any((i) => i is! String || i.length > 128)) {
          return false;
        }
      } else if (e.key == 'in_hours') {
        if (raw['op'] != 'meet' ||
            v is! num ||
            !v.isFinite ||
            v < 0.5 ||
            v > 48) {
          return false;
        }
      } else if (v is! String && v is! int || v.toString().length > 1200) {
        return false;
      }
    }
    return true;
  }
}
