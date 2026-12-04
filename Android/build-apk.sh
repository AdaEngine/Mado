#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
abi=${1:-arm64-v8a}
case "$abi" in
    arm64-v8a) arch=aarch64 ;;
    x86_64) arch=x86_64 ;;
    *) printf 'Use arm64-v8a or x86_64.\n' >&2; exit 1 ;;
esac
: "${ANDROID_SDK_ROOT:?Set ANDROID_SDK_ROOT to the Android SDK directory}"
: "${MADO_ANDROID_SWIFT_SDK:?Set MADO_ANDROID_SWIFT_SDK to swift-android inside the configured SDK bundle}"

swift_bin=${MADO_SWIFT_BIN:-swift}
android_build_tools=${MADO_ANDROID_BUILD_TOOLS:-35.0.0}
tools="$ANDROID_SDK_ROOT/build-tools/$android_build_tools"
jar="$ANDROID_SDK_ROOT/platforms/android-35/android.jar"
sdk_root=$(cd "$MADO_ANDROID_SWIFT_SDK/../.." && pwd)
bundle=$(cd "$MADO_ANDROID_SWIFT_SDK" && pwd)
work="$here/.build/apk-$abi"
stage="$work/stage"
mkdir -p "$stage/lib/$abi"

target="$arch-unknown-linux-android28"
build="$work/swift"
swift_args=(--package-path "$here" --product MadoAndroidDemo --swift-sdks-path "$sdk_root"
            --swift-sdk "$target" --scratch-path "$build" -c release)
"$swift_bin" build "${swift_args[@]}"
binary_dir=$("$swift_bin" build "${swift_args[@]}" --show-bin-path)
demo="$binary_dir/libMadoAndroidDemo.so"

python3 - "$demo" "$stage/lib/$abi" "$bundle" "$arch" <<'PY'
from collections import deque
from pathlib import Path
import re
import shutil
import subprocess
import sys

entry, destination, sdk = (Path(arg) for arg in sys.argv[1:4])
arch = sys.argv[4]
runtime = sdk / f"swift-resources/usr/lib/swift-{arch}/android"
ndk = sdk / f"ndk-sysroot/usr/lib/{arch}-linux-android"
pending = deque([entry])
library_names = set()
while pending:
    library = pending.popleft()
    if library.name in library_names:
        continue
    library_names.add(library.name)
    shutil.copyfile(library, destination / library.name)
    dynamic = subprocess.check_output(["readelf", "-d", library], text=True)
    for name in re.findall(r"\(NEEDED\).*\[(.*?)\]", dynamic):
        if (runtime / name).is_file():
            pending.append(runtime / name)
        elif name == "libc++_shared.so":
            pending.append(ndk / name)
for library in destination.glob("*.so"):
    if library.name not in library_names:
        library.unlink()
PY

unsigned="$work/unsigned.apk"
if [[ -x "$tools/aapt2" ]]; then
    "$tools/aapt2" link -I "$jar" --manifest "$here/AndroidManifest.xml" -o "$unsigned"
else
    # A WSL cross-build can reuse the Android SDK installed on the Windows host.
    "$tools/aapt2.exe" link -I "$(wslpath -w "$jar")" --manifest "$(wslpath -w "$here/AndroidManifest.xml")" \
        -o "$(wslpath -w "$unsigned")"
fi
classes="$work/java-classes"
mkdir -p "$classes"
javac --release 8 -classpath "$jar" -d "$classes" "$here"/Java/org/mado/android/*.java
java -cp "$tools/lib/d8.jar" com.android.tools.r8.D8 --min-api 28 --lib "$jar" --output "$stage" \
    "$classes"/org/mado/android/*.class
(cd "$stage" && zip -q -r "$unsigned" lib classes.dex)

keystore="$here/.build/mado-demo.jks"
(
    flock 9
    if [[ ! -f "$keystore" ]]; then
        keytool -genkeypair -keystore "$keystore" -storepass mado-demo -keypass mado-demo -alias demo \
            -dname 'CN=Mado Android Demo' -keyalg RSA -keysize 2048 -validity 3650
    fi
) 9>"$keystore.lock"
apk="$work/MadoDemo-$abi.apk"
java -jar "$tools/lib/apksigner.jar" sign --ks "$keystore" --ks-pass pass:mado-demo --out "$apk" "$unsigned"
printf '%s\n' "$apk"
