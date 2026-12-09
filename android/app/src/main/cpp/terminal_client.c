/* The Companion's Terminal client: one attached Terminal Session of a Machine, for `TerminalNative.kt`.

   The Machine carries the host's framed records (`src/terminal_protocol.h`) through `terminal.read` and
   `terminal.write`. This client reads them into a Ghostty model, as the desktop's remote session does
   (`src/api/terminal_native.c`): the ROLE, the snapshot (REPLAY up to REPLAY_END), then OUTPUT. It queues the
   records that go back: INPUT, RESIZE and TAKE. Only the Controller answers terminal queries. A Viewer shows the
   Controller's size; its first key asks for control with the generation that it saw last.

   The render frame and the selection calls follow t3code's Android terminal (MIT, Copyright (c) 2026 T3 Tools
   Inc.), `apps/mobile/modules/t3-terminal/android/src/main/cpp/t3_terminal_jni.cpp`. */
#include <jni.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <ghostty/vt.h>
#include "terminal_protocol.h"

#define METHOD(name) Java_io_github_dcostap_anvil_TerminalNative_##name

/* The same bounds as the desktop (`src/terminal_model.h`). */
#define SNAPSHOT_LIMIT (128u * 1024u * 1024u)
#define CONTINUATION_LIMIT (65u * 1024u * 1024u)
#define FRAME_MAGIC 0x31545641u /* "AVT1" */

enum {
  FLAG_BOLD = 1 << 0, FLAG_ITALIC = 1 << 1, FLAG_FAINT = 1 << 2, FLAG_INVERSE = 1 << 3, FLAG_INVISIBLE = 1 << 4,
  FLAG_STRIKETHROUGH = 1 << 5, FLAG_OVERLINE = 1 << 6, FLAG_UNDERLINE = 1 << 7, FLAG_SELECTED = 1 << 8,
};

/* `feed` result bits. */
enum { FEED_CHANGED = 1, FEED_EXITED = 2, FEED_INVALID = 4 };

typedef struct { uint8_t *bytes; size_t length, capacity; } Bytes;

typedef struct {
  pthread_mutex_t lock;
  GhosttyTerminal terminal;
  GhosttyRenderState render;
  GhosttyRenderStateRowIterator rows;
  GhosttyRenderStateRowCells cells;
  GhosttyKeyEncoder encoder;
  GhosttyKeyEvent event;
  Bytes replay, out;
  /* Until REPLAY_END. The attach ROLE comes before the snapshot and applies with it. */
  bool replaying, role_pending;
  AnvilTerminalRole pending_role;
  bool viewer, take_pending, exited, failed;
  uint32_t generation, clients, busy, exit_code;
  char controller[ANVIL_TERMINAL_NAME_LENGTH];
  /* `size` is the model's size. `wanted` is the size that fits the phone's screen. */
  AnvilTerminalSize size, wanted;
} Session;

/* The desktop's terminal colours (`data/colors/default.lua`). */
static const uint32_t FOREGROUND = 0xbcc9d9, BACKGROUND = 0x1c1e26, CURSOR = 0xffffff;
static const uint32_t PALETTE[16] = {
  0x1c1e26, 0xe05260, 0x59a577, 0xe9b379, 0x1f4f8f, 0xac88bf, 0x339c9c, 0xbcc9d9,
  0x5a6270, 0xf06a75, 0x70bd8b, 0xf2c47e, 0x7abcf2, 0xc69ada, 0x55b8b8, 0xf4f7fb,
};

static bool append(Bytes *buffer, const void *bytes, size_t length) {
  if (!length) return true;
  size_t required = buffer->length + length;
  if (required > buffer->capacity) {
    size_t capacity = buffer->capacity ? buffer->capacity : 4096;
    while (capacity < required) capacity *= 2;
    uint8_t *next = realloc(buffer->bytes, capacity);
    if (!next) return false;
    buffer->bytes = next; buffer->capacity = capacity;
  }
  memcpy(buffer->bytes + buffer->length, bytes, length);
  buffer->length += length;
  return true;
}

static void release(Bytes *buffer) {
  free(buffer->bytes);
  buffer->bytes = NULL; buffer->length = buffer->capacity = 0;
}

static bool queue_record(Session *session, uint16_t type, const void *payload, uint32_t size) {
  AnvilIPCHeader header = { size, type, ANVIL_TERMINAL_PROTOCOL_VERSION };
  return append(&session->out, &header, sizeof(header)) && append(&session->out, payload, size);
}

