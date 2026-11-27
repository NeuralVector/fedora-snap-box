#define _GNU_SOURCE
#define _LARGEFILE64_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char *program_invocation_name;
extern char *program_invocation_short_name;

static int shim_initialized = 0;
static int cached_is_target = 0;

static int (*real_fstatat)(int, const char *, struct stat *, int) = NULL;
static int (*real_fstatat64)(int, const char *, struct stat64 *, int) = NULL;
static int (*real_stat)(const char *, struct stat *) = NULL;
static int (*real_lstat)(const char *, struct stat *) = NULL;
static int (*real_open)(const char *, int, ...) = NULL;
static int (*real_open64)(const char *, int, ...) = NULL;
static int (*real_openat)(int, const char *, int, ...) = NULL;
static int (*real_openat64)(int, const char *, int, ...) = NULL;
static FILE *(*real_fopen)(const char *, const char *) = NULL;
static FILE *(*real_fopen64)(const char *, const char *) = NULL;
static ssize_t (*real_readlink)(const char *, char *, size_t) = NULL;
static ssize_t (*real_readlinkat)(int, const char *, char *, size_t) = NULL;
static int (*real_access)(const char *, int) = NULL;
static int (*real_faccessat)(int, const char *, int, int) = NULL;
static int (*real_setns)(int, int) = NULL;

static int matches_snap_helper_name(const char *name) {
    if (!name || !*name) return 0;
    const char *slash = strrchr(name, '/');
    const char *base = slash ? (slash + 1) : name;
    return strcmp(base, "snap-confine") == 0 ||
           strcmp(base, "snap-update-ns") == 0 ||
           strcmp(base, "snap-discard-ns") == 0;
}

__attribute__((constructor))
static void init_shim(void) {
    if (shim_initialized) return;

    int saved_errno = errno;

    real_fstatat    = dlsym(RTLD_NEXT, "fstatat");
    real_fstatat64  = dlsym(RTLD_NEXT, "fstatat64");
    real_stat       = dlsym(RTLD_NEXT, "stat");
    real_lstat      = dlsym(RTLD_NEXT, "lstat");
    real_open       = dlsym(RTLD_NEXT, "open");
    real_open64     = dlsym(RTLD_NEXT, "open64");
    real_openat     = dlsym(RTLD_NEXT, "openat");
    real_openat64   = dlsym(RTLD_NEXT, "openat64");
    real_fopen      = dlsym(RTLD_NEXT, "fopen");
    real_fopen64    = dlsym(RTLD_NEXT, "fopen64");
    real_readlink   = dlsym(RTLD_NEXT, "readlink");
    real_readlinkat = dlsym(RTLD_NEXT, "readlinkat");
    real_access     = dlsym(RTLD_NEXT, "access");
    real_faccessat  = dlsym(RTLD_NEXT, "faccessat");
    real_setns      = dlsym(RTLD_NEXT, "setns");

    if (matches_snap_helper_name(program_invocation_short_name) ||
        matches_snap_helper_name(program_invocation_name)) {
        cached_is_target = 1;
    }

    errno = saved_errno;
    shim_initialized = 1;
}

static inline void ensure_init(void) {
    if (__builtin_expect(!shim_initialized, 0)) {
        init_shim();
    }
}

static inline int is_target_process(void) {
    ensure_init();
    return cached_is_target;
}

static inline const char *redirect_path(const char *path) {
    if (!path || !is_target_process()) return path;

    if (strncmp(path, "/proc/1/root/", 13) == 0) {
        return path + 12; /* "/proc/1/root/usr/..." -> "/usr/..." */
    }
    if (strcmp(path, "/proc/1/root") == 0) {
        return "/";
    }
    if (strcmp(path, "/proc/1/ns/mnt") == 0) {
        return "/proc/self/ns/mnt";
    }
    if (strcmp(path, "/proc/1/mountinfo") == 0) {
        return "/proc/self/mountinfo";
    }
    if (strcmp(path, "/run/systemd/container") == 0) {
        return "/etc/snap-container-env";
    }
    return path;
}

static inline int open_needs_mode(int flags) {
    if (flags & O_CREAT) return 1;
#ifdef O_TMPFILE
    if ((flags & O_TMPFILE) == O_TMPFILE) return 1;
#endif
    return 0;
}

