#define _GNU_SOURCE
#include "CTMTProcess.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <limits.h>
#include <libproc.h>
#include <sys/clonefile.h>
#include <sys/proc.h>
#else
#include <dirent.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#endif

static volatile sig_atomic_t interrupted;
static void mark_interrupted(int signal_number) { interrupted = signal_number; }

// Hashing a whole executable byte by byte takes seconds in unoptimized Swift, but not in unoptimized C.
uint64_t tmt_fnv1a64(uint64_t hash, const uint8_t *bytes, size_t count) {
    for (size_t i = 0; i < count; i++) hash = (hash ^ bytes[i]) * UINT64_C(0x100000001b3);
    return hash;
}

void tmt_install_interrupt_handlers(void) {
    signal(SIGPIPE, SIG_IGN);
    struct sigaction action = {0};
    action.sa_handler = mark_interrupted;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigset_t unblock;
    sigemptyset(&unblock);
    sigaddset(&unblock, SIGINT);
    sigaddset(&unblock, SIGTERM);
    pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);
}

int tmt_interrupted(void) { return interrupted != 0; }
int tmt_interrupt_signal(void) { return (int)interrupted; }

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

typedef struct {
    pid_t pid;
    uint64_t start_sec;
    uint64_t start_usec;
} TrackedProcess;

typedef struct {
    TrackedProcess *items;
    int count;
    int capacity;
} TrackedList;

static void tracked_add(TrackedList *list, pid_t pid, const struct proc_bsdinfo *info) {
    for (int i = 0; i < list->count; ++i) {
        if (list->items[i].pid == pid &&
            list->items[i].start_sec == info->pbi_start_tvsec &&
            list->items[i].start_usec == info->pbi_start_tvusec) {
            return;
        }
    }
    if (list->count >= list->capacity) {
        int next = list->capacity == 0 ? 16 : list->capacity * 2;
        if (next > 4096) return;
        TrackedProcess *grown = realloc(list->items, (size_t)next * sizeof(*grown));
        if (!grown) return;
        list->items = grown;
        list->capacity = next;
    }
    list->items[list->count].pid = pid;
    list->items[list->count].start_sec = info->pbi_start_tvsec;
    list->items[list->count].start_usec = info->pbi_start_tvusec;
    list->count += 1;
}

static void record_descendants(pid_t parent, const struct proc_bsdinfo *parent_info, pid_t group, int include_same_group, TrackedList *tracked) {
    const int max_count = INT_MAX / (int)sizeof(pid_t);
    int count = proc_listchildpids(parent, NULL, 0);
    if (count <= 0 || count > max_count - 8) return;
    int capacity = count + 8;
    pid_t *children = malloc((size_t)capacity * sizeof(*children));
    if (!children) return;
    count = proc_listchildpids(parent, children, capacity * (int)sizeof(*children));
    if (count > capacity) count = capacity;
    for (int index = 0; index < count; ++index) {
        if (!process_is_current(parent, parent_info)) break;
        pid_t pid = children[index];
        struct proc_bsdinfo info;
        if (pid <= 0 || !process_info(pid, &info) || info.pbi_ppid != (uint32_t)parent) continue;
        if (include_same_group || info.pbi_pgid != (uint32_t)group) tracked_add(tracked, pid, &info);
        record_descendants(pid, &info, group, include_same_group, tracked);
    }
    free(children);
}

static void record_detached_descendants(pid_t parent, const struct proc_bsdinfo *parent_info, pid_t group, TrackedList *tracked) {
    record_descendants(parent, parent_info, group, 0, tracked);
}

static int any_tracked_alive(const TrackedList *tracked) {
    for (int i = 0; i < tracked->count; ++i) {
        struct proc_bsdinfo actual;
        if (process_info(tracked->items[i].pid, &actual) &&
            actual.pbi_start_tvsec == tracked->items[i].start_sec &&
            actual.pbi_start_tvusec == tracked->items[i].start_usec) {
            return 1;
        }
    }
    return 0;
}

