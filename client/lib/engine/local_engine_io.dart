import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../diagnostics/diagnostics.dart';
import 'local_engine.dart';

LocalEngine? createLocalEngine() => Platform.isWindows || Platform.isMacOS || Platform.isLinux
    ? DesktopEngine()
    : Platform.isIOS
        ? IosEngine()
        : null;

/// The engine inside the iOS app (`ios/Runner/EmbeddedEngine.m`): a JVM linked into the app runs it, and the
/// `yingzhou/engine` channel starts it. It lives as long as the app. An app built without that JVM answers that it
/// has no engine, and the user connects to one on another device as before.
class IosEngine implements LocalEngine {
  /// [listening] says whether something accepts connections on a port of this device (tests swap it); [patience]
  /// is how long the engine gets to come up.
  IosEngine({MethodChannel? channel, Future<bool> Function(int port)? listening, this.patience = const Duration(seconds: 120)})
    : _channel = channel ?? const MethodChannel('yingzhou/engine'),
      _listening = listening ?? _accepts;

  final MethodChannel _channel;
  final Future<bool> Function(int port) _listening;
  final Duration patience;
  final _notes = <String>[];
  String? _log;

  /// What kept the engine from starting, in full (the app shows the last entry); without that, the last lines the
  /// engine printed (its log file).
  @override
  List<String> get recentOutput => _notes.isNotEmpty ? List.unmodifiable(_notes) : _logTail(20);

  List<String> _logTail(int count) {
    final log = _log;
    if (log == null) return const [];
    try {
      final lines = File(log).readAsLinesSync();
      return lines.sublist(lines.length > count ? lines.length - count : 0);
    } on FileSystemException {
      return const [];
    }
  }

  /// Asks the app to start its JVM, then waits for the engine to listen: the JVM here is an interpreter, and on a
  /// phone the engine takes its time. False when the app has no engine, when the last start ended the app (the
  /// app then shows what was recorded instead of trying again), or when the engine gives up or does not come up.
  @override
  Future<bool> start(int port) async {
    try {
      final answer = await _channel.invokeMapMethod<String, Object?>('start', {'port': port});
      _log = answer?['log'] as String?;
      if (answer?['started'] != true) {
        _notes.add(answer?['reason'] as String? ?? '内置引擎没有启动');
        return false;
      }
    } on PlatformException catch (e) {
      _notes.add(e.message ?? e.code);
      return false;
    } on MissingPluginException {
      _notes.add('这个安装包没有内置引擎');
      return false;
    }
    final waited = Stopwatch()..start();
    while (waited.elapsed < patience) {
      if (await _listening(port)) return true;
      // What the launcher writes when the JVM or the engine has ended (EmbeddedEngine.m).
      final tail = _logTail(12);
      if (tail.any((l) => l.contains('JNI_CreateJavaVM returned') || l.contains('not on the class path') || l.contains('the engine ended'))) {
        _notes.add('内置引擎没有起来。记录的最后几行：\n${tail.join('\n')}');
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    _notes.add('内置引擎在 ${patience.inSeconds} 秒内没有起来。记录的最后几行：\n${_logTail(12).join('\n')}');
    return false;
  }

  static Future<bool> _accepts(int port) async {
    try {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(seconds: 1));
      socket.destroy();
      return true;
    } on SocketException {
      return false;
    } on TimeoutException {
      return false;
    }
  }

  @override
  void stop() {}
}

/// Runs `tvbox.engine.server.MainKt` from the engine bundled next to the app:
///
/// - packaged: `<app dir>/engine/lib/*.jar` with a trimmed runtime in `<app dir>/engine/jre`;
/// - development: the repo's `engine/server/build/install/tvbox-engine` (from `./gradlew :server:installDist`),
///   with `JAVA_HOME` or `java` on PATH.
///
/// The engine gets a pipe on stdin and `--exit-with-stdin`, so it ends with the app, even after a crash.
///
/// Everything it prints goes to the diagnostics folder (`engine.log`, see `diagnostics/diagnostics_store_io.dart`),
/// and when it ends without being asked to, a crash record with its last lines is kept, so an engine that dies on
/// start or later leaves a trace.
class DesktopEngine implements LocalEngine {
  /// [diagnostics] is [Diagnostics.instance] when null. Tests point [engineDir] at an engine and add [extraArgs].
  DesktopEngine({this.diagnostics, this.engineDir, this.extraArgs = const []});

  final Diagnostics? diagnostics;
  final Directory? engineDir;
  final List<String> extraArgs;
  Process? _process;
  bool _stopping = false;
  final _output = <String>[];

