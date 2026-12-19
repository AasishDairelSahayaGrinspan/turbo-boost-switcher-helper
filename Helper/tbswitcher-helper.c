/*
 * tbswitcher-helper - privileged helper for Turbo Boost Switcher
 *
 * This is the piece the free build is missing: a small root daemon that the
 * app talks to over a unix socket. The app asks for admin rights once, when
 * the daemon is installed; after that, loading/unloading the kext and reading
 * the CPU frequency never need an authorization dialog again.
 *
 * Only a fixed, hard-coded set of operations is exposed. No shell, no
 * user-supplied paths beyond the kext path that root installed into the
 * launchd plist, and that path is validated to be the DisableTurboBoost kext.
 *
 * License: GPL-2.0 (same as the application).
 */

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <pwd.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <syslog.h>
#include <time.h>
#include <unistd.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/Kext/KextManager.h>

#define HELPER_VERSION "1.2"
#define KEXT_IDENTIFIER "com.rugarciap.DisableTurboBoost"
#define MAX_REQUEST 64
#define MAX_OUTPUT 65536

static const char *g_kext_path = NULL;
static const char *g_socket_path = NULL;
static int g_listen_fd = -1;

/* ------------------------------------------------------------------ utils */

static void log_line(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsyslog(LOG_DAEMON | LOG_NOTICE, fmt, ap);
    va_end(ap);
}

/* Run a fixed command, capture stdout+stderr, return its exit status. */
static int run_command(char *const argv[], char *out, size_t out_size) {
    int fds[2];
    if (pipe(fds) != 0) {
        snprintf(out, out_size, "pipe: %s", strerror(errno));
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(fds[0]);
        close(fds[1]);
        snprintf(out, out_size, "fork: %s", strerror(errno));
        return -1;
    }

    if (pid == 0) {
        dup2(fds[1], STDOUT_FILENO);
        dup2(fds[1], STDERR_FILENO);
        close(fds[0]);
        close(fds[1]);
        execv(argv[0], argv);
        _exit(127);
    }

    close(fds[1]);

    size_t used = 0;
    char buf[512];
    ssize_t n;
    while ((n = read(fds[0], buf, sizeof(buf))) > 0) {
        if (used + 1 < out_size) {
            size_t room = out_size - 1 - used;
            size_t chunk = (size_t)n < room ? (size_t)n : room;
            memcpy(out + used, buf, chunk);
            used += chunk;
        }
    }
    close(fds[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) { /* retry */ }

    out[used] = '\0';
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1;
}

/* Collapse the captured output to a single safe line for the wire protocol. */
static void single_line(char *s) {
    for (; *s; s++) {
        if (*s == '\n' || *s == '\r' || *s == '\t') *s = ' ';
    }
}

/* True when the path really is the DisableTurboBoost kernel extension. */
static int kext_is_valid(const char *path) {
    if (!path || path[0] != '/') return 0;

    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return 0;

    size_t len = strlen(resolved);
    if (len < 5 || strcmp(resolved + len - 5, ".kext") != 0) return 0;

    struct stat st;
    if (stat(resolved, &st) != 0 || !S_ISDIR(st.st_mode)
        || st.st_uid != 0 || st.st_gid != 0
        || (st.st_mode & (S_IWGRP | S_IWOTH)) != 0) return 0;

    /* The parent controls whether the bundle itself can be replaced. */
    char parent[PATH_MAX];
    snprintf(parent, sizeof(parent), "%s", resolved);
    char *slash = strrchr(parent, '/');
    if (!slash) return 0;
    if (slash == parent) slash[1] = '\0';
    else *slash = '\0';
    struct stat parent_st;
    if (stat(parent, &parent_st) != 0 || !S_ISDIR(parent_st.st_mode)
        || parent_st.st_uid != 0 || parent_st.st_gid != 0
        || (parent_st.st_mode & (S_IWGRP | S_IWOTH)) != 0) return 0;

    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        NULL, (const UInt8 *)resolved, (CFIndex)len, true);
    if (!url) return 0;

    CFBundleRef bundle = CFBundleCreate(NULL, url);
    CFRelease(url);
    if (!bundle) return 0;

    int ok = 0;
    CFStringRef identifier = CFBundleGetIdentifier(bundle);
    if (identifier) {
        char idbuf[256];
        ok = CFStringGetCString(identifier, idbuf, sizeof(idbuf), kCFStringEncodingUTF8)
             && strcmp(idbuf, KEXT_IDENTIFIER) == 0;
    }
    CFRelease(bundle);
    return ok;
}

