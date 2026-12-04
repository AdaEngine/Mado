#ifndef MADO_ANDROID_DEMO_H
#define MADO_ANDROID_DEMO_H

#include <android/log.h>
#include <android/native_window.h>
#include <stdint.h>

static inline void mado_demo_log(const char *text) {
    __android_log_write(ANDROID_LOG_INFO, "MadoDemo", text);
}

static inline void mado_demo_paint(void *handle, uint32_t color) {
    ANativeWindow *window = handle;
    ANativeWindow_Buffer buffer;
    if (ANativeWindow_lock(window, &buffer, NULL) != 0) return;
    if (buffer.format == WINDOW_FORMAT_RGBA_8888 || buffer.format == WINDOW_FORMAT_RGBX_8888) {
        for (int32_t row = 0; row < buffer.height; ++row) {
            uint32_t *pixels = (uint32_t *)buffer.bits + row * buffer.stride;
            for (int32_t column = 0; column < buffer.width; ++column) pixels[column] = color;
        }
    }
    ANativeWindow_unlockAndPost(window);
}
#endif
