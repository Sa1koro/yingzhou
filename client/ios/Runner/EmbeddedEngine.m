#import "EmbeddedEngine.h"

// Set by Flutter/EmbeddedEngine.xcconfig (tools/ios-runtime/stage.sh), together with the JVM's static libraries
// and headers. Without it this file is only the channel that says there is no engine.
#if YZ_EMBEDDED_JVM
#include <jni.h>
#include <os/proc.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
static void runEngine(int port, NSString *data, NSString *log, NSString *classpath, NSString *runtime, unsigned long long heap);
static void mark(const char *format, ...) __attribute__((format(printf, 1, 2)));
static unsigned long long fittedHeap(void);
/// The engine's log, as a C path for the JVM's own output; set before the JVM's thread starts.
static const char *engineLogPath = NULL;
#endif

@implementation EmbeddedEngine

#if YZ_EMBEDDED_JVM
/// Where the engine prints to, once it has been started.
static NSString *engineLog = nil;
/// Why this run of the app does not start the engine, once that has been said.
static NSString *engineRefusal = nil;
#endif

+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger {
    FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:@"yingzhou/engine" binaryMessenger:messenger];
    [channel setMethodCallHandler:^(FlutterMethodCall *call, FlutterResult result) {
        if ([call.method isEqualToString:@"start"]) {
            NSDictionary *arguments = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
            NSNumber *port = [arguments[@"port"] isKindOfClass:NSNumber.class] ? arguments[@"port"] : @9978;
            result([self startOnPort:port.intValue]);
        } else {
            result(FlutterMethodNotImplemented);
        }
    }];
}

/// The JVM's files in the app: `lib` is its home (the classes, security settings, time zones) and `engine/host`
/// holds the engine's jars. The home is not ours to place: before it reads any option, the JVM looks for its
/// classes in `lib` beside the program it is linked into, and ends the process when they are not there.
+ (NSString *)runtimeFolder { return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"lib"]; }
+ (NSString *)jarFolder { return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"engine/host"]; }

#if YZ_EMBEDDED_JVM
/// The last lines of a text file, each cut to a length that fits a phone's screen.
+ (NSString *)tailOf:(NSString *)path lines:(NSUInteger)wanted {
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (text.length == 0) return @"";
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (line.length > 0) [kept addObject:line.length > 200 ? [[line substringToIndex:200] stringByAppendingString:@"…"] : line];
    }
    NSUInteger from = kept.count > wanted ? kept.count - wanted : 0;
    return [[kept subarrayWithRange:NSMakeRange(from, kept.count - from)] componentsJoinedByString:@"\n"];
}

/// What a JVM that gave up wrote about it: the head of its newest error report in the temporary folder, which
/// names the error. The reports are removed: each belongs to one start.
+ (NSString *)jvmErrorReport {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *folder = NSTemporaryDirectory();
    NSString *newest = nil;
    NSDate *newestDate = nil;
    for (NSString *file in [files contentsOfDirectoryAtPath:folder error:NULL]) {
        if (![file hasPrefix:@"hs_err_pid"]) continue;
        NSString *path = [folder stringByAppendingPathComponent:file];
        NSDate *date = [files attributesOfItemAtPath:path error:NULL][NSFileModificationDate];
        if (!newest || (date && (!newestDate || [date compare:newestDate] == NSOrderedDescending))) { newest = path; newestDate = date; }
    }
    if (!newest) return @"";
    NSString *text = [NSString stringWithContentsOfFile:newest encoding:NSUTF8StringEncoding error:NULL] ?: @"";
    NSMutableArray<NSString *> *head = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        // "#  Internal Error (file:line)", "#  SIGSEGV (0xb) at pc=…", "#  Error: …", "# Java VM: …"
        if ([line hasPrefix:@"#  "] || [line hasPrefix:@"# Java VM"] || [line hasPrefix:@"Current thread"]) {
            [head addObject:line.length > 200 ? [line substringToIndex:200] : line];
        }
        if (head.count >= 8) break;
    }
    for (NSString *file in [files contentsOfDirectoryAtPath:folder error:NULL]) {
        if ([file hasPrefix:@"hs_err_pid"]) [files removeItemAtPath:[folder stringByAppendingPathComponent:file] error:NULL];
    }
    return [head componentsJoinedByString:@"\n"];
}
#endif

