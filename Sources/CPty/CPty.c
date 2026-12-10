#include "CPty.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

// What the child tells the parent when it could not become the program: which step, and errno.
struct failure {
    int step;
    int code;
};

int duckdb_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *directory,
                     unsigned short columns, unsigned short rows, unsigned short pixel_width, unsigned short pixel_height,
                     pid_t *pid, int *terminal, int *failed_step) {
    *failed_step = DUCKDB_PTY_STEP_TERMINAL;

    // A pipe that closes by itself when the child becomes the program. If the parent reads
    // nothing from it, all went well.
    int report[2];
    if (pipe(report) != 0) return errno;
    fcntl(report[0], F_SETFD, FD_CLOEXEC);
    fcntl(report[1], F_SETFD, FD_CLOEXEC);

    struct winsize size = { .ws_row = rows, .ws_col = columns, .ws_xpixel = pixel_width, .ws_ypixel = pixel_height };
    int highest = getdtablesize();

    // forkpty: a new pseudo-terminal; the child is in a new session, the terminal is its
    // controlling terminal (TIOCSCTTY) and its descriptors 0, 1 and 2.
    // While terminals are opened and closed elsewhere (by other programs too) the system now and then makes none,
    // with a code that is no error number (-6), and makes one when asked again a moment later: asked a few times.
    int primary = -1;
    pid_t child = -1;
    for (int attempt = 0; attempt < 6; attempt++) {
        if (attempt > 0) usleep(2000 * attempt);
        child = forkpty(&primary, NULL, NULL, &size);
        if (child >= 0) break;
    }
    if (child < 0) {
        int code = errno;
        close(report[0]);
        close(report[1]);
        return code;
    }

    if (child == 0) {
        // In the child. Only system calls from here on.
        // The terminal's settings are those of any new terminal; in addition, erasing a
        // character in its own line editing takes a whole UTF-8 sequence.
        struct termios settings;
        if (tcgetattr(STDIN_FILENO, &settings) == 0) {
            settings.c_iflag |= IUTF8;
            tcsetattr(STDIN_FILENO, TCSANOW, &settings);
        }
        for (int number = 1; number < NSIG; number++) signal(number, SIG_DFL);
        sigset_t none;
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, NULL);
        for (int fd = STDERR_FILENO + 1; fd < highest; fd++) {
            if (fd != report[1]) close(fd);
        }
        struct failure failure = { DUCKDB_PTY_STEP_EXECUTE, 0 };
        if (directory != NULL && chdir(directory) != 0) {
            failure.step = DUCKDB_PTY_STEP_DIRECTORY;
        } else {
            execve(path, argv, envp);
        }
        failure.code = errno;
        ssize_t ignored = write(report[1], &failure, sizeof failure);
        (void)ignored;
        _exit(127);
    }

    close(report[1]);
    fcntl(primary, F_SETFD, FD_CLOEXEC);
    struct failure failure;
    ssize_t count;
    do {
        count = read(report[0], &failure, sizeof failure);
    } while (count < 0 && errno == EINTR);
    close(report[0]);
    if (count == (ssize_t)sizeof failure) {
        // The child has reported and is exiting: collect it, so that nothing is left behind.
        int status;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
        close(primary);
        *failed_step = failure.step;
        return failure.code != 0 ? failure.code : EIO;
    }
    *pid = child;
    *terminal = primary;
    *failed_step = 0;
    return 0;
}
