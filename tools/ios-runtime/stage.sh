#!/bin/bash
# The engine inside the iOS app runs in a JVM that is linked into the app: OpenJDK's Zero interpreter, built by
# Yingxia's scripts (jo32/tvbox-silicon, Scripts/build-apple-jvm.sh). This puts that JVM where the app's build
# and the built app need it. macOS on Apple silicon only. <target> is `ios` (a device) or `ios-simulator`.
#
#   tools/ios-runtime/stage.sh jvm <yingxia checkout> <target>
#       builds the JVM's static libraries and module classes for the target, when they are not there yet.
#   tools/ios-runtime/stage.sh host-jdk <yingxia checkout>
#       builds a JDK of the same sources for this Mac, for its jlink (see `image`). Half an hour on a small machine.
#   tools/ios-runtime/stage.sh image <yingxia checkout> <target>
#       links the module classes into one image file. An app for a device needs that: tools that sign an app
#       take every file that begins with CAFEBABE, as every .class file does, for a program to sign, and fail.
#   tools/ios-runtime/stage.sh flags <yingxia checkout> <target>
#       writes client/ios/Flutter/EmbeddedEngine.xcconfig: the runner is then compiled with the engine's launcher
#       (ios/Runner/EmbeddedEngine.m) and linked with the JVM's static libraries. Without that file the app
#       builds as before, without an engine of its own.
#   tools/ios-runtime/stage.sh embed <yingxia checkout> <target> <Runner.app> <folder of the engine's jars>
#       copies what the JVM reads at run time into the built app (lib: the classes, security settings,
#       certificates, time zones) and the engine's jars (engine/host). The JVM looks for its classes beside the
#       program it is linked into before it reads any option, so its home is the app's lib folder and nowhere
#       else. An app for the simulator is signed again for it; one for a device is left unsigned.
#   tools/ios-runtime/stage.sh ipa <Runner.app> <file.ipa>
#       packs the app as an .ipa (unsigned: whoever installs it signs it).
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
command="${1:-}"
usage() {
  echo "usage: $0 jvm|image|flags <yingxia checkout> <ios|ios-simulator> | host-jdk <yingxia checkout> | embed <yingxia checkout> <target> <Runner.app> <engine jars> | ipa <Runner.app> <file.ipa>" >&2
  exit 2
}

if [ "$command" = ipa ]; then
  app="$(cd "${2:?the built Runner.app}" && pwd)"
  out="${3:?the .ipa to write}"
  stage="$(mktemp -d)"
  mkdir "$stage/Payload"
  cp -R "$app" "$stage/Payload/Runner.app"
  rm -f "$out"
  (cd "$stage" && zip -qry packed.ipa Payload)
  mv "$stage/packed.ipa" "$out"
  rm -rf "$stage"
  echo "packed $out ($(du -h "$out" | cut -f1))"
  exit 0
fi

yingxia="$(cd "${2:?the Yingxia checkout}" && pwd)"
work="$yingxia/build/apple-runtime"
sources="$work/openjdk-mobile"
boot="$work/boot-jdk/jdk-26.0.2.1+1/Contents/Home"
# The JDK for this Mac: its packed image when that was built, else the one the build runs from.
host="$sources/build/macosx-host/images/jdk"
if [ ! -x "$host/bin/jlink" ]; then host="$sources/build/macosx-host/jdk"; fi
# The modules Yingxia's script builds; jdk.charsets has GBK, GB2312, GB18030 and Big5, which sites still serve.
modules=java.base,java.management,java.logging,java.naming,java.security.sasl,java.xml,jdk.zipfs,jdk.httpserver,jdk.unsupported,jdk.charsets

target() {
  case "${1:-}" in
    ios) conf=ios-aarch64-zero-release ;;
    ios-simulator) conf=ios-aarch64-zero-simulator ;;
    *) usage ;;
  esac
  target="$1"
  jdk="$sources/build/$conf"
  lib="$jdk/images/static-libs/lib"
  ffi="$work/libffi-$target-3.4.8/install/lib/libffi.a"
  image="$work/yz-image-$target/modules"
}

