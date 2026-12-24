#ifndef CTMTPROCESS_H
#define CTMTPROCESS_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    int error;
    int code;
    int signal;
    int timed_out;
    int output_exceeded;
    int sigkill_escalated;
    int exited_during_grace;
} TMTProcessResult;

void tmt_install_interrupt_handlers(void);
int tmt_interrupted(void);
int tmt_interrupt_signal(void);
int tmt_clone_file(const char *source, const char *destination);
/* Continues a 64-bit FNV-1a hash over `count` bytes. `bytes` may be NULL when `count` is 0. */
uint64_t tmt_fnv1a64(uint64_t hash, const uint8_t *bytes, size_t count);
TMTProcessResult tmt_run_process(const char *command, char *const argv[], char *const envp[],
                                 const char *directory, const char *output, uint64_t timeout_ms,
                                 uint64_t kill_grace_ms);
#endif
