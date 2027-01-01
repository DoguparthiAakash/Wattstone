/*
 * /init for the graphical test in the JavaScript model: uses the FPU, draws
 * on the screen and reports keyboard and pointer events on the serial
 * console. Raw system calls, no C library.
 */
#define SYS_openat     56
#define SYS_read       63
#define SYS_write      64
#define SYS_exit       93
#define SYS_nanosleep 101
#define SYS_fsync      82
#define SYS_clone     220
#define SYS_execve    221
#define SYS_lseek      62
#define SYS_wait4     260
#define SIGCHLD        17
#define O_RDWR          2
#define O_NONBLOCK   2048

static long syscall4(long n, long a, long b, long c, long d)
{
    register long a0 __asm__("a0") = a;
    register long a1 __asm__("a1") = b;
    register long a2 __asm__("a2") = c;
    register long a3 __asm__("a3") = d;
    register long a7 __asm__("a7") = n;
    __asm__ volatile ("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a7) : "memory");
    return a0;
}
#define syscall(n, a, b, c, d) syscall4(n, (long)(a), (long)(b), (long)(c), (long)(d))

static void print(const char *s)
{
    long n = 0;
    while (s[n]) n++;
    syscall(SYS_write, 1, s, n, 0);
}

static void number(long v)
{
    char text[24], *p = text + sizeof text;
    unsigned long u = v < 0 ? -v : v;
    *--p = 0;
    do *--p = '0' + u % 10; while (u /= 10);
    if (v < 0) *--p = '-';
    print(" ");
    print(p);
}

static void pause_ms(long ms)
{
    long t[2] = {ms / 1000, ms % 1000 * 1000000};
    syscall(SYS_nanosleep, t, 0, 0, 0);
}

static void stop(const char *message)
{
    print(message);
    for (;;) pause_ms(3600000);                   /* init must not exit */
}

static void check(int ok, const char *what)
{
    if (!ok) {
        print("wattstone-desktop: FAIL ");
        stop(what);
    }
}

struct event { long sec, usec; unsigned short type, code; int value; };

void _start(void)
{
    /* Floating point must survive another process using the registers. */
    volatile double x = 2.0;
    double sum = x * 1.5;
    long child = syscall(SYS_clone, SIGCHLD, 0, 0, 0);
    check(child >= 0, "fork\n");
    if (child == 0) {
        volatile double other = 1000.0;
        double y = other / 3.0;
        pause_ms(10);
        syscall(SYS_exit, y > 333.0 && y < 334.0 ? 0 : 1, 0, 0, 0);
    }
    int status = -1;
    pause_ms(5);
    check(syscall(SYS_wait4, child, &status, 0, 0) == child && status == 0, "child float\n");
    check(sum + x == 5.0, "float\n");
    print("wattstone-desktop: fpu ok\n");

    /* A hard disk, if there is a writable one: write, flush, read back. */
    long disk = syscall(SYS_openat, -100, "/dev/vda", O_RDWR, 0);
    static unsigned char block[4096], back[4096];
    for (int i = 0; i < 4096; i++) block[i] = i * 7 + 1;
    if (disk >= 0 && syscall(SYS_lseek, disk, 1 << 20, 0, 0) == 1 << 20 &&
        syscall(SYS_write, disk, block, 4096, 0) == 4096 && syscall(SYS_fsync, disk, 0, 0, 0) == 0) {
        check(syscall(SYS_lseek, disk, 1 << 20, 0, 0) == 1 << 20 &&
              syscall(SYS_read, disk, back, 4096, 0) == 4096 && back[4095] == block[4095], "disk read back\n");
        print("wattstone-desktop: disk written\n");
    }

    /* The AI library's test, as its own program. */
    child = syscall(SYS_clone, SIGCHLD, 0, 0, 0);
    check(child >= 0, "fork\n");
    if (child == 0) {
        static char *const arguments[] = {"/wsai_test", 0};
        syscall(SYS_execve, "/wsai_test", arguments, 0, 0);
        syscall(SYS_exit, 1, 0, 0, 0);
    }
    check(syscall(SYS_wait4, child, &status, 0, 0) == child && status == 0, "wsai\n");

    /* Text and a red, green and blue bar on the screen (the first console). */
    long tty = syscall(SYS_openat, -100, "/dev/tty1", O_RDWR, 0);
    check(tty >= 0, "no /dev/tty1\n");
    static const char picture[] =
        "\033[2J\033[HWattstone screen test: the quick brown fox jumps over the lazy dog.\r\n"
        "\033[45;1H\033[41m                                        "
        "\033[42m                                        "
        "\033[44m                                        \033[0m\033[3;1H";
    check(syscall(SYS_write, tty, picture, sizeof picture - 1, 0) == sizeof picture - 1, "draw\n");

    long input[2];
    input[0] = syscall(SYS_openat, -100, "/dev/input/event0", O_NONBLOCK, 0);
    input[1] = syscall(SYS_openat, -100, "/dev/input/event1", O_NONBLOCK, 0);
    check(input[0] >= 0 && input[1] >= 0, "no input devices\n");
    print("wattstone-desktop: ready\n");

    int released = 0;
    while (!released) {
        for (int d = 0; d < 2; d++) {
            struct event e;
            while (syscall(SYS_read, input[d], &e, sizeof e, 0) == sizeof e) {
                if (e.type == 0) continue;        /* sync */
                print("wattstone-input:");
                number(e.type); number(e.code); number(e.value);
                print("\n");
                if (e.type == 1 && e.code == 0x110 && e.value == 0) released = 1;
            }
        }
        pause_ms(10);
    }
    stop("wattstone-desktop: done\n");
}
