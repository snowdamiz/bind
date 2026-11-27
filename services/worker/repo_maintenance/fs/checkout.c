#define _GNU_SOURCE
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
    uint64_t len;
    char data[];
} MeshBytes;

enum { SHA_LEN = 40, INVOCATION_LEN = 32, MAX_CHECKOUT_PATH = 4096 };
enum { MAX_CLEANUP_PATH = MAX_CHECKOUT_PATH + NAME_MAX + 1, MAX_TREE_DEPTH = MAX_CHECKOUT_PATH / 2 + 1 };
enum { CLEANUP_FAILED = -1, CLEANUP_BUSY = -2, EVICT_INVALID_ID = -3 };
enum { TARBALL_PUBLISHED, TARBALL_AVAILABLE, TARBALL_RESTAGE, TARBALL_INVALID_RECEIPT = -3 };
static const char retired_prefix[] = ".expired-";
static const char attempts_name[] = ".tarball-attempts";
static const char staged_prefix[] = "bind-checkout-";
static const char discarded_prefix[] = ".discarded-";
static const int dir_flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;

static bool copy_path(const MeshBytes *bytes, char *path, size_t capacity)
{
    if (bytes->len == 0 || bytes->len >= capacity || memchr(bytes->data, 0, bytes->len))
        return false;
    memcpy(path, bytes->data, bytes->len);
    path[bytes->len] = 0;
    return true;
}

static bool trusted_owner(const struct stat *info)
{
    return info->st_uid == 0 || info->st_uid == geteuid();
}

static bool owned(const struct stat *info)
{
    return info->st_uid == geteuid() && !(info->st_mode & (S_IWGRP | S_IWOTH));
}