/* ------------------------------------------------------- peer permissions */

static int uid_in_admin_group(uid_t uid) {
    if (uid == 0) return 1;

    struct passwd *pw = getpwuid(uid);
    if (!pw) return 0;

    struct group *admin = getgrnam("admin");
    if (!admin) return 0;

    int count = 16;
    int *groups = calloc((size_t)count, sizeof(int));
    if (!groups) return 0;

    if (getgrouplist(pw->pw_name, (int)pw->pw_gid, groups, &count) < 0) {
        free(groups);
        groups = calloc((size_t)count, sizeof(int));
        if (!groups) return 0;
        if (getgrouplist(pw->pw_name, (int)pw->pw_gid, groups, &count) < 0) {
            free(groups);
            return 0;
        }
    }

    int allowed = 0;
    for (int i = 0; i < count; i++) {
        if (groups[i] == (int)admin->gr_gid) {
            allowed = 1;
            break;
        }
    }
    free(groups);
    return allowed;
}

static int uid_owns_console(uid_t uid) {
    struct stat st;
    if (stat("/dev/console", &st) != 0) return 0;
    return st.st_uid == uid;
}

static int uid_is_allowed(uid_t uid) {
    return uid == 0 || uid_owns_console(uid) || uid_in_admin_group(uid);
}

/* ------------------------------------------------------------- operations */

/* True when the DisableTurboBoost kext is currently loaded in the kernel.
 * This - not a command's exit code - is the ground truth every operation
 * below verifies against, so both LOAD and UNLOAD are idempotent. */
static int kext_is_loaded(void) {
    CFStringRef ids[] = {CFSTR(KEXT_IDENTIFIER)};
    CFArrayRef id_array = CFArrayCreate(NULL, (const void **)ids, 1, NULL);
    if (!id_array) return 0;
    CFDictionaryRef loaded = KextManagerCopyLoadedKextInfo(id_array, NULL);
    CFRelease(id_array);
    long count = loaded ? (long)CFDictionaryGetCount(loaded) : 0;
    if (loaded) CFRelease(loaded);
    return count > 0;
}

#define MAX_ATTEMPTS 3
#define RETRY_DELAY_US 300000

static int do_load(char *out, size_t out_size) {
    /* Idempotent: already loaded (e.g. toggled twice, or right after wake)
     * is success, not an error. */
    if (kext_is_loaded()) {
        snprintf(out, out_size, "OK");
        return 0;
    }

    /* install-helper.sh stores the extension in a root-owned directory and
     * establishes ownership when it installs/replaces the pinned bundle.
     * Recursively chowning it on every toggle made the common path slow. */
    char buf[MAX_OUTPUT] = {0};

    /* kextutil can transiently fail (kernel busy right after wake, kext
     * still unloading, ...). Retry, and verify against kernel state. */
    for (int attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
        memset(buf, 0, sizeof(buf));
        char *load_argv[] = {"/usr/bin/kextutil", (char *)g_kext_path, NULL};
        run_command(load_argv, buf, sizeof(buf));
        if (kext_is_loaded()) {
            snprintf(out, out_size, "OK");
            log_line("kext loaded");
            return 0;
        }
        if (attempt + 1 < MAX_ATTEMPTS) usleep(RETRY_DELAY_US);
    }
    single_line(buf);
    snprintf(out, out_size, "ERR\t3\tkextutil failed: %s", buf);
    log_line("LOAD kextutil failed: %s", buf);
    return -1;
}

