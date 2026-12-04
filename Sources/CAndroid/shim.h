#ifndef MADO_ANDROID_SHIM_H
#define MADO_ANDROID_SHIM_H

#include <android/configuration.h>
#include <android/input.h>
#include <android/looper.h>
#include <android/native_activity.h>
#include <android/native_window.h>
#include <android/window.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/eventfd.h>
#include <sys/timerfd.h>
#include <unistd.h>

static inline int mado_android_eventfd(void) { return eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC); }

static inline void mado_android_wake(int fd) {
    uint64_t value = 1;
    while (write(fd, &value, sizeof(value)) < 0 && errno == EINTR) {}
}

static inline int mado_android_take(int fd) {
    uint64_t value;
    ssize_t count;
    do { count = read(fd, &value, sizeof(value)); } while (count < 0 && errno == EINTR);
    return count == sizeof(value);
}

static inline int mado_android_timer(void) { return timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC); }

static inline void mado_android_schedule(int fd, int64_t seconds, long nanoseconds) {
    struct itimerspec timer = {0};
    timer.it_value.tv_sec = seconds;
    timer.it_value.tv_nsec = nanoseconds;
    timerfd_settime(fd, 0, &timer, NULL);
}

static inline int mado_android_density(ANativeActivity *activity) {
    AConfiguration *config = AConfiguration_new();
    if (!config) return 0;
    AConfiguration_fromAssetManager(config, activity->assetManager);
    int density = AConfiguration_getDensity(config);
    AConfiguration_delete(config);
    return density;
}

static inline int mado_android_finish_jni(JNIEnv *env, int result) {
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); result = -1; }
    (*env)->PopLocalFrame(env, NULL);
    return result;
}

static inline jmethodID mado_android_activity_method(ANativeActivity *activity, const char *name, const char *signature) {
    JNIEnv *env = activity->env;
    jclass type = (*env)->GetObjectClass(env, activity->clazz);
    return type ? (*env)->GetMethodID(env, type, name, signature) : NULL;
}

typedef void (*mado_android_ime_callback)(void *, void *, int64_t, int32_t, void *, int32_t, int32_t);
typedef uint8_t (*mado_android_drop_callback)(void *, void *, int64_t, void *);

static inline int mado_android_ime_bind(ANativeActivity *activity, int64_t host, mado_android_ime_callback callback) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 2) < 0) return -1;
    jclass type = (*env)->GetObjectClass(env, activity->clazz);
    jmethodID method = type ? (*env)->GetMethodID(env, type, "madoBindIme", "(J)V") : NULL;
    if (method && callback) {
        JNINativeMethod native = {"nativeImeEvent", "(JILjava/lang/String;II)V", (void *)callback};
        if ((*env)->RegisterNatives(env, type, &native, 1) != JNI_OK)
            return mado_android_finish_jni(env, -1);
    }
    if (method) (*env)->CallVoidMethod(env, activity->clazz, method, (jlong)host);
    return mado_android_finish_jni(env, method ? 0 : -1);
}

static inline int mado_android_file_drop_bind(ANativeActivity *activity, mado_android_drop_callback callback) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 2) < 0) return -1;
    jclass type = (*env)->GetObjectClass(env, activity->clazz);
    jmethodID method = type ? (*env)->GetMethodID(env, type, "madoSetFileDropEnabled", "(Z)V") : NULL;
    JNINativeMethod native = {"nativeFilesDropped", "(J[Ljava/lang/String;)Z", (void *)callback};
    int result = method ? (*env)->RegisterNatives(env, type, &native, 1) : -1;
    return mado_android_finish_jni(env, result);
}

static inline int mado_android_toggle_service(ANativeActivity *activity, const char *name, int enabled) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 2) < 0) return -1;
    jmethodID method = mado_android_activity_method(activity, name, "(Z)V");
    if (method) (*env)->CallVoidMethod(env, activity->clazz, method, (jboolean)(enabled != 0));
    return mado_android_finish_jni(env, method ? 0 : -1);
}

