# Mado

Mado переносит оконный API `winit` 0.31 на Swift. Библиотека создаёт окна и поверхности, передаёт события и предоставляет нативные дескрипторы для графического движка. Поддержка каждой платформы описана ниже.

## Запуск

Для настольной сборки нужен Swift 6.0 или новее. В папке `mado` выполните команду.

```sh
swift run MadoDemo
```

На Windows используется Win32 из установленного Windows SDK. На Linux нужен X11, XWayland или Wayland. Пакеты для сборки в Ubuntu — `libx11-dev`, `libxrandr-dev`, `libx11-xcb-dev`, `libxcb1-dev`, `libxcb-randr0-dev`, `libxi-dev`, `libxext-dev`, `libxcursor-dev`, `libwayland-dev`, `libxkbcommon-dev` и `libcairo2-dev`. В окружении с `DISPLAY` по умолчанию используется X11. Для Wayland запустите `swift run MadoDemo --wayland` или создайте `EventLoop(linuxBackend: .wayland)`. Демо выводит имя монитора и события изменения размера и текстового ввода в терминал.

## Возможности

- Цикл событий с режимами `.wait`, `.poll` и `.waitUntil`. `EventLoopProxy` будит цикл из фонового потока.
- Несколько окон с отдельными `WindowID`. Можно менять размер, положение, видимость, рамку и курсор. На X11 разворачивание, сворачивание и полноэкранный режим зависят от оконного менеджера.
- События фокуса, изменения размера, перерисовки, клавиатуры, текстового ввода и мыши. На X11 масштаб берётся из `MADO_X11_SCALE_FACTOR` или `Xft.dpi`. На Wayland масштаб задаёт композитор.
- `availableMonitors()`, `primaryMonitor()` и `window.currentMonitor` дают снимки мониторов с размером, положением, масштабом и частотой обновления, когда она доступна.
- `Window.nativeHandle` возвращает HWND, пару `Display*` и XID для X11, `wl_display` и `wl_surface` для Wayland, `ANativeWindow` для Android или идентификатор холста для браузера. Android выдаёт дескриптор на период жизни поверхности между `canCreateSurfaces` и `destroySurfaces`.

Обычный `EventLoop` работает в главном потоке, создаёт окна через `ActiveEventLoop` и закрывает их при выходе. Событие `.closeRequested` позволяет приложению решить, закрыть выбранное окно через `destroy()` или завершить цикл через `exit()`.

```swift
import Mado

@MainActor
final class App: ApplicationHandler {
    func canCreateSurfaces(_ eventLoop: ActiveEventLoop) {
        do {
            let window = try eventLoop.createWindow(WindowAttributes(title: "Моё окно"))
            window.requestRedraw()
        } catch {
            print(error)
            eventLoop.exit()
        }
    }

    func windowEvent(_ eventLoop: ActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        if event == .closeRequested { eventLoop.exit() }
    }
}

try EventLoop().runApp(App())
```

## Расширенный API Windows

Настройки `WindowAttributes.windows` позволяют задать владельца, дочернее окно, popup, модальный диалог, меню, имя оконного класса, значки и оформление DWM. `WindowsWindowPositioner` привязывает popup к прямоугольнику в окне владельца и может перевернуть, сдвинуть или уменьшить его по границам рабочей области монитора. Открытый popup следует за окном-владельцем Mado.

`Window` на Windows позволяет менять минимальный и максимальный размеры, оконные кнопки, уровень окна, цвет рамки и заголовка, тему, значки и системное меню. `setCursorGrab`, `setCursorPosition` и `setCustomCursor` управляют курсором. `dragWindow` и `dragResizeWindow` запускают системное перемещение и изменение размера. Режимы дисплея доступны через `WindowsVideoMode.available(on:)`. Для небольших изменений используйте обычное окно или `setBorderlessFullscreen(on:)`. `setExclusiveFullscreen` меняет системный видеорежим и восстанавливает его при выходе из полноэкранного режима или уничтожении окна.

`listenToDevices(.whenFocused)` включает Raw Input. `ApplicationHandler.deviceEvent` получает события устройств, движения, колеса, кнопок и клавиш. Событие `.pen` передаёт координаты, давление, наклон, вращение и состояние кнопки пера, если их предоставляет устройство.

`runAppOnDemand` запускает отдельную сессию на том же цикле событий. `startPumping`, `pumpEvents(timeout:)` и `stopPumping` позволяют приложению управлять обработкой очереди Windows. `EventLoop(windows:)` принимает настройки DPI и перехватчик сообщений.

