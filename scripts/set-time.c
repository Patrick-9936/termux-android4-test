/* Tiny static ARMv7 helper: settimeofday(epoch, NULL) as root.
 * The API 17 emulator has no working RTC and boots at 1970-01-01, which makes
 * TLS certificates "not yet valid"; the harness sets the guest clock to the
 * GitHub runner's UTC epoch before HTTPS/apt tests. */
typedef unsigned int u32;

static long sys3(long n, long a, long b) {
    register long r0 asm("r0") = a;
    register long r1 asm("r1") = b;
    register long r7 asm("r7") = n;
    asm volatile("svc #0" : "+r"(r0) : "r"(r1), "r"(r7) : "memory", "cc");
    return r0;
}

static void err(const char *s) {
    long n = 0;
    while (s[n]) n++;
    sys3(4, 2, (long)s); /* not reached fully, fine for diagnostics */
}

void cstart(u32 *sp) {
    u32 argc = sp[0];
    char **argv = (char **)(sp + 1);
    if (argc < 2) {
        sys3(4, 2, (long)"usage: set-time EPOCH_SECONDS\n");
        sys3(1, 2, 0);
        for (;;) {}
    }
    const char *s = argv[1];
    long v = 0;
    while (*s >= '0' && *s <= '9') { v = v * 10 + (*s - '0'); s++; }
    long tv[2];
    tv[0] = v;
    tv[1] = 0;
    sys3(79, (long)tv, 0); /* __NR_settimeofday on ARM EABI */
    sys3(1, 0, 0);         /* exit(0); caller verifies /system/bin/date */
    for (;;) {}
}

__attribute__((naked, used)) void _start(void) {
    asm volatile("mov r0, sp\n\tbl cstart\n");
}
