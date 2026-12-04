#ifndef MADO_X11_SHIM_H
#define MADO_X11_SHIM_H

#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/XKBlib.h>
#include <X11/Xlib-xcb.h>
#include <X11/Xcursor/Xcursor.h>
#include <xcb/randr.h>
#include <X11/cursorfont.h>
#include <X11/extensions/Xrandr.h>
#include <X11/extensions/XInput2.h>
#include <X11/extensions/shape.h>
#include <X11/keysym.h>
#include <stdlib.h>
#include <locale.h>
#include <string.h>
#include <sys/eventfd.h>

static inline int mado_check_request(xcb_connection_t *connection, xcb_void_cookie_t cookie);

static inline Window mado_x11_create_window(Display *display, int screen, Window parent, VisualID visual_id,
                                           int x, int y, unsigned width, unsigned height, int redirect,
                                           Colormap *colormap) {
    Visual *visual = DefaultVisual(display, screen);
    int depth = DefaultDepth(display, screen);
    if (visual_id) {
        XVisualInfo query = {0};
        query.screen = screen;
        query.visualid = visual_id;
        int count = 0;
        XVisualInfo *result = XGetVisualInfo(display, VisualScreenMask | VisualIDMask, &query, &count);
        if (!result || count == 0) { if (result) XFree(result); return 0; }
        visual = result[0].visual;
        depth = result[0].depth;
        XFree(result);
    }
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_colormap_t map = xcb_generate_id(connection);
    xcb_visualid_t visual_xid = XVisualIDFromVisual(visual);
    if (!mado_check_request(connection, xcb_create_colormap_checked(connection, XCB_COLORMAP_ALLOC_NONE,
            map, RootWindow(display, screen), visual_xid))) return 0;
    *colormap = map;
    xcb_window_t window = xcb_generate_id(connection);
    const uint32_t mask = XCB_CW_BACK_PIXEL | XCB_CW_BORDER_PIXEL | XCB_CW_OVERRIDE_REDIRECT | XCB_CW_COLORMAP;
    const uint32_t attributes[] = {visual_id ? 0 : (uint32_t)WhitePixel(display, screen), 0, redirect != 0, map};
    int16_t window_x = x < INT16_MIN ? INT16_MIN : x > INT16_MAX ? INT16_MAX : x;
    int16_t window_y = y < INT16_MIN ? INT16_MIN : y > INT16_MAX ? INT16_MAX : y;
    if (!mado_check_request(connection, xcb_create_window_checked(connection, depth, window, parent, window_x, window_y,
            width, height, 0, XCB_WINDOW_CLASS_INPUT_OUTPUT, visual_xid, mask, attributes))) return 0;
    return window;
}

static inline void mado_x11_class(Display *display, Window window, const char *instance, const char *app) {
    XClassHint hint = {(char *)instance, (char *)app};
    XSetClassHint(display, window, &hint);
}

static inline void mado_x11_send_root(Display *display, Window root, Window window, Atom message,
                                      long a, long b, long c, long d, long e) {
    XEvent event = {0};
    event.xclient.type = ClientMessage;
    event.xclient.display = display;
    event.xclient.window = window;
    event.xclient.message_type = message;
    event.xclient.format = 32;
    event.xclient.data.l[0] = a; event.xclient.data.l[1] = b; event.xclient.data.l[2] = c;
    event.xclient.data.l[3] = d; event.xclient.data.l[4] = e;
    XSendEvent(display, root, False, SubstructureRedirectMask | SubstructureNotifyMask, &event);
    XFlush(display);
}

static inline int mado_x11_hit_test(Display *display, Window window, int enabled) {
    int event, error, major, minor;
    if (!XShapeQueryExtension(display, &event, &error) ||
        !XShapeQueryVersion(display, &major, &minor) || (major == 1 && minor < 1)) return 0;
    if (enabled) XShapeCombineMask(display, window, ShapeInput, 0, 0, None, ShapeSet);
    else XShapeCombineRectangles(display, window, ShapeInput, 0, 0, NULL, 0, ShapeSet, Unsorted);
    XFlush(display);
    return 1;
}

