#define _GNU_SOURCE
#define _LARGEFILE64_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <link.h>
#include <sched.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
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

static void init_shim(void);

/* -------------------------------------------------------------------------- */
/* RTLD_NEXT lookup via dl_iterate_phdr (avoids dlsym@GLIBC_2.34 dependency)  */
/* -------------------------------------------------------------------------- */
static uint32_t gnu_hash_str(const char *s) {
    uint32_t h = 5381U;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        h = (h << 5) + h + *p;
    }
    return h;
}

static uint32_t sysv_hash_str(const char *s) {
    uint32_t h = 0U, g;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        h = (h << 4) + *p;
        if ((g = h & 0xf0000000U) != 0U) h ^= g >> 24;
        h &= ~g;
    }
    return h;
}

static inline const void *rebase_dyn_ptr(ElfW(Addr) base, ElfW(Addr) ptr) {
    if (!ptr) return NULL;
    return (const void *)((base && ptr < base) ? (base + ptr) : ptr);
}

static void *resolve_sym_addr(ElfW(Addr) base, const ElfW(Sym) *sym) {
    uintptr_t addr = (uintptr_t)base + (uintptr_t)sym->st_value;
#if __ELF_NATIVE_CLASS == 64
    unsigned int stype = ELF64_ST_TYPE(sym->st_info);
#else
    unsigned int stype = ELF32_ST_TYPE(sym->st_info);
#endif
    if (stype == STT_GNU_IFUNC) {
        addr = (uintptr_t)((void *(*)(void))addr)();
    }
    return (void *)addr;
}

static void *elf_lookup_in_phdr(const struct dl_phdr_info *info, const char *name) {
    const ElfW(Dyn) *dyn = NULL;
    for (ElfW(Half) i = 0; i < info->dlpi_phnum; i++) {
        if (info->dlpi_phdr[i].p_type == PT_DYNAMIC) {
            dyn = (const ElfW(Dyn) *)((uintptr_t)info->dlpi_addr + info->dlpi_phdr[i].p_vaddr);
            break;
        }
    }
    if (!dyn) return NULL;

    ElfW(Addr) strtab_raw = 0, symtab_raw = 0, gnu_raw = 0, sysv_raw = 0, ver_raw = 0;
    for (; dyn->d_tag != DT_NULL; dyn++) {
        switch (dyn->d_tag) {
            case DT_STRTAB:   strtab_raw = dyn->d_un.d_ptr; break;
            case DT_SYMTAB:   symtab_raw = dyn->d_un.d_ptr; break;
            case DT_GNU_HASH: gnu_raw    = dyn->d_un.d_ptr; break;
            case DT_HASH:     sysv_raw   = dyn->d_un.d_ptr; break;
            case DT_VERSYM:   ver_raw    = dyn->d_un.d_ptr; break;
        }
    }
    const char *strtab = (const char *)rebase_dyn_ptr(info->dlpi_addr, strtab_raw);
    const ElfW(Sym) *symtab = (const ElfW(Sym) *)rebase_dyn_ptr(info->dlpi_addr, symtab_raw);
    const uint16_t *versym = (const uint16_t *)rebase_dyn_ptr(info->dlpi_addr, ver_raw);
    if (!strtab || !symtab) return NULL;

    if (gnu_raw) {
        const uint32_t *gh = (const uint32_t *)rebase_dyn_ptr(info->dlpi_addr, gnu_raw);
        uint32_t nbuckets = gh[0];
        uint32_t symoffset = gh[1];
        uint32_t bloom_size = gh[2];
        const uint32_t *buckets = (const uint32_t *)((const ElfW(Addr) *)(gh + 4) + bloom_size);
        const uint32_t *chain = buckets + nbuckets;
        if (nbuckets > 0) {
            uint32_t h = gnu_hash_str(name);
            uint32_t idx = buckets[h % nbuckets];
            if (idx >= symoffset) {
                uint32_t h1 = h | 1U;
                for (;;) {
                    const ElfW(Sym) *s = &symtab[idx];
                    uint32_t ch = chain[idx - symoffset];
                    if ((ch | 1U) == h1 &&
                        s->st_shndx != SHN_UNDEF &&
                        (!versym || !(versym[idx] & 0x8000U)) &&
                        strcmp(strtab + s->st_name, name) == 0) {
                        return resolve_sym_addr(info->dlpi_addr, s);
                    }
                    if (ch & 1U) break;
                    idx++;
                }
            }
        }
        return NULL;
    }

    if (sysv_raw) {
        const uint32_t *sh = (const uint32_t *)rebase_dyn_ptr(info->dlpi_addr, sysv_raw);
        uint32_t nbuckets = sh[0];
        const uint32_t *buckets = sh + 2;
        const uint32_t *chain = buckets + nbuckets;
        if (nbuckets > 0) {
            uint32_t h = sysv_hash_str(name);
            for (uint32_t idx = buckets[h % nbuckets]; idx != 0; idx = chain[idx]) {
                const ElfW(Sym) *s = &symtab[idx];
                if (s->st_shndx != SHN_UNDEF &&
                    (!versym || !(versym[idx] & 0x8000U)) &&
                    strcmp(strtab + s->st_name, name) == 0) {
                    return resolve_sym_addr(info->dlpi_addr, s);
                }
            }
        }
    }
    return NULL;
}