static bool queue_input(Session *session, const uint8_t *bytes, size_t length) {
  for (size_t offset = 0; offset < length;) {
    size_t count = length - offset;
    if (count > ANVIL_TERMINAL_MAX_PAYLOAD) count = ANVIL_TERMINAL_MAX_PAYLOAD;
    if (!queue_record(session, ANVIL_TERMINAL_INPUT, bytes + offset, (uint32_t)count)) return false;
    offset += count;
  }
  return true;
}

static GhosttyColorRgb rgb(uint32_t value) {
  return (GhosttyColorRgb){ (uint8_t)(value >> 16), (uint8_t)(value >> 8), (uint8_t)value };
}

static uint32_t argb(GhosttyColorRgb color) {
  return 0xFF000000u | (uint32_t)color.r << 16 | (uint32_t)color.g << 8 | color.b;
}

static GhosttyColorRgb blend(GhosttyColorRgb front, GhosttyColorRgb back, unsigned weight) {
  return (GhosttyColorRgb){
    (uint8_t)((front.r * weight + back.r * (255 - weight)) / 255),
    (uint8_t)((front.g * weight + back.g * (255 - weight)) / 255),
    (uint8_t)((front.b * weight + back.b * (255 - weight)) / 255),
  };
}

/* Query answers. Only the Controller answers, as the host drops a Viewer's input. */
static void write_pty(GhosttyTerminal terminal, void *userdata, const uint8_t *data, size_t length) {
  (void)terminal;
  Session *session = userdata;
  if (!session->viewer && data && length) queue_input(session, data, length);
}

static bool color_scheme(GhosttyTerminal terminal, void *userdata, GhosttyColorScheme *out) {
  (void)terminal; (void)userdata;
  *out = GHOSTTY_COLOR_SCHEME_DARK;
  return true;
}

static bool report_size(GhosttyTerminal terminal, void *userdata, GhosttySizeReportSize *out) {
  (void)terminal;
  Session *session = userdata;
  out->rows = session->size.rows; out->columns = session->size.cols;
  out->cell_width = session->size.cell_width; out->cell_height = session->size.cell_height;
  return true;
}

static GhosttyString version(GhosttyTerminal terminal, void *userdata) {
  (void)terminal; (void)userdata;
  static const uint8_t name[] = "Anvil Terminal";
  return (GhosttyString){ .ptr = name, .len = sizeof(name) - 1 };
}

/* The desktop's model options (`anvil_terminal_model_options`) without images, then this client's callbacks and
   colours. */
static bool configure(Session *session) {
  GhosttyTerminal model = session->terminal;
  bool off = false;
  size_t continuation = CONTINUATION_LIMIT;
  if (ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK, &off) != GHOSTTY_SUCCESS ||
      /* Pi's OSC 133 A marker must not move the cursor during synchronized repaint, as on the host. */
      ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT_FRESH_LINE_IN_SYNCHRONIZED_OUTPUT, &off)
        != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &continuation) != GHOSTTY_SUCCESS)
    return false;
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_USERDATA, session);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)write_pty);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, (const void *)color_scheme);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_SIZE, (const void *)report_size);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_XTVERSION, (const void *)version);
  GhosttyColorRgb foreground = rgb(FOREGROUND), background = rgb(BACKGROUND), cursor = rgb(CURSOR);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background);
  ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor);
  GhosttyColorRgb palette[256];
  if (ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, palette) == GHOSTTY_SUCCESS) {
    for (int i = 0; i < 16; i++) palette[i] = rgb(PALETTE[i]);
    ghostty_terminal_set(model, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, palette);
  }
  return true;
}

static void resize_model(Session *session, uint16_t cols, uint16_t rows) {
  AnvilTerminalSize size = { cols, rows, session->wanted.cell_width, session->wanted.cell_height };
  if (session->terminal &&
      ghostty_terminal_resize(session->terminal, cols, rows, size.cell_width, size.cell_height) == GHOSTTY_SUCCESS)
    session->size = size;
}

static bool ready(const Session *session) {
  return session->terminal && !session->replaying && !session->failed && !session->exited;
}

/* At the ROLE's place in the output. A Viewer's screen follows the host's size there. A Controller sets the size
   itself, so it ignores the size, except in the ROLE that makes it the Controller. */
