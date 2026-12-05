#include <unistd.h>
#include <fcntl.h>

__attribute__((constructor))
static void ly_diag_write(void) {
    const char *path = "/var/mobile/Library/Caches/ly_diag.txt";
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        const char msg[] = "LY-DIAG-SKIP-LIBVAL\n";
        write(fd, msg, sizeof(msg) - 1);
        close(fd);
    }
}
