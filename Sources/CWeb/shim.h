#ifndef MADO_WEB_SHIM_H
#define MADO_WEB_SHIM_H

#include <stddef.h>
#include <stdint.h>

#define MADO_IMPORT(name) __attribute__((import_module("mado"), import_name(name)))
MADO_IMPORT("schedule") void webSchedule(double milliseconds);
MADO_IMPORT("wake") void webWake(void);
MADO_IMPORT("take_wake") int32_t webTakeWake(void);
MADO_IMPORT("create") void webCreate(uint32_t id, double width, double height, int32_t visible,
                                    int32_t resizable, int32_t decorated);
MADO_IMPORT("command") void webCommand(uint32_t id, int32_t kind, double first, double second);
MADO_IMPORT("title") void webTitle(uint32_t id, const uint8_t *address, size_t count);
MADO_IMPORT("screen") double webScreen(int32_t field);
MADO_IMPORT("clipboard_read") void webClipboardRead(uint32_t id);
MADO_IMPORT("clipboard_write") int32_t webClipboardWrite(const uint8_t *address, size_t count);
#undef MADO_IMPORT

#endif
