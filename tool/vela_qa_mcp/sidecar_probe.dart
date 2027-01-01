import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  test('QA receipt config with unavailable local API has no launcher', () async {
    final exe = p.absolute('build/windows/x64/runner/Release/vela_desktop.exe');
    expect(File(exe).existsSync(), true);
    final cfg = VelaRuntimeConfig.load(resolvedExecutable: exe);
    expect(cfg.sourcePath, endsWith('vela_runtime.json'));
    expect(cfg.danmuApiLauncherPath, isEmpty);
    expect(Uri.parse(cfg.danmuApiEndpoint).host, anyOf('localhost','127.0.0.1','::1'));
    var count = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: cfg.danmuApiEndpoint,
      launcherPath: cfg.danmuApiLauncherPath,
      httpClient: MockClient((_) async {count++; return http.Response('',503);}),
      probePort: () async => false,
    );
    addTearDown(client.dispose);
    expect(await client.ensureSidecarAvailable(), false);
    expect(client.lastFailureKind, SidecarFailureKind.launch);
    expect(client.lastError, '未找到侧车启动器');
    final first = count;
    expect(first, greaterThan(0));
    expect(await client.ensureSidecarAvailable(), false);
    expect(count, first);
    expect(client.inFailureBackoff,true);
  });

  test('same real lifecycle distinguishes missing entry and healthy isolated Node', () async {
    final dir=await Directory.systemTemp.createTemp('vela-qa-node-');
    // Preserve the child log as private evidence. The wrapper checks exclusive
    // access after flutter_tester exits, then removes the temporary process dir.
    final launcher=await File(p.join(dir.path,'launcher')).create();
    final reservation=await ServerSocket.bind(InternetAddress.loopbackIPv4,0);
    final port=reservation.port;
    await reservation.close();
    final client=DanmuApiSidecarClient(
        baseEndpoint:'http://127.0.0.1:$port/qa', launcherPath:launcher.path,
        sidecarLogPathOverride:p.join(dir.path,'node.log'));
    addTearDown(client.dispose);
    expect(await client.ensureSidecarAvailable(),false);
    expect(client.lastError,'未找到 danmu_api/server.js');
    await File(p.join(dir.path,'server.js')).writeAsString(r'''
const env=process.env;
if(env.DANMU_API_HOST!=='127.0.0.1')process.exit(2);
require("node:http").createServer((req,res)=>{
  res.end(req.url.endsWith('/api/v2/favorite/list')?'{"favorites":[]}':'{}');
}).listen(Number(env.DANMU_API_PORT),env.DANMU_API_HOST);
''');
    client.clearFailureBackoff();
    expect(await client.ensureSidecarAvailable(),true,reason:client.lastError);
    expect(client.lastError,isEmpty);
    final selected=client.activePort!;
    await client.stop();
    expect(client.activePort,isNull);
    await client.dispose();
    final free=await ServerSocket.bind(InternetAddress.loopbackIPv4,selected);
    await free.close();
  });
}