static void apply_role(Session *session, const AnvilTerminalRole *role) {
  bool was_viewer = session->viewer;
  session->viewer = !role->controller;
  /* A refused TAKE always meets a newer generation. A ROLE that only counts Clients keeps the request. */
  if (role->generation != session->generation) session->take_pending = false;
  session->generation = role->generation;
  session->clients = role->clients;
  memcpy(session->controller, role->controller_name, sizeof(session->controller));
  session->controller[sizeof(session->controller) - 1] = 0;
  if ((session->viewer || was_viewer) && role->size.cols && role->size.rows &&
      (role->size.cols != session->size.cols || role->size.rows != session->size.rows))
    resize_model(session, role->size.cols, role->size.rows);
  /* The screen can change size while it waits for control. */
  AnvilTerminalSize wanted = session->wanted;
  if (!session->viewer && was_viewer && (wanted.cols != session->size.cols || wanted.rows != session->size.rows) &&
      queue_record(session, ANVIL_TERMINAL_RESIZE, &wanted, sizeof(wanted)))
    resize_model(session, wanted.cols, wanted.rows);
}

static void free_model(Session *session) {
  if (session->terminal) ghostty_terminal_free(session->terminal);
  session->terminal = NULL;
}

static bool decode_snapshot(Session *session) {
  GhosttySnapshotDecoder decoder = NULL;
  GhosttyTerminal model = NULL;
  size_t continuation = CONTINUATION_LIMIT, consumed = 0;
  bool ok = session->replay.length &&
    ghostty_snapshot_decoder_new_buf(NULL, &decoder, session->replay.bytes, session->replay.length) == GHOSTTY_SUCCESS &&
    ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES, &continuation)
      == GHOSTTY_SUCCESS &&
    ghostty_snapshot_decoder_decode(decoder, &model) == GHOSTTY_SUCCESS &&
    ghostty_snapshot_decoder_get(decoder, GHOSTTY_SNAPSHOT_DECODER_DATA_SOURCE_OFFSET, &consumed) == GHOSTTY_SUCCESS &&
    consumed == session->replay.length;
  ghostty_snapshot_decoder_free(decoder);
  release(&session->replay);
  if (!ok) {
    if (model) ghostty_terminal_free(model);
    return false;
  }
  free_model(session);
  session->terminal = model;
  uint16_t cols = 0, rows = 0;
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_COLS, &cols);
  ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_ROWS, &rows);
  session->size = (AnvilTerminalSize){ cols, rows, 0, 0 };
  if (!configure(session)) return false;
  resize_model(session, cols, rows);
  session->replaying = false;
  if (session->role_pending) {
    session->role_pending = false;
    apply_role(session, &session->pending_role);
  }
  /* The program kept running while no Client showed it, so it gets this Client's colour scheme again. */
  GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_REPORT_COLOR_SCHEME };
  uint8_t report[32];
  size_t length = 0;
  if (!session->viewer && ghostty_terminal_get(model, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS &&
      mode.value && ghostty_color_scheme_report_encode(GHOSTTY_COLOR_SCHEME_DARK, report, sizeof(report), &length)
        == GHOSTTY_SUCCESS)
    queue_input(session, report, length);
  return true;
}

static uint32_t read_records(Session *session, const uint8_t *bytes, size_t length) {
  uint32_t result = 0;
  size_t offset = 0;
  while (offset < length) {
    AnvilIPCHeader header;
    if (length - offset < sizeof(header)) return result | FEED_INVALID;
    memcpy(&header, bytes + offset, sizeof(header));
    offset += sizeof(header);
    if (header.size > length - offset) return result | FEED_INVALID;
    const uint8_t *payload = bytes + offset;
    offset += header.size;
    switch (header.type) {
      case ANVIL_TERMINAL_ROLE: {
        if (header.size != sizeof(AnvilTerminalRole) && header.size != ANVIL_TERMINAL_BASE_ROLE_SIZE)
          return result | FEED_INVALID;
        AnvilTerminalRole role = {0};
        memcpy(&role, payload, header.size);
        if (role.controller > 1 || !role.clients || role.clients > 64 || role.views > role.clients ||
            !memchr(role.controller_name, 0, sizeof(role.controller_name))) return result | FEED_INVALID;
        if (session->replaying) { session->pending_role = role; session->role_pending = true; }
        else apply_role(session, &role);
        result |= FEED_CHANGED;
        break;
      }
      case ANVIL_TERMINAL_REPLAY:
        if (!session->replaying || !header.size || header.size > SNAPSHOT_LIMIT - session->replay.length ||
            !append(&session->replay, payload, header.size)) return result | FEED_INVALID;
        break;
      case ANVIL_TERMINAL_REPLAY_END:
        if (!session->replaying || header.size || !decode_snapshot(session)) return result | FEED_INVALID;
        result |= FEED_CHANGED;
        break;
      case ANVIL_TERMINAL_OUTPUT:
        if (session->replaying || !header.size) return result | FEED_INVALID;
        ghostty_terminal_vt_write(session->terminal, payload, header.size);
        result |= FEED_CHANGED;
        break;
      case ANVIL_TERMINAL_STATUS:
        /* Newer hosts add agent fields after `busy`; the phone reads only `busy`. */
        if (session->replaying || header.size < sizeof(uint32_t)) return result | FEED_INVALID;
        memcpy(&session->busy, payload, sizeof(uint32_t));
        if (session->busy > 1) return result | FEED_INVALID;
        break;
      case ANVIL_TERMINAL_EXITED:
        if (session->replaying || header.size != sizeof(AnvilTerminalExited)) return result | FEED_INVALID;
        memcpy(&session->exit_code, payload, sizeof(uint32_t));
        session->exited = true;
        return result | FEED_EXITED;
      default:
        /* WELCOME, EDITOR_READY and records of a newer host carry nothing for the phone. */
        break;
    }
  }
  return result;
}

