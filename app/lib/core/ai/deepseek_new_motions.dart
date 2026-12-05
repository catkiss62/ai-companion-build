// 新动作目录。三组同名原生轨迹分别在 DeepseekNewIdle / Reaction / Dance。
// 旧动作和装扮不在这里注册。设置预览与 JEV 使用相同名称。
class DeepseekNewMotions {
  static const idle = ['侧头张望','慢歪头','发呆','无声哼歌','想一想','打哈欠','打盹','把玩狗尾草'];
  static const reactions = <String,String>{
    '挑一下眉':'反问或调侃', '轻摇头':'否认或不同意', '连点两下':'很赞同',
    '缩一下':'被戳中、有点怂', '叹气':'释然或无奈', '害羞低头':'难为情',
    '得意扬头':'小得意', '偷笑':'忍不住笑', '无语':'被噎住', '吓一跳':'突然吃惊',
  };
  static const dance = ['反向摇摆','歪头律动','慢摇'];
}
