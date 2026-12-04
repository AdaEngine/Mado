#ifndef MADO_WAYLAND_DEMO_H
#define MADO_WAYLAND_DEMO_H

#include <wayland-client.h>

int mado_wl_demo_paint(struct wl_display *display, struct wl_surface *surface,
                        int32_t width, int32_t height, uint32_t color);

#endif
