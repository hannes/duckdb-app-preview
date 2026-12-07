// Starting a program on a new pseudo-terminal. C, because the few steps between fork and exec
// run in a copy of a process with many threads and must use nothing but system calls.
#ifndef DUCKDB_APP_CPTY_H
#define DUCKDB_APP_CPTY_H

#include <sys/types.h>

/// Opens a pseudo-terminal of `columns` x `rows` characters and starts `path` on it: in a
/// session of its own, with that terminal as its controlling terminal and as its standard
/// input, output and error; no other descriptor of the caller stays open in it; signals are
/// handled as in a fresh login. `argv` and `envp` are NULL-terminated; `directory` may be NULL.
///
/// Returns 0 and sets `*pid` and `*terminal` (the controlling side of the pseudo-terminal,
/// close-on-exec), or returns the errno of what failed and sets `*failed_step` to one of the
/// DUCKDB_PTY_STEP_ values. A program that cannot be executed is reported here, as an error,
/// not as a child that exits.
int duckdb_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *directory,
                     unsigned short columns, unsigned short rows, unsigned short pixel_width, unsigned short pixel_height,
                     pid_t *pid, int *terminal, int *failed_step);

#define DUCKDB_PTY_STEP_TERMINAL 1   // opening the pseudo-terminal, or starting a process at all
#define DUCKDB_PTY_STEP_DIRECTORY 2  // changing to `directory`
#define DUCKDB_PTY_STEP_EXECUTE 3    // executing `path`

#endif