static int open_root(const MeshBytes *input, struct stat *info)
{
    char path[PATH_MAX];
    if (!copy_path(input, path, sizeof(path)) || path[0] != '/' || path[1] == 0)
        return -1;

    int fd = open("/", dir_flags);
    char *part = path + 1;
    while (fd >= 0) {
        char *slash = strchr(part, '/');
        if (slash)
            *slash = 0;
        struct stat parent;
        int child = -1;
        if (*part && strcmp(part, ".") && strcmp(part, "..") &&
            fstat(fd, &parent) == 0 && trusted_owner(&parent) &&
            (!(parent.st_mode & (S_IWGRP | S_IWOTH)) || (parent.st_mode & S_ISVTX)))
            child = openat(fd, part, dir_flags);
        close(fd);
        fd = child;
        if (fd >= 0 && (fstat(fd, info) < 0 || !trusted_owner(info))) {
            close(fd);
            return -1;
        }
        if (!slash)
            break;
        part = slash + 1;
    }
    if (fd >= 0 && !owned(info)) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool repo_name(const char *name)
{
    size_t len = strspn(name, "0123456789");
    return len > 0 && name[0] != '0' && name[len] == 0 &&
        (len < 19 || (len == 19 && strcmp(name, "9223372036854775807") <= 0));
}

static bool hex_name(const char *name, size_t length)
{
    return strspn(name, "0123456789abcdef") == length && name[length] == 0;
}

static bool sha_name(const char *name)
{
    return hex_name(name, SHA_LEN);
}

static int open_owned(int parent, const char *name, dev_t device, struct stat *info)
{
    int fd = openat(parent, name, dir_flags);
    if (fd < 0)
        return (errno == ENOENT || errno == ENOTDIR || errno == ELOOP) ? -2 : -1;
    if (fstat(fd, info) < 0) {
        close(fd);
        return -1;
    }
    if (info->st_dev != device || !owned(info)) {
        close(fd);
        return -2;
    }
    return fd;
}

static bool positioned_at(int parent, const char *name, const struct stat *opened)
{
    struct stat current;
    return fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
        current.st_dev == opened->st_dev && current.st_ino == opened->st_ino;
}

static bool absent_at(int parent, const char *name)
{
    struct stat info;
    return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT;
}

static int lock_exclusive(int fd)
{
    if (flock(fd, LOCK_EX | LOCK_NB) == 0)
        return 0;
    return errno == EWOULDBLOCK ? CLEANUP_BUSY : CLEANUP_FAILED;
}

int64_t bind_checkout_lease(const MeshBytes *root, const MeshBytes *repository,
                           const MeshBytes *commit)
{
    char repo[20], sha[SHA_LEN + 1];
    if (!copy_path(repository, repo, sizeof(repo)) || !repo_name(repo) ||
        !copy_path(commit, sha, sizeof(sha)) || !sha_name(sha))
        return -1;
    struct stat root_info, repo_info, checkout_info;
    int root_fd = open_root(root, &root_info);
    if (root_fd < 0)
        return -1;
    int repo_fd = open_owned(root_fd, repo, root_info.st_dev, &repo_info);
    int checkout = repo_fd;
    if (repo_fd >= 0) {
        checkout = open_owned(repo_fd, sha, root_info.st_dev, &checkout_info);
        if (checkout >= 0) {
            if (flock(checkout, LOCK_SH | LOCK_NB) < 0) {
                int result = errno == EWOULDBLOCK ? -2 : -1;
                close(checkout);
                checkout = result;
            } else if (!positioned_at(root_fd, repo, &repo_info) ||
                       !positioned_at(repo_fd, sha, &checkout_info)) {
                close(checkout);
                checkout = -2;
            }
        }
        close(repo_fd);
    }
    close(root_fd);
    return checkout;
}

int64_t bind_checkout_release(int64_t fd)
{
    return close((int)fd);
}

static DIR *directory_stream(int fd)
{
    int scan = openat(fd, ".", dir_flags);
    if (scan < 0)
        return NULL;
    DIR *stream = fdopendir(scan);
    if (!stream)
        close(scan);
    return stream;
}

struct ancestor {
    ino_t inode;
    size_t name_offset;
};

static int empty_tree(int checkout, struct stat info)
{
    // Keep only the current directory open. A stored parent inode fences ".."
    // on ascent. A stage can add one directory above the extracted checkout.
    struct ancestor parents[MAX_TREE_DEPTH];
    char names[MAX_CLEANUP_PATH];
    size_t depth = 0, used = 0;
    int fd = openat(checkout, ".", dir_flags);
    DIR *stream = NULL;
    int result = -1;
    if (fd < 0)
        return -1;

    while (true) {
        if (!stream) {
            stream = directory_stream(fd);
            if (!stream)
                break;
        }
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) {
            if (errno)
                break;
            if (depth == 0) {
                result = 0;
                break;
            }
            struct ancestor expected = parents[--depth];
            used = expected.name_offset;
            struct stat parent_info;
            int parent = openat(fd, "..", dir_flags);
            if (parent < 0)
                break;
            if (fstat(parent, &parent_info) < 0 || parent_info.st_dev != info.st_dev ||
                parent_info.st_ino != expected.inode ||
                !positioned_at(parent, names + used, &info) ||
                unlinkat(parent, names + used, AT_REMOVEDIR) < 0) {
                close(parent);
                break;
            }
            closedir(stream);
            stream = NULL;
            close(fd);
            fd = parent;
            info = parent_info;
            continue;
        }

        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, ".."))
            continue;
        struct stat child;
        int child_fd = open_owned(fd, name, info.st_dev, &child);
        if (child_fd == -2) {
            // unlinkat without AT_REMOVEDIR removes the link itself.
            if (unlinkat(fd, name, 0) < 0 && errno != ENOENT)
                break;
            continue;
        }
        if (child_fd < 0)
            break;
        size_t bytes = strlen(name) + 1;
        if (depth == MAX_TREE_DEPTH || bytes > sizeof(names) - used) {
            close(child_fd);
            break;
        }
        parents[depth++] = (struct ancestor){info.st_ino, used};
        memcpy(names + used, name, bytes);
        used += bytes;
        closedir(stream);
        stream = NULL;
        close(fd);
        fd = child_fd;
        info = child;
    }
    if (stream)
        closedir(stream);
    close(fd);
    return result;
}

