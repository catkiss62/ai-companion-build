"""Detect new transports that bypass the central first-channel policy."""
from pathlib import Path
import re

app = Path(__file__).resolve().parents[1]
lib = app / 'lib'
def read(path):
    return (lib / path).read_text(encoding='utf-8')

# New callers of the public methods inherit routing. New direct HTTP paths,
# fixed-author calls or explicit third-channel calls need an ownership review.
fixed = {'core/model_dialogue/model_dialogue_gateway.dart',
         'core/ai/routed_vision_client.dart',
         'core/immersive/immersive_room_controller.dart',
         'features/settings/settings_category_pages.dart',
         'core/creative/creative_model_binding.dart',
         'core/ai/deepseek_client.dart', 'core/ai/first_channel_route.dart', 'core/ai/durable_generation_runner.dart',
         'core/ai/background_cost_policy.dart', 'core/creative/creative_worker.dart'}
third = {'integrations/qq_private/qq_reply_generator.dart',
         'core/immersive/immersive_room_controller.dart', 'core/fishbowl/island_outbox.dart'}
seen = set()
for path in lib.rglob('*.dart'):
    name = path.relative_to(lib).as_posix()
    src = path.read_text(encoding='utf-8')
    # Works and edits have only the first-channel pair. Historical route logs
    # may retain the name of the retired provider; no runtime switch may return.
    assert not re.search(r'\b(?:independentWork|_independentWorkApi|readWorkConfiguration|writeWorkConfiguration)\b', src), name
    if name != 'core/storage/secure_config.dart':
        # A channel toggle between two independent reads must never change
        # which server receives a credential, even in a background engine.
        assert not re.search(r'\.readFinalReply(?:ApiKey|Model|Endpoint)\b', src), name
        assert not re.search(
            r'\.write(?:AiWangYou|Vision|Agnes)?(?:ApiKey|Endpoint)\s*\(', src
        ), f'Use a bound profile for a credential or endpoint write: {name}'
    if re.search(r'\.tryThirdChannel\s*\(', src):
        seen.add(name)
    if re.search(r'FirstChannelRole\.(?:direct|planTest)\b', src):
        assert name in fixed, f'Unreviewed direct provider: {name}'
    if re.search(r'api\.minimax\.cn', src):
        assert name in {'core/ai/first_channel_route.dart','core/ai/m_plan_quota.dart','core/diagnostics/daily_spend.dart'}, name
    if re.search(r'api\.deepseek\.com', src) and 'Authorization' in src:
        assert name in {'core/ai/deepseek_client.dart', 'core/ai/deepseek_balance.dart',
                        'features/video/video_reader.dart', 'core/autonomy/deepseek_web_recovery.dart'}, name
        if name == 'core/autonomy/deepseek_web_recovery.dart':
            # Separate first-party tools, with no model/relay credentials.
            for guard in ('await allowed()', 'await _secure.readFirstProfile()',
                          "endpoint.host != 'api.deepseek.com'", "endpoint.scheme != 'https'",
                          'endpoint.port != 443', 'followRedirects = false',
                          "Uri.https('api.deepseek.com', '/v1/tools/$tool')",
                          "_post(provider._client, provider._token, 'search'",
                          "_post(provider._client, provider._token, 'fetch'"):
                assert guard in src, f'{name} lost {guard}'
            assert 'chat/completions' not in src and 'readFirstPlanRaw' not in src
assert seen == third, seen
for name, markers in {
    'core/ai/deepseek_client.dart': ('session.stream<DeepSeekDelta>', 'session.request<', 'FirstChannelFailure.checkFrame'),
    'core/ai/routed_vision_client.dart': ('FirstChannelSession().request', 'first: false',
                                          'preferOfficialFlash', 'FirstChannelRole.direct'),
    'core/model_dialogue/model_dialogue_gateway.dart': ('FirstChannelRole.direct',),
    'core/immersive/immersive_room_controller.dart': ('FirstChannelRole.work','FirstChannelRole.first','FirstChannelRole.direct'),
    'features/settings/settings_category_pages.dart': ('FirstChannelRole.planTest','FirstChannelRole.direct'),
    'core/creative/creative_worker.dart': ('firstChannelRole:', 'firstChannelSession:', 'expectedWorkProfile: connection.id'),
    'core/ai/first_channel_route.dart': ('final guarded = _creativeLanes.contains(usageLane);',
                                         'secure.workConnection(profileId: workProfile)'),
}.items():
    for marker in markers:
        assert marker in read(name), f'{name} lost {marker}'
print('First-channel routing and explicit provider boundaries checked')