Для Win32-окна на отдельном потоке создайте `WindowsThreadEventLoop` прямо на этом потоке и передайте обработчик `WindowsThreadApplicationHandler`. Окна и обработчик остаются на потоке-владельце, а `EventLoopProxy` можно отправить на другой поток и использовать для пробуждения. На процесс допускается один активный Win32-цикл. Обычный `EventLoop` по-прежнему использует `@MainActor`. Доступность отдельных параметров DWM зависит от версии Windows.

В Windows `KeyEvent` передаёт физическую позицию (`physicalKey`), значение в текущей раскладке (`logicalKey`), значение без модификаторов (`keyWithoutModifiers`), текст и текст со всеми модификаторами. Например, у Ctrl+A физическая позиция `KeyA`, а `textWithAllModifiers` может содержать управляющий символ. `modifierKeys` различает левую и правую клавиши, а `isSynthetic` отмечает события, которые Mado создаёт при смене фокуса. Для готового текстового ввода используйте `.textInput` и события IME.

`setWindowsClipboard`, `windowsClipboardFormats` и `readWindowsClipboard` передают несколько форматов. `WindowsTransferItem` поддерживает текст, HTML, PNG, списки файлов, DIB и зарегистрированные форматы Win32. `startWindowsDrag` запускает исходящее OLE-перетаскивание и возвращает действие или отмену. Входящие события сообщают о входе, движении, выходе и сбросе. По умолчанию Mado принимает файлы с действием копирования. `setWindowsDropPolicy` позволяет выбрать действие и форматы. Для перемещения завершите обработку в синхронном приёмнике до подтверждения Windows.

OLE передаёт данные через `HGLOBAL` и `IStream`. Для передачи файлов без пути на диске используйте `WindowsTransferItem.virtualFiles`. Получатель выбирает `.fileDescriptors` и нужные `.fileContents(index:)`. Mado читает выбранные потоки частями и выдаёт готовые байты в `WindowsDrop`.

## Текстовый буфер обмена

Вызовите эти методы внутри `ApplicationHandler`. Результат чтения приходит через обратный вызов в главном потоке. Значение `nil` означает, что текст в буфере обмена отсутствует.

```swift
try eventLoop.setClipboardText("Привет! 🙂")
try eventLoop.requestClipboardText { result in
    switch result {
    case .success(let text): print(text ?? "Буфер обмена пуст")
    case .failure(let error): print(error.localizedDescription)
    }
}
```

На X11 Mado отдаёт содержимое буфера обмена другим приложениям, пока работает цикл событий. После закрытия приложения данные сохраняются, если их уже забрал менеджер буфера обмена. Mado поддерживает обычную и поэтапную передачу через INCR.

На Wayland записывайте данные после события клавиатуры, мыши или касания. Композитор требует серийный номер ввода для записи.

В Linux `setLinuxClipboard` публикует несколько `LinuxTransferItem` с типами MIME и двоичными данными. `requestLinuxClipboardFormats` запрашивает список типов, а `requestLinuxClipboardData` читает выбранный тип. Для выделения PRIMARY передайте `selection: .primary`. На Wayland PRIMARY доступен при поддержке `primary-selection-v1` композитором.

## Перетаскивание файлов

Событие `.filesDropped` передаёт локальные пути в Windows, X11 и Wayland. В браузере событие содержит имена файлов, а `droppedFiles(id)` у объекта `startMado` возвращает объекты `File` из последнего перетаскивания на этот холст.

В Linux окно по умолчанию принимает `text/uri-list` с копированием. Для постоянной политики задайте `WindowAttributes.linux.dropFormats` и `dropAction`. Через `setLinuxDropHandler` можно выбирать несколько форматов и допустимые действия по позиции курсора и содержимому предложения. Верните `nil`, чтобы отклонить предложение. `requestLinuxDragData` читает предложенный формат до сброса. После успешного сброса `.linuxDragDropped` передаёт выбранные данные в `items`.

Для отправки вызовите `startLinuxDrag` из обработчика нажатия кнопки мыши. Wayland также поддерживает начало перетаскивания из события касания. Для файлов используйте `LinuxTransferItem.files` с массивом URL. `LinuxDragPayload` запрашивает данные у приложения только при чтении формата получателем. `LinuxDragIcon` задаёт изображение и смещение, а `cancelLinuxDrag` завершает исходящее перетаскивание. Обрабатывайте результат `.move` как подтверждение передачи.

