// duckdb, as it is on the shell PATH once DuckDB.app is installed:
// DuckDB.app/Contents/Helpers/bin/duckdb (that directory holds nothing else).
//
// It becomes the DuckDB command line client inside the app, Contents/Helpers/duckdb, with the
// same arguments, input, output, exit status and signals: it ends in an execv.
//
// Before that, at most once in 24 hours and only when someone is sitting at a terminal, it
// asks DuckDB.app to look for an update in the background. People who only ever type `duckdb`
// never open the app, and would otherwise never hear of a new version. Nothing is waited for
// and nothing is printed; if there is an update, DuckDB.app shows its usual window.
//
// The check is NOT started when
//   - standard input or standard output is not a terminal (scripts, pipes, editors, CI), or
//   - DUCKDB_APP_NO_UPDATE_CHECK is set (to anything), or
//   - the last check (by this program or by opening the app) was less than 24 hours ago:
//     the time of ~/Library/Application Support/DuckDB/last-update-check.
// DuckDB.app itself does nothing if automatic update checks are switched off
// (defaults write org.duckdb.DuckDB SUEnableAutomaticChecks -bool false).
//
// A compiled program and not a shell script because it runs at every `duckdb`: starting
// /bin/sh costs several milliseconds, this costs a fraction of one (docs/DEVELOPING.md, "duckdb on the
// shell PATH", has the measurements). Built by scripts/build-app.sh with clang, for both
// architectures; tested by Tests/LauncherCoreTests (DuckdbOnThePath).
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define DAY (24 * 60 * 60)

// Cuts the last path component off, in place: "/a/b/c" -> "/a/b". Returns 0 if there is none.
static int parent(char *path) {
    char *slash = strrchr(path, '/');
    if (slash == NULL || slash == path) return 0;
    *slash = '\0';
    return 1;
}

// Asks the app, detached from this terminal and without waiting, to look for an update.
static void request_update_check(const char *app) {
    const char *opener = getenv("DUCKDB_APP_TEST_OPEN");      // the tests' stand-in for open(1)
    if (opener == NULL || opener[0] != '/') opener = "/usr/bin/open";
    pid_t child = fork();
    if (child == 0) {
        // A session of its own: the end of the terminal session (or Ctrl-C in duckdb) does
        // not reach it. Forked once more so that nothing is left for duckdb to wait for.
        setsid();
        if (fork() == 0) {
            int null = open("/dev/null", O_RDWR);
            if (null >= 0) { dup2(null, 0); dup2(null, 1); dup2(null, 2); if (null > 2) close(null); }
            // A new instance of the app in "only look for an update" mode, not brought to the front.
            execl(opener, opener, "-n", "-g", app, "--args", "--check-for-updates", (char *)NULL);
            _exit(127);
        }
        _exit(0);
    }
    if (child > 0) {
        int status;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    }
}

static void maybe_request_update_check(const char *app) {
    if (!isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO)) return;
    if (getenv("DUCKDB_APP_NO_UPDATE_CHECK") != NULL) return;
    const char *home = getenv("HOME");
    if (home == NULL || home[0] != '/') return;

    char directory[PATH_MAX], stamp[PATH_MAX];
    if (snprintf(directory, sizeof directory, "%s/Library/Application Support/DuckDB", home) >= (int)sizeof directory) return;
    if (snprintf(stamp, sizeof stamp, "%s/last-update-check", directory) >= (int)sizeof stamp) return;

    struct stat info;
    if (stat(stamp, &info) == 0) {
        time_t age = time(NULL) - info.st_mtime;
        if (age >= 0 && age < DAY) return;                     // looked less than 24 hours ago
    }
    // Due. The stamp first: if it cannot be written, nothing is started (or every `duckdb`
    // would start a check).
    mkdir(directory, 0755);                                    // ~/Library/Application Support exists
    int fd = open(stamp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    futimes(fd, NULL);
    close(fd);
    request_update_check(app);
}

int main(int argc, char **argv) {
    (void)argc;
    // Where this program really is, symbolic links resolved: <app>/Contents/Helpers/bin/duckdb
    char given[PATH_MAX * 2], path[PATH_MAX];
    uint32_t size = sizeof given;
    if (_NSGetExecutablePath(given, &size) != 0 || realpath(given, path) == NULL) {
        fprintf(stderr, "duckdb: cannot find the app it belongs to (%s)\n", strerror(errno));
        return 127;
    }
    char cli[PATH_MAX], app[PATH_MAX];
    if (!parent(path) || !parent(path)) {                      // -> <app>/Contents/Helpers
        fprintf(stderr, "duckdb: unexpected location\n");
        return 127;
    }
    if (snprintf(cli, sizeof cli, "%s/duckdb", path) >= (int)sizeof cli) return 127;
    strlcpy(app, path, sizeof app);
    if (parent(app) && parent(app)) {                          // -> <app>
        maybe_request_update_check(app);
    }
    execv(cli, argv);
    fprintf(stderr, "duckdb: cannot run %s: %s\n", cli, strerror(errno));
    return 127;
}
