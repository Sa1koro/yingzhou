#import "EmbeddedEngine.h"

// Set by Flutter/EmbeddedEngine.xcconfig (tools/ios-runtime/stage.sh), together with the JVM's static libraries
// and headers. Without it this file is only the channel that says there is no engine.
#if YZ_EMBEDDED_JVM
#include <jni.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
static void runEngine(int port, NSString *data, NSString *log, NSString *classpath, NSString *runtime);
static void mark(const char *format, ...) __attribute__((format(printf, 1, 2)));
/// The engine's log, as a C path for the JVM's own output; set before the JVM's thread starts.
static const char *engineLogPath = NULL;
#endif

@implementation EmbeddedEngine

#if YZ_EMBEDDED_JVM
/// Where the engine prints to, once it has been started.
static NSString *engineLog = nil;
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

/// The JVM's files in the app: `lib` is its home (the module classes, security settings, time zones) and
/// `engine/host` holds the engine's jars. The home is not ours to place: before it reads any option, the JVM looks
/// for `lib/modules` beside the binary it is linked into, and ends the process when that is not there.
+ (NSString *)runtimeFolder { return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"lib"]; }
+ (NSString *)jarFolder { return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"engine/host"]; }

+ (NSDictionary *)startOnPort:(int)port {
#if YZ_EMBEDDED_JVM
    @synchronized (self) {
        if (engineLog) return @{@"started": @YES, @"log": engineLog};
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *runtime = [self runtimeFolder];
        NSString *jarFolder = [self jarFolder];
        NSMutableArray<NSString *> *jars = [NSMutableArray array];
        for (NSString *file in [[files contentsOfDirectoryAtPath:jarFolder error:NULL] sortedArrayUsingSelector:@selector(compare:)]) {
            if ([file.pathExtension isEqualToString:@"jar"]) [jars addObject:[jarFolder stringByAppendingPathComponent:file]];
        }
        if (jars.count == 0 || ![files fileExistsAtPath:[runtime stringByAppendingPathComponent:@"modules/java.base"]]) {
            NSLog(@"embedded engine: files missing in the app (%d jars in engine/host)", (int)jars.count);
            return @{@"started": @NO, @"reason": @"这个安装包里的引擎文件不完整"};
        }
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        NSString *data = [support stringByAppendingPathComponent:@"engine"];
        NSString *log = [caches stringByAppendingPathComponent:@"engine.log"];
        [files createDirectoryAtPath:data withIntermediateDirectories:YES attributes:nil error:NULL];
        [files createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:NULL];
        [files removeItemAtPath:log error:NULL];
        engineLog = log;
        engineLogPath = strdup(log.fileSystemRepresentation);
        mark("start asked: port %d, %d jars", port, (int)jars.count);
        NSString *classpath = [jars componentsJoinedByString:@":"];
        // The JVM wants a deep stack for its first thread, and that thread stays in the engine's main for good.
        NSThread *thread = [[NSThread alloc] initWithBlock:^{ runEngine(port, data, log, classpath, runtime); }];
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

static void runEngine(int port, NSString *data, NSString *log, NSString *classpath, NSString *runtime) {
    @autoreleasepool {
        NSArray<NSString *> *arguments = @[
            // As Yingxia's apps start this JVM: one collector, -Xrs and no attach listener (the JVM is a guest in
            // this process), a deep stack for the interpreter. Classes converted from dex are not verified, as on
            // the desktop.
            @"-Xmx512m", @"-Xms32m", @"-Xss2m", @"-XX:CompressedClassSpaceSize=128m", @"-XX:+UseSerialGC",
            @"-XX:+DisableAttachMechanism", @"-Xrs",
            // Signals that are handled when the JVM starts stay as they are (quietSignals).
            @"-XX:+AllowUserSignalHandlers",
            @"-XX:+UnlockDiagnosticVMOptions", @"-XX:-BytecodeVerificationRemote",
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
