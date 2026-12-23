/* Minimal static ARMv7 helper for API 17 emulator smoke tests.
 * Usage: run-with-groups UID GID G1,G2,... PROG [ARGS...]
 * Must run as root (adb root). Sets supplementary groups (e.g. 3003 inet so
 * Android's paranoid-network / DNS works), setgid/setuid to the app UID, then
 * execs PROG with the original environment. Raw ARM EABI syscalls only. */
typedef unsigned int u32;

static long sys4(long n, long a, long b, long c) {
    register long r0 asm("r0") = a;
    register long r1 asm("r1") = b;
    register long r2 asm("r2") = c;
    register long r7 asm("r7") = n;
    asm volatile("svc #0" : "+r"(r0) : "r"(r1), "r"(r2), "r"(r7) : "memory", "cc");
    return r0;
}

static void err(const char *s) {
    long n = 0;
    while (s[n]) n++;
    sys4(4, 2, (long)s, n);
}

static long parse_dec(const char *s) {
    long v = 0;
    while (*s >= '0' && *s <= '9') { v = v * 10 + (*s - '0'); s++; }
    return v;
}

void cstart(u32 *sp) {
    u32 argc = sp[0];
    char **argv = (char **)(sp + 1);
    char **envp = argv + argc + 1;
    if (argc < 5) {
        err("usage: run-with-groups UID GID G1,G2,... PROG [ARGS...]\n");
        sys4(1, 127, 0, 0);
        for (;;) {}
    }
    long uid = parse_dec(argv[1]);
    long gid = parse_dec(argv[2]);
    u32 gids[32];
    int ng = 0;
    gids[ng++] = (u32)gid;
    const char *p = argv[3];
    while (*p && ng < 32) {
        long g = 0;
        while (*p >= '0' && *p <= '9') { g = g * 10 + (*p - '0'); p++; }
        int dup = 0;
        for (int i = 0; i < ng; i++) if (gids[i] == (u32)g) dup = 1;
        if (!dup && g > 0) gids[ng++] = (u32)g;
        if (*p == ',') p++;
        else if (*p) break;
    }
    if (sys4(206, ng, (long)gids, 0) != 0) { /* setgroups32 */
        err("run-with-groups: setgroups failed\n");
    }
    if (sys4(214, gid, 0, 0) != 0) { /* setgid32 */
        err("run-with-groups: setgid failed\n");
    }
    if (sys4(213, uid, 0, 0) != 0) { /* setuid32 */
        err("run-with-groups: setuid failed\n");
    }
    sys4(11, (long)argv[4], (long)(argv + 4), (long)envp); /* execve */
    err("run-with-groups: execve failed\n");
    sys4(1, 127, 0, 0);
    for (;;) {}
}

__attribute__((naked, used)) void _start(void) {
    asm volatile("mov r0, sp\n\tbl cstart\n");
}