static int do_unload(char *out, size_t out_size) {
    /* Idempotent: not loaded is success. This is the "turn Turbo Boost
     * back on" path - it must work even if the kext file on disk was
     * moved, replaced with the app, deleted or no longer validates, so
     * it deliberately does NOT check the file on disk and unloads by
     * bundle identifier instead of by path. */
    if (!kext_is_loaded()) {
        snprintf(out, out_size, "OK");
        return 0;
    }

    char buf[MAX_OUTPUT] = {0};
    for (int attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
        memset(buf, 0, sizeof(buf));
        char *by_id_argv[] = {"/sbin/kextunload", "-b", KEXT_IDENTIFIER, NULL};
        int status = run_command(by_id_argv, buf, sizeof(buf));
        if (!kext_is_loaded()) {
            snprintf(out, out_size, "OK");
            log_line("kext unloaded");
            return 0;
        }
        if (status != 0 && attempt == 0) {
            /* Fall back to unload-by-path for very old OS behaviour. */
            memset(buf, 0, sizeof(buf));
            char *by_path_argv[] = {"/sbin/kextunload",
                                    (char *)g_kext_path, NULL};
            run_command(by_path_argv, buf, sizeof(buf));
            if (!kext_is_loaded()) {
                snprintf(out, out_size, "OK");
                log_line("kext unloaded");
                return 0;
            }
        }
        if (attempt + 1 < MAX_ATTEMPTS) usleep(RETRY_DELAY_US);
    }
    single_line(buf);
    snprintf(out, out_size, "ERR\t4\tkextunload failed: %s", buf);
    log_line("UNLOAD kextunload failed: %s", buf);
    return -1;
}

static int parse_frequency(const char *text, double *ghz) {
    const char *p = strstr(text, "System Average");
    if (!p) return 0;

    /*
     * powermetrics prints, for example:
     *   System Average frequency as fraction of nominal: 99.43% (2585.21 Mhz)
     * The value inside the parentheses is what we want.
     */
    const char *open = strchr(p, '(');
    if (open) {
        const char *number = open + 1;
        while (*number == ' ') number++;

        char *end = NULL;
        double value = strtod(number, &end);
        if (end != number && value > 0) {
            const char *unit = end;
            while (*unit == ' ') unit++;
            if (strncasecmp(unit, "ghz", 3) == 0) {
                *ghz = value;
            } else {
                *ghz = value / 1000.0;   /* Mhz -> GHz */
            }
            return 1;
        }
    }

    /* Fallback: the first "<number> Mhz/Ghz" after "System Average". */
    const char *mhz = strcasestr(p, "mhz");
    const char *ghz_hit = strcasestr(p, "ghz");
    const char *hit = NULL;
    double divisor = 1000.0;

    if (mhz && (!ghz_hit || mhz < ghz_hit)) {
        hit = mhz;
    } else if (ghz_hit) {
        hit = ghz_hit;
        divisor = 1.0;
    }

    if (hit) {
        const char *q = hit;
        while (q > p && (isdigit((unsigned char)q[-1]) || q[-1] == '.')) q--;

        char number[32];
        size_t n = (size_t)(hit - q);
        if (n > 0 && n < sizeof(number)) {
            memcpy(number, q, n);
            number[n] = '\0';
            double value = atof(number);
            if (value > 0) {
                *ghz = value / divisor;
                return 1;
            }
        }
    }
    return 0;
}

static int do_freq(char *out, size_t out_size) {
    char buf[MAX_OUTPUT] = {0};
    char *argv[] = {"/usr/bin/powermetrics", "-n", "1", "-i", "10", NULL};
    int status = run_command(argv, buf, sizeof(buf));
    if (status != 0) {
        single_line(buf);
        snprintf(out, out_size, "ERR\t5\tpowermetrics failed: %s", buf);
        return -1;
    }

    double ghz = 0;
    if (!parse_frequency(buf, &ghz)) {
        snprintf(out, out_size, "ERR\t6\tfrequency not found");
        return -1;
    }
    snprintf(out, out_size, "OK\t%.2f", ghz);
    return 0;
}

/* --------------------------------------------------------------- protocol */

static void write_all(int fd, const char *text) {
    size_t len = strlen(text);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, text + sent, len - sent);
        if (n <= 0) {
            if (errno == EINTR) continue;
            return;
        }
        sent += (size_t)n;
    }
}

