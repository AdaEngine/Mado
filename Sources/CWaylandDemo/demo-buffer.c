#define _GNU_SOURCE
#include "CWaylandDemo.h"
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static void release_buffer(void *data, struct wl_buffer *buffer) {
    wl_buffer_destroy(buffer);
}

static const struct wl_buffer_listener buffer_listener = {.release = release_buffer};

static void bind_shm(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    struct wl_shm **shm = data;
    if (!*shm && strcmp(interface, wl_shm_interface.name) == 0) {
        *shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    }
}

static void ignore_global_remove(void *data, struct wl_registry *registry, uint32_t name) {}
static const struct wl_registry_listener registry_listener = {.global = bind_shm, .global_remove = ignore_global_remove};

int mado_wl_demo_paint(struct wl_display *display, struct wl_surface *surface,
                        int32_t width, int32_t height, uint32_t color) {
    if (width <= 0 || height <= 0 || width > 16384 || height > 16384) return -1;
    struct wl_shm *shm = NULL;
    struct wl_registry *registry = wl_display_get_registry(display);
    if (!registry) return -1;
    wl_registry_add_listener(registry, &registry_listener, &shm);
    int status = wl_display_roundtrip(display);
    wl_registry_destroy(registry);
    if (status < 0 || !shm) return -1;

    int bytes = width * height * 4;
    int fd = memfd_create("mado-demo", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, bytes) < 0) {
        if (fd >= 0) close(fd);
        wl_shm_destroy(shm);
        return -1;
    }
    uint32_t *pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (pixels == MAP_FAILED) {
        close(fd);
        wl_shm_destroy(shm);
        return -1;
    }
    for (int i = 0; i < width * height; ++i) pixels[i] = color;
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, bytes);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, WL_SHM_FORMAT_XRGB8888);
    munmap(pixels, bytes);
    close(fd);
    wl_shm_pool_destroy(pool);
    wl_shm_destroy(shm);
    if (!buffer) return -1;
    wl_buffer_add_listener(buffer, &buffer_listener, NULL);
    wl_surface_attach(surface, buffer, 0, 0);
    wl_surface_damage(surface, 0, 0, INT32_MAX, INT32_MAX);
    wl_surface_commit(surface);
    return wl_display_flush(display);
}
