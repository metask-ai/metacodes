#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

extern uint32_t __start___sancov_guards[] __attribute__((weak));
extern uint32_t __stop___sancov_guards[] __attribute__((weak));

__thread uintptr_t __sancov_lowest_stack;

static int claimed;
static uint64_t *slots;

__attribute__((no_sanitize("coverage"))) static void open_slots(void) {
    if (__atomic_exchange_n(&claimed, 1, __ATOMIC_ACQ_REL) != 0) return;
    const char *dir = getenv("METACODES_TTY_COVERAGE_DIR");
    if (dir == NULL || __start___sancov_guards == NULL) return;
    size_t count = (size_t)(__stop___sancov_guards - __start___sancov_guards);
    char path[4096];
    if (snprintf(path, sizeof path, "%s/%d.pcs", dir, (int)getpid()) >= (int)sizeof path) return;
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    if (ftruncate(fd, (off_t)(count * sizeof(uint64_t))) != 0) {
        close(fd);
        return;
    }
    void *mapped = mmap(NULL, count * sizeof(uint64_t), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (mapped != MAP_FAILED) __atomic_store_n(&slots, (uint64_t *)mapped, __ATOMIC_RELEASE);
}

__attribute__((no_sanitize("coverage"), constructor)) static void start_recording(void) { open_slots(); }

__attribute__((no_sanitize("coverage"))) void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *stop) {
    (void)start;
    (void)stop;
}

__attribute__((no_sanitize("coverage"))) void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
    uint64_t *recorded = __atomic_load_n(&slots, __ATOMIC_ACQUIRE);
    if (recorded == NULL) {
        open_slots();
        recorded = __atomic_load_n(&slots, __ATOMIC_ACQUIRE);
        if (recorded == NULL) return;
    }
    size_t index = (size_t)(guard - __start___sancov_guards);
    if (recorded[index] == 0) recorded[index] = (uint64_t)(uintptr_t)__builtin_return_address(0);
}