+ (NSDictionary *)startOnPort:(int)port {
#if YZ_EMBEDDED_JVM
    @synchronized (self) {
        if (engineLog) return @{@"started": @YES, @"log": engineLog};
        if (engineRefusal) return @{@"started": @NO, @"reason": engineRefusal};
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *runtime = [self runtimeFolder];
        NSString *jarFolder = [self jarFolder];
        NSMutableArray<NSString *> *jars = [NSMutableArray array];
        for (NSString *file in [[files contentsOfDirectoryAtPath:jarFolder error:NULL] sortedArrayUsingSelector:@selector(compare:)]) {
            if ([file.pathExtension isEqualToString:@"jar"]) [jars addObject:[jarFolder stringByAppendingPathComponent:file]];
        }
        // The classes come as one image (lib/lib/modules) or, in a build for the simulator, as folders.
        BOOL classes = [files fileExistsAtPath:[runtime stringByAppendingPathComponent:@"lib/modules"]]
            || [files fileExistsAtPath:[runtime stringByAppendingPathComponent:@"modules/java.base"]];
        if (jars.count == 0 || !classes) {
            NSLog(@"embedded engine: files missing in the app (%d jars in engine/host, classes %d)", (int)jars.count, (int)classes);
            return @{@"started": @NO, @"reason": @"这个安装包里的引擎文件不完整"};
        }
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        NSString *data = [support stringByAppendingPathComponent:@"engine"];
        NSString *log = [caches stringByAppendingPathComponent:@"engine.log"];
        [files createDirectoryAtPath:data withIntermediateDirectories:YES attributes:nil error:NULL];
        [files createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:NULL];

        // A JVM that gives up ends the whole app, and on a phone nobody sees why. When the last start got as far
        // as creating the JVM and the engine never listened, this run shows what was written then instead of
        // trying again; the run after it tries again.
        NSString *before = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:NULL] ?: @"";
        if ([before containsString:@"[app] creating the JVM"] && ![before containsString:@"tvbox-engine listening on "]) {
            NSString *report = [self jvmErrorReport];
            NSString *record = [self tailOf:log lines:10];
            [files removeItemAtPath:[caches stringByAppendingPathComponent:@"engine.failed.log"] error:NULL];
            [files moveItemAtPath:log toPath:[caches stringByAppendingPathComponent:@"engine.failed.log"] error:NULL];
            engineRefusal = [NSString stringWithFormat:@"上次启动内置引擎时应用中途退出了，这次先不启动它。\n把下面的记录截图发给开发者；完全退出应用再打开，会重新尝试。\n\n%@%@%@",
                             record, report.length > 0 ? @"\n\n" : @"", report];
            NSLog(@"embedded engine: not started, the last start did not finish");
            return @{@"started": @NO, @"reason": engineRefusal};
        }
        [files removeItemAtPath:log error:NULL];
        [self jvmErrorReport];

        engineLog = log;
        engineLogPath = strdup(log.fileSystemRepresentation);
        mark("start asked: port %d, %d jars, iOS %s", port, (int)jars.count, NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String);
        unsigned long long heap = fittedHeap();
        if (heap == 0) {
            mark("not started: no room in the address space for the Java heap");
            engineLog = nil;
            engineRefusal = @"内置引擎没有启动：这台设备给应用的地址空间不够放下 Java 堆。";
            return @{@"started": @NO, @"reason": engineRefusal};
        }
        NSString *classpath = [jars componentsJoinedByString:@":"];
        // The JVM wants a deep stack for its first thread, and that thread stays in the engine's main for good.
        NSThread *thread = [[NSThread alloc] initWithBlock:^{ runEngine(port, data, log, classpath, runtime, heap); }];
        thread.name = @"embedded-engine";
        thread.stackSize = 8 * 1024 * 1024;
        [thread start];
        return @{@"started": @YES, @"log": log};
    }
#else
    return @{@"started": @NO, @"reason": @"这个安装包没有内置引擎"};
#endif
}

#if YZ_EMBEDDED_JVM
/// A step of the start, in the engine's log (and the system's): when the engine does not come up, the last one
/// says how far it got.
static void mark(const char *format, ...) {
    char line[1024];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line, sizeof line, format, arguments);
    va_end(arguments);
    NSLog(@"embedded engine: %s", line);
    FILE *file = engineLogPath ? fopen(engineLogPath, "a") : NULL;
    if (file) {
        fprintf(file, "[app] %s\n", line);
        fclose(file);
    }
}

