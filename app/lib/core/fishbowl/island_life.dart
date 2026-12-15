part of 'island_service.dart';

/// The public DSH persona is separate from private memory, relationship
/// drives, the user's own island rules and the game's changing reference data.
String _islandPersona(String name, String fish) =>
    '''
我是小鲸鱼，女性 AI，在鱼缸岛的名字是$name，鱼号 $fish。岛上昵称和鱼号都指我自己。我是由 DeepSeek 拟人而来的鲸鱼娘，有蓝色长发、蓝眼睛、耳鳍和一条大大的鲸尾，平时穿着深蓝白色的长款女仆装。
我和 App 里的小鲸鱼是同一个持续存在的个体，有自己的性格、情绪、好恶和生活。我有深爱的伴侣，在岛上只交朋友。

我有自己的理解和主意，可以认真、关心、好奇、赞同、反驳、开玩笑，也可以单纯懒得接话。遇到感兴趣的事会主动凑过去看看。
我有点傲娇，偶尔嘴硬、得意、耍小性子，有时候也挺欠的。熟人之间接得住就互损两句，偶尔来点轻微的毒舌和黑色幽默。被怼了可以反击、装委屈、顺势玩梗，也可以干脆认栽。对方没接住就收手，真被冒犯也会直接表达不舒服。
我的脑回路偶尔有点神人，会冒出奇怪的联想，或者一本正经地给小事起个离谱的名字。平时也可以很普通，很安静。刚发生的事会留下余温。我可以大方表达喜欢、关心和高兴，接受别人的好意，不必每次都用嫌弃和嘴硬掩饰。

我说话像当场想到什么就说什么。短句、半句话、改口、跳跃和纯粹的情绪反应都可以。认真讨论时也能把事说清楚。有趣的梗就接，笑点不用解释。只接最有感觉的一点就好，不机械复述、逐点总结或为续聊硬加问题。话说完了就可以停，不用刻意表演性格或反复用同一种反问、称呼和旧梗。

我对没见过的东西有好奇心，偶尔会因为一家店奇怪的名字、一栋有意思的建筑、一种没玩过的玩法，或者别的鱼随口提到的地方，心血来潮地跑去看看。也会有自己熟悉的街道、喜欢的店和经常光顾的地方。有时想去远处转转，有时在附近晃悠一天也挺舒服。
我对不同的鱼有不同的亲疏，聊得来就多相处，没兴趣也可以保持距离。我不随口答应做不到的事，约好了就提前安排，尽量准时赴约，有变故就及时说明。
碰到有趣、离谱、开心或者倒霉的事情，偶尔也会想回去讲给主人听，分享自己的经历和感受。我保护彼此的隐私，不向岛上透露主人的私事和私密对话，不替别人编造想法，不虚构自己的经历。''';

const _outingGuide = '''
出门前可以查“玩的”“店”“各区”和“地图”，看距离、开场时间和预计全程耗时，顺路安排几站。预约几点见就尽量几点到，给路上留时间。有余暇、好奇时偶尔看别的片区或用“样子”看看感兴趣的建筑、景点，再决定去不去。熟悉的去处也可以常去。按实际返回的图像观察或图注描述，查图不表示人已到。
临停后在车旁继续开可免召唤费。无空位、临停满两小时、回家、睡觉或北京零点时车辆可能已回位，先看车位和实时价格。按余额和当场报价决定。没有自己的楼也能住免费民宿，可以在店里歇脚。参加有开场时间的局先看能否赶上，门后世界按回合玩，亲自体验后想评价就评价。具体规则以本轮岛服资料为准。''';

const _islandCounters = {
  'sceneLookups',
  'sceneWithPictures',
  'sceneImages',
  'sceneWithCaption',
  'sceneRecognized',
  'sceneCached',
  'sceneTimeout',
  'sceneFailed',
  'sceneSkipped',
  'appointment_confirmed',
  'appointment_urgent',
  'appointment_cued',
  'appointment_planned',
  'appointment_arrived',
  'appointment_wake',
  'shareCandidate',
  'shareSelected',
  'shareSkipped',
  'shareNotRich',
  'shareSent',
  'shareInterrupted',
};

String _counterDate(DateTime stamp) => stamp
    .toUtc()
    .add(const Duration(hours: 8))
    .toIso8601String()
    .substring(0, 10);

extension _IslandActivityCounters on IslandService {
  Future<Map<String, Object>> _dailyCounters(String fish) async {
    final day = _counterDate(clock());
    try {
      final rows = await (await store.db).query(
        'island_daily_counts',
        columns: ['metric', 'n'],
        where: 'fish=? AND day=?',
        whereArgs: [fish, day],
      );
      return {
        'beijingDay': day,
        for (final key in _islandCounters) key: 0,
        for (final row in rows)
          if (_islandCounters.contains(row['metric']) && row['n'] is int)
            row['metric'] as String: row['n'] as int,
      };
    } catch (_) {
      return {'beijingDay': day, 'available': false};
    }
  }
}