struct next_sym_ctx {
    const char *name;
    uintptr_t self_addr;
    int seen_self;
    void *result;
};

static int find_next_cb(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    struct next_sym_ctx *ctx = (struct next_sym_ctx *)data;
    if (!ctx->seen_self) {
        for (ElfW(Half) i = 0; i < info->dlpi_phnum; i++) {
            if (info->dlpi_phdr[i].p_type != PT_LOAD) continue;
            uintptr_t start = (uintptr_t)info->dlpi_addr + info->dlpi_phdr[i].p_vaddr;
            uintptr_t end = start + info->dlpi_phdr[i].p_memsz;
            if (ctx->self_addr >= start && ctx->self_addr < end) {
                ctx->seen_self = 1;
                break;
            }
        }
        return 0;
    }
    void *found = elf_lookup_in_phdr(info, ctx->name);
    if (found) {
        ctx->result = found;
        return 1;
    }
    return 0;
}

static void *shim_next_sym(const char *name) {
    struct next_sym_ctx ctx = {
        .name = name,
        .self_addr = (uintptr_t)&init_shim,
        .seen_self = 0,
        .result = NULL,
    };
    dl_iterate_phdr(find_next_cb, &ctx);
    return ctx.result;
}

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

    real_fstatat    = shim_next_sym("fstatat");
    real_fstatat64  = shim_next_sym("fstatat64");
    real_stat       = shim_next_sym("stat");
    real_lstat      = shim_next_sym("lstat");
    real_open       = shim_next_sym("open");
    real_open64     = shim_next_sym("open64");
    real_openat     = shim_next_sym("openat");
    real_openat64   = shim_next_sym("openat64");
    real_fopen      = shim_next_sym("fopen");
    real_fopen64    = shim_next_sym("fopen64");
    real_readlink   = shim_next_sym("readlink");
    real_readlinkat = shim_next_sym("readlinkat");
    real_access     = shim_next_sym("access");
    real_faccessat  = shim_next_sym("faccessat");
    real_setns      = shim_next_sym("setns");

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

/*
 * Prevent any container process (including upgraded/raw SELinux tools) from
 * mutating the shared host kernel's live SELinux policy or enforcement state
 * via /sys/fs/selinux or /mnt/host/sys/fs/selinux.
 */