static inline int mado_android_ime_enable(ANativeActivity *activity, int enabled) {
    return mado_android_toggle_service(activity, "madoSetImeEnabled", enabled);
}

static inline void mado_android_file_drop_enable(ANativeActivity *activity, int enabled) {
    mado_android_toggle_service(activity, "madoSetFileDropEnabled", enabled);
}

static inline int mado_android_ime_area(ANativeActivity *activity, int x, int y, int width, int height) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 2) < 0) return -1;
    jmethodID method = mado_android_activity_method(activity, "madoSetImeCursorArea", "(IIII)V");
    if (method) (*env)->CallVoidMethod(env, activity->clazz, method, x, y, width, height);
    return mado_android_finish_jni(env, method ? 0 : -1);
}

static inline int mado_android_ime_context(ANativeActivity *activity, const uint16_t *text, int length, int start, int end) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 3) < 0) return -1;
    jmethodID method = mado_android_activity_method(activity, "madoSetImeSurroundingText", "(Ljava/lang/String;II)V");
    const uint16_t empty = 0;
    jstring value = method ? (*env)->NewString(env, length ? text : &empty, length) : NULL;
    if (value) (*env)->CallVoidMethod(env, activity->clazz, method, value, start, end);
    return mado_android_finish_jni(env, value ? 0 : -1);
}

static inline const uint16_t *mado_android_get_string(void *rawEnv, void *rawText, int32_t *count) {
    JNIEnv *env = rawEnv;
    jstring text = rawText;
    *count = (*env)->GetStringLength(env, text);
    return (*env)->GetStringChars(env, text, NULL);
}

static inline void mado_android_release_string(void *rawEnv, void *rawText, const uint16_t *units) {
    JNIEnv *env = rawEnv;
    (*env)->ReleaseStringChars(env, rawText, units);
}

static inline int32_t mado_android_drop_count(void *rawEnv, void *paths) {
    JNIEnv *env = rawEnv;
    return (*env)->GetArrayLength(env, paths);
}

static inline void *mado_android_drop_path(void *rawEnv, void *paths, int32_t index) {
    JNIEnv *env = rawEnv;
    return (*env)->GetObjectArrayElement(env, paths, index);
}

static inline void mado_android_release_local(void *rawEnv, void *object) {
    JNIEnv *env = rawEnv;
    (*env)->DeleteLocalRef(env, object);
}

static inline void mado_android_title(ANativeActivity *activity, const uint16_t *text, int length) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 4) < 0) return;
    jclass type = (*env)->GetObjectClass(env, activity->clazz);
    jmethodID set = type ? (*env)->GetMethodID(env, type, "setTitle", "(Ljava/lang/CharSequence;)V") : NULL;
    const uint16_t empty = 0;
    jstring title = set ? (*env)->NewString(env, length ? text : &empty, length) : NULL;
    if (title) (*env)->CallVoidMethod(env, activity->clazz, set, title);
    mado_android_finish_jni(env, 0);
}

static inline int mado_android_key_character(ANativeActivity *activity, int device, int key, int modifiers) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 4) < 0) return -1;
    jclass type = (*env)->FindClass(env, "android/view/KeyCharacterMap");
    jmethodID load = type ? (*env)->GetStaticMethodID(env, type, "load", "(I)Landroid/view/KeyCharacterMap;") : NULL;
    jmethodID get = load ? (*env)->GetMethodID(env, type, "get", "(II)I") : NULL;
    jobject map = get ? (*env)->CallStaticObjectMethod(env, type, load, device) : NULL;
    int value = map ? (*env)->CallIntMethod(env, map, get, key, modifiers) : -1;
    return mado_android_finish_jni(env, value);
}