static void kill_tracked_detached(const TrackedList *tracked) {
    for (int i = tracked->count - 1; i >= 0; --i) {
        struct proc_bsdinfo actual;
        if (process_info(tracked->items[i].pid, &actual) &&
            actual.pbi_start_tvsec == tracked->items[i].start_sec &&
            actual.pbi_start_tvusec == tracked->items[i].start_usec) {
            kill(tracked->items[i].pid, SIGKILL);
        }
    }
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

static int group_has_other_live_members(pid_t group, pid_t leader) {
    errno = 0;
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)group, NULL, 0);
    if (bytes < 0 || (bytes == 0 && errno != 0)) return 1;
    if (bytes == 0) return 0;
    int capacity = (bytes / (int)sizeof(pid_t)) + 8;
    if (capacity <= 0) return 1;
    pid_t *pids = malloc((size_t)capacity * sizeof(*pids));
    if (!pids) return 1;
    errno = 0;
    int actual_bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)group, pids, capacity * (int)sizeof(pid_t));
    if (actual_bytes < 0 || (actual_bytes == 0 && errno != 0)) {
        free(pids);
        return 1;
    }
    int count = actual_bytes / (int)sizeof(pid_t);
    if (count >= capacity) {
        // Buffer may have been truncated; conservatively treat as still having members.
        free(pids);
        return 1;
    }
    int found = 0;
    for (int i = 0; i < count; ++i) {
        pid_t pid = pids[i];
        if (pid <= 0 || pid == leader) continue;
        struct proc_bsdinfo info;
        if (process_info(pid, &info)) {
            if (info.pbi_status != SZOMB) {
                found = 1;
                break;
            }
        } else if (kill(pid, 0) == 0 || errno != ESRCH) {
            // Could not inspect process info, and it is not confirmed gone.
            found = 1;
            break;
        }
    }
    free(pids);
    return found;
}
#else
typedef struct {
    pid_t pid;
    pid_t ppid;
    pid_t pgid;
    char state;
    long num_threads;
    // Field 22 of /proc/<pid>/stat: together with the PID it identifies a process across PID reuse.
    unsigned long long start_time;
} ProcessStat;

typedef struct {
    ProcessStat *items;
    int count;
    int capacity;
} ProcessList;

// Returns 1 when the record was read, 0 when the process is gone, and -1 when it exists but could not be inspected.
static int process_stat(pid_t pid, ProcessStat *record) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
    FILE *f = fopen(path, "re");
    if (!f) return errno == ENOENT || errno == ESRCH ? 0 : -1;
    char buf[1024];
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    int read_err = ferror(f);
    fclose(f);
    if (read_err || n == 0) {
        return kill(pid, 0) == 0 || errno != ESRCH ? -1 : 0;
    }
    buf[n] = '\0';
    // The command name may contain spaces and parentheses, so parse from the last closing one.
    char *rparen = strrchr(buf, ')');
    if (!rparen || rparen[1] != ' ' || rparen[2] == '\0' || rparen[3] != ' ') return -1;
    long ppid = 0, pgid = 0, num_threads = 1;
    unsigned long long start_time = 0;
    int parsed = sscanf(
        rparen + 4,
        "%ld %ld %*d %*d %*d %*u %*u %*u %*u %*u %*u %*u %*d %*d %*d %*d %ld %*d %llu",
        &ppid, &pgid, &num_threads, &start_time
    );
    if (parsed != 4) return -1;
    record->pid = pid;
    record->ppid = (pid_t)ppid;
    record->pgid = (pid_t)pgid;
    record->state = rparen[2];
    record->num_threads = num_threads;
    record->start_time = start_time;
    return 1;
}

static int stat_is_live(const ProcessStat *record) {
    if (record->state == 'X') return 0;
    // A zombie leader can still have running threads.
    return record->state != 'Z' || record->num_threads > 1;
}

