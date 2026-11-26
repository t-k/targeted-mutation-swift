#define _GNU_SOURCE
#include "CTMTProcess.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <limits.h>
#include <libproc.h>
#include <sys/clonefile.h>
#endif

static volatile sig_atomic_t interrupted;
static void mark_interrupted(int signal_number) { interrupted = signal_number; }

void tmt_install_interrupt_handlers(void) {
    struct sigaction action = {0};
    action.sa_handler = mark_interrupted;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
}

int tmt_interrupted(void) { return interrupted != 0; }

int tmt_clone_file(const char *source, const char *destination) {
#ifdef __APPLE__
    return clonefile(source, destination, 0);
#else
    (void)source;
    (void)destination;
    return -1;
#endif
}

static uint64_t elapsed_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
}

#ifdef __APPLE__
static int process_info(pid_t pid, struct proc_bsdinfo *info) {
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info)) == sizeof(*info);
}

static int process_is_current(pid_t pid, const struct proc_bsdinfo *expected) {
    struct proc_bsdinfo actual;
    return process_info(pid, &actual) && expected->pbi_start_tvsec == actual.pbi_start_tvsec &&
        expected->pbi_start_tvusec == actual.pbi_start_tvusec;
}

static void kill_detached_descendants(pid_t parent, const struct proc_bsdinfo *parent_info, pid_t group) {
    const int max_count = INT_MAX / (int)sizeof(pid_t);
    int count = proc_listchildpids(parent, NULL, 0);
    if (count <= 0 || count > max_count - 8) return;
    int capacity = count + 8;
    pid_t *children = malloc((size_t)capacity * sizeof(*children));
    if (!children) return;
    for (;;) {
        count = proc_listchildpids(parent, children, capacity * (int)sizeof(*children));
        if (count < capacity) break;
        count = capacity;
        if (capacity > max_count / 2) break;
        int expanded = capacity * 2;
        pid_t *larger = realloc(children, (size_t)expanded * sizeof(*children));
        if (!larger) break;
        children = larger;
        capacity = expanded;
    }
    for (int index = 0; index < count; ++index) {
        if (!process_is_current(parent, parent_info)) break;
        pid_t pid = children[index];
        struct proc_bsdinfo info;
        if (pid <= 0 || !process_info(pid, &info) || info.pbi_ppid != (uint32_t)parent) continue;
        int detached = info.pbi_pgid != (uint32_t)group;
        if (detached) kill(pid, SIGSTOP);
        kill_detached_descendants(pid, &info, group);
        if (detached && process_is_current(pid, &info)) kill(pid, SIGKILL);
    }
    free(children);
}
#endif

TMTProcessResult tmt_run_process(const char *command, char *const argv[], char *const envp[],
                                 const char *directory, const char *output, uint64_t timeout_ms) {
    TMTProcessResult result = {0};
    if (interrupted) {
        result.error = EINTR;
        return result;
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attrs;
    result.error = posix_spawn_file_actions_init(&actions);
    if (result.error) return result;
    result.error = posix_spawnattr_init(&attrs);
    if (result.error) {
        posix_spawn_file_actions_destroy(&actions);
        return result;
    }
    int log = open(output, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (log < 0) {
        result.error = errno;
        posix_spawnattr_destroy(&attrs);
        posix_spawn_file_actions_destroy(&actions);
        return result;
    }
    sigset_t mask;
    sigemptyset(&mask);
    sigset_t defaults;
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGINT);
    sigaddset(&defaults, SIGTERM);
    sigaddset(&defaults, SIGPIPE);

    if (!(result.error = posix_spawn_file_actions_addchdir_np(&actions, directory)) &&
        !(result.error = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)) &&
        !(result.error = posix_spawn_file_actions_adddup2(&actions, log, STDOUT_FILENO)) &&
        !(result.error = posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)) &&
        !(result.error = posix_spawnattr_setpgroup(&attrs, 0)) &&
        !(result.error = posix_spawnattr_setsigmask(&attrs, &mask)) &&
        !(result.error = posix_spawnattr_setsigdefault(&attrs, &defaults)) &&
        !(result.error = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))) {
        pid_t child;
        result.error = posix_spawnp(&child, command, &actions, &attrs, argv, envp);
        if (!result.error) {
            uint64_t start = elapsed_ms();
            int status = 0;
            struct timespec short_wait = {.tv_nsec = 2000000};
            for (;;) {
                siginfo_t info = {0};
                int pending = waitid(P_PID, child, &info, WEXITED | WNOHANG | WNOWAIT);
                if (pending == 0 && info.si_pid == child) break;
                if (pending < 0 && errno != EINTR) {
                    result.error = errno;
                    break;
                }
                if (elapsed_ms() - start >= timeout_ms || interrupted) {
                    result.timed_out = !interrupted;
                    if (interrupted) result.error = EINTR;
#ifdef __APPLE__
                    // SwiftPM can launch its test helper in a different group. Find it while the parent is still attached.
                    kill(-child, SIGSTOP);
                    struct proc_bsdinfo leader;
                    if (process_info(child, &leader)) kill_detached_descendants(child, &leader, child);
#else
                    kill(-child, SIGTERM);
                    struct timespec grace = {.tv_nsec = 100000000};
                    nanosleep(&grace, NULL);
#endif
                    break;
                }
                nanosleep(&short_wait, NULL);
            }
            // The leader remains waitable until the group is cleaned up, so its PID cannot be reused.
            kill(-child, SIGKILL);
            pid_t waited;
            do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
            if (waited < 0 && !result.error) result.error = errno;
            if (waited > 0 && WIFEXITED(status)) result.code = WEXITSTATUS(status);
            if (waited > 0 && WIFSIGNALED(status)) result.signal = WTERMSIG(status);
        }
    }
    close(log);
    posix_spawnattr_destroy(&attrs);
    posix_spawn_file_actions_destroy(&actions);
    return result;
}
