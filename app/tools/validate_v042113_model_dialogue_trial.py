"""Isolated model dialogue room wiring and exact user-supplied background."""
from pathlib import Path
from hashlib import sha256
root=Path(__file__).resolve().parents[1]
read=lambda p:(root/p).read_text()
core=[read('lib/core/model_dialogue/'+name+'.dart') for name in (
    'model_dialogue_models','model_dialogue_repository','model_dialogue_prompt',
    'model_dialogue_gateway','model_dialogue_controller')]
# +358 authorizes shared memory and explicit end-of-room archiving. Participant
# gateway isolation remains mandatory; ordinary extraction/worldbooks stay out.
for s in core:
    for forbidden in ("import '../relationship/", "import '../personality/",
                      "import '../immersive/", 'applyPostTurnThought', 'jsonCompletion('):
        assert forbidden not in s,forbidden
repo,prompt,gateway,controller=core[1:]
assert 'SqliteSettingsReader.read' in repo and 'ticket.fence.matches(txn)' in repo
assert 'room.requestId!=ticket.requestId' in repo
assert 'cancellation.isCancelled' in repo and 'beforeCommit' in repo
assert "'model_dialogue_room_v1:'" in repo and "'model_dialogue_message_v1:'" in repo
assert 'import' not in prompt.replace("import 'dart:convert';",'').replace("import 'model_dialogue_models.dart';",'').replace("import 'model_dialogue_time.dart';",'')
assert 'attempt<=2' in gateway and gateway.count('client.streamChat(')==1
for name in ('endpoint.apiKey','endpoint.endpoint','endpoint.model','endpoint.provider'):
    assert name in gateway,name
assert 'FinalReplyRoute(' not in gateway and 'fallback' not in gateway.lower().split('class modeldialoguegateway')[1]
for lane in ('first', 'second'):
    assert f'read{lane.capitalize()}Profile()' in gateway
    assert f'apiKey:{lane}.apiKey' in gateway and f'endpoint:{lane}.endpoint' in gateway
assert "'chat_turn_lease'" in controller and 'cancelTicket' in controller
page=read('lib/features/model_dialogue/model_dialogue_page.dart')
assert 'Live2D' not in page and 'ChatPortraitStage' not in page
assert 'setImmersiveChatPageVisible(true)' in page and 'setImmersiveChatPageVisible(false)' in page
assert "'assets/model_dialogue/background.jpg'" in page
assert sha256((root/'assets/model_dialogue/background.jpg').read_bytes()).hexdigest()=='2108cb1b63383f26dd5414a805c1bace8fd72d37790cbbb885d55f194da75e63'
chat=read('lib/features/chat/chat_page.dart')
# Both layouts provide a direct shortcut to the one original lobby.
entries = chat.split('List<Widget> _commonPanelEntries(', 1)[1].split('  Future<void> ', 1)[0]
assert chat.count("..._commonPanelEntries(dialogContext, pageContext, balance)") == 2
assert chat.count("title: '模型对谈'") == 1
assert "title: '模型对谈'" in entries and "const ModelDialogueLobbyPage()" in entries
assert "ExpansionTile(" not in entries
workflow=(root.parent/'.github/workflows/system-logic-validation.yml').read_text()
for test in ('model_dialogue_v042113_test.dart','model_dialogue_page_v042113_test.dart'):
    assert test in workflow
assert any(v in read('pubspec.yaml') for v in ('version: 0.42.114+358','version: 0.42.115+359', 'version: 0.42.116+360', 'version: 0.42.117+361', 'version: 0.42.118+362', 'version: 0.42.119+363', 'version: 0.42.120+364', 'version: 0.42.121+365', 'version: 0.42.122+366', 'version: 0.42.123+367', 'version: 0.42.124+368', 'version: 0.42.125+369', 'version: 0.42.126+370', 'version: 0.42.148+392'))
assert '    - assets/model_dialogue/' in read('pubspec.yaml')
print('isolated model dialogue, fixed same-model retry, lifecycle fences and exact background wired')
