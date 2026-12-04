#!/bin/bash
# The engine inside the iOS app runs in a JVM that is linked into the app: OpenJDK's Zero interpreter, built by
# Yingxia's scripts (jo32/tvbox-silicon, Scripts/build-apple-jvm.sh). This puts that JVM where the app's build
# and the built app need it. macOS only; the iOS simulator on Apple silicon only, so far.
#
#   tools/ios-runtime/stage.sh flags <yingxia checkout>
#       writes client/ios/Flutter/EmbeddedEngine.xcconfig: the runner is then compiled with the engine's launcher
#       (ios/Runner/EmbeddedEngine.m) and linked with the JVM's static libraries. Without that file the app
#       builds as before, without an engine of its own.
#   tools/ios-runtime/stage.sh embed <yingxia checkout> <Runner.app> <folder of the engine's jars>
#       copies what the JVM reads at run time into the built app (lib: module classes, security settings,
#       certificates, time zones) and the engine's jars (engine/host), and signs the app again for the simulator.
#       The JVM looks for lib/modules beside the binary it is linked into before it reads any option, so its
#       home is the app's lib folder and nowhere else.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
command="${1:-}"
yingxia="$(cd "${2:?the Yingxia checkout}" && pwd)"
target=ios-simulator
conf=ios-aarch64-zero-simulator
jdk="$yingxia/build/apple-runtime/openjdk-mobile/build/$conf"
lib="$jdk/images/static-libs/lib"
boot="$yingxia/build/apple-runtime/boot-jdk/jdk-26.0.2.1+1/Contents/Home"
ffi="$yingxia/build/apple-runtime/libffi-$target-3.4.8/install/lib/libffi.a"
for file in "$lib/zero/libjvm.a" "$ffi" "$boot/include/jni.h"; do
  test -f "$file" || { echo "missing $file: build the JVM first (Scripts/build-apple-jvm.sh $target, then Scripts/test-apple-jvm.sh $target)" >&2; exit 1; }
done

case "$command" in
  flags)
    # Every object of the JVM and of the class library's native halves is kept: the JVM finds them by name.
    link="-Wl,-force_load,$lib/zero/libjvm.a"
    for name in java net nio zip jimage verify; do link="$link -Wl,-force_load,$lib/lib$name.a"; done
    out="$root/client/ios/Flutter/EmbeddedEngine.xcconfig"
    cat > "$out" <<EOF
// Written by tools/ios-runtime/stage.sh: the JVM (OpenJDK Zero) for the engine inside the app.
GCC_PREPROCESSOR_DEFINITIONS = \$(inherited) YZ_EMBEDDED_JVM=1
HEADER_SEARCH_PATHS = \$(inherited) "$boot/include" "$boot/include/darwin"
OTHER_LDFLAGS = \$(inherited) $link $ffi -lc++ -lz -liconv -framework Security -framework CoreGraphics -Wl,-export_dynamic
EXCLUDED_ARCHS[sdk=iphonesimulator*] = i386 x86_64
// The JVM looks for the native halves of its class library in the main program only. A debug build would
// otherwise keep the app's code, the JVM with it, in a library of its own (Runner.debug.dylib).
ENABLE_DEBUG_DYLIB = NO
EOF
    echo "wrote $out"
    ;;
  embed)
    app="${3:?the built Runner.app}"
    jars="${4:?the folder with the engine jars}"
    test -d "$app" || { echo "no app at $app" >&2; exit 1; }
    home="$app/lib"
    mkdir -p "$home/modules" "$home/lib/security" "$home/conf/security" "$app/engine/host"
    rsync -a --delete "$jdk/jdk/modules/" "$home/modules/"
    # The JVM build makes static libraries and classes, not a runtime image: the settings and the trust store
    # an image would have come from the JDK that built it.
    cp "$boot/conf/security/java.security" "$home/conf/security/java.security"
    rsync -a --delete "$boot/conf/security/policy/" "$home/conf/security/policy/"
    cp "$boot/lib/security/cacerts" "$home/lib/security/cacerts"
    cp "$boot/lib/tzdb.dat" "$home/lib/tzdb.dat"
    rm -f "$app/engine/host/"*.jar
    cp "$jars"/*.jar "$app/engine/host/"
    codesign --force --sign - "$app"
    echo "engine in $app: jars $(du -sh "$app/engine" | cut -f1), JVM home $(du -sh "$home" | cut -f1) ($(ls "$app/engine/host" | wc -l | tr -d ' ') jars, $(ls "$home/modules" | wc -l | tr -d ' ') modules)"
    ;;
  *)
    echo "usage: $0 flags <yingxia checkout> | embed <yingxia checkout> <Runner.app> <engine jars>" >&2
    exit 2
    ;;
esac