static inline int mado_x11_select_raw(Display *display, Window root, int enabled) {
    unsigned char raw[XIMaskLen(XI_LASTEVENT)] = {0}, changes[XIMaskLen(XI_LASTEVENT)] = {0};
    XISetMask(changes, XI_HierarchyChanged);
    XISetMask(changes, XI_DeviceChanged);
    if (enabled) {
        XISetMask(raw, XI_RawMotion);
        XISetMask(raw, XI_RawButtonPress); XISetMask(raw, XI_RawButtonRelease);
        XISetMask(raw, XI_RawKeyPress); XISetMask(raw, XI_RawKeyRelease);
    }
    XIEventMask masks[] = {{XIAllMasterDevices, sizeof(raw), raw}, {XIAllDevices, sizeof(changes), changes}};
    int status = XISelectEvents(display, root, masks, 2);
    XFlush(display);
    return status;
}

static inline void mado_x11_raw_motion(const XIRawEvent *event, double *x, double *y) {
    *x = *y = 0;
    const unsigned char *mask = event->valuators.mask;
    const double *value = event->raw_values;
    if (!mask || !value || event->valuators.mask_len < 1) return;
    if (XIMaskIsSet(mask, 0)) *x = *value++;
    if (XIMaskIsSet(mask, 1)) *y = *value;
}

static inline int mado_x11_initialize_threads(void) {
    if (!XInitThreads()) return 0;
    setlocale(LC_CTYPE, "");
    return 1;
}

static inline XIM mado_x11_open_input_method(Display *display) {
    XIM method = XSetLocaleModifiers("") ? XOpenIM(display, NULL, NULL, NULL) : NULL;
    if (!method && XSetLocaleModifiers("@im=none")) method = XOpenIM(display, NULL, NULL, NULL);
    return method;
}

static inline XIC mado_create_input_context(XIM input_method, Window window) {
    return XCreateIC(input_method,
                     XNInputStyle, (XIMStyle)(XIMPreeditNothing | XIMStatusNothing),
                     XNClientWindow, window,
                     XNFocusWindow, window,
                     (char *)0);
}

typedef int (*mado_xim_start)(XIC, XPointer, XPointer);

static inline XIC mado_x11_preedit_context(XIM method, Window window, XPointer client,
                                           mado_xim_start start, XIMProc done, XIMProc draw, XIMProc caret) {
    XIMStyles *styles = NULL;
    if (XGetIMValues(method, XNQueryInputStyle, &styles, NULL) || !styles) return NULL;
    XIMStyle style = 0;
    for (unsigned short i = 0; i < styles->count_styles; ++i) {
        XIMStyle value = styles->supported_styles[i];
        if (value == (XIMPreeditCallbacks | XIMStatusNothing)) { style = value; break; }
        if (value == (XIMPreeditCallbacks | XIMStatusNone)) style = value;
    }
    XFree(styles);
    if (!style) return NULL;
    XIMCallback begin = {client, (XIMProc)start};
    XIMCallback finish = {client, done};
    XIMCallback update = {client, draw};
    XIMCallback move = {client, caret};
    XVaNestedList attrs = XVaCreateNestedList(0, XNPreeditStartCallback, &begin, XNPreeditDoneCallback, &finish,
        XNPreeditDrawCallback, &update, XNPreeditCaretCallback, &move, NULL);
    if (!attrs) return NULL;
    XIC context = XCreateIC(method, XNInputStyle, style, XNClientWindow, window, XNFocusWindow, window,
        XNPreeditAttributes, attrs, NULL);
    XFree(attrs);
    return context;
}

static inline void mado_x11_select_ime_events(Display *display, Window window, XIC context, long baseMask) {
    long filterMask = 0;
    XGetICValues(context, XNFilterEvents, &filterMask, NULL);
    XSelectInput(display, window, baseMask | filterMask);
}

static inline void mado_x11_ime_area(XIC context, short x, short y, unsigned short width, unsigned short height) {
    XPoint spot = {x, y};
    XRectangle area = {x, y, width, height};
    XVaNestedList attrs = XVaCreateNestedList(0, XNSpotLocation, &spot, XNArea, &area, NULL);
    if (!attrs) return;
    XSetICValues(context, XNPreeditAttributes, attrs, NULL);
    XFree(attrs);
}

