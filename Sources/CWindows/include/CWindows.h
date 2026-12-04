#ifndef MADO_WINDOWS_H
#define MADO_WINDOWS_H

#include <windows.h>

static inline UINT mado_win32_track_system_menu(HMENU menu, HWND window, int x, int y) {
    return (UINT)TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, x, y, 0, window, NULL);
}

typedef DWORD (*MadoDropCallback)(void *context, int phase, void *data, LONG x, LONG y, DWORD keys, DWORD actions);
typedef void (*MadoDropRead)(void *context, HGLOBAL storage);
typedef void (*MadoDropChunk)(void *context, const BYTE *bytes, ULONG length);

typedef struct MadoDropFormat {
    UINT format;
    LONG index;
} MadoDropFormat;

typedef struct MadoTransferItem {
    UINT format;
    LONG index;
    HGLOBAL storage;
    UINT media;
    ULONGLONG length;
} MadoTransferItem;

HRESULT mado_win32_register_drop(HWND window, MadoDropCallback callback, void *context, void **registration);
void mado_win32_close_drop(HWND window, void *registration);
UINT mado_win32_drop_formats(void *source, MadoDropFormat *formats, UINT capacity);
HRESULT mado_win32_read_drop(void *source, UINT format, LONG index, MadoDropRead read, MadoDropChunk chunk, void *context);
HRESULT mado_win32_start_drag(const MadoTransferItem *items, UINT count, DWORD actions, DWORD *performed);

#endif
