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

  test('an app with the JVM starts its engine on the port asked for, and shows what the engine printed', () async {
    final log = File('${Directory.systemTemp.createTempSync('ios-engine').path}/engine.log')
      ..writeAsStringSync([for (var i = 1; i <= 30; i++) 'line $i'].join('\n'));
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return {'started': true, 'log': log.path};
    });
    final engine = IosEngine();
    expect(await engine.start(9978), isTrue);
    expect(calls.single.method, 'start');
    expect(calls.single.arguments, {'port': 9978});
    expect(engine.recentOutput.length, 20);
    expect(engine.recentOutput.last, 'line 30');
    engine.stop();
  });

  test('an app built without the JVM says it has no engine', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => {'started': false, 'reason': '这个安装包没有内置引擎'});
    final engine = IosEngine();
    expect(await engine.start(9978), isFalse);
    expect(engine.recentOutput, ['这个安装包没有内置引擎']);
  });

  test('a runner without the channel is an app without an engine', () async {
    final engine = IosEngine();
    expect(await engine.start(9978), isFalse);
    expect(engine.recentOutput, ['这个安装包没有内置引擎']);
  });
}