Доступны копирование и перемещение. X11 также поддерживает ссылку, а Wayland позволяет запросить решение после сброса. Чтобы показать выбор, верните `.ask` как предпочтительное действие и включите в список допустимых действий `.copy` или `.move`. Затем обработайте `.linuxDragActionRequested` и передайте действие в `resolveLinuxDragAction`. Значение `nil` или истечение 30 секунд отклоняет сброс.

На Android откройте Mado рядом с приложением, которое поддерживает перетаскивание файлов между окнами. Удерживайте один или несколько выбранных файлов и перетащите их на поверхность Mado. Приложение-источник должно передать Android разрешение на чтение. Демо окрашивает окно в зелёный и выводит пути и размеры файлов в `adb logcat -s MadoDemo`.

На Android `.filesDropped` передаёт пути к копиям в кэше приложения. Копирование идёт в фоне, а событие приходит после завершения. При нескольких файлах событие содержит все успешно скопированные пути. Для долговременного хранения переместите нужные копии из кэша в постоянное хранилище приложения.

## Композиция текста через IME

Включите композицию через `try window.setIMEEnabled(true)`. Метод `setIMECursorArea(position:size:)` задаёт область курсора в физических пикселях относительно поверхности. Событие `.ime(.preedit(...))` содержит текущий вариант текста и положение курсора внутри него в байтах UTF-8. Событие `.ime(.commit(...))` передаёт готовый текст для вставки. Обрабатывайте также `.textInput` для клавиш, которые платформа передаёт напрямую.

На Wayland и Android редактор может передать текст и выделение через `setIMESurroundingText(_:selection:)`. Диапазон выделения задаётся в байтах UTF-8. Обрабатывайте `.ime(.deleteSurrounding(...))` как удаление указанного количества байтов до и после выделения. Передавайте обновлённый контекст после изменений текста или выделения.

В демо Windows, Linux и веба F2 включает и выключает IME. X11 использует системную локаль и XIM из `XMODIFIERS`. Если XIM поддерживает обратные вызовы композиции, Mado получает черновик. Встроенный Compose передаёт готовый текст. Wayland использует `text-input-v3` или `text-input-v1`, в зависимости от композитора. На Android касание демо открывает системную клавиатуру.

## Веб и WebAssembly

