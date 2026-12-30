/* Lets Radiance's AQL backend start under WSL2. It opens /dev/kfd for things WSL has no driver for: sleeping on
 * interrupts, its own SDMA queues and a memory query. Radiance has a fallback for each when the driver says no
 * (polling, copy kernels, its own accounting), but it stops if /dev/kfd is missing or if its first signal has no event.
 * So: hand it a file that refuses every ioctl, and mark that one signal, which only its error callback fires.
 * gcc -O2 -shared -fPIC -o wslkfd.so wslkfd.c   (load with LD_PRELOAD; does nothing if /dev/dxg is missing) */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

typedef struct { uint64_t handle; } sig_t;
static int fake = -1;
static __thread int first_signal;

int open(const char *path, int flags, ...) {
    va_list ap; va_start(ap, flags); int mode = (flags & (O_CREAT | O_TMPFILE)) ? va_arg(ap, int) : 0; va_end(ap);
    if (path && !strcmp(path, "/dev/kfd") && !access("/dev/dxg", F_OK)) {
        fake = (int)syscall(SYS_openat, AT_FDCWD, "/dev/null", O_RDWR | O_CLOEXEC, 0);
        first_signal = 1;
        return fake;
    }
    return (int)syscall(SYS_openat, AT_FDCWD, path, flags, mode);
}

int ioctl(int fd, unsigned long request, ...) {
    va_list ap; va_start(ap, request); void *arg = va_arg(ap, void *); va_end(ap);
    if (fd == fake && fd >= 0) { errno = ENOTTY; return -1; }
    return (int)syscall(SYS_ioctl, fd, request, arg);
}

int hsa_signal_create(int64_t value, uint32_t n, const void *consumers, sig_t *out) {
    static int (*real)(int64_t, uint32_t, const void *, sig_t *);
    if (!real) real = (int (*)(int64_t, uint32_t, const void *, sig_t *))dlsym(RTLD_NEXT, "hsa_signal_create");
    int r = real(value, n, consumers, out);
    if (!r && first_signal) {
        first_signal = 0;
        ((volatile uint64_t *)out->handle)[2] = 1;     /* amd_signal_t.event_mailbox_ptr */
    }
    return r;
}