static inline void mado_set_client_data(XClientMessageEvent *event, long first,
                                        long second, long third, long fourth) {
    event->format = 32;
    event->data.l[0] = first;
    event->data.l[1] = second;
    event->data.l[2] = third;
    event->data.l[3] = fourth;
    event->data.l[4] = 0;
}

static inline long mado_first_client_data(XClientMessageEvent event) {
    return event.data.l[0];
}

static inline uint32_t mado_client_data_word(const XClientMessageEvent *event, int index) {
    return (uint32_t)event->data.l[index];
}

static inline int mado_x11_input_extension(Display *display, int *supports_touch, int *supports_scroll) {
    int opcode = 0, event = 0, error = 0;
    int major = 2, minor = 2;
    if (!XQueryExtension(display, "XInputExtension", &opcode, &event, &error) ||
        XIQueryVersion(display, &major, &minor) != Success || major < 2) return 0;
    *supports_touch = major > 2 || minor >= 2;
    *supports_scroll = major > 2 || minor >= 1;
    return opcode;
}

static inline void mado_x11_select_window_input(Display *display, Window window, int touch, int scroll) {
    unsigned char mask[XIMaskLen(XI_LASTEVENT)] = {0};
    if (touch) {
        XISetMask(mask, XI_TouchBegin); XISetMask(mask, XI_TouchUpdate); XISetMask(mask, XI_TouchEnd);
    }
    if (scroll) {
        XISetMask(mask, XI_Motion); XISetMask(mask, XI_ButtonPress); XISetMask(mask, XI_ButtonRelease);
        XISetMask(mask, XI_Enter); XISetMask(mask, XI_Leave);
    }
    XIEventMask events = {XIAllMasterDevices, sizeof(mask), mask};
    XISelectEvents(display, window, &events, 1);
}

static inline int mado_x11_grab_drag_pointer(Display *display, int device, Window window, Time time, Cursor cursor) {
    unsigned char mask[XIMaskLen(XI_Motion)] = {0};
    XISetMask(mask, XI_ButtonRelease);
    XISetMask(mask, XI_Motion);
    XIEventMask events = {device, sizeof(mask), mask};
    return XIGrabDevice(display, device, window, time, cursor, XIGrabModeAsync, XIGrabModeAsync, False, &events);
}

static inline Cursor mado_x11_drag_cursor(Display *display, const uint8_t *rgba, uint32_t width, uint32_t height,
                                         int32_t x, int32_t y) {
    int64_t left = x < 0 ? x : 0, top = y < 0 ? y : 0;
    int64_t right = (int64_t)x + width, bottom = (int64_t)y + height;
    int64_t columns = (right > 0 ? right : 1) - left, rows = (bottom > 0 ? bottom : 1) - top;
    if (columns > 1024 || rows > 1024) return None;
    XcursorImage *image = XcursorImageCreate(columns, rows);
    if (!image) return None;
    image->xhot = -left;
    image->yhot = -top;
    memset(image->pixels, 0, columns * rows * sizeof(*image->pixels));
    for (uint32_t row = 0; row < height; ++row) {
        size_t offset = ((int64_t)row + y - top) * columns + ((int64_t)x - left);
        XcursorPixel *dest = image->pixels + offset;
        for (uint32_t col = 0; col < width; ++col, rgba += 4) {
            uint32_t a = rgba[3];
            uint32_t r = (rgba[0] * a + 127) / 255, g = (rgba[1] * a + 127) / 255, b = (rgba[2] * a + 127) / 255;
            dest[col] = a << 24 | r << 16 | g << 8 | b;
        }
    }
    Cursor cursor = XcursorImageLoadCursor(display, image);
    XcursorImageDestroy(image);
    return cursor;
}

typedef struct {
    int number;
    int direction;
    double increment;
    double value;
} MadoX11ScrollAxis;

