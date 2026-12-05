import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tvbox_client/engine/local_engine_io.dart';

/// The engine inside the iOS app is started over the `yingzhou/engine` channel (ios/Runner/EmbeddedEngine.m).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('yingzhou/engine');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  File logWith(Iterable<String> lines) => File('${Directory.systemTemp.createTempSync('ios-engine').path}/engine.log')..writeAsStringSync(lines.join('\n'));

  test('an app with the JVM starts its engine on the port asked for, and waits until it listens', () async {
    final log = logWith([for (var i = 1; i <= 30; i++) 'line $i']);
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return {'started': true, 'log': log.path};
    });
    var asked = 0;
    final engine = IosEngine(listening: (port) async {
      expect(port, 9978);
      return ++asked >= 3;
    });
    expect(await engine.start(9978), isTrue);
    expect(asked, 3, reason: 'not there at once: asked again until it was');
    expect(calls.single.method, 'start');
    expect(calls.single.arguments, {'port': 9978});
    expect(engine.recentOutput.length, 20);
    expect(engine.recentOutput.last, 'line 30');
    engine.stop();
  });

  test('an app built without the JVM says it has no engine', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => {'started': false, 'reason': '这个安装包没有内置引擎'});
    final engine = IosEngine(listening: (_) async => fail('nothing to wait for'));
    expect(await engine.start(9978), isFalse);
    expect(engine.recentOutput, ['这个安装包没有内置引擎']);
  });

  test('a runner without the channel is an app without an engine', () async {
    final engine = IosEngine(listening: (_) async => fail('nothing to wait for'));
    expect(await engine.start(9978), isFalse);
    expect(engine.recentOutput, ['这个安装包没有内置引擎']);
  });

  test('what the last start left behind is shown in full instead of starting again', () async {
    const record = '上次启动内置引擎时应用中途退出了，这次先不启动它。\n[app] creating the JVM\n[app] the JVM is aborting';
    messenger.setMockMethodCallHandler(channel, (call) async => {'started': false, 'reason': record});
    final engine = IosEngine(listening: (_) async => fail('nothing to wait for'));
    expect(await engine.start(9978), isFalse);
    expect(engine.recentOutput.last, record, reason: 'one entry, so the app shows all of it');
  });

  test('an engine that gives up, or never listens, ends the wait with what it wrote', () async {
    final gaveUp = logWith(['[app] creating the JVM (home /app/lib)', '[app] JNI_CreateJavaVM returned -1']);
    messenger.setMockMethodCallHandler(channel, (call) async => {'started': true, 'log': gaveUp.path});
    final first = IosEngine(listening: (_) async => false);
    expect(await first.start(9978), isFalse);
    expect(first.recentOutput.single, allOf(startsWith('内置引擎没有起来'), contains('JNI_CreateJavaVM returned -1')));

    final silent = logWith(['[app] creating the JVM (home /app/lib)']);
    messenger.setMockMethodCallHandler(channel, (call) async => {'started': true, 'log': silent.path});
    final second = IosEngine(listening: (_) async => false, patience: const Duration(milliseconds: 600));
    expect(await second.start(9978), isFalse);
    expect(second.recentOutput.single, allOf(contains('秒内没有起来'), contains('creating the JVM')));
  });
}