static Session *from(jlong handle) { return (Session *)(intptr_t)handle; }

static jbyteArray java_bytes(JNIEnv *env, const uint8_t *bytes, size_t length) {
  jbyteArray array = (*env)->NewByteArray(env, (jsize)length);
  if (array && length) (*env)->SetByteArrayRegion(env, array, 0, (jsize)length, (const jbyte *)bytes);
  return array;
}

JNIEXPORT jlong JNICALL METHOD(create)(JNIEnv *env, jclass cls) {
  (void)env; (void)cls;
  Session *session = calloc(1, sizeof(*session));
  if (!session) return 0;
  pthread_mutex_init(&session->lock, NULL);
  if (ghostty_render_state_new(NULL, &session->render) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_iterator_new(NULL, &session->rows) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_cells_new(NULL, &session->cells) != GHOSTTY_SUCCESS ||
      ghostty_key_encoder_new(NULL, &session->encoder) != GHOSTTY_SUCCESS ||
      ghostty_key_event_new(NULL, &session->event) != GHOSTTY_SUCCESS) {
    ghostty_key_event_free(session->event);
    ghostty_key_encoder_free(session->encoder);
    ghostty_render_state_row_cells_free(session->cells);
    ghostty_render_state_row_iterator_free(session->rows);
    ghostty_render_state_free(session->render);
    pthread_mutex_destroy(&session->lock);
    free(session);
    return 0;
  }
  session->replaying = session->viewer = true;
  return (jlong)(intptr_t)session;
}

JNIEXPORT void JNICALL METHOD(destroy)(JNIEnv *env, jclass cls, jlong handle) {
  (void)env; (void)cls;
  Session *session = from(handle);
  if (!session) return;
  free_model(session);
  ghostty_key_event_free(session->event);
  ghostty_key_encoder_free(session->encoder);
  ghostty_render_state_row_cells_free(session->cells);
  ghostty_render_state_row_iterator_free(session->rows);
  ghostty_render_state_free(session->render);
  release(&session->replay);
  release(&session->out);
  pthread_mutex_destroy(&session->lock);
  free(session);
}

/* A new attach: the host sends a new ROLE and snapshot. The old screen stays until the snapshot replaces it. */
JNIEXPORT void JNICALL METHOD(reset)(JNIEnv *env, jclass cls, jlong handle, jint cols, jint rows, jint cell_width,
    jint cell_height) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  release(&session->replay);
  release(&session->out);
  session->replaying = session->viewer = true;
  session->role_pending = session->take_pending = session->exited = session->failed = false;
  session->generation = session->clients = session->busy = 0;
  session->wanted = (AnvilTerminalSize){ (uint16_t)cols, (uint16_t)rows, (uint32_t)cell_width, (uint32_t)cell_height };
  pthread_mutex_unlock(&session->lock);
}

JNIEXPORT jint JNICALL METHOD(feed)(JNIEnv *env, jclass cls, jlong handle, jbyteArray data) {
  (void)cls;
  Session *session = from(handle);
  jsize length = (*env)->GetArrayLength(env, data);
  jbyte *bytes = (*env)->GetByteArrayElements(env, data, NULL);
  if (!bytes) return FEED_INVALID;
  pthread_mutex_lock(&session->lock);
  uint32_t result = session->failed ? FEED_INVALID : read_records(session, (const uint8_t *)bytes, (size_t)length);
  if (result & FEED_INVALID) session->failed = true;
  pthread_mutex_unlock(&session->lock);
  (*env)->ReleaseByteArrayElements(env, data, bytes, JNI_ABORT);
  return (jint)result;
}