Используйте Linux или WSL, Swift 6.3.1 и [SDK WebAssembly той же версии](https://www.swift.org/documentation/articles/wasm-getting-started.html). Команда сборки создаёт модуль WASI reactor, чтобы цикл событий работал через браузер после возврата из `runApp`.

```sh
swift build -c release --product MadoDemo --swift-sdk swift-6.3.1-RELEASE_wasm \
  -Xswiftc -Xclang-linker -Xswiftc -mexec-model=reactor
cp .build/wasm32-unknown-wasip1/release/MadoDemo.wasm Web/
npm --prefix Web ci
python3 Web/serve.py
```

Если `Web/MadoDemo.wasm` и зависимости уже собраны, на Windows достаточно выполнить `py -3 Web/serve.py` из папки `mado`. Скрипт запускает сервер и открывает [локальное демо](http://127.0.0.1:8080/) в браузере.

`Web/host.js` создаёт HTML-холсты и передаёт события DOM в Swift. Графический код может получить холст через `canvas(id)` у объекта, который возвращает `startMado`. Полноэкранный режим и буфер обмена зависят от разрешений и действий пользователя в браузере. Для буфера обмена нужен безопасный контекст, например `localhost`.

## Android

Используйте Linux или WSL, Swift 6.3.1, [Swift SDK для Android](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html) той же версии и NDK r27d. Настройте пакет SDK его скриптом `swift-android/scripts/setup-android-sdk.sh`. Для APK нужны Android SDK Platform 35, Build Tools 35.0.0, JDK, Python 3, `readelf` и `zip`.

```sh
export ANDROID_SDK_ROOT=/path/to/Android/Sdk
export MADO_ANDROID_SWIFT_SDK=/path/to/swift-6.3.1-RELEASE_android.artifactbundle/swift-android
bash Android/build-apk.sh x86_64
adb install -r Android/.build/apk-x86_64/MadoDemo-x86_64.apk
```

Для устройства ARM64 передайте `arm64-v8a` вместо `x86_64`. Демо открывает одну поверхность, при касании меняет цвет и показывает клавиатуру. События IME видны в `adb logcat -s MadoDemo`. Первое нажатие «Назад» скрывает клавиатуру, следующее отправляет событие закрытия.

Для своего приложения вызовите `AndroidActivityHost.run` из `ANativeActivity_onCreate`. Для экранной клавиатуры и перетаскивания файлов включите [исходники Java](Android/Java/org/mado/android) в APK и укажите `org.mado.android.MadoActivity` в манифесте. Вызывайте `setIMEEnabled(true)` из активного окна, чтобы показать клавиатуру, и `setIMEEnabled(false)`, чтобы закрыть её.

## Покрытие платформ

| Возможность | Windows | Linux X11 | Linux Wayland | Android | Веб |
|---|---|---|---|---|---|
| Окно или поверхность, перерисовка, масштаб | Да | Да, DPI X11 | Целый и дробный масштаб, кадровый callback | Да, одна поверхность | Да, HTML canvas |
| Клавиатура и текст | Да | Физические и логические клавиши, XKB | Физические и логические клавиши, XKB и повтор | Аппаратная клавиатура | DOM |
| Устройства ввода | Мышь, касания, перо и Raw Input | Мышь, сырые события XInput 2, касания с XInput 2.2, перо и панель планшета при поддержке драйвером | Мышь, касания, перо, панель планшета, жесты и относительное движение | Мышь и касания | Мышь и касания |
| Мониторы | Список и основной | Список, основной и видеорежимы RandR | Список выходов | Дисплей приложения | Дисплей браузера |
| Буфер обмена | Текст, файлы, DIB и зарегистрированные форматы | Двоичные форматы, CLIPBOARD и PRIMARY | Двоичные форматы, обычный буфер и PRIMARY при поддержке композитора | Текст | Текст через Clipboard API |
| Перетаскивание файлов | Приём и отправка через OLE | Приём и отправка файлов и двоичных форматов через XDND | Приём и отправка файлов и двоичных форматов через Wayland | Приём копий в кэше | Приём имён и объектов `File` |
| Композиция IME | Черновик и подтверждение | XIM и Compose | Text input v3 и v1 | Системная клавиатура и события композиции | Черновик и подтверждение |

### X11

`WindowAttributes.linux` задаёт класс окна, экран, визуал, родителя, связь диалога с родителем и свойства оконного менеджера. Через `Window` доступны иконка, размеры и шаг изменения размера, команды перемещения и изменения размера, меню, захват и позиция курсора. `x11VideoModes()` перечисляет режимы RandR, а `setExclusiveFullscreen(_ :)` сохраняет предыдущий режим и восстанавливает его при выходе. Поддержка команд оконного менеджера зависит от окружения.

### Wayland

`WindowAttributes.linux.waylandRole` создаёт диалог или всплывающее окно. Для модального диалога нужен `xdg-dialog`. Для перемещения всплывающего окна через `repositionWaylandPopup` нужен `xdg-shell` версии 3. Mado запрашивает оформление у композитора, а при клиентском режиме рисует рамку с кнопками. `prePresentNotify()` перед отрисовкой позволяет согласовать следующий запрос перерисовки с кадровым callback. Дробный масштаб, ограничения курсора, активация, жесты и перо зависят от протоколов композитора.

### Цикл Linux на отдельном потоке

Создайте `LinuxThreadEventLoop` и обработчик `LinuxThreadApplicationHandler` на рабочем потоке. Вызовы обработчика и операции с `LinuxThreadWindow` выполняются на том же потоке. Для пробуждения цикла с другого потока передайте `EventLoopProxy`. Доступны `runAppOnDemand`, `startPumping`, `pumpEvents` и `stopPumping`. Обычный `EventLoop` доступен на главном потоке.

```swift
import Foundation
import Mado

final class WorkerApp: LinuxThreadApplicationHandler {
    func canCreateSurfaces(_ loop: LinuxThreadActiveEventLoop) {
        do {
            _ = try loop.createWindow(WindowAttributes(title: "Mado на рабочем потоке"))
        } catch {
            print(error)
            loop.exit()
        }
    }

    func windowEvent(_ loop: LinuxThreadActiveEventLoop, windowID: WindowID, event: WindowEvent) {
        if event == .closeRequested { loop.exit() }
    }
}

let finished = DispatchSemaphore(value: 0)
Thread.detachNewThread {
    defer { finished.signal() }
    do {
        try LinuxThreadEventLoop().runApp(WorkerApp())
    } catch {
        print(error)
    }
}
finished.wait()
```

Для планшетов `.pen` передаёт координаты, давление, наклон и дополнительные характеристики инструмента в `details`. `.tabletToolButton` и `.tabletToolWheel` описывают события кнопок и колеса инструмента. `.tabletPad` передаёт события панели. На Wayland набор полей и элементов управления зависит от версии `tablet-v2` и устройства. На X11 доступны значения, которые драйвер передаёт через XInput2. Идентификаторы оборудования и переключение режимов панели доступны на Wayland при наличии соответствующих событий.
