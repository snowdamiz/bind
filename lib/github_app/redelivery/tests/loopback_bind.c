#include <netinet/in.h>
#include <stdio.h>
#include <sys/socket.h>

/* Mesh HTTP.serve binds :: on the pinned runtime. Restrict that fixture
 * socket to an IPv4-mapped loopback address before the OS sees the bind. */
#ifdef __APPLE__
static int real_bind(int fd, const struct sockaddr *addr, socklen_t size) {
    return bind(fd, addr, size);
}

static int loopback_bind(int fd, const struct sockaddr *addr, socklen_t size);
__attribute__((used, section("__DATA,__interpose")))
static const struct {
    typeof(&bind) replacement;
    typeof(&bind) original;
} bind_interpose = {loopback_bind, bind};
#else
#include <dlfcn.h>

static int real_bind(int fd, const struct sockaddr *addr, socklen_t size) {
    int (*original)(int, const struct sockaddr *, socklen_t) = dlsym(RTLD_NEXT, "bind");
    return original(fd, addr, size);
}
#define loopback_bind bind
#endif

#ifdef __APPLE__
static
#endif
int loopback_bind(int fd, const struct sockaddr *addr, socklen_t size) {
    if (addr->sa_family == AF_INET6 && size >= sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 local = *(const struct sockaddr_in6 *)addr;
        if (IN6_IS_ADDR_UNSPECIFIED(&local.sin6_addr)) {
            local.sin6_addr = (struct in6_addr){
                .s6_addr = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 127, 0, 0, 1}
            };
            int result = real_bind(fd, (const struct sockaddr *)&local, size);
            if (result == 0) {
                fputs("fixture bound IPv4 loopback\n", stderr);
            }
            return result;
        }
    }
    return real_bind(fd, addr, size);
}