static int process_is_current(const ProcessStat *expected) {
    ProcessStat actual;
    return process_stat(expected->pid, &actual) == 1 && actual.start_time == expected->start_time &&
        stat_is_live(&actual);
}

static int list_append(ProcessList *list, const ProcessStat *record, int limit) {
    if (list->count >= list->capacity) {
        int next = list->capacity == 0 ? 64 : list->capacity * 2;
        if (next > limit) return 0;
        ProcessStat *grown = realloc(list->items, (size_t)next * sizeof(*grown));
        if (!grown) return 0;
        list->items = grown;
        list->capacity = next;
    }
    list->items[list->count++] = *record;
    return 1;
}

static int list_contains(const ProcessList *list, const ProcessStat *record) {
    for (int i = 0; i < list->count; ++i) {
        if (list->items[i].pid == record->pid && list->items[i].start_time == record->start_time) return 1;
    }
    return 0;
}

// Reads the numeric entries of /proc. Unlike macOS there is no unprivileged call that lists the children of one process.
static void snapshot_processes(ProcessList *all) {
    all->count = 0;
    DIR *dir = opendir("/proc");
    if (!dir) return;
    struct dirent *ent;
    while ((ent = readdir(dir))) {
        char *end = NULL;
        long pid = strtol(ent->d_name, &end, 10);
        ProcessStat record;
        if (!end || *end != '\0' || pid <= 0 || process_stat((pid_t)pid, &record) != 1) continue;
        if (!list_append(all, &record, 1 << 20)) break;
    }
    closedir(dir);
}

// Adds every live descendant of the leader, or of an already tracked process, that moved to another process group.
// Tracked processes stay roots of the search because an orphan is reparented and is no longer below the leader.
static void record_detached_descendants(const ProcessStat *leader, ProcessList *tracked) {
    ProcessList all = {0};
    ProcessList family = {0};
    snapshot_processes(&all);
    for (int i = 0; i < all.count; ++i) {
        const ProcessStat *record = &all.items[i];
        int is_leader = record->pid == leader->pid && record->start_time == leader->start_time;
        if (is_leader || list_contains(tracked, record)) list_append(&family, record, 1 << 20);
    }
    // The family grows while it is scanned, so this visits the whole tree in breadth-first order.
    for (int parent = 0; parent < family.count; ++parent) {
        pid_t parent_pid = family.items[parent].pid;
        for (int i = 0; i < all.count; ++i) {
            const ProcessStat *record = &all.items[i];
            if (record->ppid != parent_pid || list_contains(&family, record)) continue;
            if (!list_append(&family, record, 1 << 20)) break;
            if (record->pgid != leader->pid && stat_is_live(record)) list_append(tracked, record, 4096);
        }
    }
    free(family.items);
    free(all.items);
}

static int any_tracked_alive(const ProcessList *tracked) {
    for (int i = 0; i < tracked->count; ++i) {
        if (process_is_current(&tracked->items[i])) return 1;
    }
    return 0;
}

static void signal_tracked(const ProcessList *tracked, int from, int signal_number) {
    for (int i = tracked->count - 1; i >= from; --i) {
        const ProcessStat *item = &tracked->items[i];
        if (!process_is_current(item)) continue;
#if defined(SYS_pidfd_open) && defined(SYS_pidfd_send_signal)
        int pidfd = (int)syscall(SYS_pidfd_open, item->pid, 0);
        if (pidfd >= 0) {
            if (process_is_current(item)) {
                (void)syscall(SYS_pidfd_send_signal, pidfd, signal_number, NULL, 0);
            }
            close(pidfd);
            continue;
        }
        if (errno != ENOSYS && errno != EPERM) continue;
#endif
        if (process_is_current(item)) kill(item->pid, signal_number);
    }
}