/* The records that wait for `terminal.write`, or an empty array. */
JNIEXPORT jbyteArray JNICALL METHOD(outgoing)(JNIEnv *env, jclass cls, jlong handle) {
  (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  jbyteArray array = java_bytes(env, session->out.bytes, session->out.length);
  if (array) session->out.length = 0;
  pthread_mutex_unlock(&session->lock);
  return array;
}

/* The Machine refused a write. A TAKE in it never gets its ROLE, so the next key asks again. */
JNIEXPORT void JNICALL METHOD(dropped)(JNIEnv *env, jclass cls, jlong handle) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  session->take_pending = false;
  pthread_mutex_unlock(&session->lock);
}

static bool request_control(Session *session) {
  if (!ready(session) || !session->viewer || session->take_pending) return false;
  AnvilTerminalTake take = { session->generation, session->wanted };
  session->take_pending = queue_record(session, ANVIL_TERMINAL_TAKE, &take, sizeof(take));
  return session->take_pending;
}

/* Typed input. A Viewer first asks for control. The input follows on the same link, so the host gives it to the
   program only when the request wins. Typing shows the bottom of the screen. */
static bool typed(Session *session, const uint8_t *bytes, size_t length) {
  if (!ready(session) || !length) return false;
  if (session->viewer && !session->take_pending) request_control(session);
  GhosttyTerminalScrollViewport bottom = { .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM };
  ghostty_terminal_scroll_viewport(session->terminal, bottom);
  return queue_input(session, bytes, length);
}

JNIEXPORT jboolean JNICALL METHOD(input)(JNIEnv *env, jclass cls, jlong handle, jbyteArray data) {
  (void)cls;
  Session *session = from(handle);
  jsize length = (*env)->GetArrayLength(env, data);
  jbyte *bytes = (*env)->GetByteArrayElements(env, data, NULL);
  if (!bytes) return JNI_FALSE;
  pthread_mutex_lock(&session->lock);
  bool ok = typed(session, (const uint8_t *)bytes, (size_t)length);
  pthread_mutex_unlock(&session->lock);
  (*env)->ReleaseByteArrayElements(env, data, bytes, JNI_ABORT);
  return ok ? JNI_TRUE : JNI_FALSE;
}

/* One key with Ghostty's encoder, so it follows the program's modes, such as application cursor keys or the
   Kitty keyboard protocol. `key` is a GhosttyKey and `mods` are GHOSTTY_MODS_* bits. `text` is what the key types
   without modifiers, or null. */
JNIEXPORT jboolean JNICALL METHOD(key)(JNIEnv *env, jclass cls, jlong handle, jint key, jint mods, jstring text) {
  (void)cls;
  Session *session = from(handle);
  const char *utf8 = text ? (*env)->GetStringUTFChars(env, text, NULL) : NULL;
  pthread_mutex_lock(&session->lock);
  bool ok = false;
  if (ready(session)) {
    ghostty_key_encoder_set_from_terminal(session->encoder, session->terminal);
    ghostty_key_event_set_action(session->event, GHOSTTY_KEY_ACTION_PRESS);
    ghostty_key_event_set_key(session->event, (GhosttyKey)key);
    ghostty_key_event_set_mods(session->event, (GhosttyMods)mods);
    ghostty_key_event_set_consumed_mods(session->event, 0);
    ghostty_key_event_set_composing(session->event, false);
    size_t length = utf8 ? strlen(utf8) : 0;
    ghostty_key_event_set_utf8(session->event, (GhosttyString){ .ptr = (const uint8_t *)utf8, .len = length });
    uint32_t unshifted = length == 1 ? (uint32_t)(unsigned char)utf8[0] : 0;
    ghostty_key_event_set_unshifted_codepoint(session->event, unshifted);
    uint8_t encoded[128];
    size_t written = 0;
    ok = ghostty_key_encoder_encode(session->encoder, session->event, encoded, sizeof(encoded), &written)
      == GHOSTTY_SUCCESS && written && typed(session, encoded, written);
  }
  pthread_mutex_unlock(&session->lock);
  if (utf8) (*env)->ReleaseStringUTFChars(env, text, utf8);
  return ok ? JNI_TRUE : JNI_FALSE;
}

/* Pasted text, bracketed when the program asked for it. */
JNIEXPORT jboolean JNICALL METHOD(paste)(JNIEnv *env, jclass cls, jlong handle, jbyteArray data) {
  (void)cls;
  Session *session = from(handle);
  jsize length = (*env)->GetArrayLength(env, data);
  char *text = malloc(length ? (size_t)length : 1);
  if (!text) return JNI_FALSE;
  (*env)->GetByteArrayRegion(env, data, 0, length, (jbyte *)text);
  pthread_mutex_lock(&session->lock);
  bool ok = false;
  if (ready(session)) {
    GhosttyTerminalModeConfig mode = { .mode = GHOSTTY_MODE_BRACKETED_PASTE, .value = false };
    ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode);
    size_t needed = 0;
    ghostty_paste_encode(text, (size_t)length, mode.value, NULL, 0, &needed);
    uint8_t *encoded = malloc(needed ? needed : 1);
    size_t written = 0;
    ok = encoded && ghostty_paste_encode(text, (size_t)length, mode.value, encoded, needed, &written)
      == GHOSTTY_SUCCESS && typed(session, encoded, written);
    free(encoded);
  }
  pthread_mutex_unlock(&session->lock);
  free(text);
  return ok ? JNI_TRUE : JNI_FALSE;
}