static bool named_entry(int parent, const char *name, const struct stat *info);

static int clean_directory(int parent, const char *name, dev_t device,
                           const int64_t *cutoff, size_t hex_len)
{
    bool evict = cutoff == NULL;
    bool retired = !strncmp(name, retired_prefix, sizeof(retired_prefix) - 1);
    const char *key = retired ? name + sizeof(retired_prefix) - 1 : name;
    if (!hex_name(key, hex_len)) {
        // A noncanonical hex name can alias a valid SHA on a case-insensitive volume.
        if (evict && strspn(key, "0123456789abcdefABCDEF") == hex_len && key[hex_len] == 0)
            return CLEANUP_FAILED;
        return 0;
    }

    struct stat info;
    int checkout = open_owned(parent, name, device, &info);
    if (checkout < 0)
        return checkout == -2 && (!evict || absent_at(parent, name)) ? 0 : CLEANUP_FAILED;
    if (hex_len == INVOCATION_LEN && (info.st_mode & 07777) != 0700) {
        close(checkout);
        return CLEANUP_FAILED;
    }
    int result = lock_exclusive(checkout);
    if (result < 0) {
        if (result == CLEANUP_BUSY && !evict)
            result = 0;
        goto done;
    }
    if (!positioned_at(parent, name, &info)) {
        if (evict)
            result = CLEANUP_BUSY;
        goto done;
    }
    if (cutoff && !retired) {
        if (fstat(checkout, &info) < 0) {
            result = CLEANUP_FAILED;
            goto done;
        }
#ifdef __APPLE__
        struct timespec modified = info.st_mtimespec;
#else
        struct timespec modified = info.st_mtim;
#endif
        if (modified.tv_sec > *cutoff / 1000 ||
            (modified.tv_sec == *cutoff / 1000 && modified.tv_nsec >= (*cutoff % 1000) * 1000000))
            goto done;
    }

    char tombstone[sizeof(retired_prefix) + SHA_LEN];
    if (!retired) {
        snprintf(tombstone, sizeof(tombstone), "%s%s", retired_prefix, key);
        // Retire the directory before unlinking any children, so a crash never
        // turns a partially erased checkout into a cache hit.
        struct stat prior_info;
        if (hex_len == INVOCATION_LEN &&
            fstatat(parent, tombstone, &prior_info, AT_SYMLINK_NOFOLLOW) == 0 &&
            !named_entry(parent, tombstone, &prior_info)) {
            result = CLEANUP_FAILED;
            goto done;
        }
        int prior = clean_directory(parent, tombstone, device, cutoff, hex_len);
        if (prior < 0) {
            result = prior;
            goto done;
        }
        if (!absent_at(parent, tombstone) || !positioned_at(parent, name, &info) ||
            renameat(parent, name, parent, tombstone) < 0) {
            result = CLEANUP_FAILED;
            goto done;
        }
        name = tombstone;
    }
    result = positioned_at(parent, name, &info) && empty_tree(checkout, info) == 0 &&
             positioned_at(parent, name, &info) && unlinkat(parent, name, AT_REMOVEDIR) == 0
             ? 1 : CLEANUP_FAILED;
done:
    close(checkout);
    return result;
}

static int64_t clean_directory_set(int parent, dev_t device, const int64_t *cutoff, size_t hex_len)
{
    DIR *stream = directory_stream(parent);
    if (!stream)
        return CLEANUP_FAILED;
    int64_t removed = 0;
    bool failed = false;
    bool busy = false;
    while (true) {
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) {
            failed = failed || errno != 0;
            break;
        }
        int result = clean_directory(parent, entry->d_name, device, cutoff, hex_len);
        if (result == CLEANUP_BUSY)
            busy = true;
        else if (result < 0)
            failed = true;
        else
            removed += result;
    }
    closedir(stream);
    if (busy)
        return CLEANUP_BUSY;
    return failed ? CLEANUP_FAILED : removed;
}