case "$command" in
  jvm)
    target "${3:-}"
    if [ -f "$lib/zero/libjvm.a" ] && [ -f "$ffi" ] && [ -d "$jdk/jdk/modules/java.base" ] && [ -f "$jdk/spec.gmk" ]; then
      echo "the JVM for $target is there: $lib"
    else
      # Their script clones the sources, which only works when the folder is not there: what a cache brought
      # back of another build of them is set aside meanwhile.
      if [ -d "$sources" ] && [ ! -d "$sources/.git" ]; then rm -rf "$sources.kept"; mv "$sources" "$sources.kept"; fi
      (cd "$yingxia" && JOBS="${JOBS:-$(sysctl -n hw.ncpu)}" Scripts/build-apple-jvm.sh "$target")
      if [ -d "$sources.kept" ]; then cp -R "$sources.kept/." "$sources/"; rm -rf "$sources.kept"; fi
    fi
    ;;
  host-jdk)
    if [ -x "$host/bin/jlink" ] && [ -x "$host/bin/jmod" ]; then
      echo "the host JDK is there: $host"
      exit 0
    fi
    test -x "$boot/bin/java" || { echo "missing $boot: build the JVM for a target first (stage.sh jvm)" >&2; exit 1; }
    # The sources as Yingxia's script leaves them: its revision, its patch. They are not there when the JVM for
    # the target came out of a cache.
    if [ ! -d "$sources/.git" ]; then
      revision="$(sed -n 's/^REVISION=//p' "$yingxia/Scripts/build-apple-jvm.sh")"
      test -n "$revision"
      rm -rf "$sources.fresh"
      git init -q "$sources.fresh"
      git -C "$sources.fresh" remote add origin https://github.com/openjdk/mobile.git
      git -C "$sources.fresh" fetch -q --depth 1 origin "$revision"
      git -C "$sources.fresh" checkout -q --detach FETCH_HEAD
      git -C "$sources.fresh" apply "$yingxia/Runtime/AppleRuntime/patches/openjdk-apple-zero.patch"
      # What a cache brought back of an earlier build of these sources stays.
      if [ -d "$sources" ]; then cp -R "$sources/." "$sources.fresh/"; rm -rf "$sources"; fi
      mv "$sources.fresh" "$sources"
    fi
    # A JDK for the Mac compiles shaders for its windows, and its configure asks for the tool even when nothing
    # of that is built; newer Xcodes only fetch it on request.
    xcrun -sdk macosx metal --version >/dev/null 2>&1 || xcodebuild -downloadComponent MetalToolchain || true
    jobs="${JOBS:-$(sysctl -n hw.ncpu)}"
    (cd "$sources" && sh configure --with-conf-name=macosx-host --disable-warnings-as-errors --with-native-debug-symbols=none --with-boot-jdk="$boot")
    # jlink and jmod need the JVM and six modules; the JDK that the build runs from has them once these are
    # made, in a fraction of the time the whole JDK takes. The whole JDK is made when that gives no working jlink.
    built="$sources/build/macosx-host/jdk"
    if (cd "$sources" && make CONF=macosx-host JOBS="$jobs" hotspot java.base java.compiler jdk.compiler jdk.internal.opt jdk.jdeps jdk.jlink) \
      && "$built/bin/jlink" --version && "$built/bin/jmod" --version; then
      host="$built"
    else
      echo "the JDK the build runs from has no working jlink: making the whole JDK" >&2
      (cd "$sources" && make CONF=macosx-host JOBS="$jobs" jdk-image)
      host="$sources/build/macosx-host/images/jdk"
    fi
    "$host/bin/jlink" --version
    echo "host JDK: $host"
    ;;
  image)
    target "${3:-}"
    for file in "$host/bin/jlink" "$host/bin/jmod" "$jdk/spec.gmk"; do
      test -e "$file" || { echo "missing $file (stage.sh host-jdk, stage.sh jvm)" >&2; exit 1; }
    done
    link="$work/yz-jlink-$target"
    rm -rf "$link" "$(dirname "$image")"
    mkdir -p "$link/jmods" "$(dirname "$image")"
    # The module classes as built have no target platform, which jlink asks of java.base; a jmod records it.
    platform="$(sed -n 's/^OPENJDK_MODULE_TARGET_PLATFORM := //p' "$jdk/spec.gmk")"
    test -n "$platform"
    "$host/bin/jmod" create --class-path "$jdk/jdk/modules/java.base" --target-platform "$platform" "$link/jmods/java.base.jmod"
    path="$link/jmods"
    for module in ${modules//,/ }; do [ "$module" = java.base ] || path="$path:$jdk/jdk/modules/$module"; done
    "$host/bin/jlink" --module-path "$path" --add-modules "$modules" --output "$link/image"
    cp "$link/image/lib/modules" "$image"
    echo "image for $platform: $image ($(du -h "$image" | cut -f1))"
    ;;
  flags)
    target "${3:-}"
    for file in "$lib/zero/libjvm.a" "$ffi" "$boot/include/jni.h"; do
      test -f "$file" || { echo "missing $file (stage.sh jvm)" >&2; exit 1; }
    done
    # Every object of the JVM and of the class library's native halves is kept: the JVM finds them by name.
    link="-Wl,-force_load,$lib/zero/libjvm.a"
    for name in java net nio zip jimage verify management; do
      if [ -f "$lib/lib$name.a" ]; then link="$link -Wl,-force_load,$lib/lib$name.a"; fi
    done
    out="$root/client/ios/Flutter/EmbeddedEngine.xcconfig"
    cat > "$out" <<EOF