// Stops detached descendants before looking for their children, so none of them can fork between the scan and SIGKILL.
static void kill_detached_descendants(const ProcessStat *leader, ProcessList *tracked) {
    // Nothing was seen outside the group, and the children of an exited leader are already reparented.
    if (tracked->count == 0 && !process_is_current(leader)) return;
    int stopped = 0;
    for (int pass = 0; pass < 16; ++pass) {
        signal_tracked(tracked, stopped, SIGSTOP);
        stopped = tracked->count;
        record_detached_descendants(leader, tracked);
        if (tracked->count == stopped) break;
    }
    signal_tracked(tracked, 0, SIGKILL);
}

static int group_has_other_live_members(pid_t group, pid_t leader) {
    DIR *dir = opendir("/proc");
    if (!dir) return 1;
    int found = 0;
    struct dirent *ent;
    for (;;) {
        errno = 0;
        ent = readdir(dir);
        if (!ent) {
            if (errno != 0) found = 1;
            break;
        }
        char *end = NULL;
        long pid_val = strtol(ent->d_name, &end, 10);
        if (!end || *end != '\0' || pid_val <= 0 || (pid_t)pid_val == leader) continue;
        ProcessStat record;
        int status = process_stat((pid_t)pid_val, &record);
        if (status == 0) continue;
        // A process that cannot be inspected is treated as a live member.
        if (status < 0 || (record.pgid == group && stat_is_live(&record))) {
            found = 1;
            break;
        }
    }
    closedir(dir);
    return found;
}
#endif

