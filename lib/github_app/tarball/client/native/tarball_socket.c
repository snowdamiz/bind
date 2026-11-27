#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

enum { REQUEST_LIMIT = 4608, REPLY_LIMIT = 512 };

// Mesh ABI 1 places the byte count before the Bytes payload.
typedef struct {
    uint64_t len;
    uint8_t data[];
} MeshBytes;

typedef struct {
    uint8_t tag;
    void *value;
} MeshResult;

extern void *mesh_string_new(const uint8_t *data, uint64_t len);

static MeshResult failure(const char *code) {
    return (MeshResult){1, mesh_string_new((const uint8_t *)code, strlen(code))};
}

static int64_t monotonic_ms(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return -1;
    }
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static int64_t phase_deadline(int64_t start, int64_t budget, int64_t total_deadline) {
    const int64_t deadline = start + budget;
    return deadline < total_deadline ? deadline : total_deadline;
}

static const char *wait_until(int fd, short events, int64_t deadline) {
    struct pollfd socket = {.fd = fd, .events = events};
    for (;;) {
        const int64_t now = monotonic_ms();
        if (now < 0) {
            return "io";
        }
        if (now >= deadline) {
            return "timeout";
        }
        const int ready = poll(&socket, 1, (int)(deadline - now));
        if (ready > 0) {
            const int64_t woke = monotonic_ms();
            if (woke < 0) {
                return "io";
            }
            return woke < deadline ? NULL : "timeout";
        }
        if (ready < 0 && errno != EINTR) {
            return "io";
        }
    }
}

static int open_socket(void) {
#if defined(SOCK_CLOEXEC) && defined(SOCK_NONBLOCK)
    const int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
#else
    const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd >= 0 && (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, O_NONBLOCK) < 0)) {
        close(fd);
        return -1;
    }
#endif
#ifdef SO_NOSIGPIPE
    const int on = 1;
    if (fd >= 0 && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)) < 0) {
        close(fd);
        return -1;
    }
#endif
    return fd;
}

static const char *connect_until(int fd, const struct sockaddr_un *address, socklen_t size,
                                 int64_t deadline) {
    if (connect(fd, (const struct sockaddr *)address, size) == 0) {
        return NULL;
    }
    if (errno != EINPROGRESS && errno != EINTR) {
        return "io";
    }
    const char *error = wait_until(fd, POLLOUT, deadline);
    if (error != NULL) {
        return error;
    }
    int pending = 0;
    socklen_t length = sizeof(pending);
    return getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length) == 0 && pending == 0
        ? NULL : "io";
}

static const char *write_request(int fd, const MeshBytes *request, int64_t deadline) {
#ifdef MSG_NOSIGNAL
    const int flags = MSG_NOSIGNAL;
#else
    const int flags = 0;
#endif
    size_t written = 0;
    while (written < request->len) {
        const char *error = wait_until(fd, POLLOUT, deadline);
        if (error != NULL) {
            return error;
        }
        const ssize_t count = send(fd, request->data + written, request->len - written, flags);
        if (count > 0) {
            written += (size_t)count;
        } else if (count == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
            return "io";
        }
    }
    const int64_t now = monotonic_ms();
    if (now < 0) {
        return "io";
    }
    if (now >= deadline) {
        return "timeout";
    }
    return shutdown(fd, SHUT_WR) == 0 ? NULL : "io";
}

static MeshResult read_reply(int fd, int64_t deadline) {
    uint8_t reply[REPLY_LIMIT + 1];
    size_t used = 0;
    for (;;) {
        const char *error = wait_until(fd, POLLIN, deadline);
        if (error != NULL) {
            return failure(error);
        }
        const ssize_t count = recv(fd, reply + used, sizeof(reply) - used, 0);
        if (count == 0) {
            break;
        }
        if (count > 0) {
            used += (size_t)count;
            if (used > REPLY_LIMIT) {
                return failure("receipt");
            }
        } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            return failure("io");
        }
    }
    if (used == 0 || reply[used - 1] != '\n' || memchr(reply, '\n', used - 1) != NULL) {
        return failure("receipt");
    }
    for (size_t i = 0; i + 1 < used; i++) {
        if (reply[i] == 0 || reply[i] > 0x7f) {
            return failure("receipt");
        }
    }
    return (MeshResult){0, mesh_string_new(reply, used - 1)};
}

MeshResult bind_tarball_socket_exchange(const MeshBytes *path, const MeshBytes *request,
                                        int64_t connect_ms, int64_t write_ms,
                                        int64_t read_ms, int64_t total_ms) {
    struct sockaddr_un address = {0};
    if (path->len == 0 || path->len >= sizeof(address.sun_path) || path->data[0] != '/'
        || memchr(path->data, 0, path->len) != NULL
        || connect_ms <= 0 || connect_ms > 5000 || write_ms <= 0 || write_ms > 4000
        || read_ms <= 0 || read_ms > 155000 || total_ms <= 0 || total_ms > 160000) {
        return failure("config");
    }
    if (request->len == 0 || request->len > REQUEST_LIMIT) {
        return failure("request");
    }
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path->data, path->len);
    const socklen_t size = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + path->len + 1);
#ifdef __APPLE__
    address.sun_len = size;
#endif

    const int64_t start = monotonic_ms();
    if (start < 0) {
        return failure("io");
    }
    const int fd = open_socket();
    if (fd < 0) {
        return failure("io");
    }
    const int64_t total_deadline = start + total_ms;
    const int64_t connect_deadline = phase_deadline(start, connect_ms, total_deadline);
    const char *error = connect_until(fd, &address, size, connect_deadline);
    const int64_t write_start = monotonic_ms();
    if (error == NULL) {
        if (write_start < 0) {
            error = "io";
        } else if (write_start >= connect_deadline) {
            error = "timeout";
        } else {
            error = write_request(fd, request, phase_deadline(write_start, write_ms, total_deadline));
        }
    }
    const int64_t read_start = monotonic_ms();
    if (error == NULL && read_start < 0) {
        error = "io";
    }
    const MeshResult result = error != NULL ? failure(error)
        : read_reply(fd, phase_deadline(read_start, read_ms, total_deadline));
    close(fd);
    return result;
}