/* The size that fits the phone's screen. A Controller resizes the session; a Viewer keeps the Controller's size
   and sends its own when it takes control. */
JNIEXPORT void JNICALL METHOD(resize)(JNIEnv *env, jclass cls, jlong handle, jint cols, jint rows, jint cell_width,
    jint cell_height) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  session->wanted = (AnvilTerminalSize){ (uint16_t)cols, (uint16_t)rows, (uint32_t)cell_width, (uint32_t)cell_height };
  if (ready(session) && !session->viewer &&
      (session->wanted.cols != session->size.cols || session->wanted.rows != session->size.rows ||
       session->wanted.cell_width != session->size.cell_width) &&
      queue_record(session, ANVIL_TERMINAL_RESIZE, &session->wanted, sizeof(session->wanted)))
    resize_model(session, session->wanted.cols, session->wanted.rows);
  pthread_mutex_unlock(&session->lock);
}

JNIEXPORT jboolean JNICALL METHOD(take)(JNIEnv *env, jclass cls, jlong handle) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  bool ok = request_control(session);
  pthread_mutex_unlock(&session->lock);
  return ok ? JNI_TRUE : JNI_FALSE;
}

/* [ready, viewer, clients, take pending, busy, exited, exit code, cols, rows, failed] */
JNIEXPORT jintArray JNICALL METHOD(status)(JNIEnv *env, jclass cls, jlong handle) {
  (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  jint values[10] = {
    ready(session), session->viewer, (jint)session->clients, session->take_pending, (jint)session->busy,
    session->exited, (jint)session->exit_code, session->size.cols, session->size.rows, session->failed,
  };
  pthread_mutex_unlock(&session->lock);
  jintArray array = (*env)->NewIntArray(env, 10);
  if (array) (*env)->SetIntArrayRegion(env, array, 0, 10, values);
  return array;
}

/* The Controller's name as UTF-8 bytes. The host sends it, so Kotlin decodes it and replaces invalid bytes. */
JNIEXPORT jbyteArray JNICALL METHOD(controller)(JNIEnv *env, jclass cls, jlong handle) {
  (void)cls;
  Session *session = from(handle);
  char name[ANVIL_TERMINAL_NAME_LENGTH];
  pthread_mutex_lock(&session->lock);
  memcpy(name, session->controller, sizeof(name));
  pthread_mutex_unlock(&session->lock);
  return java_bytes(env, (const uint8_t *)name, strlen(name));
}

JNIEXPORT void JNICALL METHOD(scroll)(JNIEnv *env, jclass cls, jlong handle, jint rows) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  if (session->terminal && rows) {
    GhosttyTerminalScrollViewport scroll = { .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, .value = { .delta = rows } };
    ghostty_terminal_scroll_viewport(session->terminal, scroll);
  }
  pthread_mutex_unlock(&session->lock);
}

static bool viewport_ref(Session *session, jint x, jint y, GhosttyGridRef *out) {
  *out = (GhosttyGridRef){0};
  GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_VIEWPORT };
  point.value.coordinate.x = (uint16_t)(x > 0 ? x : 0);
  point.value.coordinate.y = (uint32_t)(y > 0 ? y : 0);
  return ghostty_terminal_grid_ref(session->terminal, point, out) == GHOSTTY_SUCCESS;
}

JNIEXPORT jboolean JNICALL METHOD(selectWord)(JNIEnv *env, jclass cls, jlong handle, jint x, jint y) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  bool ok = false;
  if (session->terminal) {
    GhosttyTerminalSelectWordOptions options = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectWordOptions);
    GhosttySelection selection = {0};
    ok = viewport_ref(session, x, y, &options.ref) &&
      ghostty_terminal_select_word(session->terminal, &options, &selection) == GHOSTTY_SUCCESS &&
      ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS;
  }
  pthread_mutex_unlock(&session->lock);
  return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL METHOD(extendSelection)(JNIEnv *env, jclass cls, jlong handle, jint anchor_x, jint anchor_y,
    jint x, jint y) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  GhosttySelection selection = {0};
  if (session->terminal && viewport_ref(session, anchor_x, anchor_y, &selection.start) &&
      viewport_ref(session, x, y, &selection.end))
    ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection);
  pthread_mutex_unlock(&session->lock);
}

