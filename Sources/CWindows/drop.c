#define COBJMACROS
#include "CWindows.h"
#include <ole2.h>
#include <shlobj.h>
#include <stdlib.h>

typedef struct {
    IDropTarget iface;
    LONG references;
    IDataObject *data;
    MadoDropCallback callback;
    void *context;
} DropTarget;

static ULONG STDMETHODCALLTYPE target_addref(IDropTarget *iface) {
    return InterlockedIncrement(&((DropTarget *)iface)->references);
}

static void target_clear(DropTarget *target) {
    if (target->data) IDataObject_Release(target->data);
    target->data = NULL;
}

static ULONG STDMETHODCALLTYPE target_release(IDropTarget *iface) {
    DropTarget *target = (DropTarget *)iface;
    LONG references = InterlockedDecrement(&target->references);
    if (!references) { target_clear(target); free(target); }
    return references;
}

static HRESULT STDMETHODCALLTYPE target_query(IDropTarget *iface, REFIID id, void **out) {
    *out = NULL;
    if (!IsEqualIID(id, &IID_IUnknown) && !IsEqualIID(id, &IID_IDropTarget)) return E_NOINTERFACE;
    *out = iface;
    target_addref(iface);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE target_enter(IDropTarget *iface, IDataObject *data, DWORD keys,
                                               POINTL point, DWORD *effect) {
    DropTarget *target = (DropTarget *)iface;
    target_clear(target);
    if (!target->callback) { *effect = DROPEFFECT_NONE; return S_OK; }
    target->data = data;
    if (data) IDataObject_AddRef(data);
    *effect = target->callback(target->context, 0, data, point.x, point.y, keys, *effect);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE target_over(IDropTarget *iface, DWORD keys, POINTL point, DWORD *effect) {
    DropTarget *target = (DropTarget *)iface;
    *effect = target->callback
        ? target->callback(target->context, 1, target->data, point.x, point.y, keys, *effect) : DROPEFFECT_NONE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE target_leave(IDropTarget *iface) {
    DropTarget *target = (DropTarget *)iface;
    if (target->callback) target->callback(target->context, 2, NULL, 0, 0, 0, 0);
    target_clear(target);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE target_drop(IDropTarget *iface, IDataObject *data, DWORD keys,
                                              POINTL point, DWORD *effect) {
    DropTarget *target = (DropTarget *)iface;
    *effect = target->callback
        ? target->callback(target->context, 3, data, point.x, point.y, keys, *effect) : DROPEFFECT_NONE;
    target_clear(target);
    return S_OK;
}

static IDropTargetVtbl target_vtable = {
    target_query, target_addref, target_release, target_enter, target_over, target_leave, target_drop
};

HRESULT mado_win32_register_drop(HWND window, MadoDropCallback callback, void *context, void **registration) {
    *registration = NULL;
    DropTarget *target = calloc(1, sizeof(*target));
    if (!target) return E_OUTOFMEMORY;
    target->iface.lpVtbl = &target_vtable;
    target->references = 1;
    target->callback = callback;
    target->context = context;
    HRESULT result = RegisterDragDrop(window, &target->iface);
    if (SUCCEEDED(result)) *registration = target;
    else target_release(&target->iface);
    return result;
}

void mado_win32_close_drop(HWND window, void *registration) {
    DropTarget *target = registration;
    target->callback = NULL;
    target->context = NULL;
    target_clear(target);
    RevokeDragDrop(window);
    target_release(&target->iface);
}

UINT mado_win32_drop_formats(void *source, MadoDropFormat *formats, UINT capacity) {
    IDataObject *data = source;
    IEnumFORMATETC *enumerator = NULL;
    if (!data || FAILED(IDataObject_EnumFormatEtc(data, DATADIR_GET, &enumerator))) return 0;
    UINT count = 0;
    FORMATETC format;
    while (IEnumFORMATETC_Next(enumerator, 1, &format, NULL) == S_OK) {
        if ((format.tymed & (TYMED_HGLOBAL | TYMED_ISTREAM)) && format.dwAspect == DVASPECT_CONTENT) {
            if (count < capacity) formats[count] = (MadoDropFormat){format.cfFormat, format.lindex};
            count++;
        }
        CoTaskMemFree(format.ptd);
    }
    IEnumFORMATETC_Release(enumerator);
    return count;
}

static FORMATETC transfer_format(UINT format, LONG index, UINT media) {
    FORMATETC value = {(CLIPFORMAT)format, NULL, DVASPECT_CONTENT, index, media};
    return value;
}

HRESULT mado_win32_read_drop(void *source, UINT format, LONG index, MadoDropRead read, MadoDropChunk chunk, void *context) {
    FORMATETC request = transfer_format(format, index, TYMED_HGLOBAL);
    STGMEDIUM medium = {0};
    HRESULT result = IDataObject_GetData((IDataObject *)source, &request, &medium);
    if (FAILED(result) && format != CF_HDROP) {
        request.tymed = TYMED_ISTREAM;
        result = IDataObject_GetData((IDataObject *)source, &request, &medium);
    }
    if (FAILED(result)) return result;
    if (medium.tymed == TYMED_HGLOBAL && medium.hGlobal) read(context, medium.hGlobal);
    else if (medium.tymed == TYMED_ISTREAM && medium.pstm) {
        BYTE buffer[32768];
        ULONG length;
        do {
            length = 0;
            result = IStream_Read(medium.pstm, buffer, sizeof(buffer), &length);
            if (SUCCEEDED(result) && length <= sizeof(buffer)) chunk(context, buffer, length);
            else if (SUCCEEDED(result)) result = E_FAIL;
        } while (result == S_OK && length != 0);
    }
    else result = DV_E_TYMED;
    ReleaseStgMedium(&medium);
    return result;
}

typedef struct {
    IDataObject iface;
    LONG references;
    UINT count;
    MadoTransferItem items[];
} DragData;

static ULONG STDMETHODCALLTYPE data_addref(IDataObject *iface) {
    return InterlockedIncrement(&((DragData *)iface)->references);
}

static ULONG STDMETHODCALLTYPE data_release(IDataObject *iface) {
    DragData *data = (DragData *)iface;
    LONG references = InterlockedDecrement(&data->references);
    if (!references) {
        for (UINT i = 0; i < data->count; i++) GlobalFree(data->items[i].storage);
        free(data);
    }
    return references;
}

static HRESULT STDMETHODCALLTYPE data_query(IDataObject *iface, REFIID id, void **out) {
    *out = NULL;
    if (!IsEqualIID(id, &IID_IUnknown) && !IsEqualIID(id, &IID_IDataObject)) return E_NOINTERFACE;
    *out = iface;
    data_addref(iface);
    return S_OK;
}

static const MadoTransferItem *data_lookup(IDataObject *iface, FORMATETC *format) {
    DragData *data = (DragData *)iface;
    if (format->dwAspect != DVASPECT_CONTENT) return NULL;
    for (UINT i = 0; i < data->count; i++) {
        const MadoTransferItem *item = &data->items[i];
        if (item->format == format->cfFormat && item->index == format->lindex && (item->media & format->tymed))
            return item;
    }
    return NULL;
}

static HRESULT STDMETHODCALLTYPE data_get(IDataObject *iface, FORMATETC *format, STGMEDIUM *medium) {
    const MadoTransferItem *item = data_lookup(iface, format);
    if (!item) return DV_E_FORMATETC;
    HGLOBAL copy = OleDuplicateData(item->storage, format->cfFormat, GMEM_MOVEABLE);
    if (!copy) return E_OUTOFMEMORY;
    medium->pUnkForRelease = NULL;
    if (item->media & format->tymed & TYMED_HGLOBAL) {
        medium->tymed = TYMED_HGLOBAL;
        medium->hGlobal = copy;
    } else {
        IStream *stream = NULL;
        HRESULT result = CreateStreamOnHGlobal(copy, TRUE, &stream);
        if (FAILED(result)) { GlobalFree(copy); return result; }
        ULARGE_INTEGER length = {.QuadPart = item->length};
        result = IStream_SetSize(stream, length);
        if (FAILED(result)) { IStream_Release(stream); return result; }
        medium->tymed = TYMED_ISTREAM;
        medium->pstm = stream;
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE data_get_here(IDataObject *iface, FORMATETC *format, STGMEDIUM *medium) {
    return DATA_E_FORMATETC;
}

static HRESULT STDMETHODCALLTYPE data_can_get(IDataObject *iface, FORMATETC *format) {
    return data_lookup(iface, format) ? S_OK : DV_E_FORMATETC;
}

static HRESULT STDMETHODCALLTYPE data_canonical(IDataObject *iface, FORMATETC *from, FORMATETC *to) {
    to->ptd = NULL;
    return DATA_S_SAMEFORMATETC;
}

static HRESULT STDMETHODCALLTYPE data_set(IDataObject *iface, FORMATETC *format, STGMEDIUM *medium, BOOL release) {
    return E_NOTIMPL;
}

static HRESULT STDMETHODCALLTYPE data_enumerate(IDataObject *iface, DWORD direction, IEnumFORMATETC **enumerator) {
    *enumerator = NULL;
    if (direction != DATADIR_GET) return E_NOTIMPL;
    DragData *data = (DragData *)iface;
    FORMATETC *formats = calloc(data->count, sizeof(*formats));
    if (!formats) return E_OUTOFMEMORY;
    for (UINT i = 0; i < data->count; i++) {
        const MadoTransferItem *item = &data->items[i];
        formats[i] = transfer_format(item->format, item->index, item->media);
    }
    HRESULT result = SHCreateStdEnumFmtEtc(data->count, formats, enumerator);
    free(formats);
    return result;
}

static HRESULT STDMETHODCALLTYPE data_advise(IDataObject *iface, FORMATETC *format, DWORD flags,
                                             IAdviseSink *sink, DWORD *connection) {
    return OLE_E_ADVISENOTSUPPORTED;
}

static HRESULT STDMETHODCALLTYPE data_unadvise(IDataObject *iface, DWORD connection) {
    return OLE_E_ADVISENOTSUPPORTED;
}

static HRESULT STDMETHODCALLTYPE data_enum_advise(IDataObject *iface, IEnumSTATDATA **enumerator) {
    return OLE_E_ADVISENOTSUPPORTED;
}

static IDataObjectVtbl data_vtable = {
    data_query, data_addref, data_release, data_get, data_get_here, data_can_get, data_canonical,
    data_set, data_enumerate, data_advise, data_unadvise, data_enum_advise
};

typedef struct {
    IDropSource iface;
    LONG references;
    DWORD buttons;
} DragSource;

static ULONG STDMETHODCALLTYPE source_addref(IDropSource *iface) {
    return InterlockedIncrement(&((DragSource *)iface)->references);
}

static ULONG STDMETHODCALLTYPE source_release(IDropSource *iface) {
    DragSource *source = (DragSource *)iface;
    LONG references = InterlockedDecrement(&source->references);
    if (!references) free(source);
    return references;
}

static HRESULT STDMETHODCALLTYPE source_query(IDropSource *iface, REFIID id, void **out) {
    *out = NULL;
    if (!IsEqualIID(id, &IID_IUnknown) && !IsEqualIID(id, &IID_IDropSource)) return E_NOINTERFACE;
    *out = iface;
    source_addref(iface);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE source_continue(IDropSource *iface, BOOL escape, DWORD keys) {
    DragSource *source = (DragSource *)iface;
    if (escape) return DRAGDROP_S_CANCEL;
    return (keys & source->buttons) ? S_OK : DRAGDROP_S_DROP;
}

static HRESULT STDMETHODCALLTYPE source_feedback(IDropSource *iface, DWORD effect) {
    return DRAGDROP_S_USEDEFAULTCURSORS;
}

static IDropSourceVtbl source_vtable = {source_query, source_addref, source_release, source_continue, source_feedback};

HRESULT mado_win32_start_drag(const MadoTransferItem *items, UINT count, DWORD actions, DWORD *performed) {
    if (!count) return E_INVALIDARG;
    DragSource *source = calloc(1, sizeof(*source));
    DragData *data = calloc(1, sizeof(*data) + sizeof(*items) * count);
    if (!data || !source) { free(data); free(source); return E_OUTOFMEMORY; }
    data->iface.lpVtbl = &data_vtable;
    data->references = 1;
    source->iface.lpVtbl = &source_vtable;
    source->references = 1;
    if (GetKeyState(VK_LBUTTON) < 0) source->buttons |= MK_LBUTTON;
    if (GetKeyState(VK_RBUTTON) < 0) source->buttons |= MK_RBUTTON;
    if (GetKeyState(VK_MBUTTON) < 0) source->buttons |= MK_MBUTTON;
    if (!source->buttons) source->buttons = MK_LBUTTON;
    HRESULT result = E_OUTOFMEMORY;
    while (data->count < count) {
        const MadoTransferItem *item = &items[data->count];
        HGLOBAL copy = OleDuplicateData(item->storage, (CLIPFORMAT)item->format, GMEM_MOVEABLE);
        if (!copy) goto cleanup;
        data->items[data->count++] = (MadoTransferItem){item->format, item->index, copy, item->media, item->length};
    }
    ReleaseCapture();
    result = DoDragDrop(&data->iface, &source->iface, actions, performed);
cleanup:
    data_release(&data->iface);
    source_release(&source->iface);
    return result;
}
