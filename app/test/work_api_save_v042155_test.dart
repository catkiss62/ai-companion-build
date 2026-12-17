import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(()=>FlutterSecureStorage.setMockInitialValues({}));
  test('retired work settings cannot override the live first profile',() async {
    const storage = FlutterSecureStorage();
    final secure = SecureConfig.forTesting(storage);
    await secure.saveFirstProfile('live-key','https://first.test/v1/chat/completions');
    const retired = 'creative_work_connection_v1';
    await storage.write(key: retired, value: '{"mode":"independent","key":"old","endpoint":"https://work.test"}');
    final live = (await secure.workConnection())!;
    expect(live.apiKey, 'live-key');
    expect(live.endpoint, 'https://first.test/v1/chat/completions');
    await secure.retireWorkCredentials();
    final reopened = SecureConfig.forTesting(storage);
    expect(await reopened.workConnection(profileId: live.id),live);
    expect(await storage.read(key: retired), isNull);
    expect((await storage.readAll()).keys.where((key) => key.startsWith('creative_work_connection_snapshot_v1:')), isEmpty);
  });
}