JNIEXPORT jboolean JNICALL METHOD(selectAll)(JNIEnv *env, jclass cls, jlong handle) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  GhosttySelection selection = {0};
  bool ok = session->terminal && ghostty_terminal_select_all(session->terminal, &selection) == GHOSTTY_SUCCESS &&
    ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS;
  pthread_mutex_unlock(&session->lock);
  return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL METHOD(clearSelection)(JNIEnv *env, jclass cls, jlong handle) {
  (void)env; (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  if (session->terminal) ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
  pthread_mutex_unlock(&session->lock);
}

static jbyteArray format(JNIEnv *env, Session *session, const GhosttySelection *selection) {
  GhosttyFormatter formatter = NULL;
  if (ghostty_formatter_terminal_new(NULL, &formatter, session->terminal) != GHOSTTY_SUCCESS) return NULL;
  bool unwrap = true;
  uint8_t *bytes = NULL;
  size_t length = 0;
  GhosttyResult result =
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, selection) == GHOSTTY_SUCCESS &&
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) == GHOSTTY_SUCCESS
      ? ghostty_formatter_format_alloc(formatter, NULL, &bytes, &length) : GHOSTTY_INVALID_VALUE;
  ghostty_formatter_free(formatter);
  if (result != GHOSTTY_SUCCESS || !bytes) return NULL;
  jbyteArray array = java_bytes(env, bytes, length);
  ghostty_free(NULL, bytes, length);
  return array;
}

/* The selected text as UTF-8, with soft-wrapped lines joined, or null without a selection. */
JNIEXPORT jbyteArray JNICALL METHOD(selectionText)(JNIEnv *env, jclass cls, jlong handle) {
  (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  GhosttySelection selection = {0};
  jbyteArray array = session->terminal &&
    ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS
      ? format(env, session, &selection) : NULL;
  pthread_mutex_unlock(&session->lock);
  return array;
}

/* The text of the screen and its scrollback, as UTF-8, or null before the snapshot. */
JNIEXPORT jbyteArray JNICALL METHOD(text)(JNIEnv *env, jclass cls, jlong handle) {
  (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  jbyteArray array = NULL;
  uint16_t cols = 0;
  size_t total = 0;
  if (session->terminal &&
      ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols) == GHOSTTY_SUCCESS && cols &&
      ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total) == GHOSTTY_SUCCESS && total) {
    GhosttyPoint start = { .tag = GHOSTTY_POINT_TAG_SCREEN };
    GhosttyPoint end = { .tag = GHOSTTY_POINT_TAG_SCREEN };
    end.value.coordinate.x = (uint16_t)(cols - 1);
    end.value.coordinate.y = (uint32_t)(total - 1);
    GhosttySelection selection = {0};
    if (ghostty_terminal_grid_ref(session->terminal, start, &selection.start) == GHOSTTY_SUCCESS &&
        ghostty_terminal_grid_ref(session->terminal, end, &selection.end) == GHOSTTY_SUCCESS)
      array = format(env, session, &selection);
  }
  pthread_mutex_unlock(&session->lock);
  return array;
}

static void put16(Bytes *out, uint16_t value) { uint8_t b[2] = { (uint8_t)value, (uint8_t)(value >> 8) }; append(out, b, 2); }
static void put32(Bytes *out, uint32_t value) { put16(out, (uint16_t)value); put16(out, (uint16_t)(value >> 16)); }
static void put8(Bytes *out, uint8_t value) { append(out, &value, 1); }

static uint16_t style_flags(const GhosttyStyle *style, bool selected) {
  uint16_t flags = 0;
  if (style->flags & GHOSTTY_STYLE_FLAG_BOLD) flags |= FLAG_BOLD;
  if (style->flags & GHOSTTY_STYLE_FLAG_ITALIC) flags |= FLAG_ITALIC;
  if (style->flags & GHOSTTY_STYLE_FLAG_FAINT) flags |= FLAG_FAINT;
  if (style->flags & GHOSTTY_STYLE_FLAG_INVERSE) flags |= FLAG_INVERSE;
  if (style->flags & GHOSTTY_STYLE_FLAG_INVISIBLE) flags |= FLAG_INVISIBLE;
  if (style->flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) flags |= FLAG_STRIKETHROUGH;
  if (style->flags & GHOSTTY_STYLE_FLAG_OVERLINE) flags |= FLAG_OVERLINE;
  if (style->flags & GHOSTTY_STYLE_UNDERLINE_MASK) flags |= FLAG_UNDERLINE;
  if (selected) flags |= FLAG_SELECTED;
  return flags;
}

