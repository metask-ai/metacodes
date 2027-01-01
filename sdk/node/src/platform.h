#ifndef METACODES_NODE_PLATFORM_H
#define METACODES_NODE_PLATFORM_H

#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>

#include "host_api.h"

typedef SRWLOCK mutex_t;
typedef CONDITION_VARIABLE cond_t;
typedef HMODULE library_t;
#define MUTEX_INITIALIZER SRWLOCK_INIT
#define THREAD_RESULT unsigned __stdcall
#define THREAD_DONE 0

static inline void mutex_init(mutex_t *mutex) { InitializeSRWLock(mutex); }
static inline void mutex_destroy(mutex_t *mutex) { (void)mutex; }
static inline void mutex_lock(mutex_t *mutex) { AcquireSRWLockExclusive(mutex); }
static inline void mutex_unlock(mutex_t *mutex) { ReleaseSRWLockExclusive(mutex); }
static inline void cond_init(cond_t *cond) { InitializeConditionVariable(cond); }
static inline void cond_destroy(cond_t *cond) { (void)cond; }
static inline void cond_signal(cond_t *cond) { WakeConditionVariable(cond); }
static inline void cond_broadcast(cond_t *cond) { WakeAllConditionVariable(cond); }
static inline void cond_wait(cond_t *cond, mutex_t *mutex) { SleepConditionVariableSRW(cond, mutex, INFINITE, 0); }
static inline uint64_t monotonic_ms(void) { return GetTickCount64(); }
static inline void cond_wait_ms(cond_t *cond, mutex_t *mutex, uint32_t ms) {
    SleepConditionVariableSRW(cond, mutex, ms, 0);
}

static inline int spawn_detached_thread(unsigned(__stdcall *entry)(void *), void *arg, size_t stack_size) {
    uintptr_t handle = _beginthreadex(NULL, (unsigned)stack_size, entry, arg, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    if (handle == 0) return -1;
    CloseHandle((HANDLE)handle);
    return 0;
}

static inline library_t open_library(const char *path, char *error, size_t error_size) {
    int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    wchar_t *wide = count > 0 ? (wchar_t *)calloc((size_t)count, sizeof(wchar_t)) : NULL;
    if (wide == NULL || !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, count)) {
        free(wide);
        snprintf(error, error_size, "invalid library path %s", path);
        return NULL;
    }
    HMODULE library = LoadLibraryExW(wide, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    DWORD code = GetLastError();
    free(wide);
    if (library == NULL) snprintf(error, error_size, "cannot load %s (Windows error %lu)", path, (unsigned long)code);
    return library;
}

static inline void *library_symbol(library_t library, const char *name) {
    return (void *)GetProcAddress(library, name);
}

static inline void close_library(library_t library) { FreeLibrary(library); }

#else

#include <dlfcn.h>
#include <pthread.h>
#include <time.h>

typedef pthread_mutex_t mutex_t;
typedef pthread_cond_t cond_t;
typedef void *library_t;
#define MUTEX_INITIALIZER PTHREAD_MUTEX_INITIALIZER
#define THREAD_RESULT void *
#define THREAD_DONE NULL

static inline void mutex_init(mutex_t *mutex) { pthread_mutex_init(mutex, NULL); }
static inline void mutex_destroy(mutex_t *mutex) { pthread_mutex_destroy(mutex); }
static inline void mutex_lock(mutex_t *mutex) { pthread_mutex_lock(mutex); }
static inline void mutex_unlock(mutex_t *mutex) { pthread_mutex_unlock(mutex); }
static inline void cond_init(cond_t *cond) {
#ifdef __APPLE__
    pthread_cond_init(cond, NULL);
#else
    pthread_condattr_t attr;
    pthread_condattr_init(&attr);
    pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
    pthread_cond_init(cond, &attr);
    pthread_condattr_destroy(&attr);
#endif
}
static inline void cond_destroy(cond_t *cond) { pthread_cond_destroy(cond); }
static inline void cond_signal(cond_t *cond) { pthread_cond_signal(cond); }
static inline void cond_broadcast(cond_t *cond) { pthread_cond_broadcast(cond); }
static inline void cond_wait(cond_t *cond, mutex_t *mutex) { pthread_cond_wait(cond, mutex); }
static inline uint64_t monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}
static inline void cond_wait_ms(cond_t *cond, mutex_t *mutex, uint32_t ms) {
#ifdef __APPLE__
    struct timespec delay = {ms / 1000, (ms % 1000) * 1000000L};
    pthread_cond_timedwait_relative_np(cond, mutex, &delay);
#else
    uint64_t deadline = monotonic_ms() + ms;
    struct timespec end = {deadline / 1000, (deadline % 1000) * 1000000L};
    pthread_cond_timedwait(cond, mutex, &end);
#endif
}

static inline int spawn_detached_thread(void *(*entry)(void *), void *arg, size_t stack_size) {
    pthread_t thread;
    pthread_attr_t attributes;
    if (pthread_attr_init(&attributes) != 0) return -1;
    int failed = pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    if (!failed) failed = pthread_attr_setstacksize(&attributes, stack_size);
    if (!failed) failed = pthread_create(&thread, &attributes, entry, arg);
    pthread_attr_destroy(&attributes);
    return failed;
}

static inline library_t open_library(const char *path, char *error, size_t error_size) {
    library_t library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) {
        const char *reason = dlerror();
        snprintf(error, error_size, "%s", reason ? reason : "dlopen failed");
    }
    return library;
}

static inline void *library_symbol(library_t library, const char *name) { return dlsym(library, name); }

static inline void close_library(library_t library) { dlclose(library); }

#endif

#endif