static inline jobject mado_android_clipboard(ANativeActivity *activity) {
    JNIEnv *env = activity->env;
    jclass type = (*env)->GetObjectClass(env, activity->clazz);
    jmethodID lookup = type ? (*env)->GetMethodID(env, type, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;") : NULL;
    jstring name = lookup ? (*env)->NewStringUTF(env, "clipboard") : NULL;
    return name ? (*env)->CallObjectMethod(env, activity->clazz, lookup, name) : NULL;
}

static inline int mado_android_clipboard_write(ANativeActivity *activity, const uint16_t *text, int length) {
    JNIEnv *env = activity->env;
    if ((*env)->PushLocalFrame(env, 12) < 0) return -1;
    jobject manager = mado_android_clipboard(activity);
    jclass managerType = manager ? (*env)->GetObjectClass(env, manager) : NULL;
    jmethodID set = managerType ? (*env)->GetMethodID(env, managerType, "setPrimaryClip", "(Landroid/content/ClipData;)V") : NULL;
    jclass clipType = set ? (*env)->FindClass(env, "android/content/ClipData") : NULL;
    jmethodID make = clipType ? (*env)->GetStaticMethodID(env, clipType, "newPlainText",
        "(Ljava/lang/CharSequence;Ljava/lang/CharSequence;)Landroid/content/ClipData;") : NULL;
    jstring label = make ? (*env)->NewStringUTF(env, "Mado") : NULL;
    const uint16_t empty = 0;
    jstring content = label ? (*env)->NewString(env, length ? text : &empty, length) : NULL;
    jobject clip = content ? (*env)->CallStaticObjectMethod(env, clipType, make, label, content) : NULL;
    if (clip) (*env)->CallVoidMethod(env, manager, set, clip);
    return mado_android_finish_jni(env, clip ? 1 : -1);
}

static inline int mado_android_clipboard_read(ANativeActivity *activity, int limit, uint16_t **content, int32_t *length) {
    JNIEnv *env = activity->env;
    *content = NULL;
    *length = 0;
    if ((*env)->PushLocalFrame(env, 16) < 0) return -1;
    jobject manager = mado_android_clipboard(activity);
    jclass managerType = manager ? (*env)->GetObjectClass(env, manager) : NULL;
    jmethodID get = managerType ? (*env)->GetMethodID(env, managerType, "getPrimaryClip", "()Landroid/content/ClipData;") : NULL;
    jobject clip = get ? (*env)->CallObjectMethod(env, manager, get) : NULL;
    if (!clip) return mado_android_finish_jni(env, get ? 0 : -1);
    jclass clipType = (*env)->GetObjectClass(env, clip);
    jmethodID count = clipType ? (*env)->GetMethodID(env, clipType, "getItemCount", "()I") : NULL;
    int itemCount = count ? (*env)->CallIntMethod(env, clip, count) : 0;
    if (itemCount <= 0) return mado_android_finish_jni(env, 0);
    jmethodID at = (*env)->GetMethodID(env, clipType, "getItemAt", "(I)Landroid/content/ClipData$Item;");
    jobject item = at ? (*env)->CallObjectMethod(env, clip, at, 0) : NULL;
    jclass itemType = item ? (*env)->GetObjectClass(env, item) : NULL;
    jmethodID getText = itemType ? (*env)->GetMethodID(env, itemType, "getText", "()Ljava/lang/CharSequence;") : NULL;
    jobject sequence = getText ? (*env)->CallObjectMethod(env, item, getText) : NULL;
    if (!sequence) return mado_android_finish_jni(env, 0);
    jclass sequenceType = (*env)->GetObjectClass(env, sequence);
    jmethodID toString = sequenceType ? (*env)->GetMethodID(env, sequenceType, "toString", "()Ljava/lang/String;") : NULL;
    jstring text = toString ? (*env)->CallObjectMethod(env, sequence, toString) : NULL;
    if (!text) return mado_android_finish_jni(env, -1);
    int size = (*env)->GetStringLength(env, text);
    if (size > limit) return mado_android_finish_jni(env, -2);
    if (size > 0) {
        *content = malloc((size_t)size * sizeof(uint16_t));
        if (!*content) return mado_android_finish_jni(env, -1);
        (*env)->GetStringRegion(env, text, 0, size, *content);
    }
    *length = size;
    return mado_android_finish_jni(env, 1);
}
#endif