static inline int mado_x11_read_scroll_axes(Display *display, int device, MadoX11ScrollAxis *axes, int capacity) {
    int count = 0, used = 0;
    XIDeviceInfo *devices = XIQueryDevice(display, XIAllDevices, &count);
    if (!devices) return 0;
    for (int i = 0; i < count; ++i) {
        XIDeviceInfo *info = devices + i;
        if (info->deviceid != device) continue;
        for (int j = 0; j < info->num_classes && used < capacity; ++j) {
            if (info->classes[j]->type != XIScrollClass) continue;
            XIScrollClassInfo *scroll = (XIScrollClassInfo *)info->classes[j];
            if (scroll->increment == 0) continue;
            for (int k = 0; k < info->num_classes; ++k) {
                if (info->classes[k]->type != XIValuatorClass) continue;
                XIValuatorClassInfo *valuator = (XIValuatorClassInfo *)info->classes[k];
                if (valuator->number != scroll->number) continue;
                axes[used++] = (MadoX11ScrollAxis){scroll->number, scroll->scroll_type, scroll->increment, valuator->value};
                break;
            }
        }
    }
    XIFreeDeviceInfo(devices);
    return used;
}

static inline int mado_x11_has_valuator(const XIValuatorState *state, int axis, double *value) {
    if (axis < 0 || !state->mask || !state->values || axis / 8 >= state->mask_len ||
        !XIMaskIsSet(state->mask, axis)) return 0;
    int index = 0;
    for (int i = 0; i < axis; ++i) if (XIMaskIsSet(state->mask, i)) ++index;
    *value = state->values[index];
    return 1;
}

/* Checked requests keep a disappearing clipboard recipient from causing an Xlib error. */
static inline int mado_check_request(xcb_connection_t *connection, xcb_void_cookie_t cookie) {
    xcb_generic_error_t *error = xcb_request_check(connection, cookie);
    if (!error) return !xcb_connection_has_error(connection);
    free(error);
    return 0;
}

static inline int mado_x11_configure_crtc(Display *display, RRCrtc crtc, Time config_time, int16_t x, int16_t y,
                                          RRMode mode, Rotation rotation, const uint32_t *outputs, uint32_t count) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_generic_error_t *error = NULL;
    xcb_randr_set_crtc_config_reply_t *reply = xcb_randr_set_crtc_config_reply(connection,
        xcb_randr_set_crtc_config(connection, crtc, XCB_CURRENT_TIME, config_time, x, y, mode, rotation, count, outputs), &error);
    int status = reply ? reply->status : error ? error->error_code : RRSetConfigFailed;
    free(error);
    free(reply);
    return status;
}

static inline xcb_get_property_reply_t *mado_x11_get_transfer_property(Display *display, Window window, Atom atom,
                                                                       int remove, uint32_t limit, uint32_t *error_code) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_generic_error_t *error = NULL;
    xcb_get_property_reply_t *reply = xcb_get_property_reply(connection,
        xcb_get_property(connection, remove, window, atom, XCB_GET_PROPERTY_TYPE_ANY, 0, limit), &error);
    *error_code = error ? error->error_code : 0;
    free(error);
    return reply;
}

static inline int mado_clipboard_change_property(Display *display, Window recipient, Atom property,
                                                 Atom type, uint8_t format, uint32_t count,
                                                 const void *value) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    return mado_check_request(connection, xcb_change_property_checked(connection,
        XCB_PROP_MODE_REPLACE, recipient, property, type, format, count, value));
}

static inline uint32_t mado_x11_read_words(Display *display, Window window, Atom property, Atom type,
                                          uint32_t *items, uint32_t capacity) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_generic_error_t *error = NULL;
    xcb_get_property_reply_t *reply = xcb_get_property_reply(connection,
        xcb_get_property(connection, 0, window, property, type, 0, capacity), &error);
    free(error);
    if (!reply) return 0;
    uint32_t count = reply->format == 32 && reply->value_len <= capacity ? reply->value_len : 0;
    if (count) memcpy(items, xcb_get_property_value(reply), sizeof(*items) * count);
    free(reply);
    return count;
}