static void handle_client(int fd) {
    uid_t uid = (uid_t)-1;
    gid_t gid = (gid_t)-1;
    if (getpeereid(fd, &uid, &gid) != 0) {
        close(fd);
        return;
    }

    struct timeval recv_timeout = {5, 0};
    struct timeval send_timeout = {30, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recv_timeout, sizeof(recv_timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send_timeout, sizeof(send_timeout));

    char request[MAX_REQUEST + 1] = {0};
    size_t used = 0;
    while (used < MAX_REQUEST) {
        ssize_t n = read(fd, request + used, MAX_REQUEST - used);
        if (n <= 0) break;
        used += (size_t)n;
        request[used] = '\0';
        char *newline = strchr(request, '\n');
        if (newline) {
            *newline = '\0';
            break;
        }
    }

    char response[8192] = {0};

    if (!uid_is_allowed(uid)) {
        log_line("rejected request from uid %d", (int)uid);
        snprintf(response, sizeof(response), "ERR\t1\tpermission denied");
    } else if (strcmp(request, "PING") == 0) {
        snprintf(response, sizeof(response), "OK\t%s\t%s", HELPER_VERSION, g_kext_path);
    } else if (strcmp(request, "LOAD") == 0) {
        if (!kext_is_valid(g_kext_path)) {
            snprintf(response, sizeof(response), "ERR\t2\tkext not found or not valid");
        } else {
            do_load(response, sizeof(response));
        }
    } else if (strcmp(request, "UNLOAD") == 0) {
        /* No on-disk validation here on purpose: re-enabling Turbo Boost
         * (the common "it won't turn back on" failure) must work even if
         * the kext file was moved/deleted/replaced with the app. */
        do_unload(response, sizeof(response));
    } else if (strcmp(request, "FREQ") == 0) {
        do_freq(response, sizeof(response));
    } else {
        snprintf(response, sizeof(response), "ERR\t7\tunknown command");
    }

    write_all(fd, response);
    write_all(fd, "\n");
    shutdown(fd, SHUT_WR);
    close(fd);
}

/* ------------------------------------------------------------------- main */

static void on_signal(int sig) {
    if (g_listen_fd >= 0) close(g_listen_fd);
    if (g_socket_path) unlink(g_socket_path);
    _exit(sig == SIGTERM ? 0 : 1);
}

static int start_listening(const char *path) {
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);

    g_listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (g_listen_fd < 0) {
        log_line("socket: %s", strerror(errno));
        return -1;
    }

    unlink(path);

    mode_t previous_umask = umask(0);
    if (bind(g_listen_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        umask(previous_umask);
        log_line("bind %s: %s", path, strerror(errno));
        return -1;
    }
    umask(previous_umask);

    /* The socket is world-connectable, every peer is checked in handle_client. */
    chmod(path, 0666);

    if (listen(g_listen_fd, 8) != 0) {
        log_line("listen: %s", strerror(errno));
        return -1;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <kext-path> <socket-path>\n", argv[0]);
        return 2;
    }

    g_kext_path = argv[1];
    g_socket_path = argv[2];

    openlog("tbswitcher-helper", LOG_PID, LOG_DAEMON);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);
    /* Reap forked per-client children automatically. */
    signal(SIGCHLD, SIG_IGN);

    log_line("starting, kext=%s socket=%s", g_kext_path, g_socket_path);
    if (!kext_is_valid(g_kext_path)) {
        log_line("warning: kext is not valid at startup: %s", g_kext_path);
    }

    if (start_listening(g_socket_path) != 0) return 1;

    for (;;) {
        int client = accept(g_listen_fd, NULL, NULL);
        if (client < 0) {
            if (errno == EINTR) continue;
            log_line("accept: %s", strerror(errno));
            if (errno == EBADF || errno == EINVAL) break;
            continue;
        }
        /* Fork per client. FREQ runs powermetrics for ~1s (several
         * seconds under load); handling clients serially let one slow
         * FREQ make PING time out in the app, which then spuriously
         * tried to reinstall this daemon (password prompt) mid-toggle
         * and silently gave up - Turbo Boost stayed off. */
        pid_t pid = fork();
        if (pid == 0) {
            close(g_listen_fd);
            signal(SIGTERM, SIG_IGN);
            signal(SIGINT, SIG_IGN);
            signal(SIGCHLD, SIG_DFL);
            handle_client(client);
            _exit(0);
        }
        if (pid > 0) {
            close(client);
        } else {
            /* fork failed: handle inline rather than dropping it. */
            log_line("fork: %s", strerror(errno));
            handle_client(client);
        }
    }

    unlink(g_socket_path);
    return 0;
}