static int lock_root(const MeshBytes *root, struct stat *info)
{
    int fd = open_root(root, info);
    if (fd < 0)
        return CLEANUP_FAILED;
    int result = lock_exclusive(fd);
    if (result < 0) {
        close(fd);
        return result;
    }
    return fd;
}

static bool private_dir(const struct stat *info)
{
    return owned(info) && (info->st_mode & 07777) == 0700;
}

static bool named_entry(int parent, const char *name, const struct stat *info)
{
    // A successful open can also resolve a differently cased name on macOS.
    DIR *stream = directory_stream(parent);
    if (!stream)
        return false;
    bool exact = false;
    for (struct dirent *entry; (entry = readdir(stream));) {
        if (!strcmp(entry->d_name, name)) {
            exact = positioned_at(parent, name, info);
            break;
        }
    }
    closedir(stream);
    return exact;
}

static int open_private_stage(int parent, const char *name, dev_t device, struct stat *info)
{
    int fd = open_owned(parent, name, device, info);
    if (fd < 0)
        return fd;
    if (!private_dir(info) || !named_entry(parent, name, info)) {
        close(fd);
        return -1;
    }
    return fd;
}

enum staged_state { STAGED_UNSAFE, STAGED_EMPTY, STAGED_READY, STAGED_DISCARDED };

static enum staged_state inspect_attempt(int attempt, const char *name, const char *discard)
{
    DIR *stream = directory_stream(attempt);
    if (!stream)
        return STAGED_UNSAFE;
    enum staged_state state = STAGED_EMPTY;
    while (true) {
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) {
            if (errno)
                state = STAGED_UNSAFE;
            break;
        }
        const char *child = entry->d_name;
        if (!strcmp(child, ".") || !strcmp(child, ".."))
            continue;
        if (state != STAGED_EMPTY || (strcmp(child, name) && strcmp(child, discard))) {
            state = STAGED_UNSAFE;
            break;
        }
        state = strcmp(child, name) ? STAGED_DISCARDED : STAGED_READY;
    }
    closedir(stream);
    return state;
}

static bool verify_archive_tree(DIR *stream, dev_t device, size_t budget)
{
    if (!stream)
        return false;
    int parent = dirfd(stream);
    bool valid = false;
    while (true) {
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) {
            valid = errno == 0;
            break;
        }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, ".."))
            continue;
        size_t bytes = strlen(name) + 1;
        struct stat info;
        if (bytes > budget || fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) < 0 ||
            info.st_dev != device || !owned(&info))
            break;
        if (S_ISDIR(info.st_mode)) {
            int child = openat(parent, name, dir_flags);
            if (child < 0)
                break;
            struct stat opened;
            DIR *subtree = NULL;
            if (fstat(child, &opened) == 0 && opened.st_ino == info.st_ino &&
                opened.st_dev == device && private_dir(&opened))
                subtree = fdopendir(child);
            if (!subtree) {
                close(child);
                break;
            }
            if (!verify_archive_tree(subtree, device, budget - bytes))
                break;
        } else if (!S_ISREG(info.st_mode) || info.st_nlink != 1 || (info.st_mode & 07777) != 0600) {
            break;
        }
    }
    closedir(stream);
    return valid;
}

static int move_exclusive(int source, const char *name, int target, const char *position)
{
#ifdef __APPLE__
    return renameatx_np(source, name, target, position, RENAME_EXCL);
#elif defined(__linux__)
    return renameat2(source, name, target, position, RENAME_NOREPLACE);
#else
    errno = ENOTSUP;
    return -1;
#endif
}