static inline int mado_x11_atom_list_contains(Display *display, Window window, Atom property, Atom value) {
    uint32_t items[4096];
    uint32_t count = mado_x11_read_words(display, window, property, XCB_ATOM_ATOM, items, 4096);
    for (uint32_t i = 0; i < count; ++i) if (items[i] == value) return 1;
    return 0;
}

static inline char *mado_x11_atom_name(Display *display, Atom atom) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_generic_error_t *error = NULL;
    xcb_get_atom_name_reply_t *reply = xcb_get_atom_name_reply(connection, xcb_get_atom_name(connection, atom), &error);
    free(error);
    if (!reply) return NULL;
    char *result = strndup(xcb_get_atom_name_name(reply), xcb_get_atom_name_name_length(reply));
    free(reply);
    return result;
}

static inline Window mado_x11_pointer_child(Display *display, Window window) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_generic_error_t *error = NULL;
    xcb_query_pointer_reply_t *reply = xcb_query_pointer_reply(connection, xcb_query_pointer(connection, window), &error);
    free(error);
    if (!reply) return 0;
    Window child = reply->child;
    free(reply);
    return child;
}

static inline int mado_x11_deliver_client_message(Display *display, Window recipient, Window window, Atom type,
                                                  uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_client_message_event_t message = {0};
    message.response_type = XCB_CLIENT_MESSAGE;
    message.format = 32;
    message.window = window;
    message.type = type;
    message.data.data32[0] = a;
    message.data.data32[1] = b;
    message.data.data32[2] = c;
    message.data.data32[3] = d;
    message.data.data32[4] = e;
    return mado_check_request(connection, xcb_send_event_checked(connection, 0, recipient,
        XCB_EVENT_MASK_NO_EVENT, (const char *)&message));
}

static inline void mado_x11_client_message(Display *display, Window recipient, Atom type,
                                          uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e) {
    mado_x11_deliver_client_message(display, recipient, recipient, type, a, b, c, d, e);
}

static inline void mado_x11_startup_message(Display *display, Window root, Atom begin, Atom next,
                                           const uint8_t *bytes, size_t count) {
    Window sender = XCreateSimpleWindow(display, root, -100, -100, 1, 1, 0, 0, 0);
    for (size_t offset = 0; offset < count; offset += 20) {
        XEvent event = {0};
        event.xclient.type = ClientMessage;
        event.xclient.window = sender;
        event.xclient.message_type = offset ? next : begin;
        event.xclient.format = 8;
        size_t length = count - offset;
        memcpy(event.xclient.data.b, bytes + offset, length < 20 ? length : 20);
        XSendEvent(display, root, False, PropertyChangeMask, &event);
    }
    XDestroyWindow(display, sender);
    XFlush(display);
}

static inline int mado_clipboard_notify(Display *display, const XSelectionRequestEvent *request,
                                        Atom property) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    /* SendEvent copies exactly 32 bytes, including zero padding. */
    union { xcb_selection_notify_event_t event; char bytes[32]; } reply = {0};
    reply.event.response_type = XCB_SELECTION_NOTIFY;
    reply.event.time = request->time;
    reply.event.requestor = request->requestor;
    reply.event.selection = request->selection;
    reply.event.target = request->target;
    reply.event.property = property;
    return mado_check_request(connection, xcb_send_event_checked(connection, 0,
        request->requestor, XCB_EVENT_MASK_NO_EVENT, reply.bytes));
}

static inline int mado_clipboard_get_event_mask(Display *display, Window recipient, uint32_t *mask) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    xcb_generic_error_t *error = NULL;
    xcb_get_window_attributes_reply_t *reply = xcb_get_window_attributes_reply(connection,
        xcb_get_window_attributes(connection, recipient), &error);
    free(error);
    if (!reply) return 0;
    *mask = reply->your_event_mask;
    free(reply);
    return 1;
}

static inline int mado_clipboard_set_event_mask(Display *display, Window recipient, uint32_t mask) {
    xcb_connection_t *connection = XGetXCBConnection(display);
    return mado_check_request(connection, xcb_change_window_attributes_checked(connection,
        recipient, XCB_CW_EVENT_MASK, &mask));
}

#endif