/// What the JVM itself prints (most of all why it cannot start) goes to the engine's log instead of the app's
/// standard output, which nobody reads on a phone.
static jint JNICALL jvmPrint(FILE *stream, const char *format, va_list arguments) {
    FILE *file = engineLogPath ? fopen(engineLogPath, "a") : NULL;
    if (!file) return vfprintf(stream, format, arguments);
    jint written = vfprintf(file, format, arguments);
    fclose(file);
    return written;
}

/// How much heap to offer the JVM, in megabytes: a third of what iOS still lets this app use, within 256 to 768.
/// (Yingxia's apps size theirs the same way; a simulator reports no limit, so a share of the Mac's memory.)
static unsigned long long wantedHeap(void) {
    unsigned long long available = 0;
#if !TARGET_OS_SIMULATOR
    if (@available(iOS 13.0, *)) available = os_proc_available_memory();
#endif
    if (available == 0) available = NSProcessInfo.processInfo.physicalMemory / 4;
    unsigned long long megabytes = available / 3 / (1024 * 1024);
    if (megabytes < 256) megabytes = 256;
    if (megabytes > 768) megabytes = 768;
    return megabytes;
}

/// The JVM reserves address space for its whole heap, and then for 128 MB of class data, when it starts, and ends
/// the app when it cannot. So the room is tried first, and the heap made smaller until it fits; 0 when nothing does.
static bool heapFits(unsigned long long megabytes) {
    size_t heap = (size_t)megabytes << 20, classes = (size_t)128 << 20;
    void *heapSpace = mmap(NULL, heap, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (heapSpace == MAP_FAILED) return false;
    void *classSpace = mmap(NULL, classes, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    munmap(heapSpace, heap);
    if (classSpace == MAP_FAILED) return false;
    munmap(classSpace, classes);
    return true;
}

static unsigned long long fittedHeap(void) {
    unsigned long long wanted = wantedHeap();
    for (unsigned long long megabytes = wanted; megabytes >= 64; megabytes -= 64) {
        if (heapFits(megabytes)) {
            mark("Java heap up to %llu MB (wanted %llu MB)", megabytes, wanted);
            return megabytes;
        }
    }
    return 0;
}

/// How many of each signal came in that the JVM would have died of (see quietSignals).
static volatile sig_atomic_t brokenPipes = 0, oversizedFiles = 0;
static void countSignal(int number) {
    if (number == SIGPIPE) brokenPipes++;
    else if (number == SIGXFSZ) oversizedFiles++;
}

/// SIGPIPE and SIGXFSZ become ours, and do nothing. The JVM only wants to ignore them too, but its handler first
/// reads the place the signal came from, which the interpreter-only JVM cannot do: it ends the whole app instead
/// (as Yingxia's apps found). A write to a connection the other side has closed raises SIGPIPE, in this JVM or
/// anywhere else in the app; it then fails with an error, as it should.
static void quietSignals(void) {
    struct sigaction quiet;
    memset(&quiet, 0, sizeof quiet);
    quiet.sa_handler = countSignal;
    sigemptyset(&quiet.sa_mask);
    quiet.sa_flags = SA_RESTART;
    sigaction(SIGPIPE, &quiet, NULL);
    sigaction(SIGXFSZ, &quiet, NULL);
}

/// How a signal is handled at the moment, for the start's log.
static const char *handling(int number) {
    struct sigaction current;
    if (sigaction(number, NULL, &current) != 0) return "?";
    void *handler = (current.sa_flags & SA_SIGINFO) ? (void *)current.sa_sigaction : (void *)current.sa_handler;
    if (handler == (void *)SIG_DFL) return "default";
    if (handler == (void *)SIG_IGN) return "ignored";
    return handler == (void *)countSignal ? "ours" : "handled";
}

static void markSignals(const char *when) {
    mark("signals %s: SEGV %s, BUS %s, ILL %s, FPE %s, TRAP %s, PIPE %s, XFSZ %s, USR1 %s, USR2 %s, PROF %s; pipes broken so far %d", when,
         handling(SIGSEGV), handling(SIGBUS), handling(SIGILL), handling(SIGFPE), handling(SIGTRAP), handling(SIGPIPE), handling(SIGXFSZ),
         handling(SIGUSR1), handling(SIGUSR2), handling(SIGPROF), (int)brokenPipes);
}

/// The JVM ends the whole process when it gives up; these leave a line first.
static void JNICALL jvmExit(jint code) { mark("the JVM is exiting with code %d", (int)code); }
static void JNICALL jvmAbort(void) {
    mark("the JVM is aborting");
    markSignals("at the abort");
}

static void runEngine(int port, NSString *data, NSString *log, NSString *classpath, NSString *runtime, unsigned long long heap) {
    @autoreleasepool {
        NSArray<NSString *> *arguments = @[
            // As Yingxia's apps start this JVM: one collector that gives memory back to iOS after a burst, class
            // data in 128 MB of address space (a phone may not have the default 1 GB in one piece), -Xrs and no
            // attach listener (the JVM is a guest in this process), a deep stack for the interpreter.
            [NSString stringWithFormat:@"-Xmx%llum", heap], @"-Xms32m", @"-Xss2m", @"-XX:CompressedClassSpaceSize=128m",
            @"-XX:+UseSerialGC", @"-XX:MinHeapFreeRatio=10", @"-XX:MaxHeapFreeRatio=30",
            @"-XX:+DisableAttachMechanism", @"-Xrs",
            // Signals that are handled when the JVM starts stay as they are (quietSignals).
            @"-XX:+AllowUserSignalHandlers",
            // Classes converted from dex are not verified, as on the desktop.
            @"-XX:+UnlockDiagnosticVMOptions", @"-XX:-BytecodeVerificationRemote",
            @"-Dstdout.encoding=UTF-8", @"-Dstderr.encoding=UTF-8",
            [@"-Duser.timezone=" stringByAppendingString:NSTimeZone.localTimeZone.name],
            [@"-Djava.home=" stringByAppendingString:runtime],
            [@"-Djava.class.path=" stringByAppendingString:classpath],
            [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()],
            [@"-Duser.home=" stringByAppendingString:data],
        ];
        NSUInteger count = arguments.count;
        JavaVMOption options[count + 3];
        for (NSUInteger i = 0; i < count; i++) {
            options[i].optionString = (char *)arguments[i].UTF8String;
            options[i].extraInfo = NULL;
        }
        options[count] = (JavaVMOption){ .optionString = "vfprintf", .extraInfo = (void *)jvmPrint };
        options[count + 1] = (JavaVMOption){ .optionString = "exit", .extraInfo = (void *)jvmExit };
        options[count + 2] = (JavaVMOption){ .optionString = "abort", .extraInfo = (void *)jvmAbort };
        JavaVMInitArgs init = { .version = JNI_VERSION_1_8, .nOptions = (jint)(count + 3), .options = options, .ignoreUnrecognized = JNI_FALSE };
        JavaVM *vm = NULL;
        JNIEnv *env = NULL;
        markSignals("before the JVM");
        quietSignals();
        mark("creating the JVM (home %s)", runtime.UTF8String);
        jint status = JNI_CreateJavaVM(&vm, (void **)&env, &init);
        if (status != JNI_OK) {
            mark("JNI_CreateJavaVM returned %d", (int)status);
            return;
        }
        // Again, in case the JVM took them over all the same.
        quietSignals();
        mark("the JVM is up");
        markSignals("with the JVM");
        jclass launcher = (*env)->FindClass(env, "tvbox/engine/server/EmbeddedKt");
        jmethodID run = launcher ? (*env)->GetStaticMethodID(env, launcher, "runEmbedded", "(ILjava/lang/String;Ljava/lang/String;)V") : NULL;
        if (!run) {
            if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
            mark("the engine's classes are not on the class path");
            return;
        }
        jstring dataText = (*env)->NewStringUTF(env, data.UTF8String);
        jstring logText = (*env)->NewStringUTF(env, log.UTF8String);
        mark("starting the engine on port %d", port);
        // Returns only when the engine ends.
        (*env)->CallStaticVoidMethod(env, launcher, run, (jint)port, dataText, logText);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
        mark("the engine ended");
    }
}
#endif

@end