  Diagnostics get _diag => diagnostics ?? Diagnostics.instance;

  @override
  List<String> get recentOutput => List.unmodifiable(_output);

  /// The process while it runs (tests).
  Process? get process => _process;

  @override
  Future<bool> start(int port) async {
    if (_process != null) return true;
    final engineDir = this.engineDir ?? _findEngineDir();
    if (engineDir == null) {
      _remember('找不到内置引擎（engine/lib）');
      _diag.store.engineOutput('找不到内置引擎（engine/lib），应用在 ${Platform.resolvedExecutable}');
      return false;
    }
    final java = _findJava(engineDir);
    final args = [
      '-Xss1m',
      '-XX:+UseSerialGC',
      // Without these the JVM commits a heap sized from the machine's RAM before doing anything (598 MB on a
      // 32 GB PC); with them the idle engine commits about 93 MB and gives memory back after a burst.
      '-Xms16m',
      '-Xmx1g',
      '-XX:MinHeapFreeRatio=10',
      '-XX:MaxHeapFreeRatio=30',
      // Spider classes converted from dex do not always pass the JVM verifier; Android does not verify them either.
      '-XX:+UnlockDiagnosticVMOptions',
      '-XX:-BytecodeVerificationRemote',
      // Into a pipe Java writes in the system's code page (GBK on Chinese Windows); the app reads UTF-8.
      '-Dstdout.encoding=UTF-8',
      '-Dstderr.encoding=UTF-8',
      '-cp',
      '${engineDir.path}${Platform.pathSeparator}lib${Platform.pathSeparator}*',
      'tvbox.engine.server.MainKt',
      '--port',
      '$port',
      '--exit-with-stdin',
      ...extraArgs,
    ];
    _diag.store.engineStarted('$java ${args.join(' ')}');
    try {
      final process = await Process.start(java, args);
      _process = process;
      _stopping = false;
      const decoder = Utf8Decoder(allowMalformed: true);
      process.stdout.transform(decoder).transform(const LineSplitter()).listen(_print, onError: (_) {});
      process.stderr.transform(decoder).transform(const LineSplitter()).listen(_print, onError: (_) {});
      unawaited(
        process.exitCode.then((code) {
          _remember('引擎已退出（$code）');
          _diag.store.engineExited(code);
          // Asked to stop (or the app is closing): not a crash.
          if (!_stopping && identical(_process, process)) _diag.recordEngineExit(code, _output);
          if (identical(_process, process)) _process = null;
        }),
      );
      // process.stdin stays open for the life of the app; the engine exits when it closes.
      return true;
    } on ProcessException catch (e) {
      _remember('无法启动 Java：${e.message}');
      _diag.store.engineOutput('无法启动 Java（$java）：${e.message}');
      return false;
    }
  }

  @override
  void stop() {
    _stopping = true;
    _process?.kill();
    _process = null;
  }

  void _print(String line) {
    _remember(line);
    _diag.store.engineOutput(line);
  }

  void _remember(String line) {
    _output.add(line);
    if (_output.length > 50) _output.removeAt(0);
  }

  Directory? _findEngineDir() {
    final exeDir = File(Platform.resolvedExecutable).parent;
    final s = Platform.pathSeparator;
    // Windows, Linux: next to the executable (on Linux the real one; /usr/bin/yingzhou is a link to /opt/yingzhou).
    // macOS: Yingzhou.app/Contents/Resources/engine (the exe is in Contents/MacOS).
    for (final packaged in [Directory('${exeDir.path}${s}engine'), Directory('${exeDir.parent.path}${s}Resources${s}engine')]) {
      if (Directory('${packaged.path}${s}lib').existsSync()) return packaged;
    }
    // Development: walk up to the repo and use the Gradle distribution.
    var dir = exeDir;
    for (var i = 0; i < 10; i++) {
      final dev = Directory([dir.path, 'engine', 'server', 'build', 'install', 'tvbox-engine'].join(Platform.pathSeparator));
      if (Directory('${dev.path}${Platform.pathSeparator}lib').existsSync()) return dev;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  /// The bundled runtime first; `javaw` on Windows so no console window flashes up.
  String _findJava(Directory engineDir) {
    final exe = Platform.isWindows ? 'javaw.exe' : 'java';
    final s = Platform.pathSeparator;
    final bundled = File('${engineDir.path}${s}jre${s}bin$s$exe');
    if (bundled.existsSync()) return bundled.path;
    final home = Platform.environment['JAVA_HOME'];
    if (home != null && File('$home${s}bin$s$exe').existsSync()) return '$home${s}bin$s$exe';
    return Platform.isWindows ? 'javaw' : 'java';
  }
}
