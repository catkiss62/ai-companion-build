part of 'island_service.dart';

// Only a routing hint. The registered plugin tools own the conversation,
// quotation, confirmation and execution of sprite orders.
enum IslandSpriteIntent { topic }

class IslandSprites {
  static final _topic = RegExp('立绘|序列帧|走路动画|行走动画');
  static final _place = RegExp('鱼缸岛|鲸鱼岛|岛上|岛内');
  static IslandSpriteIntent? intent(String text, {bool islandContext = false}) {
    if (!_topic.hasMatch(text) || !(_place.hasMatch(text) || islandContext)) {
      return null;
    }
    if (RegExp('发给我|用生图|在相册|用.{0,6}(?:画风|NovelAI)').hasMatch(text) &&
        !RegExp('走路|序列帧|行走').hasMatch(text)) {
      return null;
    }
    return IslandSpriteIntent.topic;
  }
}
