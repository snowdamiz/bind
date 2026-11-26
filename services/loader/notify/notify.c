#define _GNU_SOURCE
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

int64_t bind_loader_lease_clock(void) {
    struct timespec now;
#ifdef __linux__
    const clockid_t clock = CLOCK_BOOTTIME;
#else
    const clockid_t clock = CLOCK_MONOTONIC_RAW;
#endif
    if (clock_gettime(clock, &now) != 0) {
        return -1;
    }
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

static unsigned long long positive_env(const char *name) {
    const char *value = getenv(name);
    if (value == NULL || value[0] == '\0' || value[strspn(value, "0123456789")] != '\0') {
        return 0;
    }
    errno = 0;
    const unsigned long long parsed = strtoull(value, NULL, 10);
    return errno == 0 ? parsed : 0;
}

static int watchdog_enabled(void) {
    const char *pid = getenv("WATCHDOG_PID");
    return positive_env("WATCHDOG_USEC") > 0 &&
           (pid == NULL || positive_env("WATCHDOG_PID") == (unsigned long long)getpid());
}

// Send from the loader itself so systemd's default NotifyAccess=main accepts it.
// The lease budget comes from PostgreSQL. Start charging it before the SQL round trip.
int64_t bind_loader_notify(int64_t started_ns, int64_t remaining_ns, int64_t ready_sent) {
    const char *path = getenv("NOTIFY_SOCKET");
    const int watchdog = watchdog_enabled();
    if (path == NULL || (ready_sent && !watchdog) || started_ns < 0 || remaining_ns <= 0) {
        return ready_sent;
    }

    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    const size_t length = strlen(path);
    if (length == 0 || length > sizeof(address.sun_path)) {
        return -1;
    }
    socklen_t size = offsetof(struct sockaddr_un, sun_path) + length;
    if (path[0] == '/' && length < sizeof(address.sun_path)) {
        memcpy(address.sun_path, path, length + 1);
        size++;
#ifdef __linux__
    } else if (path[0] == '@' && length > 1) {
        memcpy(address.sun_path + 1, path + 1, length - 1);
#endif
    } else {
        return -1;
    }
#ifdef __APPLE__
    address.sun_len = size;
#endif

    const char *message = ready_sent ? "WATCHDOG=1" : (watchdog ? "READY=1\nWATCHDOG=1" : "READY=1");
    const size_t message_length = strlen(message);
#ifdef SOCK_CLOEXEC
    const int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
#else
    const int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
#endif
    if (fd < 0) {
        return -1;
    }

    int64_t result = ready_sent;
    const int64_t now = bind_loader_lease_clock();
    if (now >= started_ns && now - started_ns < remaining_ns) {
        const ssize_t sent = sendto(fd, message, message_length, MSG_DONTWAIT,
                                    (const struct sockaddr *)&address, size);
        result = sent == (ssize_t)message_length ? 1 : -1;
    }
    close(fd);
    return result;
}
