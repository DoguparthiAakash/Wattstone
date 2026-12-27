/*
 * /init for the graphical test in the JavaScript model: uses the FPU, draws
 * on the framebuffer and reports keyboard and pointer events on the serial
 * console. Raw system calls, no C library.
 */
#define SYS_mount      40
#define SYS_openat     56
#define SYS_lseek      62
#define SYS_read       63
#define SYS_write      64
#define SYS_exit       93
#define SYS_nanosleep 101
#define SYS_clone     220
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

    /* Let the drivers' own device nodes appear in /dev. */
    syscall(SYS_mount, "devtmpfs", "/dev", "devtmpfs", 0);

    /* A red, green and blue bar near the bottom of the screen. */
    long fb = syscall(SYS_openat, -100, "/dev/fb0", O_RDWR, 0);
    if (fb < 0) {
        print("wattstone-desktop: error");
        number(fb);
        print("\n");
    }
    check(fb >= 0, "no /dev/fb0\n");
    static unsigned int line[1024];
    for (int i = 0; i < 1024; i++)
        line[i] = i < 341 ? 0xFF0000 : i < 682 ? 0x00FF00 : 0x0000FF;
    check(syscall(SYS_lseek, fb, 700 * sizeof line, 0, 0) == 700 * sizeof line, "seek\n");
    for (int i = 0; i < 16; i++)
        check(syscall(SYS_write, fb, line, sizeof line, 0) == sizeof line, "draw\n");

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
