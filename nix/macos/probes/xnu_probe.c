#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <mach/mach_traps.h>
#include <mach/mach_vm.h>
#include <os/arch/arm64.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int read_sysctl_int(const char *name) {
    int val = -1;
    size_t sz = sizeof(val);
    if (sysctlbyname(name, &val, &sz, NULL, 0) != 0) return -1;
    return val;
}

static void probe_info(void) {
    printf("=== [info] ===\n");
    printf("getpagesize()               = %d\n", getpagesize());
    printf("os_cross_arch_is_supported  = %s\n",
           os_cross_arch_is_supported(OS_CROSS_ARCH_X86_64) ? "true" : "false");
    const char *feats[] = {
        "hw.optional.arm.FEAT_LSE",
        "hw.optional.arm.FEAT_LSE2",
        "hw.optional.arm.FEAT_LRCPC",
        "hw.optional.arm.FEAT_LRCPC2",
        "hw.optional.arm.FEAT_LRCPC3",
        "hw.optional.arm.FEAT_AES",
        "hw.optional.arm.FEAT_PMULL",
        "hw.optional.arm.FEAT_SHA256",
        "hw.optional.arm.FEAT_FlagM2",
        "hw.optional.arm.FEAT_AFP",
        "hw.optional.arm.FEAT_SME",
    };
    printf("ARM64 FEAT sysctls:");
    for (size_t i = 0; i < sizeof(feats) / sizeof(feats[0]); i++) {
        int v = read_sysctl_int(feats[i]);
        const char *short_name = strrchr(feats[i], '.') + 1;
        printf(" %s=%d", short_name, v);
    }
    printf("\n");
}

/* Raw arm64 swtch_pri(0) mach trap (-59) without touching any macOS library */
static inline uint64_t test_x18_across_preempt(uint64_t sentinel, int iters, bool enable_custom) {
    uint64_t observed = 0;
    if (enable_custom) {
        os_set_custom_x18_abi_enabled(true);
    }
    __asm__ volatile(
        "mov x18, %1\n\t"
        "mov x9, %2\n\t"
        "1:\n\t"
        "mov x0, #0\n\t"
        "movn x16, #58\n\t"   /* mach trap -59 = swtch_pri */
        "svc #0x80\n\t"
        "subs x9, x9, #1\n\t"
        "b.ne 1b\n\t"
        "mov %0, x18\n\t"
        : "=r"(observed)
        : "r"(sentinel), "r"((uint64_t)iters)
        : "x0", "x9", "x16", "x18", "cc", "memory"
    );
    if (enable_custom) {
        os_set_custom_x18_abi_enabled(false);
    }
    return observed;
}

static void probe_x18(void) {
    printf("=== [x18] ===\n");
    const uint64_t sentinel = 0x123456789abcdef0ULL;
    printf("initial os_custom_x18_abi_enabled() = %s\n",
           os_custom_x18_abi_enabled() ? "true" : "false");

    uint64_t obs_off = test_x18_across_preempt(sentinel, 200, false);
    printf("custom_x18=OFF  after 200 swtch_pri traps: got=0x%016llx (%s)\n",
           (unsigned long long)obs_off, obs_off == sentinel ? "PRESERVED" : "CLOBBERED");

    uint64_t obs_on = test_x18_across_preempt(sentinel, 200, true);
    printf("custom_x18=ON   after 200 swtch_pri traps: got=0x%016llx (%s)\n",
           (unsigned long long)obs_on, obs_on == sentinel ? "PRESERVED" : "CLOBBERED");

    const int N = 1000000;
    uint64_t t0 = now_ns();
    for (int i = 0; i < N; i++) {
        os_set_custom_x18_abi_enabled(true);
        os_set_custom_x18_abi_enabled(false);
    }
    uint64_t dt = now_ns() - t0;
    printf("os_set_custom_x18_abi_enabled(true+false): %.2f ns/pair (%d iters)\n",
           (double)dt / (double)N, N);
}