// Written by tools/ios-runtime/stage.sh for $target: the JVM (OpenJDK Zero) for the engine inside the app.
GCC_PREPROCESSOR_DEFINITIONS = \$(inherited) YZ_EMBEDDED_JVM=1
HEADER_SEARCH_PATHS = \$(inherited) "$boot/include" "$boot/include/darwin"
OTHER_LDFLAGS = \$(inherited) $link $ffi -lc++ -lz -liconv -framework Security -framework CoreGraphics -Wl,-export_dynamic
EXCLUDED_ARCHS[sdk=iphonesimulator*] = i386 x86_64
// The JVM is built for iOS 17 and later.
IPHONEOS_DEPLOYMENT_TARGET = 17.0
// The JVM looks for the native halves of its class library in the main program only, by name. A debug build
// would otherwise keep the app's code, the JVM with it, in a library of its own (Runner.debug.dylib), and a
// build for distribution would strip the names.
ENABLE_DEBUG_DYLIB = NO
STRIP_STYLE = non-global
EOF
    echo "wrote $out"
    ;;
  embed)
    target "${3:-}"
    app="${4:?the built Runner.app}"
    jars="${5:?the folder with the engine jars}"
    test -d "$app" || { echo "no app at $app" >&2; exit 1; }
    home="$app/lib"
    rm -rf "$home"
    mkdir -p "$home/lib/security" "$home/conf/security" "$app/engine/host"
    if [ -f "$image" ]; then
      cp "$image" "$home/lib/modules"
      classes="one image, $(du -h "$image" | cut -f1)"
    elif [ "$target" = ios-simulator ]; then
      # Good enough for the simulator, where nobody signs the app's files one by one.
      mkdir -p "$home/modules"
      rsync -a --delete "$jdk/jdk/modules/" "$home/modules/"
      classes="$(ls "$home/modules" | wc -l | tr -d ' ') module folders"
    else
      echo "an app for a device needs the classes as one image (stage.sh image)" >&2
      exit 1
    fi
    # The JVM build makes static libraries and classes, not a runtime image: the settings and the trust store
    # an image would have come from the JDK that built it.
    cp "$boot/conf/security/java.security" "$home/conf/security/java.security"
    rsync -a --delete "$boot/conf/security/policy/" "$home/conf/security/policy/"
    cp "$boot/lib/security/cacerts" "$home/lib/security/cacerts"
    cp "$boot/lib/tzdb.dat" "$home/lib/tzdb.dat"
    rm -f "$app/engine/host/"*.jar
    cp "$jars"/*.jar "$app/engine/host/"
    if [ "$target" = ios-simulator ]; then codesign --force --sign - "$app"; fi
    echo "engine in $app: jars $(du -sh "$app/engine" | cut -f1) ($(ls "$app/engine/host" | wc -l | tr -d ' ') of them), JVM home $(du -sh "$home" | cut -f1) ($classes)"
    ;;
  *)
    usage
    ;;
esac