static void empty_cells(Bytes *out, size_t count, const GhosttyRenderStateColors *colors) {
  for (size_t i = 0; i < count; i++) {
    put32(out, argb(colors->foreground)); put32(out, argb(colors->background)); put16(out, 0); put16(out, 0);
  }
}

/* The visible screen, or null before the snapshot. Header: magic, cols, rows, cursor x and y (0xFFFF when not
   shown), cursor visible, style, blinking, scrolled back, foreground, background, cursor colour. Then for each
   cell: foreground, background, flags, the length of its UTF-8 text, and the text. */
JNIEXPORT jbyteArray JNICALL METHOD(frame)(JNIEnv *env, jclass cls, jlong handle) {
  (void)cls;
  Session *session = from(handle);
  pthread_mutex_lock(&session->lock);
  if (!session->terminal || session->replaying ||
      ghostty_render_state_update(session->render, session->terminal) != GHOSTTY_SUCCESS) {
    pthread_mutex_unlock(&session->lock);
    return NULL;
  }
  uint16_t cols = 0, rows = 0, cursor_x = 0xFFFF, cursor_y = 0xFFFF;
  bool cursor_visible = false, in_viewport = false, blinking = false;
  GhosttyCursorStyle cursor_style = GHOSTTY_CURSOR_STYLE_BLOCK;
  ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_COLS, &cols);
  ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows);
  ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE, &cursor_visible);
  ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &in_viewport);
  ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR_BLINKING, &blinking);
  ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE, &cursor_style);
  if (in_viewport) {
    ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &cursor_x);
    ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &cursor_y);
  }
  GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
  GhosttyTerminalScrollbar scrollbar = {0};
  bool scrolled = ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar)
    == GHOSTTY_SUCCESS && scrollbar.offset + scrollbar.len < scrollbar.total;
  Bytes out = {0};
  if (ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) != GHOSTTY_SUCCESS ||
      ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &session->rows)
        != GHOSTTY_SUCCESS) {
    pthread_mutex_unlock(&session->lock);
    return NULL;
  }
  GhosttyColorRgb cursor_color = colors.cursor_has_value ? colors.cursor : colors.foreground;
  put32(&out, FRAME_MAGIC);
  put16(&out, cols); put16(&out, rows); put16(&out, cursor_x); put16(&out, cursor_y);
  put8(&out, cursor_visible && in_viewport); put8(&out, (uint8_t)cursor_style); put8(&out, blinking); put8(&out, scrolled);
  put32(&out, argb(colors.foreground)); put32(&out, argb(colors.background)); put32(&out, argb(cursor_color));
  uint8_t text[256];
  uint16_t row = 0;
  while (row < rows && ghostty_render_state_row_iterator_next(session->rows)) {
    if (ghostty_render_state_row_get(session->rows, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &session->cells)
        != GHOSTTY_SUCCESS) break;
    uint16_t col = 0;
    while (col < cols && ghostty_render_state_row_cells_next(session->cells)) {
      GhosttyStyle style = {0};
      bool selected = false;
      GhosttyColorRgb foreground = colors.foreground, background = colors.background;
      ghostty_render_state_row_cells_get(session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
      ghostty_render_state_row_cells_get(session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &selected);
      ghostty_render_state_row_cells_get(session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &foreground);
      ghostty_render_state_row_cells_get(session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &background);
      if (style.flags & GHOSTTY_STYLE_FLAG_INVERSE) {
        GhosttyColorRgb swap = foreground; foreground = background; background = swap;
      }
      if (style.flags & GHOSTTY_STYLE_FLAG_FAINT) foreground = blend(foreground, background, 155);
      GhosttyBuffer buffer = { .ptr = text, .cap = sizeof(text) };
      if (ghostty_render_state_row_cells_get(session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
          &buffer) != GHOSTTY_SUCCESS) buffer.len = 0;
      put32(&out, argb(foreground)); put32(&out, argb(background));
      put16(&out, style_flags(&style, selected)); put16(&out, (uint16_t)buffer.len);
      append(&out, text, buffer.len);
      col++;
    }
    empty_cells(&out, (size_t)(cols - col), &colors);
    row++;
  }
  empty_cells(&out, (size_t)(rows - row) * cols, &colors);
  pthread_mutex_unlock(&session->lock);
  jbyteArray array = out.bytes ? java_bytes(env, out.bytes, out.length) : NULL;
  release(&out);
  return array;
}
