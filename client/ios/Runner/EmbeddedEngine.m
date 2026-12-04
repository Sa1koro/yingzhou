#import "EmbeddedEngine.h"

// Set by Flutter/EmbeddedEngine.xcconfig (tools/ios-runtime/stage.sh), together with the JVM's static libraries
// and headers. Without it this file is only the channel that says there is no engine.
#if YZ_EMBEDDED_JVM
#include <jni.h>
static void runEngine(int port, NSString *data, NSString *log, NSString *classpath, NSString *runtime);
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

/// The JVM's files in the app: `engine/lib` is its home (the module classes, security settings, time zones) and
/// `engine/host` holds the engine's jars.
+ (NSString *)runtimeFolder { return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"engine/lib"]; }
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
/// What went wrong before the engine could write its own log.
static void note(NSString *log, NSString *text) {
    NSLog(@"embedded engine: %@", text);
    [[text stringByAppendingString:@"\n"] writeToFile:log atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

static void runEngine(int port, NSString *data, NSString *log, NSString *classpath, NSString *runtime) {
    @autoreleasepool {
        NSArray<NSString *> *arguments = @[
            // As the desktop app starts it; -Xrs and no attach listener, as the JVM is a guest in this process.
            @"-Xss1m", @"-Xms16m", @"-Xmx512m", @"-XX:+UseSerialGC", @"-XX:MinHeapFreeRatio=10", @"-XX:MaxHeapFreeRatio=30",
            @"-XX:+UnlockDiagnosticVMOptions", @"-XX:-BytecodeVerificationRemote", @"-XX:+DisableAttachMechanism", @"-Xrs",
            [@"-Djava.home=" stringByAppendingString:runtime],
            [@"-Djava.class.path=" stringByAppendingString:classpath],
            [@"-Djava.io.tmpdir=" stringByAppendingString:NSTemporaryDirectory()],
            [@"-Duser.home=" stringByAppendingString:data],
        ];
        JavaVMOption options[arguments.count];
        for (NSUInteger i = 0; i < arguments.count; i++) {
            options[i].optionString = (char *)arguments[i].UTF8String;
            options[i].extraInfo = NULL;
        }
        JavaVMInitArgs init = { .version = JNI_VERSION_1_8, .nOptions = (jint)arguments.count, .options = options, .ignoreUnrecognized = JNI_FALSE };
        JavaVM *vm = NULL;
        JNIEnv *env = NULL;
        jint status = JNI_CreateJavaVM(&vm, (void **)&env, &init);
        if (status != JNI_OK) {
            note(log, [NSString stringWithFormat:@"JNI_CreateJavaVM returned %d", status]);
            return;
        }
        jclass launcher = (*env)->FindClass(env, "tvbox/engine/server/EmbeddedKt");
        jmethodID run = launcher ? (*env)->GetStaticMethodID(env, launcher, "runEmbedded", "(ILjava/lang/String;Ljava/lang/String;)V") : NULL;
        if (!run) {
            if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
            note(log, @"the engine's classes are not on the class path");
            return;
        }
        jstring dataText = (*env)->NewStringUTF(env, data.UTF8String);
        jstring logText = (*env)->NewStringUTF(env, log.UTF8String);
        // Returns only when the engine ends.
        (*env)->CallStaticVoidMethod(env, launcher, run, (jint)port, dataText, logText);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionDescribe(env); (*env)->ExceptionClear(env); }
        NSLog(@"embedded engine: ended");
    }
}
#endif

@end
