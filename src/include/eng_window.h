// Engine window/lifecycle shim — M0-T1 stubs. The real GLFW window
// (PLAN.md M0-T4/T5) grows out of this file. Main thread only
// (engine.build: main_thread_only = true).
#ifndef ENG_WINDOW_H
#define ENG_WINDOW_H

#include <stdbool.h>

// Engine-wide init/shutdown (no-op stubs until subsystems land).
// eng_init returns true on success; false + eng_last_error-style logging
// arrives with the real init (M0-T6).
bool eng_init(void);
void eng_shutdown(void);

#endif // ENG_WINDOW_H