static int is_blocked_selinux_write(int dirfd, const char *path) {
    if (!path || !*path) return 0;

    const char *slash = strrchr(path, '/');
    const char *base = slash ? (slash + 1) : path;
    if (strcmp(base, "load") != 0 &&
        strcmp(base, "enforce") != 0 &&
        strcmp(base, "disable") != 0 &&
        strcmp(base, "commit_pending_bools") != 0) {
        return 0;
    }

    int saved_errno = errno;
    char raw[PATH_MAX];
    size_t plen = strlen(path);
    if (path[0] == '/') {
        if (plen >= sizeof(raw)) {
            errno = saved_errno;
            return 0;
        }
        memcpy(raw, path, plen + 1);
    } else {
        char dirbuf[PATH_MAX];
        int ok = 0;
        if (dirfd == AT_FDCWD) {
            ok = (getcwd(dirbuf, sizeof(dirbuf)) != NULL);
        } else if (dirfd >= 0 && real_readlink) {
            char fdpath[48];
            snprintf(fdpath, sizeof(fdpath), "/proc/self/fd/%d", dirfd);
            ssize_t len = real_readlink(fdpath, dirbuf, sizeof(dirbuf) - 1);
            if (len > 0) {
                dirbuf[len] = '\0';
                ok = 1;
            }
        }
        size_t dlen = ok ? strlen(dirbuf) : 0;
        if (!ok || dlen + 1 + plen >= sizeof(raw)) {
            errno = saved_errno;
            return 0;
        }
        memcpy(raw, dirbuf, dlen);
        raw[dlen] = '/';
        memcpy(raw + dlen + 1, path, plen + 1);
    }
    errno = saved_errno;

    /* Collapse duplicate slashes so '//sys/fs//selinux/load' is still caught */
    char norm[PATH_MAX];
    size_t j = 0;
    for (size_t i = 0; raw[i] != '\0' && j + 1 < sizeof(norm); i++) {
        if (raw[i] == '/' && j > 0 && norm[j - 1] == '/') continue;
        norm[j++] = raw[i];
    }
    norm[j] = '\0';

    char *last_slash = strrchr(norm, '/');
    if (!last_slash) return 0;
    size_t dirlen = (size_t)(last_slash - norm);
    static const char suffix[] = "/sys/fs/selinux";
    size_t suflen = sizeof(suffix) - 1;
    return dirlen >= suflen && memcmp(norm + dirlen - suflen, suffix, suflen) == 0;
}

/* -------------------------------------------------------------------------- */
/* stat / lstat / fstatat / fstatat64                                         */
/* -------------------------------------------------------------------------- */
int stat(const char *pathname, struct stat *statbuf) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (real_stat) return real_stat(p, statbuf);
    if (real_fstatat) return real_fstatat(AT_FDCWD, p, statbuf, 0);
    return (int)syscall(SYS_newfstatat, AT_FDCWD, p, statbuf, 0);
}

int lstat(const char *pathname, struct stat *statbuf) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (real_lstat) return real_lstat(p, statbuf);
    if (real_fstatat) return real_fstatat(AT_FDCWD, p, statbuf, AT_SYMLINK_NOFOLLOW);
    return (int)syscall(SYS_newfstatat, AT_FDCWD, p, statbuf, AT_SYMLINK_NOFOLLOW);
}

int fstatat(int dirfd, const char *pathname, struct stat *statbuf, int flags) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (real_fstatat) return real_fstatat(dirfd, p, statbuf, flags);
    return (int)syscall(SYS_newfstatat, dirfd, p, statbuf, flags);
}

int fstatat64(int dirfd, const char *pathname, struct stat64 *statbuf, int flags) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (real_fstatat64) return real_fstatat64(dirfd, p, statbuf, flags);
    return (int)syscall(SYS_newfstatat, dirfd, p, statbuf, flags);
}

/* -------------------------------------------------------------------------- */
/* open / open64 / openat / openat64                                          */
/* -------------------------------------------------------------------------- */
int open(const char *pathname, int flags, ...) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if ((flags & O_ACCMODE) != O_RDONLY && is_blocked_selinux_write(AT_FDCWD, p)) {
        errno = EROFS;
        return -1;
    }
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
    if ((flags & O_ACCMODE) != O_RDONLY && is_blocked_selinux_write(AT_FDCWD, p)) {
        errno = EROFS;
        return -1;
    }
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
    if ((flags & O_ACCMODE) != O_RDONLY && is_blocked_selinux_write(dirfd, p)) {
        errno = EROFS;
        return -1;
    }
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
    if ((flags & O_ACCMODE) != O_RDONLY && is_blocked_selinux_write(dirfd, p)) {
        errno = EROFS;
        return -1;
    }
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
    if (mode && strpbrk(mode, "wa+") != NULL && is_blocked_selinux_write(AT_FDCWD, p)) {
        errno = EROFS;
        return NULL;
    }
    return real_fopen(p, mode);
}

FILE *fopen64(const char *pathname, const char *mode) {
    ensure_init();
    const char *p = redirect_path(pathname);
    if (mode && strpbrk(mode, "wa+") != NULL && is_blocked_selinux_write(AT_FDCWD, p)) {
        errno = EROFS;
        return NULL;
    }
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
