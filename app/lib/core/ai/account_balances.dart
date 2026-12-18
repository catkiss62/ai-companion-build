import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../storage/secure_config.dart';

enum BalanceSource {
  official('deepseek','DeepSeek'), plan('m_plan','M Plan'),
  qwen('aliyun','千问 · 阿里云'), jev('openrouter','JEV · OpenRouter');

  const BalanceSource(this.id,this.title);
  final String id,title;
  static BalanceSource parse(String? id)=>values.firstWhere((v)=>v.id==id,orElse:()=>official);
}

/// Separate from model profiles. Never added to model transfer, diagnostics,
/// settings backup, request transcripts or user-configurable service origins.
class AccountSettings {
  static const _safe=FlutterSecureStorage(aOptions:AndroidOptions());
  static const _ram='sidebar_billing_ram_v1';
  static Future<({String id,String secret})?> ram() async {
    final raw=await _safe.read(key:_ram);
    if(raw==null) return null;
    final m=jsonDecode(raw) as Map;
    return (id:m['id'] as String,secret:m['secret'] as String);
  }
  static Future<void> saveRam(String id,String secret) async {
    id=id.trim();secret=secret.trim();
    if(id.isEmpty && secret.isEmpty){await _safe.delete(key:_ram);return;}
    if(!RegExp(r'^[a-zA-Z0-9]{8,128}$').hasMatch(id) || secret.length<8 ||
        secret.length>256 || RegExp(r'\s').hasMatch(secret)){
      throw const FormatException('请核对 RAM 访问密钥');
    }
    await _safe.write(key:_ram,value:jsonEncode({'id':id,'secret':secret}));
  }
  static String linkKey(bool image)=>image?'image_account_url_v1':'relay_account_url_v1';
  static Uri? page(String raw){
    final url=Uri.tryParse(raw.trim());
    if(url==null || url.scheme!='https' || !url.hasAuthority || url.userInfo.isNotEmpty ||
        url.host.isEmpty || raw.length>2048 || RegExp(r'[\x00-\x20\\]').hasMatch(raw.trim())) return null;
    // Retain hash-based dashboard routes but reject credentials and login callbacks.
    try{
      if(RegExp(r'(?:^|[?&#;/])(?:access[_-]?token|api[_-]?key|token|auth|password|session(?:id)?|jwt|secret|code|ticket|signature|sign|key|bearer|refresh[_-]?token)=|(?:^|[?&#/=])sk-[a-z0-9_-]{10,}',caseSensitive:false)
          .hasMatch(Uri.decodeComponent(raw))) return null;
    }catch(_){return null;}
    return url;
  }
  static Future<String> link(bool image) async =>
      await _safe.read(key:linkKey(image))??'';
  static Future<void> saveLink(bool image,String text) async {
    if(text.trim().isEmpty){await _safe.delete(key:linkKey(image));return;}
    final uri=page(text);
    if(uri==null) throw const FormatException('请填写不带密钥或登录凭证的 HTTPS 页面地址');
    await _safe.write(key:linkKey(image),value:uri.toString());
  }
}

class AccountReading {
  const AccountReading(this.amount,{this.today,this.notice,this.stale=false});
  final String? amount,today,notice;
  final bool stale;
  String get display=>amount==null?notice??'查询失败':'$amount${stale?"（上次）":""}';
}

/// Only the two fixed billing endpoints are reachable with credentials.
/// Cache by credential fingerprint and coalesce overlapping sidebar refreshes.
class AccountBalances {
  AccountBalances({this.clientFactory,this.clock});
  final http.Client Function()? clientFactory;
  final DateTime Function()? clock;
  static final shared=AccountBalances();
  final _cache=<String,({AccountReading reading,DateTime at})>{};
  final _pending=<String,Future<AccountReading>>{};
  DateTime get _now=>(clock?.call()??DateTime.now()).toUtc();
  static const _timeout=Duration(seconds:7);
  static final _fund=Uri.https('business.aliyuncs.com','/');
  static String _hash(String s)=>sha256.convert(utf8.encode(s)).toString();

  static http.Request billingRequest(String id,String secret,DateTime time,String nonce){
    final stamp=time.toUtc().toIso8601String().split('.').first+'Z';
    final digest=_hash('');
    final h=<String,String>{
      'content-type':'application/x-www-form-urlencoded',
      'host':_fund.host,
      'x-acs-action':'GetFundAccountAvailableAmount',
      'x-acs-content-sha256':digest,
      'x-acs-date':stamp,
      'x-acs-signature-nonce':nonce,
      'x-acs-version':'2023-09-30',
    };
    final keys=h.keys.toList()..sort();
    final names=keys.join(';');
    final canonicalHeaders=keys.map((k)=>'$k:${h[k]}\n').join();
    final canonical='POST\n/\n\n$canonicalHeaders\n$names\n$digest';
    const algorithm='ACS3-HMAC-SHA256';
    final signingInput='$algorithm\n${_hash(canonical)}';
    final signature=Hmac(sha256,utf8.encode(secret)).convert(utf8.encode(signingInput));
    return http.Request('POST',_fund)
      ..followRedirects=false
      ..headers.addAll(h)
      ..headers['Accept']='application/json'
      ..headers['Authorization']='$algorithm Credential=$id,SignedHeaders=$names,Signature=$signature';
  }