TMTProcessResult tmt_run_process(const char *command, char *const argv[], char *const envp[],
                                 const char *directory, const char *output, uint64_t timeout_ms,
                                 uint64_t kill_grace_ms) {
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
        for (int attempt = 0; attempt < 10; ++attempt) {
            // Setup and ETXTBSY retries can outlive the check at entry.
            if (interrupted) {
                result.error = EINTR;
                break;
            }
            result.error = posix_spawnp(&child, command, &actions, &attrs, argv, envp);
            if (result.error != ETXTBSY) break;
            struct timespec retry_wait = {.tv_nsec = 10000000};
            nanosleep(&retry_wait, NULL);
        }
        if (!result.error) {
            const uint64_t max_output_bytes = 64ULL * 1024 * 1024;
            uint64_t start = elapsed_ms();
            int status = 0;
            struct timespec short_wait = {.tv_nsec = 2000000};
#ifdef __APPLE__
            TrackedList tracked = {0};
            struct proc_bsdinfo initial_leader;
            int has_leader = process_info(child, &initial_leader);
            int poll_ticks = 0;
#else
            ProcessList tracked = {0};
            ProcessStat leader;
            int has_leader = process_stat(child, &leader) == 1;
            uint64_t next_scan = start + 50;
#endif
            int leader_exited = 0;
            int exited_during_grace = 0;
            for (;;) {
                siginfo_t info = {0};
                int pending = waitid(P_PID, child, &info, WEXITED | WNOHANG | WNOWAIT);
                if (pending == 0 && info.si_pid == child) break;
                if (pending < 0 && errno != EINTR) {
                    result.error = errno;
                    break;
                }
                struct stat log_stat;
                int exceeded = (fstat(log, &log_stat) == 0 && (uint64_t)log_stat.st_size > max_output_bytes);
                if (exceeded || elapsed_ms() - start >= timeout_ms || interrupted) {
                    if (exceeded) result.output_exceeded = 1;
                    else if (interrupted) result.error = EINTR;
                    else result.timed_out = 1;
                    if (!exceeded && kill_grace_ms > 0) {
#ifdef __APPLE__
                        if (has_leader && process_is_current(child, &initial_leader)) {
                            record_descendants(child, &initial_leader, child, 1, &tracked);
                        }
#else
                        if (has_leader) record_detached_descendants(&leader, &tracked);
#endif
                        kill(-child, SIGTERM);
                        uint64_t grace_start = elapsed_ms();
                        int grace_ticks = 0;
                        while (elapsed_ms() - grace_start < kill_grace_ms) {
                            struct stat grace_stat;
                            if (fstat(log, &grace_stat) == 0 && (uint64_t)grace_stat.st_size > max_output_bytes) {
                                result.output_exceeded = 1;
                                break;
                            }
                            if (!leader_exited) {
#ifdef __APPLE__
                                if (has_leader && (grace_ticks % 4 == 0) && process_is_current(child, &initial_leader)) {
                                    record_descendants(child, &initial_leader, child, 1, &tracked);
                                }
#else
                                if (has_leader && grace_ticks % 25 == 24) record_detached_descendants(&leader, &tracked);
#endif
                                siginfo_t grace_info = {0};
                                int grace_pending = waitid(P_PID, child, &grace_info, WEXITED | WNOHANG | WNOWAIT);
                                if (grace_pending == 0 && grace_info.si_pid == child) {
#ifdef __APPLE__
                                    if (has_leader && process_is_current(child, &initial_leader)) {
                                        record_descendants(child, &initial_leader, child, 1, &tracked);
                                    }
#endif
                                    // Keep the leader unreaped (zombie) until cleanup completes so its PID/PGID cannot be reused.
                                    leader_exited = 1;
                                } else if (grace_pending < 0 && errno != EINTR) {
                                    break;
                                }
                            }
                            if (leader_exited) {
                                if (!group_has_other_live_members(child, child)) {
                                    if (!any_tracked_alive(&tracked)) {
                                        exited_during_grace = 1;
                                        break;
                                    }
                                }
                            }
                            grace_ticks += 1;
                            nanosleep(&short_wait, NULL);
                        }
                        if (exited_during_grace) {
                            result.exited_during_grace = 1;
                        } else {
                            result.sigkill_escalated = 1;
                        }
                    }
                    if (!exited_during_grace) {
#ifdef __APPLE__
                        // SwiftPM can launch its test helper in a different group. Find it while the parent is still attached.
                        if (!leader_exited) {
                            kill(-child, SIGSTOP);
                            struct proc_bsdinfo leader;
                            if (process_info(child, &leader)) kill_detached_descendants(child, &leader, child);
                        }
#else
                        // Record helpers in other groups while their parents are still attached.
                        if (has_leader) record_detached_descendants(&leader, &tracked);
                        if (!exceeded && kill_grace_ms == 0) {
                            kill(-child, SIGTERM);
                            struct timespec grace = {.tv_nsec = 100000000};
                            nanosleep(&grace, NULL);
                        }
                        kill(-child, SIGSTOP);
#endif
                    }
                    break;
                }
#ifdef __APPLE__
                if (has_leader && (poll_ticks % 8 == 0) && process_is_current(child, &initial_leader)) {
                    record_detached_descendants(child, &initial_leader, child, &tracked);
                }
                poll_ticks += 1;
#else
                // Remember helpers early: once their parent exits they can no longer be traced back to the leader.
                if (has_leader && elapsed_ms() >= next_scan) {
                    uint64_t scan_start = elapsed_ms();
                    record_detached_descendants(&leader, &tracked);
                    uint64_t scan_end = elapsed_ms();
                    // A full /proc scan is costly on busy hosts; keep it below roughly 5% of the wait.
                    uint64_t pause = (scan_end - scan_start) * 20;
                    next_scan = scan_end + (pause > 50 ? pause : 50);
                }
#endif
                nanosleep(&short_wait, NULL);
            }
            // The leader remains waitable until the group is cleaned up, so its PID/PGID cannot be reused.
#ifdef __APPLE__
            kill_tracked_detached(&tracked);
            free(tracked.items);
#else
            if (has_leader) kill_detached_descendants(&leader, &tracked);
            free(tracked.items);
#endif
            // Always send a final SIGKILL to the process group before reaping the leader so no
            // racing group member can survive even if grace-period enumeration saw an empty group.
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
