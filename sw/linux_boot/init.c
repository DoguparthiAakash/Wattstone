/*
 * The first user program: /init in the built-in RAM disk. It uses raw system
 * calls (no C library) to check that processes, memory and timers work, then
 * reports on the console. The testbench watches for the last line.
 */
#define SYS_openat     56
#define SYS_lseek      62
#define SYS_read       63
#define SYS_write      64
#define SYS_exit       93
#define SYS_nanosleep 101
#define SYS_getpid    172
#define SYS_clone     220
#define SYS_mmap      222
#define SYS_wait4     260
#define SIGCHLD        17

static long syscall6(long n, long a, long b, long c, long d, long e, long f)
{
    register long a0 __asm__("a0") = a;
    register long a1 __asm__("a1") = b;
    register long a2 __asm__("a2") = c;
    register long a3 __asm__("a3") = d;
    register long a4 __asm__("a4") = e;
    register long a5 __asm__("a5") = f;
    register long a7 __asm__("a7") = n;
    __asm__ volatile ("ecall" : "+r"(a0)
                      : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5), "r"(a7)
                      : "memory");
    return a0;
}
#define syscall(n, a, b, c, d) syscall6(n, (long)(a), (long)(b), (long)(c), (long)(d), 0, 0)

static void print(const char *s)
{
    long n = 0;
    while (s[n]) n++;
    syscall(SYS_write, 1, s, n, 0);
}

static void stop(const char *message)
{
    print(message);
    for (;;) {
        long forever[2] = {3600, 0};
        syscall(SYS_nanosleep, forever, 0, 0, 0);   /* init must not exit */
    }
}

static void check(int ok, const char *what)
{
    if (!ok) {
        print("wattstone-init: FAIL ");
        stop(what);
    }
}

void _start(void)
{
    print("wattstone-init: running in user space\n");
    check(syscall(SYS_getpid, 0, 0, 0, 0) == 1, "pid\n");

    /* Fresh memory is faulted in page by page. */
    long size = 256 * 4096;
    unsigned char *m = (unsigned char *)syscall6(SYS_mmap, 0, size, 3 /* rw */,
                                                 0x22 /* private, anonymous */, -1, 0);
    check((long)m > 0, "mmap\n");
    for (long i = 0; i < size; i += 4096) m[i] = (unsigned char)(i >> 12);

    /* A child gets a copy; its writes must not reach the parent. */
    long child = syscall(SYS_clone, SIGCHLD, 0, 0, 0);
    check(child >= 0, "fork\n");
    if (child == 0) {
        for (long i = 0; i < size; i += 4096) m[i] ^= 0xFF;
        syscall(SYS_exit, 42, 0, 0, 0);
    }
    int status = 0;
    check(syscall(SYS_wait4, child, &status, 0, 0) == child, "wait\n");
    check((status >> 8 & 0xFF) == 42, "child status\n");
    for (long i = 0; i < size; i += 4096)
        check(m[i] == (unsigned char)(i >> 12), "copy-on-write\n");

    long pause[2] = {0, 20 * 1000 * 1000};          /* 20 ms */
    check(syscall(SYS_nanosleep, pause, 0, 0, 0) == 0, "sleep\n");

    /* With a CD image attached (JavaScript model only), read its signature. */
    long disk = syscall(SYS_openat, -100 /* AT_FDCWD */, "/dev/vda", 0, 0);
    if (disk >= 0) {
        unsigned char sector[512];
        check(syscall(SYS_lseek, disk, 16 * 2048, 0, 0) == 16 * 2048, "disk seek\n");
        check(syscall(SYS_read, disk, sector, sizeof sector, 0) == sizeof sector, "disk read\n");
        check(sector[1] == 'C' && sector[2] == 'D' && sector[5] == '1', "disk data\n");
        print("wattstone-init: disk read ok\n");
    }

    stop("wattstone-init: done\n");
}