/* -------------------------------------------------------------------------- */
/* stat / lstat / fstatat / fstatat64                                         */
/* -------------------------------------------------------------------------- */
int stat(const char *pathname, struct stat *statbuf) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (real_stat) return real_stat(p, statbuf);
    return real_fstatat(AT_FDCWD, p, statbuf, 0);
}

int lstat(const char *pathname, struct stat *statbuf) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (real_lstat) return real_lstat(p, statbuf);
    return real_fstatat(AT_FDCWD, p, statbuf, AT_SYMLINK_NOFOLLOW);
}

int fstatat(int dirfd, const char *pathname, struct stat *statbuf, int flags) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_fstatat(dirfd, p, statbuf, flags);
}

int fstatat64(int dirfd, const char *pathname, struct stat64 *statbuf, int flags) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_fstatat64(dirfd, p, statbuf, flags);
}

/* -------------------------------------------------------------------------- */
/* open / open64 / openat / openat64                                          */
/* -------------------------------------------------------------------------- */
int open(const char *pathname, int flags, ...) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (open_needs_mode(flags)) {
        va_list ap;
        va_start(ap, flags);
        mode_t mode = va_arg(ap, mode_t);
        va_end(ap);
        return real_open(p, flags, mode);
    }
    return real_open(p, flags);
}

int open64(const char *pathname, int flags, ...) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (open_needs_mode(flags)) {
        va_list ap;
        va_start(ap, flags);
        mode_t mode = va_arg(ap, mode_t);
        va_end(ap);
        return real_open64(p, flags, mode);
    }
    return real_open64(p, flags);
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (open_needs_mode(flags)) {
        va_list ap;
        va_start(ap, flags);
        mode_t mode = va_arg(ap, mode_t);
        va_end(ap);
        return real_openat(dirfd, p, flags, mode);
    }
    return real_openat(dirfd, p, flags);
}

int openat64(int dirfd, const char *pathname, int flags, ...) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (open_needs_mode(flags)) {
        va_list ap;
        va_start(ap, flags);
        mode_t mode = va_arg(ap, mode_t);
        va_end(ap);
        return real_openat64(dirfd, p, flags, mode);
    }
    return real_openat64(dirfd, p, flags);
}

/* -------------------------------------------------------------------------- */
/* fopen / fopen64                                                            */
/* -------------------------------------------------------------------------- */
FILE *fopen(const char *pathname, const char *mode) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_fopen(p, mode);
}

FILE *fopen64(const char *pathname, const char *mode) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_fopen64(p, mode);
}

/* -------------------------------------------------------------------------- */
/* readlink / readlinkat                                                      */
/* -------------------------------------------------------------------------- */
ssize_t readlink(const char *pathname, char *buf, size_t bufsiz) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_readlink(p, buf, bufsiz);
}

ssize_t readlinkat(int dirfd, const char *pathname, char *buf, size_t bufsiz) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_readlinkat(dirfd, p, buf, bufsiz);
}

/* -------------------------------------------------------------------------- */
/* access / faccessat                                                         */
/* -------------------------------------------------------------------------- */
int access(const char *pathname, int mode) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_access(p, mode);
}

int faccessat(int dirfd, const char *pathname, int mode, int flags) {
    ensure_init();
    const char *p = redirect_path(pathname);
    return real_faccessat(dirfd, p, mode, flags);
}

/* -------------------------------------------------------------------------- */
/* setns guard (skip no-op reassociation onto our own mount namespace)        */
/* -------------------------------------------------------------------------- */
int setns(int fd, int nstype) {
    ensure_init();
    if (is_target_process() && (nstype == CLONE_NEWNS || nstype == 0)) {
        int saved_errno = errno;
        char linkbuf[64] = {0};
        char fdpath[48];
        snprintf(fdpath, sizeof(fdpath), "/proc/self/fd/%d", fd);
        ssize_t len = real_readlink(fdpath, linkbuf, sizeof(linkbuf) - 1);
        if (len > 0) {
            linkbuf[len] = '\0';
            if (strncmp(linkbuf, "mnt:[", 5) == 0) {
                char self_ns[64] = {0};
                ssize_t slen = real_readlink("/proc/self/ns/mnt", self_ns, sizeof(self_ns) - 1);
                if (slen > 0) {
                    self_ns[slen] = '\0';
                    if (strcmp(linkbuf, self_ns) == 0) {
                        errno = saved_errno;
                        return 0;
                    }
                }
            }
        }
        errno = saved_errno;
    }
    return real_setns(fd, nstype);
}