  Future<({int status,Map body})> _get(http.Request request) async{
    final client=clientFactory?.call()??http.Client();
    Future<({int status,Map body})> fetch() async{
      final response=await client.send(request);
      if(response.statusCode!=200) return (status:response.statusCode,body:const <String,Object>{});
      final bytes=<int>[];
      await for(final chunk in response.stream){
        if(bytes.length+chunk.length>128*1024) throw const FormatException();
        bytes.addAll(chunk);
      }
      final payload=jsonDecode(utf8.decode(bytes));
      if(payload is! Map) throw const FormatException();
      return (status:200,body:payload);
    }
    try{return await fetch().timeout(_timeout);}
    catch(_){return (status:0,body:const <String,Object>{});}
    finally{client.close();}
  }

  static double? _value(Object? value){
    final n=double.tryParse(value?.toString().replaceAll(',','')??'');
    return n!=null && n.isFinite?n:null;
  }
  static String _usd(double n)=>'\$${n.toStringAsFixed(4)}';

  Future<AccountReading> _query(BalanceSource source,String id,String key) async{
    if(source==BalanceSource.qwen){
      final r=await _get(billingRequest(id,key,_now,const Uuid().v4()));
      if(r.status==403 || r.status==400 || r.status==401) return const AccountReading(null,notice:'请核对 RAM 授权和设备时间');
      final data=r.body['Data']??r.body;
      if(data is! Map) return const AccountReading(null,notice:'无法读取账户');
      final money=_value(data['AvailableAmount']);
      final unit=data['Currency'];
      if(money==null || (unit!='CNY' && unit!='USD')) return const AccountReading(null,notice:'余额暂不可用');
      return AccountReading('${unit=="CNY"?"¥":"\$"}${money.toStringAsFixed(2)}');
    }
    Future<({int status,Map body})> router(String api)=>_get(
      http.Request('GET',Uri.https('openrouter.ai','/api/v1/$api'))
      ..followRedirects=false..headers['Authorization']='Bearer $key');
    final results=await Future.wait([router('credits'),router('key')]);
    final credits=results.first.body['data'];
    final info=results.last.body['data'];
    final purchased=credits is Map?_value(credits['total_credits']):null;
    final used=credits is Map?_value(credits['total_usage']):null;
    final today=info is Map?_value(info['usage_daily']):null;
    return AccountReading(purchased!=null && used!=null?_usd(purchased-used):null,
      today:today!=null?_usd(today):null,
      notice:results.first.status==403?'无账户余额权限':
        results.first.status==401?'密钥无效':purchased==null || used==null?'余额暂不可用':null);
  }

  Future<AccountReading> read(BalanceSource source,SecureConfig secure,{bool refresh=false}) async{
    if(source!=BalanceSource.qwen && source!=BalanceSource.jev) throw ArgumentError('source');
    Future<({String id,String secret})?> credentials() async {
      if(source==BalanceSource.qwen) return AccountSettings.ram();
      final token=(await secure.readOpenRouterApiKey()??'').trim();
      return token.isEmpty?null:(id:'openrouter',secret:token);
    }
    try{
      final pair=await credentials();
      if(pair==null) return AccountReading(null,notice:source==BalanceSource.jev?'未配置 JEV':'未配置 RAM');
      final hash=_hash('${source.id}\n${pair.id}\n${pair.secret}');
      final now=_now;
      final old=_cache[hash];
      final sameDay=old!=null && old.at.toIso8601String().split('T').first==now.toIso8601String().split('T').first;
      if(!refresh && sameDay && now.difference(old.at).inSeconds<60) return old.reading;
      final request=_pending[hash]??=_query(source,pair.id,pair.secret);
      AccountReading result;
      try{result=await request;}finally{if(identical(_pending[hash],request))_pending.remove(hash);}
      if(await credentials()!=pair) return const AccountReading(null,notice:'账号已更换');
      if(result.amount==null && old!=null && old.reading.amount!=null &&
          !const {'密钥无效','无账户余额权限','请核对 RAM 授权和设备时间'}.contains(result.notice)){
        return AccountReading(old.reading.amount,stale:true,today:result.today);
      }
      if(_cache.length>=8) _cache.clear();
      _cache[hash]=(reading:result,at:now);
      return result;
    }catch(_){return const AccountReading(null,notice:'查询失败');}
  }
}