static void probe_jit(void) {
    printf("=== [jit] ===\n");
    size_t ps = (size_t)getpagesize();
    void *p = mmap(NULL, ps, PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (p == MAP_FAILED) {
        printf("MAP_JIT mmap FAILED: errno=%d (%s)\n", errno, strerror(errno));
        return;
    }
    printf("MAP_JIT mmap OK at %p (page=%zu)\n", p, ps);

    /* Emit: add w0, w0, #42 ; ret */
    uint32_t code[2] = { 0x1100a800U, 0xd65f03c0U };
    pthread_jit_write_protect_np(0);
    memcpy(p, code, sizeof(code));
    pthread_jit_write_protect_np(1);
    sys_icache_invalidate(p, sizeof(code));

    int (*fn)(int) = (int (*)(int))p;
    int res = fn(100);
    printf("MAP_JIT execute(100) = %d (%s)\n", res, res == 142 ? "PASS" : "FAIL");

    /* Verify MAP_JIT | MAP_FIXED rejection */
    void *pf = mmap((void *)0x7100000000ULL, ps, PROT_READ | PROT_WRITE | PROT_EXEC,
                    MAP_PRIVATE | MAP_ANON | MAP_JIT | MAP_FIXED, -1, 0);
    if (pf == MAP_FAILED) {
        printf("MAP_JIT|MAP_FIXED rejected as expected: errno=%d (%s)\n", errno, strerror(errno));
    } else {
        printf("MAP_JIT|MAP_FIXED unexpectedly SUCCEEDED at %p\n", pf);
        munmap(pf, ps);
    }

    const int N = 2000000;
    uint64_t t0 = now_ns();
    for (int i = 0; i < N; i++) {
        pthread_jit_write_protect_np(0);
        pthread_jit_write_protect_np(1);
    }
    uint64_t dt = now_ns() - t0;
    printf("pthread_jit_write_protect_np(0+1): %.2f ns/pair (%d iters)\n",
           (double)dt / (double)N, N);
    munmap(p, ps);
}

static void probe_va(void) {
    printf("=== [va] ===\n");
    mach_vm_size_t ps = (mach_vm_size_t)getpagesize();
    const uint64_t addrs[] = {
        0x10000ULL,
        0x7ffe0000ULL,
        0xffff0000ULL,
        0x100000000ULL,
        0x180000000ULL,
        0x200000000ULL,
        0x7000000000ULL,
        0x10000000000ULL,
    };
    for (size_t i = 0; i < sizeof(addrs) / sizeof(addrs[0]); i++) {
        mach_vm_address_t addr = addrs[i];
        kern_return_t kr = mach_vm_allocate(mach_task_self(), &addr, ps, VM_FLAGS_FIXED);
        if (kr == KERN_SUCCESS) {
            printf("  0x%012llx -> MAPPED (page=%llu)\n",
                   (unsigned long long)addrs[i], (unsigned long long)ps);
            mach_vm_deallocate(mach_task_self(), addr, ps);
        } else {
            printf("  0x%012llx -> FAILED kr=%d (%s)\n",
                   (unsigned long long)addrs[i], kr, mach_error_string(kr));
        }
    }
}

static void probe_tso(void) {
    printf("=== [tso] ===\n");
    kern_return_t kr1 = thread_set_x86_64_compat(1);
    kern_return_t kr0 = (kr1 == KERN_SUCCESS) ? thread_set_x86_64_compat(0) : -1;
    printf("thread_set_x86_64_compat(1)=%d (%s), (0)=%d\n",
           kr1, mach_error_string(kr1), kr0);
    if (kr1 == KERN_SUCCESS && kr0 == KERN_SUCCESS) {
        const int N = 100000;
        uint64_t t0 = now_ns();
        for (int i = 0; i < N; i++) {
            thread_set_x86_64_compat(1);
            thread_set_x86_64_compat(0);
        }
        uint64_t dt = now_ns() - t0;
        printf("thread_set_x86_64_compat(1+0): %.2f ns/pair (%d iters)\n",
               (double)dt / (double)N, N);
    }
}

static void probe_4k(const char *self_path) {
    printf("=== [4k] ===\n");
    printf("parent getpagesize() = %d\n", getpagesize());
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    int rc = posix_spawnattr_set_4k_page_size_np(&attr);
    if (rc != 0) {
        printf("posix_spawnattr_set_4k_page_size_np FAILED rc=%d (%s)\n", rc, strerror(rc));
        posix_spawnattr_destroy(&attr);
        return;
    }
    pid_t pid = 0;
    char *argv[] = { (char *)self_path, "child4k", NULL };
    rc = posix_spawn(&pid, self_path, NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    if (rc != 0) {
        printf("posix_spawn(4k) FAILED rc=%d (%s)\n", rc, strerror(rc));
        return;
    }
    int status = 0;
    waitpid(pid, &status, 0);
    if (WIFEXITED(status)) {
        printf("4k child exited code=%d\n", WEXITSTATUS(status));
    } else if (WIFSIGNALED(status)) {
        printf("4k child KILLED by signal=%d (exit %d)\n", WTERMSIG(status), 128 + WTERMSIG(status));
    }
}

static void probe_sync(void) {
    printf("=== [sync] (unlinked temp-file MAP_SHARED + os_sync_wait_on_address SHARED) ===\n");
    char tmpl[] = "/tmp/amphora-sync-probe-XXXXXX";
    int fd = mkstemp(tmpl);
    if (fd < 0) {
        perror("mkstemp");
        return;
    }
    unlink(tmpl); /* Zero filesystem / shm_open 31-byte namespace footprint */
    if (ftruncate(fd, 4096) != 0) {
        perror("ftruncate");
        close(fd);
        return;
    }
    _Atomic uint32_t *shm = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (shm == MAP_FAILED) {
        perror("mmap");
        return;
    }
    atomic_store_explicit(&shm[0], 0, memory_order_relaxed);
    atomic_store_explicit(&shm[1], 0, memory_order_relaxed);

    const int ROUNDS = 10000;
    pid_t pid = fork();
    if (pid == 0) {
        for (int i = 1; i <= ROUNDS; i++) {
            while (atomic_load_explicit(&shm[0], memory_order_acquire) < (uint32_t)i) {
                os_sync_wait_on_address((void *)&shm[0], (uint64_t)(i - 1), sizeof(uint32_t),
                                        OS_SYNC_WAIT_ON_ADDRESS_SHARED);
            }
            atomic_store_explicit(&shm[1], (uint32_t)i, memory_order_release);
            os_sync_wake_by_address_any((void *)&shm[1], sizeof(uint32_t),
                                        OS_SYNC_WAKE_BY_ADDRESS_SHARED);
        }
        _exit(0);
    }

    uint64_t t0 = now_ns();
    for (int i = 1; i <= ROUNDS; i++) {
        atomic_store_explicit(&shm[0], (uint32_t)i, memory_order_release);
        os_sync_wake_by_address_any((void *)&shm[0], sizeof(uint32_t),
                                    OS_SYNC_WAKE_BY_ADDRESS_SHARED);
        while (atomic_load_explicit(&shm[1], memory_order_acquire) < (uint32_t)i) {
            os_sync_wait_on_address((void *)&shm[1], (uint64_t)(i - 1), sizeof(uint32_t),
                                    OS_SYNC_WAIT_ON_ADDRESS_SHARED);
        }
    }
    uint64_t dt = now_ns() - t0;
    int status = 0;
    waitpid(pid, &status, 0);
    munmap((void *)shm, 4096);
    printf("cross-process ping-pong (%d rounds / %d wakes): %.2f us/round (%.2f us/wake)\n",
           ROUNDS, ROUNDS * 2,
           (double)dt / (double)ROUNDS / 1000.0,
           (double)dt / (double)(ROUNDS * 2) / 1000.0);
}

static void probe_clonefile(void) {
    printf("=== [clonefile] (1000-file mock prefix APFS clonefile + write isolation) ===\n");
    char root[] = "/tmp/amphora-clone-probe-XXXXXX";
    if (!mkdtemp(root)) {
        perror("mkdtemp");
        return;
    }
    char src[512], dst[512], fpath[600];
    snprintf(src, sizeof(src), "%s/template.noindex", root);
    snprintf(dst, sizeof(dst), "%s/prefix-001.noindex", root);
    mkdir(src, 0755);
    char sub[560];
    snprintf(sub, sizeof(sub), "%s/system32", src);
    mkdir(sub, 0755);
    for (int i = 0; i < 1000; i++) {
        snprintf(fpath, sizeof(fpath), "%s/mod_%04d.dll", sub, i);
        int fd = open(fpath, O_CREAT | O_WRONLY | O_TRUNC, 0644);
        if (fd >= 0) {
            const char msg[] = "ORIG";
            (void)write(fd, msg, 4);
            close(fd);
        }
    }

    uint64_t t0 = now_ns();
    int rc = clonefile(src, dst, 0);
    uint64_t dt = now_ns() - t0;
    if (rc != 0) {
        printf("clonefile FAILED: errno=%d (%s)\n", errno, strerror(errno));
    } else {
        /* Mutate cloned file and check source isolation */
        char dst_f[600], src_f[600];
        snprintf(dst_f, sizeof(dst_f), "%s/system32/mod_0000.dll", dst);
        snprintf(src_f, sizeof(src_f), "%s/system32/mod_0000.dll", src);
        int fd = open(dst_f, O_WRONLY | O_TRUNC);
        if (fd >= 0) { (void)write(fd, "MOD!", 4); close(fd); }
        char buf[8] = {0};
        fd = open(src_f, O_RDONLY);
        if (fd >= 0) { (void)read(fd, buf, 4); close(fd); }
        printf("clonefile(1000 files) OK in %.3f ms; source untouched=%s (\"%s\")\n",
               (double)dt / 1e6, strcmp(buf, "ORIG") == 0 ? "PASS" : "FAIL", buf);
    }

    char cmd[640];
    snprintf(cmd, sizeof(cmd), "rm -rf '%s'", root);
    (void)system(cmd);
}

int main(int argc, char **argv) {
    const char *mode = (argc > 1) ? argv[1] : "all";
    if (strcmp(mode, "child4k") == 0) {
        printf("4k child ALIVE: getpagesize()=%d\n", getpagesize());
        probe_va();
        probe_tso();
        return 0;
    }
    if (strcmp(mode, "all") == 0 || strcmp(mode, "info") == 0) probe_info();
    if (strcmp(mode, "all") == 0 || strcmp(mode, "x18") == 0) probe_x18();
    if (strcmp(mode, "all") == 0 || strcmp(mode, "jit") == 0) probe_jit();
    if (strcmp(mode, "all") == 0 || strcmp(mode, "va") == 0) probe_va();
    if (strcmp(mode, "all") == 0 || strcmp(mode, "tso") == 0) probe_tso();
    if (strcmp(mode, "all") == 0 || strcmp(mode, "4k") == 0) probe_4k(argv[0]);
    if (strcmp(mode, "all") == 0 || strcmp(mode, "sync") == 0) probe_sync();
    if (strcmp(mode, "all") == 0 || strcmp(mode, "clonefile") == 0) probe_clonefile();
    return 0;
}
