/// The owner request, never a tool result or quoted relay, selects the
/// optional, billable topics. No movement is initiated by this class.
class IslandLookRequest {
  IslandLookRequest(this.text);
  final String text;

  late final Set<String> topics = _topics();
  Set<String> _topics() {
    if (RegExp(r'不用看|别看|别查|不要看|不必看|不要识图|不用识图|别识图|不看图').hasMatch(text)) {
      return {};
    }
    if (!RegExp(r'看|瞧|查|地图里|地图上|图上有|识别|识图|描述|欣赏|观察|截图|长什么样|什么样子|长啥样|外观如何|来张|调出|打开|测试').hasMatch(text)) return {};
    return {
      if (text.contains('地图') || text.contains('俯视图')) '地图',
      if (RegExp(r'外观|外形|样子|长什么样|长啥样|街景|第一视角|第一人称截图|地点照片|建筑照片|建筑的照片').hasMatch(text) &&
          !RegExp(r'立绘|形象|皮肤|换装|车模|相册|合影|合照').hasMatch(text)) '样子',
    };
  }

  String? get simpleBuilding {
    if (topics.isEmpty || RegExp(r'去|到|开车|然后|顺便|另外|带话|私信|转告|发给|帮我发|价格|多少|谁|找|预约|如果').hasMatch(text)) {
      return null;
    }
    final all = RegExp(r'(?<![a-zA-Z0-9])B-\d{2,6}(?![a-zA-Z0-9])', caseSensitive: false)
        .allMatches(text).toList();
    return all.length == 1 ? all.first[0]!.toUpperCase() : null;
  }

  late final bool findFish = !RegExp(r'照片|合照|合影|账单|找车|找店|找地|找[一两]?家|找[一两]?个|聊天记录').hasMatch(text) &&
      RegExp(r'找人|找鱼|找朋友|找好友|去找|去见|按(?:鱼名|鱼号|名字)|导航到.{1,16}(?:身边|那[里儿])|去.{1,16}(?:身边|那[里儿])|(?:她|他|朋友|好友).{0,8}在哪|查.{0,10}(?:在哪|位置)|看看.{1,12}在哪').hasMatch(text);
}
