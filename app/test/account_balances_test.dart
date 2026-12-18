import 'package:ai_companion_localfirst/features/creative/balance_with_spend.dart';
import 'dart:async';
import 'package:ai_companion_localfirst/core/ai/account_balances.dart';
import 'package:ai_companion_localfirst/core/memory/recall_provider.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:ai_companion_localfirst/features/memory/recall_settings_page.dart';
import 'package:ai_companion_localfirst/features/settings/account_access.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure=SecureConfig.forTesting(const FlutterSecureStorage());
  setUp(()=>FlutterSecureStorage.setMockInitialValues({}));
  test('Beijing account lookup signs only the fixed, empty form using ACS3',()async{
    final r=AccountBalances.billingRequest('example-fake-id','example-fake-secret',
      DateTime.utc(2026,1,2,10),'testnonce');
    expect(r.method,'POST');
    expect(r.url.toString(),'https://business.aliyuncs.com/');
    expect(r.followRedirects,isFalse);
    expect(r.headers['Authorization'],endsWith('Signature=ef7b048af88e5fa9950dd1927987121bdad7cf886634a9ef053ac988a65c63c8'));
    expect(r.headers.toString(),isNot(contains('example-fake-secret')));
    expect(r.bodyBytes,isEmpty);
  });
  test('RAM is device-only, independent of vision and cleared on request',()async{
    await AccountSettings.saveRam('ram-test-id'.replaceAll('-',''),'example-fake-secret');
    int calls=0;
    final client=AccountBalances(clientFactory:()=>MockClient((request)async{
      calls++;
      expect(request.url.host,'business.aliyuncs.com');
      return http.Response('{"AvailableAmount":"14.892","CashAmount":"45","Currency":"CNY"}',200);
    }));
    final first=await client.read(BalanceSource.qwen,secure);
    expect(first.amount,'¥14.89');
    expect(first.today,isNull);
    expect((await client.read(BalanceSource.qwen,secure)).amount,first.amount);
    expect(calls,1);
    await AccountSettings.saveRam('','');
    expect((await client.read(BalanceSource.qwen,secure)).amount,isNull);
    expect(calls,1);
  });
  test('account credits and key daily spend stay distinct on denied access',()async{
    await secure.writeOpenRouterApiKey('router-test');
    var access=true;
    final client=AccountBalances(clientFactory:()=>MockClient((request)async{
      expect(request.url.host,'openrouter.ai');
      expect(request.headers['Authorization'],'Bearer router-test');
      expect(request.followRedirects,isFalse);
      if(request.url.path=='/api/v1/credits'){
        return access?http.Response('{"data":{"total_credits":20,"total_usage":6.125}}',200):
            http.Response('private error',403);
      }
      return http.Response('{"data":{"limit_remaining":0.11,"usage_daily":0.0012}}',200);
    }));
    final first=await client.read(BalanceSource.jev,secure);
    expect(first.amount,r'$13.8750');
    expect(first.today,r'$0.0012');
    access=false;
    final denied=await client.read(BalanceSource.jev,secure,refresh:true);
    expect(denied.amount,isNull);
    expect(denied.today,first.today);
    expect(denied.display,'无账户余额权限');
  });
  test('discard receipts when key changed in flight',()async{
    await secure.writeOpenRouterApiKey('old');
    final sent=Completer<void>(),gate=Completer<void>();
    final client=AccountBalances(clientFactory:()=>MockClient((request)async{
      if(!sent.isCompleted) sent.complete();
      await gate.future;
      return http.Response('{"data":{"total_credits":99,"total_usage":0}}',200);
    }));
    final reading=client.read(BalanceSource.jev,secure);
    await sent.future;
    await secure.writeOpenRouterApiKey('new');
    gate.complete();
    expect((await reading).amount,isNull);
  });
  test('separate browser routes exclude credentials, callbacks and insecure URLs',()async{
    const good='https://site.example/#/wallet';
    await AccountSettings.saveLink(false,good);
    expect(await AccountSettings.link(false),good);
    expect(await AccountSettings.link(true),'');
    for(final s in ['https://u:p@site.example','http://site.example','intent://site.example',
        'https://site.example/#/page?token=x','https://site.example/?code=123',
        'https://site.example/?access_token=secret','javascript:alert(1)']){
      expect(AccountSettings.page(s),isNull,reason:s);
    }
  });
  testWidgets('sidebar currency lines align and oversized amounts wrap',(tester)async{
    for(final amounts in [
      ['DeepSeek 余额：¥35.59','今日：-¥0.03'],[r'JEV  $8.7258',r'今日密钥 $0.0861'],
      ['阿里云可用  ¥1234567890.12'],['M Plan 查询中…'],['DeepSeek 余额：查询失败','今日：--']
    ]){
      for(final narrow in [false,true]){
        await tester.pumpWidget(MaterialApp(home:Scaffold(body:MediaQuery(
          data:MediaQueryData(textScaler:TextScaler.linear(narrow?1.8:1)),
          child:SizedBox(width:narrow?176:520,child:BalanceAmounts(
            children:[for(final amount in amounts) InkWell(onTap:(){},child:Text(amount))]))))));
        expect(tester.takeException(),isNull);
        if(amounts.length==2){
          final first=tester.getTopLeft(find.text(amounts.first)).dy;
          final next=tester.getTopLeft(find.text(amounts.last)).dy;
          expect(next,narrow?greaterThan(first):equals(first));
        }
      }
    }
  });

  testWidgets('local selection never grants network access and link setup fits a narrow screen',(tester)async{
    tester.view.physicalSize=const Size(340,740);
    tester.view.devicePixelRatio=1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home:Scaffold(body:ListViewForTest())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地 BGE'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存召回设置'));
    await tester.pumpAndSettle();
    expect((await RecallSettings.read()).cloud,isFalse);
    expect((await RecallSettings.read()).enabled,isTrue);
    await tester.tap(find.text('千问 3.7'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存召回设置'));
    await tester.pumpAndSettle();
    expect((await RecallSettings.read()).cloud,isFalse);
    await tester.tap(find.text('余额查询网址'));
    await tester.pumpAndSettle();
    expect(find.text('第二通道余额网址'),findsOneWidget);
    expect(tester.takeException(),isNull);
  });
}
class ListViewForTest extends StatelessWidget{
  const ListViewForTest({super.key});
  @override
  Widget build(BuildContext context)=>ListView(children:const [
    RecallControls(), AccountLinkTile(image:false),
  ]);
}
