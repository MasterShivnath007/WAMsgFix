// Raises the memory limit of WhatsApp's notification extension to 40 MB. iOS allows about
// 24 MB, and WhatsApp uses 21 MB before it has even connected, so it was being killed
// before it could fetch the message. Loads only into runningboardd, which sets the limits.
// From WAJetsam-ServiceExtensionFix by 551. memory/rootless.dylib is that release's own
// build (2.0.2), because newer iPhones need arm64e and this script can't produce it.
#import <Foundation/Foundation.h>
#include <dlfcn.h>

#include <errno.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "WAJetsamPolicy.h"

#define PROC_PIDPATHINFO_MAXSIZE 4096

#define MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK 5
#define MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT      6
#define MEMORYSTATUS_CMD_SET_MEMLIMIT_PROPERTIES    7

typedef struct memorystatus_memlimit_properties {
    int32_t  memlimit_active;
    uint32_t memlimit_active_attr;
    int32_t  memlimit_inactive;
    uint32_t memlimit_inactive_attr;
} memorystatus_memlimit_properties_t;

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern int memorystatus_control(uint32_t command,
                                int32_t pid,
                                uint32_t flags,
                                void *buffer,
                                size_t buffersize);

static int (*orig_memorystatus_control)(uint32_t, int32_t, uint32_t, void *, size_t);

static const char *waj_basename(const char *path) {
    if (!path) return NULL;
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static bool waj_current_executable_is(const char *name) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return false;
    const char *base = waj_basename(path);
    return base && strcmp(base, name) == 0;
}

static bool waj_target_pid(int32_t pid) {
    if (pid < 2) return false;
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    int n = proc_pidpath(pid, path, PROC_PIDPATHINFO_MAXSIZE);
    return n > 0 && waj_is_whatsapp_service_path(path);
}

static int waj_hooked_memorystatus_control(uint32_t command,
                                           int32_t pid,
                                           uint32_t flags,
                                           void *buffer,
                                           size_t buffersize) {
    bool set_cmd = command == MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK ||
                   command == MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT ||
                   command == MEMORYSTATUS_CMD_SET_MEMLIMIT_PROPERTIES;

    if (!set_cmd || !orig_memorystatus_control) {
        return orig_memorystatus_control
            ? orig_memorystatus_control(command, pid, flags, buffer, buffersize)
            : -1;
    }

    if (command == MEMORYSTATUS_CMD_SET_MEMLIMIT_PROPERTIES &&
        (!buffer || buffersize != sizeof(memorystatus_memlimit_properties_t))) {
        return orig_memorystatus_control(command, pid, flags, buffer, buffersize);
    }

    int incoming_errno = errno;
    if (!waj_target_pid(pid)) {
        errno = incoming_errno;
        return orig_memorystatus_control(command, pid, flags, buffer, buffersize);
    }

    uint32_t new_flags = flags;
    memorystatus_memlimit_properties_t modified;
    void *new_buffer = buffer;

    if (command == MEMORYSTATUS_CMD_SET_MEMLIMIT_PROPERTIES) {
        modified = *(memorystatus_memlimit_properties_t *)buffer;
        modified.memlimit_active = waj_clamp_positive_limit(modified.memlimit_active);
        modified.memlimit_inactive = waj_clamp_positive_limit(modified.memlimit_inactive);
        new_buffer = &modified;
    } else {
        new_flags = waj_clamp_flags_limit(flags);
    }

    errno = incoming_errno;
    return orig_memorystatus_control(command, pid, new_flags, new_buffer, buffersize);
}

__attribute__((constructor)) static void start(void) {
    if (!waj_current_executable_is("runningboardd")) return;
    void (*hook)(void *, void *, void **) = (void (*)(void *, void *, void **))dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!hook) {
        void *substrate = dlopen("/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", RTLD_LAZY);
        if (substrate) hook = (void (*)(void *, void *, void **))dlsym(substrate, "MSHookFunction");
    }
    if (hook) hook((void *)memorystatus_control, (void *)waj_hooked_memorystatus_control, (void **)&orig_memorystatus_control);
}
