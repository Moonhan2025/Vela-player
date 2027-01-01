// Run from apps/vela_desktop. Only instrument temporary copies.
const fs = require('node:fs');
const read = name => fs.readFileSync(name, 'utf8').replaceAll('\r','');
const paths = ['lib/src/ui/v0107_probe_shell.dart',
  'lib/src/playback/v0107_probe_backend.dart','test/v0107_probe_test.dart'];
const marker = '// v0107 generated probe\n';
if (process.argv[2] === 'clean') {
  for (const name of paths) if (fs.existsSync(name) && read(name).startsWith(marker)) fs.unlinkSync(name);
  process.exit();
}
const write = (i,s) => fs.writeFileSync(paths[i], marker+s, {flag:'wx'});
console.log('SLOC',read('lib/src/ui/cinema_curtain_transition.dart')
  .replace(/\/\*[\s\S]*?\*\//g,'').split('\n').filter(l=>!/^\s*(\/\/|$)/.test(l)).length);
write(0, read('lib/src/ui/vela_shell_page.dart')
  .replace('void _onTick(Duration elapsed) {','void _onTick(Duration elapsed) { probeTicks++;')
  +'\nint probeTicks = 0;\n');
const backend = read('lib/src/playback/libmpv_plan_b_player_backend.dart');
const verify = backend.includes('void _syncTelemetryTimer()');
const start = backend.includes('void _syncTelemetryTimer()') ? '_syncTelemetryTimer();' :
  backend.match(/_telemetryTimer = Timer\.periodic[^]*?\n    \}\);/)[0];
write(1,backend.replace('Future<String> _readProp(String key) async {',`
  int reads = 0;
  void probe(PlaybackStatus status) {
    _initialized = true;
    _state = _state.copyWith(status: status);
    ${start}
  }
  void stopProbe() => _telemetryTimer?.cancel();
  void transition(PlaybackStatus status) => _emitState(_state.copyWith(status: status));
  Future<String> _readProp(String key) async { reads++; return '';
`));
write(2, "import 'package:vela_desktop/src/playback/v0107_probe_backend.dart';\n"+
 read('test/shell_osd_v091_wiring_test.dart')
 .replace('ui/vela_shell_page.dart','ui/v0107_probe_shell.dart')
 .replace('void main() {',`
void main() {
  testWidgets('v0107 probe', (tester) async {
    var decoded = 0;
    final service = DefaultThumbnailPreviewService(decoder:
      _RecordingShellFrameDecoder(onDecode: (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 32));
        decoded++;
      }));
    addTearDown(service.dispose);
    final c = await _mountThumbnailShell(tester,service);
    Future<void> sample(PlaybackStatus status) async {
      final b = LibmpvPlanBPlayerBackend(surfaceHost:_FakeSurfaceHost());
      b.probe(status);
      probeTicks = 0;
      for(var i=0;i<160;i++) {
        await tester.pump(const Duration(microseconds:6250));
      }
      print('status=$status ticks=$probeTicks reads=\${b.reads}');
      if (${verify}) {
        expect(probeTicks, 0);
        expect(b.reads, 0);
      }
      b.stopProbe();
    }
    await sample(PlaybackStatus.idle);
    await c.openMediaItem(_item,showToast:false);
    await tester.pump(const Duration(milliseconds:120));
    await c.playerBackend.pause();
    await tester.pump();
    expect(c.playbackState.isPlaying,isFalse);
    await sample(PlaybackStatus.paused);
    final rect = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
    final drag = await tester.startGesture(rect.centerLeft+const Offset(10,0));
    final images = <Object>{};
    final card = find.byKey(const ValueKey('seekbar-thumbnail-preview-card'));
    final wall = Stopwatch()..start();
    for(var i=1;i<=30;i++) {
      await drag.moveBy(const Offset(12,0),timeStamp:Duration(milliseconds:i*10));
      await tester.pump(const Duration(milliseconds:10));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds:5)));
      await tester.pump();
      if(card.evaluate().isNotEmpty) {
        final image = tester.widget<RawImage>(find.descendant(of:card,matching:find.byType(RawImage))).image!;
        if(images.add(image)) print('paint t=\${i*10}ms wall=\${wall.elapsedMilliseconds}ms');
      }
    }
    print('moving paints=\${images.length} decoded=$decoded wall=\${wall.elapsedMilliseconds}ms');
    for (var i=1;i<=30;i++) {
      await tester.pump(const Duration(milliseconds:10));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds:5)));
      await tester.pump();
      if(card.evaluate().isNotEmpty) {
        final image = tester.widget<RawImage>(find.descendant(of:card,matching:find.byType(RawImage))).image!;
        if(images.add(image)) print('settled paint t=\${300+i*10}ms wall=\${wall.elapsedMilliseconds}ms');
      }
    }
    expect(images,isNotEmpty);
    if (${verify}) expect(images.length, greaterThan(2));
    await drag.up();
    ${verify ? `
    final b = LibmpvPlanBPlayerBackend(surfaceHost:_FakeSurfaceHost());
    b.probe(PlaybackStatus.playing);
    await tester.pump(const Duration(seconds:1));
    expect(b.reads,0);
    b.setTelemetryObserved(true);
    await tester.pump();
    expect(b.reads,13);
    await tester.pump(const Duration(seconds:1));
    expect(b.reads,39);
    b.transition(PlaybackStatus.paused);
    await tester.pump(const Duration(seconds:1));
    expect(b.reads,39);
    b.transition(PlaybackStatus.playing);
    await tester.pump(const Duration(milliseconds:500));
    expect(b.reads,52);
    b.setTelemetryObserved(false);
    await tester.pump(const Duration(seconds:1));
    expect(b.reads,52);
    b.stopProbe();
    print('playing / observed / paused / resumed / closed reads=0 / 39 / 39 / 52 / 52');
    ` : ''}
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds:100));
  });
}
void otherTests() {`));
