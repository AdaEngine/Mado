#ifndef MADO_WAYLAND_H
#define MADO_WAYLAND_H

#include <wayland-client.h>
#include <wayland-cursor.h>
#include <xkbcommon/xkbcommon.h>
#include <xkbcommon/xkbcommon-compose.h>
#include <sys/types.h>
#include <string.h>
#include "xdg-shell-client-protocol.h"
#include "text-input-v1-client-protocol.h"
#include "text-input-v3-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "fractional-scale-client-protocol.h"
#include "xdg-decoration-client-protocol.h"
#include "pointer-constraints-client-protocol.h"
#include "relative-pointer-client-protocol.h"
#include "xdg-activation-client-protocol.h"
#include "primary-selection-v1-client-protocol.h"
#include "xdg-dialog-client-protocol.h"
#include "pointer-gestures-client-protocol.h"
#include "tablet-v2-client-protocol.h"

static inline void *mado_wl_bind_extension(struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    const struct wl_interface *type = NULL;
    uint32_t preferred = 1;
    if (!strcmp(interface, "wp_viewporter")) type = &wp_viewporter_interface;
    else if (!strcmp(interface, "wp_fractional_scale_manager_v1")) type = &wp_fractional_scale_manager_v1_interface;
    else if (!strcmp(interface, "zxdg_decoration_manager_v1")) type = &zxdg_decoration_manager_v1_interface;
    else if (!strcmp(interface, "zwp_pointer_constraints_v1")) type = &zwp_pointer_constraints_v1_interface;
    else if (!strcmp(interface, "zwp_relative_pointer_manager_v1")) type = &zwp_relative_pointer_manager_v1_interface;
    else if (!strcmp(interface, "xdg_activation_v1")) type = &xdg_activation_v1_interface;
    else if (!strcmp(interface, "zwp_primary_selection_device_manager_v1")) type = &zwp_primary_selection_device_manager_v1_interface;
    else if (!strcmp(interface, "xdg_wm_dialog_v1")) type = &xdg_wm_dialog_v1_interface;
    else if (!strcmp(interface, "zwp_pointer_gestures_v1")) { type = &zwp_pointer_gestures_v1_interface; preferred = 3; }
    else if (!strcmp(interface, "zwp_tablet_manager_v2")) { type = &zwp_tablet_manager_v2_interface; preferred = 2; }
    return type ? wl_registry_bind(registry, name, type, version < preferred ? version : preferred) : NULL;
}

static inline struct zwp_text_input_manager_v1 *mado_wl_bind_ime_v1(struct wl_registry *registry, uint32_t name) {
    return wl_registry_bind(registry, name, &zwp_text_input_manager_v1_interface, 1);
}

static inline struct zwp_text_input_manager_v3 *mado_wl_bind_ime_v3(struct wl_registry *registry, uint32_t name) {
    return wl_registry_bind(registry, name, &zwp_text_input_manager_v3_interface, 1);
}

static inline struct wl_compositor *mado_wl_bind_compositor(struct wl_registry *registry, uint32_t name, uint32_t version) {
    return wl_registry_bind(registry, name, &wl_compositor_interface, version);
}

static inline struct xdg_wm_base *mado_wl_bind_shell(struct wl_registry *registry, uint32_t name, uint32_t version) {
    return wl_registry_bind(registry, name, &xdg_wm_base_interface, version);
}

static inline struct wl_output *mado_wl_bind_output(struct wl_registry *registry, uint32_t name, uint32_t version) {
    return wl_registry_bind(registry, name, &wl_output_interface, version);
}

static inline struct wl_seat *mado_wl_bind_seat(struct wl_registry *registry, uint32_t name, uint32_t version) {
    return wl_registry_bind(registry, name, &wl_seat_interface, version);
}

static inline struct wl_data_device_manager *mado_wl_bind_data_manager(struct wl_registry *registry, uint32_t name, uint32_t version) {
    return wl_registry_bind(registry, name, &wl_data_device_manager_interface, version);
}

static inline struct wl_shm *mado_wl_bind_shm(struct wl_registry *registry, uint32_t name) {
    return wl_registry_bind(registry, name, &wl_shm_interface, 1);
}

static inline struct wl_subcompositor *mado_wl_bind_subcompositor(struct wl_registry *registry, uint32_t name) {
    return wl_registry_bind(registry, name, &wl_subcompositor_interface, 1);
}

int mado_wl_clip_pipe(int fds[2]);
int mado_wl_nonblocking(int fd);
ssize_t mado_wl_clip_write(int fd, const void *bytes, size_t count);
int mado_wl_paint_frame(struct wl_shm *shm, struct wl_surface *surface, int32_t width, int32_t height,
                        int32_t scale, const char *title, int buttons, int dark, int active);
struct wl_buffer *mado_wl_rgba_buffer(struct wl_shm *shm, const uint8_t *rgba, uint32_t width, uint32_t height);

struct xkb_state *mado_wl_read_keymap(uint32_t format, int fd, uint32_t size);
uint32_t mado_wl_key_modifiers(struct xkb_state *state);
uint32_t mado_wl_unmodified_keysym(struct xkb_state *state, uint32_t key);
struct xkb_compose_state *mado_wl_compose_state(void);

#endif
