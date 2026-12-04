#define _GNU_SOURCE
#include "CWayland.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>

int mado_wl_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags == -1 ? -1 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

int mado_wl_clip_pipe(int fds[2]) {
    if (pipe2(fds, O_CLOEXEC) < 0) return -1;
    if (mado_wl_nonblocking(fds[0]) == 0) return 0;
    int failure = errno;
    close(fds[0]);
    close(fds[1]);
    errno = failure;
    return -1;
}

ssize_t mado_wl_clip_write(int fd, const void *bytes, size_t count) {
    // A clipboard recipient may close its pipe between poll() and write().
    sigset_t blocked, previous, pending;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGPIPE);
    int error = pthread_sigmask(SIG_BLOCK, &blocked, &previous);
    if (error != 0) { errno = error; return -1; }
    sigpending(&pending);
    int already_pending = sigismember(&pending, SIGPIPE);
    ssize_t written = write(fd, bytes, count);
    int failure = errno;
    if (written < 0 && failure == EPIPE && !already_pending) {
        struct timespec immediate = {0, 0};
        while (sigtimedwait(&blocked, NULL, &immediate) < 0 && errno == EINTR) {}
    }
    pthread_sigmask(SIG_SETMASK, &previous, NULL);
    errno = failure;
    return written;
}
