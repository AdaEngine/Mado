#include "CWayland.h"
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

struct xkb_state *mado_wl_read_keymap(uint32_t format, int fd, uint32_t size) {
    if (format != WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 || size == 0) { close(fd); return NULL; }
    struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (!context) { close(fd); return NULL; }
    void *bytes = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    struct xkb_state *state = NULL;
    if (bytes != MAP_FAILED) {
        struct xkb_keymap *keymap = xkb_keymap_new_from_buffer(context, bytes, size - 1,
            XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
        if (keymap) {
            state = xkb_state_new(keymap);
            xkb_keymap_unref(keymap);
        }
        munmap(bytes, size);
    }
    xkb_context_unref(context);
    return state;
}

uint32_t mado_wl_key_modifiers(struct xkb_state *state) {
    uint32_t result = 0;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_SHIFT, XKB_STATE_MODS_EFFECTIVE) == 1) result |= 1;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_CTRL, XKB_STATE_MODS_EFFECTIVE) == 1) result |= 2;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_ALT, XKB_STATE_MODS_EFFECTIVE) == 1) result |= 4;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_LOGO, XKB_STATE_MODS_EFFECTIVE) == 1) result |= 8;
    if (xkb_state_mod_name_is_active(state, XKB_MOD_NAME_CAPS, XKB_STATE_MODS_LOCKED) == 1) result |= 16;
    return result;
}

uint32_t mado_wl_unmodified_keysym(struct xkb_state *state, uint32_t key) {
    const xkb_keysym_t *symbols = NULL;
    xkb_layout_index_t layout = xkb_state_key_get_layout(state, key);
    if (layout == XKB_LAYOUT_INVALID) return XKB_KEY_NoSymbol;
    int count = xkb_keymap_key_get_syms_by_level(xkb_state_get_keymap(state), key, layout, 0, &symbols);
    return count == 1 ? symbols[0] : XKB_KEY_NoSymbol;
}

struct xkb_compose_state *mado_wl_compose_state(void) {
    const char *locale = getenv("LC_ALL");
    if (!locale || !*locale) locale = getenv("LC_CTYPE");
    if (!locale || !*locale) locale = getenv("LANG");
    if (!locale || !*locale) locale = "C";
    struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (!context) return NULL;
    struct xkb_compose_table *table = xkb_compose_table_new_from_locale(context, locale, XKB_COMPOSE_COMPILE_NO_FLAGS);
    struct xkb_compose_state *state = table ? xkb_compose_state_new(table, XKB_COMPOSE_STATE_NO_FLAGS) : NULL;
    if (table) xkb_compose_table_unref(table);
    xkb_context_unref(context);
    return state;
}