int64_t bind_checkout_admit_tarball(const MeshBytes *root, const MeshBytes *repository,
                                   const MeshBytes *commit, const MeshBytes *invocation,
                                   const MeshBytes *checkout_name)
{
    char repo_name_buf[20], sha[SHA_LEN + 1], id[INVOCATION_LEN + 1], name[sizeof(staged_prefix) + 6];
    const char alphanumeric[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    if (!copy_path(repository, repo_name_buf, sizeof(repo_name_buf)) || !repo_name(repo_name_buf) ||
        !copy_path(commit, sha, sizeof(sha)) || !sha_name(sha) || strspn(sha, "0") == SHA_LEN ||
        !copy_path(invocation, id, sizeof(id)) || !hex_name(id, INVOCATION_LEN) ||
        !copy_path(checkout_name, name, sizeof(name)) ||
        strncmp(name, staged_prefix, sizeof(staged_prefix) - 1) ||
        strspn(name + sizeof(staged_prefix) - 1, alphanumeric) != 6)
        return TARBALL_INVALID_RECEIPT;

    // Readers need only the checkout lease. All changes to canonical positions
    // run under the same root lock as expiry and eviction.
    struct stat root_info, attempts_info, attempt_info, staged_info, repo_info, cached_info;
    int root_fd = lock_root(root, &root_info);
    if (root_fd < 0)
        return root_fd;
    dev_t device = root_info.st_dev;
    int attempts = -1, attempt = -1, staged = -1, repo = -1, cached = -1;
    int result = CLEANUP_FAILED;
    if (!private_dir(&root_info))
        goto done;
    attempts = open_private_stage(root_fd, attempts_name, device, &attempts_info);
    if (attempts < 0)
        goto done;
    attempt = open_private_stage(attempts, id, device, &attempt_info);
    if (attempt < 0 && (attempt != -2 || !absent_at(attempts, id)))
        goto done;
    if (attempt >= 0) {
        int locked = lock_exclusive(attempt);
        if (locked < 0) {
            result = locked;
            goto done;
        }
    }
    char discard[sizeof(discarded_prefix) - 1 + sizeof(name)];
    snprintf(discard, sizeof(discard), "%s%s", discarded_prefix, name);
    enum staged_state state = attempt < 0 ? STAGED_EMPTY : inspect_attempt(attempt, name, discard);
    if (state == STAGED_UNSAFE)
        goto done;
    const char *entry = state == STAGED_DISCARDED ? discard : name;
    if (state != STAGED_EMPTY) {
        staged = open_owned(attempt, entry, device, &staged_info);
        if (staged < 0 || !private_dir(&staged_info))
            goto done;
    }

    repo = open_owned(root_fd, repo_name_buf, device, &repo_info);
    if (repo < 0) {
        if (repo != -2 || !absent_at(root_fd, repo_name_buf))
            goto done;
    } else {
        cached = open_owned(repo, sha, device, &cached_info);
        if ((cached < 0 && (cached != -2 || !absent_at(repo, sha))) ||
            (cached >= 0 && !named_entry(repo, sha, &cached_info)))
            goto done;
    }

    if (state == STAGED_READY && !verify_archive_tree(directory_stream(staged), device, MAX_CHECKOUT_PATH))
        goto done;
    if (!positioned_at(root_fd, attempts_name, &attempts_info) ||
        (attempt >= 0 && !positioned_at(attempts, id, &attempt_info)) ||
        (staged >= 0 && !positioned_at(attempt, entry, &staged_info)) ||
        (repo >= 0 && !positioned_at(root_fd, repo_name_buf, &repo_info)) ||
        (cached >= 0 && !positioned_at(repo, sha, &cached_info)))
        goto done;

    int outcome = cached >= 0 ? TARBALL_AVAILABLE : TARBALL_RESTAGE;
    if (state == STAGED_READY && cached < 0) {
        if (repo < 0) {
            if (mkdirat(root_fd, repo_name_buf, 0700) < 0)
                goto done;
            repo = open_owned(root_fd, repo_name_buf, device, &repo_info);
            if (repo < 0)
                goto done;
        }
        const struct timespec publication[] = {{0, UTIME_OMIT}, {0, UTIME_NOW}};
        if (futimens(staged, publication) < 0 || move_exclusive(attempt, name, repo, sha) < 0)
            goto done;
        outcome = TARBALL_PUBLISHED;
    } else if (staged >= 0) {
        // Make a losing stage ineligible for publication before removing any children.
        if ((state == STAGED_READY && move_exclusive(attempt, name, attempt, discard) < 0) ||
            !positioned_at(attempt, discard, &staged_info) || empty_tree(staged, staged_info) < 0 ||
            !positioned_at(attempt, discard, &staged_info) || unlinkat(attempt, discard, AT_REMOVEDIR) < 0)
            goto done;
    }
    if (attempt >= 0 &&
        (!positioned_at(attempts, id, &attempt_info) || unlinkat(attempts, id, AT_REMOVEDIR) < 0))
        goto done;
    result = outcome;
done:
    if (cached >= 0)
        close(cached);
    if (repo >= 0)
        close(repo);
    if (staged >= 0)
        close(staged);
    if (attempt >= 0)
        close(attempt);
    if (attempts >= 0)
        close(attempts);
    close(root_fd);
    return result;
}

int64_t bind_checkout_evict(const MeshBytes *root, const MeshBytes *repository)
{
    char name[20];
    if (!copy_path(repository, name, sizeof(name)) || !repo_name(name))
        return EVICT_INVALID_ID;

    struct stat root_info, repo_info;
    int root_fd = lock_root(root, &root_info);
    if (root_fd < 0)
        return root_fd;

    int repo = open_owned(root_fd, name, root_info.st_dev, &repo_info);
    int64_t result = CLEANUP_FAILED;
    if (repo >= 0) {
        // readdir on a changing directory may skip entries. Confirm completion
        // with a pass that made no removals, under the caller's publication fence.
        do {
            if (!positioned_at(root_fd, name, &repo_info)) {
                result = CLEANUP_BUSY;
                break;
            }
            result = clean_directory_set(repo, root_info.st_dev, NULL, SHA_LEN);
        } while (result > 0);
        if (result == 0 && !positioned_at(root_fd, name, &repo_info))
            result = CLEANUP_BUSY;
        close(repo);
    } else if (repo == -2 && absent_at(root_fd, name)) {
        result = 0;
    }
    close(root_fd);
    return result;
}

static int64_t clean_stages(int root, dev_t device, int64_t cutoff)
{
    struct stat info;
    int attempts = open_private_stage(root, attempts_name, device, &info);
    if (attempts < 0)
        return attempts == -2 && absent_at(root, attempts_name) ? 0 : CLEANUP_FAILED;

    int64_t total = 0;
    int64_t removed;
    do {
        if (!positioned_at(root, attempts_name, &info)) {
            total = CLEANUP_FAILED;
            break;
        }
        removed = clean_directory_set(attempts, device, &cutoff, INVOCATION_LEN);
        if (removed < 0) {
            total = removed;
            break;
        }
        total += removed;
    } while (removed > 0);
    close(attempts);
    return total;
}

int64_t bind_checkout_sweep(const MeshBytes *root, int64_t cutoff)
{
    struct stat root_info;
    int fd = lock_root(root, &root_info);
    if (fd < 0)
        return fd;
    DIR *stream = directory_stream(fd);
    if (!stream) {
        close(fd);
        return -1;
    }

    int64_t removed = clean_stages(fd, root_info.st_dev, cutoff);
    bool failed = removed < 0;
    while (true) {
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) {
            failed = failed || errno != 0;
            break;
        }
        if (!repo_name(entry->d_name))
            continue;
        struct stat repo_info;
        int repo = open_owned(fd, entry->d_name, root_info.st_dev, &repo_info);
        if (repo == -2)
            continue;
        if (repo < 0) {
            failed = true;
            continue;
        }
        int64_t result = clean_directory_set(repo, root_info.st_dev, &cutoff, SHA_LEN);
        close(repo);
        if (result < 0)
            failed = true;
        else
            removed += result;
    }
    closedir(stream);
    close(fd);
    return failed ? -1 : removed;
}
