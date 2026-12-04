#define _GNU_SOURCE
#include "CWayland.h"
#include <cairo/cairo.h>
#include <sys/mman.h>
#include <unistd.h>

static void draw_buttons(cairo_t *cr, int width, int buttons) {
    for (int button = 0; button < 3; ++button) {
        int center = width - 17 - 34 * button;
        if (!(buttons & (1 << button)) || center < 9) continue;
        if (button == 0) {
            cairo_move_to(cr, center - 4, 13);
            cairo_line_to(cr, center + 4, 21);
            cairo_move_to(cr, center + 4, 13);
            cairo_line_to(cr, center - 4, 21);
        } else if (button == 1) {
            cairo_rectangle(cr, center - 4, 13, 8, 8);
        } else {
            cairo_move_to(cr, center - 4, 20);
            cairo_line_to(cr, center + 4, 20);
        }
        cairo_stroke(cr);
    }
}

static struct wl_buffer *make_buffer(struct wl_shm *shm, int fd, int32_t width, int32_t height, int32_t stride, size_t size) {
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    if (!pool) return NULL;
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, stride, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    return buffer;
}

struct wl_buffer *mado_wl_rgba_buffer(struct wl_shm *shm, const uint8_t *rgba, uint32_t width, uint32_t height) {
    if (!width || !height || width > 32767 || height > 32767) return NULL;
    size_t size = (size_t)width * height * 4;
    if (size > 64 * 1024 * 1024) return NULL;
    int fd = memfd_create("mado-drag-icon", MFD_CLOEXEC);
    if (fd < 0) return NULL;
    if (ftruncate(fd, size) != 0) { close(fd); return NULL; }
    uint32_t *pixels = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (pixels == MAP_FAILED) { close(fd); return NULL; }
    for (size_t i = 0; i < size / 4; ++i, rgba += 4) {
        uint32_t a = rgba[3];
        uint32_t r = (rgba[0] * a + 127) / 255, g = (rgba[1] * a + 127) / 255, b = (rgba[2] * a + 127) / 255;
        pixels[i] = a << 24 | r << 16 | g << 8 | b;
    }
    munmap(pixels, size);
    struct wl_buffer *buffer = make_buffer(shm, fd, width, height, width * 4, size);
    close(fd);
    return buffer;
}

int mado_wl_paint_frame(struct wl_shm *shm, struct wl_surface *surface, int32_t width, int32_t height,
                        int32_t scale, const char *title, int buttons, int dark, int active) {
    if (width <= 0 || height <= 0 || scale <= 0 || width > 32767 / scale || height > 32767 / scale) return 0;
    int32_t pixel_width = width * scale, pixel_height = height * scale;
    int stride = cairo_format_stride_for_width(CAIRO_FORMAT_ARGB32, pixel_width);
    size_t size = (size_t)stride * pixel_height;
    if (stride <= 0 || size > 64 * 1024 * 1024) return 0;
    int fd = memfd_create("mado-titlebar", MFD_CLOEXEC);
    if (fd < 0) return 0;
    if (ftruncate(fd, size) != 0) { close(fd); return 0; }
    unsigned char *data = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (data == MAP_FAILED) { close(fd); return 0; }
    cairo_surface_t *image = cairo_image_surface_create_for_data(data, CAIRO_FORMAT_ARGB32, pixel_width, pixel_height, stride);
    cairo_t *cr = cairo_create(image);
    cairo_scale(cr, scale, scale);
    double gray = dark ? (active ? .20 : .24) : (active ? .91 : .94);
    cairo_set_source_rgb(cr, gray, gray, gray);
    cairo_paint(cr);
    if (title) {
        gray = dark ? .93 : .19;
        cairo_set_source_rgb(cr, gray, gray, gray);
        cairo_set_line_width(cr, 1.5);
        draw_buttons(cr, width, buttons);
        if (width > 120) {
            cairo_rectangle(cr, 12, 0, width - 120, height);
            cairo_clip(cr);
            cairo_select_font_face(cr, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
            cairo_set_font_size(cr, 13);
            cairo_move_to(cr, 12, 22);
            cairo_show_text(cr, title);
        }
    }
    int rendered = cairo_status(cr) == CAIRO_STATUS_SUCCESS;
    cairo_destroy(cr);
    cairo_surface_flush(image);
    cairo_surface_destroy(image);
    munmap(data, size);
    struct wl_buffer *buffer = rendered ? make_buffer(shm, fd, pixel_width, pixel_height, stride, size) : NULL;
    close(fd);
    if (!buffer) return 0;
    if (wl_proxy_get_version((struct wl_proxy *)surface) >= WL_SURFACE_SET_BUFFER_SCALE_SINCE_VERSION)
        wl_surface_set_buffer_scale(surface, scale);
    wl_surface_attach(surface, buffer, 0, 0);
    wl_surface_damage(surface, 0, 0, width, height);
    wl_surface_commit(surface);
    wl_buffer_destroy(buffer);
    return 1;
}
