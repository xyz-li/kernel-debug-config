#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/personality.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <unistd.h>

static void probe(const char *name, unsigned long value) {
    errno = 0;
    long result = syscall(SYS_personality, value);
    if (result >= 0) {
        printf("personality(%s): success, previous=0x%lx\n", name, result);
    } else {
        printf("personality(%s): -1, errno=%d (%s)\n", name, errno,
               strerror(errno));
    }
}

int main(int argc, char **argv) {
    if (argc > 2 || (argc == 2 && strcmp(argv[1], "--loop") != 0)) {
        fprintf(stderr, "usage: %s [--loop]\n", argv[0]);
        return 2;
    }
    // Keep output visible while runsc is attached to a pipe or debugger.
    setvbuf(stdout, NULL, _IONBF, 0);

    struct utsname uts;
    if (uname(&uts) != 0) {
        perror("uname");
        return 1;
    }
    printf("kernel release: %s\n", uts.release);

    do {
        // Supported: set a no-op personality, then read it back.
        probe("PER_BSD [supported no-op]", PER_BSD);
        probe("query", 0xffffffffUL);

        // Unsupported by gVisor: a flag that changes the ASLR policy.
        probe("ADDR_NO_RANDOMIZE [unsupported]", ADDR_NO_RANDOMIZE);
        probe("query after rejected call", 0xffffffffUL);
        if (argc == 2) {
            sleep(2);
        }
    } while (argc == 2);
    return 0;
}
