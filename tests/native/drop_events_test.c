#include <SDL3/SDL.h>
#include <stdio.h>
#include "system_events.h"

#define CHECK(condition) do { \
  if (!(condition)) { \
    fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); \
    return 1; \
  } \
} while (0)

int main(void) {
  SDL_Event event = {0}, result;
  event.type = SDL_EVENT_DROP_BEGIN;
  event.drop.windowID = 17;
  system_push_event(&event);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_DROP_BEGIN && result.drop.windowID == 17);

  /* Hover must not fill the queue or cross a payload boundary. */
  event.type = SDL_EVENT_DROP_POSITION;
  for (int i = 0; i < 1000; ++i) {
    event.drop.x = (float)i + 0.5f;
    event.drop.y = 12.25f;
    system_push_event(&event);
  }
  event.type = SDL_EVENT_DROP_FILE;
  event.drop.data = "C:/drop/one.txt";
  system_push_event(&event);
  event.type = SDL_EVENT_DROP_POSITION;
  event.drop.x = 42.5f;
  system_push_event(&event);
  event.type = SDL_EVENT_DROP_TEXT;
  event.drop.data = "first\r\n\r\nlast\r\n";
  system_push_event(&event);
  event.type = SDL_EVENT_DROP_COMPLETE;
  event.drop.data = NULL;
  system_push_event(&event);

  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_DROP_POSITION);
  CHECK(result.drop.x == 999.5f && result.drop.y == 12.25f);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_DROP_FILE);
  CHECK(SDL_strcmp(result.drop.data, "C:/drop/one.txt") == 0);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_DROP_POSITION && result.drop.x == 42.5f);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_DROP_TEXT);
  CHECK(SDL_strcmp(result.drop.data, "first\r\n\r\nlast\r\n") == 0);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_DROP_COMPLETE && result.drop.windowID == 17);
  CHECK(!system_event_pop(&result));
  puts("PASS drop lifecycle, coordinates, payloads, and hover backlog");

  /* Producers can release UTF-8 payloads before Lua drains its queue. */
  const Uint32 payload_types[] = {SDL_EVENT_TEXT_INPUT, SDL_EVENT_TEXT_EDITING, SDL_EVENT_DROP_TEXT};
  for (unsigned i = 0; i < SDL_arraysize(payload_types); i++) {
    char text[] = "first\r\n\r\nlast\r\n";
    SDL_zero(event);
    event.type = payload_types[i];
    if (event.type == SDL_EVENT_TEXT_INPUT) event.text.text = text;
    else if (event.type == SDL_EVENT_TEXT_EDITING) event.edit.text = text;
    else event.drop.data = text;
    system_push_event(&event);
    text[0] = 'X';
    CHECK(system_event_pop(&result));
    const char *saved = result.type == SDL_EVENT_TEXT_INPUT ? result.text.text
                      : result.type == SDL_EVENT_TEXT_EDITING ? result.edit.text : result.drop.data;
    CHECK(SDL_strcmp(saved, "first\r\n\r\nlast\r\n") == 0);
    CHECK(!system_event_pop(&result));
  }
  puts("PASS queued UTF-8 payload ownership");

  /* A drag must retain motion on both sides of the press boundary. */
  SDL_zero(event);
  event.type = SDL_EVENT_MOUSE_MOTION;
  event.motion.windowID = 17;
  event.motion.x = 10;
  system_push_event(&event);
  event.type = SDL_EVENT_MOUSE_BUTTON_DOWN;
  event.button.windowID = 17;
  system_push_event(&event);
  event.type = SDL_EVENT_MOUSE_MOTION;
  event.motion.windowID = 17;
  event.motion.x = 80;
  system_push_event(&event);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_MOUSE_MOTION && result.motion.x == 10);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_MOUSE_BUTTON_DOWN);
  CHECK(system_event_pop(&result));
  CHECK(result.type == SDL_EVENT_MOUSE_MOTION && result.motion.x == 80);
  CHECK(!system_event_pop(&result));
  puts("PASS motion ordering across a drag press");

  /* A focus flush discards queued keys of its type and keeps other events. */
  SDL_zero(event);
  event.type = SDL_EVENT_KEY_DOWN;
  event.key.windowID = 17;
  system_push_event(&event);
  event.type = SDL_EVENT_KEY_UP;
  system_push_event(&event);
  system_flush_events(SDL_EVENT_KEY_DOWN);
  CHECK(system_event_pop(&result) && result.type == SDL_EVENT_KEY_UP);
  CHECK(!system_event_pop(&result));

  /* A full event queue refuses a key instead of overwriting queued events. */
  SDL_zero(event);
  event.type = SDL_EVENT_MOUSE_BUTTON_DOWN;
  for (int i = 0; i < 10000; i++) {
    int before = system_pending_event_count();
    system_push_event(&event);
    if (system_pending_event_count() == before) break;
  }
  event.type = SDL_EVENT_KEY_DOWN;
  event.key.windowID = 17;
  CHECK(!system_push_event(&event));
  while (system_event_pop(&result)) CHECK(result.type == SDL_EVENT_MOUSE_BUTTON_DOWN);
  puts("PASS focus flush and full queue");
  return 0;
}
