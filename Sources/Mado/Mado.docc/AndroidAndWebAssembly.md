# Android and WebAssembly

Build the included demos and connect Mado to a native activity or a browser host.

## Android

Use Linux or WSL with Swift 6.3.1, the [matching Swift SDK for Android](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html), and NDK r27d. Configure the Swift SDK with its `swift-android/scripts/setup-android-sdk.sh` script. The APK build also needs Android SDK Platform 35, Build Tools 35.0.0, a JDK, Python 3, `readelf`, and `zip`.

Run the following commands from the Mado checkout.

```sh
export ANDROID_SDK_ROOT=/path/to/Android/Sdk
export MADO_ANDROID_SWIFT_SDK=/path/to/swift-6.3.1-RELEASE_android.artifactbundle/swift-android
bash Android/build-apk.sh x86_64
adb install -r Android/.build/apk-x86_64/MadoDemo-x86_64.apk
```

Use `arm64-v8a` with the same script for an ARM64 device. The demo exposes one surface. Tap it to show the keyboard and use `adb logcat -s MadoDemo` to inspect text input and IME events. The first Back press hides the keyboard. A subsequent press offers a close request.

For your own application, call `AndroidActivityHost.run(_:activity:)` from `ANativeActivity_onCreate`. Include the [Java activity sources](https://github.com/AdaEngine/Mado/tree/main/Android/Java/org/mado/android) and set the manifest activity to `org.mado.android.MadoActivity` for the software keyboard and file drops. Retain the native surface only for the lifetime reported by the application handler.

A source application must grant Android read access to dragged files. Mado copies them to your app's cache in the background and sends the paths of successful copies in `.filesDropped`. Move the copies to persistent storage if you need to keep them.

## WebAssembly

Use Linux or WSL with Swift 6.3.1 and the [matching WebAssembly SDK](https://www.swift.org/documentation/articles/wasm-getting-started.html). Build the demo as a WASI reactor so the browser can drive the event loop after `runApp` returns.

```sh
swift build -c release --product MadoDemo --swift-sdk swift-6.3.1-RELEASE_wasm \
  -Xswiftc -Xclang-linker -Xswiftc -mexec-model=reactor
cp .build/wasm32-unknown-wasip1/release/MadoDemo.wasm Web/
npm --prefix Web ci
python3 Web/serve.py
```

The script serves the demo at [localhost port 8080](http://127.0.0.1:8080/). On Windows, you can start it with `py -3 Web/serve.py` once the WebAssembly module and JavaScript dependencies are in place.

`Web/host.js` creates canvases and sends DOM events to Swift. Use `canvas(id)` on the object returned by `startMado` to connect a renderer. Use `droppedFiles(id)` to access browser `File` objects. Fullscreen and clipboard availability depend on browser permissions and user interactions. A secure context such as localhost is required for clipboard access.
