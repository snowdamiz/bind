#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define FACTS_LIMIT (4 * 1024 * 1024 + 1)
#define SOURCE_LIMIT (512 * 1024)
#define PARSE_NS INT64_C(2000000000)

typedef struct { uint64_t size; unsigned char data[]; } MeshBuffer;
typedef struct { uint8_t tag; void *value; } MeshResult;
extern void *mesh_string_new(const unsigned char *, uint64_t);
extern void *mesh_bytes_copy_from(const unsigned char *, uint64_t);

static MeshResult failure(const char *code) {
    return (MeshResult){1, mesh_string_new((const unsigned char *)code, strlen(code))};
}

static int64_t now_ns(void) {
    struct timespec time;
    if (clock_gettime(CLOCK_MONOTONIC, &time) != 0) return -1;
    return time.tv_sec * INT64_C(1000000000) + time.tv_nsec;
}

static int spawn_parser(pid_t *child, char *path, char *language, int input, int output) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    int error = posix_spawn_file_actions_init(&actions);
    if (error) return error;
    error = posix_spawnattr_init(&attrs);
    if (error) {
        posix_spawn_file_actions_destroy(&actions);
        return error;
    }

    sigset_t empty, defaults;
    sigemptyset(&empty);
    sigfillset(&defaults);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#ifdef __APPLE__
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    error = posix_spawnattr_setflags(&attrs, flags);
    if (!error) error = posix_spawnattr_setsigmask(&attrs, &empty);
    if (!error) error = posix_spawnattr_setsigdefault(&attrs, &defaults);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO);
    if (!error) error = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
#ifdef __linux__
    if (!error) error = posix_spawn_file_actions_addclosefrom_np(&actions, 3);
#endif
    char *const argv[] = {path, language, NULL};
    char *const env[] = {NULL};
    if (!error) error = posix_spawn(child, path, &actions, &attrs, argv, env);
    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    return error;
}

static const char *wait_for_parser(pid_t child, int64_t start) {
    const struct timespec pause = {.tv_nsec = 1000000};
    const char *failure_code = "PARSER_IO";
    for (;;) {
        int64_t now = now_ns();
        if (now < 0) break;
        if (now - start >= PARSE_NS) {
            failure_code = "PARSER_TIMEOUT";
            break;
        }
        int status;
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child) {
            if (WIFSIGNALED(status) && WTERMSIG(status) == SIGALRM) return "PARSER_TIMEOUT";
            if (WIFEXITED(status) && WEXITSTATUS(status) == 124) return "PARSER_TIMEOUT";
            if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return NULL;
            return "PARSER_CRASH";
        }
        if (result < 0 && errno != EINTR) return "PARSER_IO";
        nanosleep(&pause, NULL);
    }
    kill(child, SIGKILL);
    while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    return failure_code;
}

static MeshResult run_parser(char *path, char *language, const MeshBuffer *source, FILE *input, FILE *output) {
    if (fwrite(source->data, 1, source->size, input) != source->size ||
        fflush(input) != 0 || fseek(input, 0, SEEK_SET) != 0) return failure("PARSER_IO");

    int64_t start = now_ns();
    if (start < 0) return failure("PARSER_IO");
    pid_t child;
    if (spawn_parser(&child, path, language, fileno(input), fileno(output)) != 0) {
        return failure("PARSER_LAUNCH");
    }
    const char *error = wait_for_parser(child, start);
    if (error) return failure(error);

    unsigned char *buffer = malloc(FACTS_LIMIT);
    if (!buffer) return failure("PARSER_IO");
    MeshResult result;
    if (fseek(output, 0, SEEK_SET) == 0) {
        size_t size = fread(buffer, 1, FACTS_LIMIT, output);
        if (size && buffer[size - 1] == '\n' && fgetc(output) == EOF && !ferror(output)) {
            result = (MeshResult){0, mesh_bytes_copy_from(buffer, size - 1)};
            free(buffer);
            return result;
        }
    }
    free(buffer);
    return failure("PARSER_PROTOCOL");
}

MeshResult bind_index_launch_parser(const MeshBuffer *path, const MeshBuffer *language, const MeshBuffer *source) {
    char executable[4096], tag[6];
    if (!path || !language || !source || !path->size || path->data[0] != '/' ||
        path->size >= sizeof(executable) || memchr(path->data, 0, path->size) ||
        !language->size || language->size >= sizeof(tag) || source->size > SOURCE_LIMIT) {
        return failure("PARSER_INPUT");
    }
    memcpy(executable, path->data, path->size);
    executable[path->size] = 0;
    memcpy(tag, language->data, language->size);
    tag[language->size] = 0;

    FILE *input = tmpfile();
    if (!input) return failure("PARSER_IO");
    FILE *output = tmpfile();
    MeshResult result = output ? run_parser(executable, tag, source, input, output) : failure("PARSER_IO");
    if (output) fclose(output);
    fclose(input);
    return result;
}

int64_t bind_index_parser_limits(void) {
    const struct rlimit core = {0, 0};
    const struct rlimit output = {FACTS_LIMIT, FACTS_LIMIT};
    alarm(2);
    if (setrlimit(RLIMIT_CORE, &core) != 0 || setrlimit(RLIMIT_FSIZE, &output) != 0) return 1;
    return 0;
}

MeshResult bind_index_read_source(void) {
    unsigned char *buffer = malloc(SOURCE_LIMIT);
    if (!buffer) return failure("PARSER_IO");
    size_t size = fread(buffer, 1, SOURCE_LIMIT, stdin);
    MeshResult result = fgetc(stdin) != EOF || ferror(stdin)
        ? failure("PARSER_INPUT")
        : (MeshResult){0, mesh_bytes_copy_from(buffer, size)};
    free(buffer);
    return result;
}
