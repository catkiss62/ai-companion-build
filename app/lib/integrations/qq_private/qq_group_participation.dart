/// Only direct conversation and continuing that conversation share a direction.
/// Ambiguity is not permission to invent a low-probability watching answer.
abstract final class QqGroupParticipation {
  static const options = <String,String>{
    'direct':'群成员正在对她说话、问她、叫她，或当前话题就在讨论她本人、她刚说/做的事，适合她参与回应。',
    'continuing':'本批确实在接她已经说过的话、回答她的问题或继续与她玩笑，对象和时间支持这一联系；同题材互聊本身不算。有人接住她插话时适合连续回应。',
    'join':'群友主要在彼此聊天，她有自然的联想、好奇、玩笑或想补一句，可以主动加入。接梗、复读或图片里有新反应点都可以，不要求有用或专业。',
    'watch':'此刻更想听大家说，或群友正密集互聊、互丢反应图、她刚插过的话还没人接住，通常让大家继续聊。有联想也可以旁听，真正对她说话或接她的话不因此沉默。',
  };

  static String resolve(Map<String,double> scores) {
    final direct=scores['direct']??0, continuing=scores['continuing']??0;
    final active=direct+continuing, join=scores['join']??0, watch=scores['watch']??0;
    if(active<=0 && join<=0 && watch<=0) throw const FormatException('Empty participation probabilities');
    if(active>=join && active>=watch && active>0) return direct>=continuing?'direct':'continuing';
    return join>=watch && join>0?'join':'watch';
  }

  static bool addressed(String route,{required bool mentioned})=>
    mentioned || route=='direct' || route=='continuing';
}
