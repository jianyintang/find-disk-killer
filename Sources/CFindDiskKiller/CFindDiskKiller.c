#include "CFindDiskKiller.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreServices/CoreServices.h>
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOBlockStorageDriver.h>
#include <libproc.h>
#include <mach/host_info.h>
#include <mach/mach_host.h>
#include <mach/mach_time.h>
#include <net/if.h>
#include <net/if_types.h>
#include <net/route.h>
#include <stdbool.h>
#include <errno.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <sys/proc_info.h>
#include <sys/vnode.h>
#include <time.h>

#define DM_FILE_EVENT_RING_CAPACITY 512
#define DM_FILE_EVENT_MAX_ROOTS 512

struct DMFSEventWatcher {
    FSEventStreamRef stream;
    dispatch_queue_t queue;
    pthread_mutex_t lock;
    DMFileChangeEvent *events;
    size_t head;
    size_t count;
    int had_gap;
    int history_done;
};

static void dm_fsevent_callback(
    ConstFSEventStreamRef stream_ref,
    void *context,
    size_t event_count,
    void *event_paths,
    const FSEventStreamEventFlags event_flags[],
    const FSEventStreamEventId event_ids[]
) {
    (void)stream_ref;
    DMFSEventWatcher *watcher = context;
    if (watcher == NULL || event_paths == NULL) {
        return;
    }
    CFArrayRef paths = (CFArrayRef)event_paths;
    pthread_mutex_lock(&watcher->lock);
    for (size_t index = 0; index < event_count; index++) {
        FSEventStreamEventFlags flags = event_flags[index];
        if (flags & kFSEventStreamEventFlagHistoryDone) {
            watcher->history_done = 1;
            if (flags == kFSEventStreamEventFlagHistoryDone) continue;
        }
        if ((flags & (kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagRootChanged)) != 0) {
            watcher->had_gap = 1;
        }

        CFStringRef path = (CFStringRef)CFArrayGetValueAtIndex(paths, (CFIndex)index);
        if (path == NULL || CFGetTypeID(path) != CFStringGetTypeID()) {
            watcher->had_gap = 1;
            continue;
        }
        DMFileChangeEvent event = {0};
        event.event_id = event_ids[index];
        event.flags = flags;
        if (!CFStringGetCString(
            path,
            event.path,
            sizeof(event.path),
            kCFStringEncodingUTF8
        )) {
            watcher->had_gap = 1;
            continue;
        }
        size_t slot;
        if (watcher->count < DM_FILE_EVENT_RING_CAPACITY) {
            slot = (watcher->head + watcher->count) % DM_FILE_EVENT_RING_CAPACITY;
            watcher->count++;
        } else {
            slot = watcher->head;
            watcher->head = (watcher->head + 1) % DM_FILE_EVENT_RING_CAPACITY;
            watcher->had_gap = 1;
        }
        watcher->events[slot] = event;
    }
    pthread_mutex_unlock(&watcher->lock);
}

static DMFSEventWatcher *dm_watch_since(
    const char *const root_paths[],
    int path_count, uint64_t since
) {
    if (root_paths == NULL || path_count <= 0 || path_count > DM_FILE_EVENT_MAX_ROOTS) {
        return NULL;
    }
    DMFSEventWatcher *watcher = calloc(1, sizeof(DMFSEventWatcher));
    if (watcher == NULL) {
        return NULL;
    }
    watcher->events = calloc(DM_FILE_EVENT_RING_CAPACITY, sizeof(DMFileChangeEvent));
    if (watcher->events == NULL || pthread_mutex_init(&watcher->lock, NULL) != 0) {
        free(watcher->events);
        free(watcher);
        return NULL;
    }

    CFMutableArrayRef paths = CFArrayCreateMutable(
        kCFAllocatorDefault,
        path_count,
        &kCFTypeArrayCallBacks
    );
    if (paths == NULL) {
        dm_fsevent_watcher_destroy(watcher);
        return NULL;
    }
    for (int index = 0; index < path_count; index++) {
        const char *root_path = root_paths[index];
        if (root_path == NULL || root_path[0] != '/') {
            CFRelease(paths);
            dm_fsevent_watcher_destroy(watcher);
            return NULL;
        }
        CFStringRef root = CFStringCreateWithCString(
            kCFAllocatorDefault,
            root_path,
            kCFStringEncodingUTF8
        );
        if (root == NULL) {
            CFRelease(paths);
            dm_fsevent_watcher_destroy(watcher);
            return NULL;
        }
        CFArrayAppendValue(paths, root);
        CFRelease(root);
    }
    FSEventStreamContext context = {0, watcher, NULL, NULL, NULL};
    watcher->stream = FSEventStreamCreate(
        kCFAllocatorDefault,
        dm_fsevent_callback,
        &context,
        paths,
        since,
        since == kFSEventStreamEventIdSinceNow ? 2.0 : 0.05,
        kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagWatchRoot
    );
    CFRelease(paths);
    if (watcher->stream == NULL) {
        dm_fsevent_watcher_destroy(watcher);
        return NULL;
    }
    watcher->queue = dispatch_queue_create("com.find-disk-killer.fsevents", DISPATCH_QUEUE_SERIAL);
    FSEventStreamSetDispatchQueue(watcher->stream, watcher->queue);
    return watcher;
}

DMFSEventWatcher *dm_fsevent_watcher_create_paths(const char *const paths[], int count) {
    return dm_watch_since(paths, count, kFSEventStreamEventIdSinceNow);
}

uint64_t dm_storage_event_cursor(void) { return FSEventsGetCurrentEventId(); }

// A journal gap, a wrapped ID or an incomplete replay invalidates the hint.
// This hint is never used to authorize a cleanup.
int dm_storage_history_clean(const char *path, uint64_t cursor) {
    if (!cursor || cursor > FSEventsGetCurrentEventId()) return 0;
    const char *paths[] = {path};
    DMFSEventWatcher *w = dm_watch_since(paths, 1, cursor);
    if (!w) return 0;
    int clean = 0;
    if (dm_fsevent_watcher_start(w)) {
        for (int i = 0; i < 40; ++i) {
            pthread_mutex_lock(&w->lock);
            int changed = w->had_gap || w->count;
            int done = w->history_done;
            pthread_mutex_unlock(&w->lock);
            if (changed) break;
            if (done) {
                dm_fsevent_watcher_flush(w);
                pthread_mutex_lock(&w->lock);
                clean = !w->had_gap && !w->count;
                pthread_mutex_unlock(&w->lock);
                break;
            }
            usleep(5000);
        }
    }
    dm_fsevent_watcher_destroy(w);
    return clean;
}

DMFSEventWatcher *dm_fsevent_watcher_create(const char *root_path) {
    const char *paths[] = {root_path};
    return dm_fsevent_watcher_create_paths(paths, 1);
}

int dm_fsevent_watcher_start(DMFSEventWatcher *watcher) {
    if (watcher == NULL || watcher->stream == NULL) {
        return 0;
    }
    return FSEventStreamStart(watcher->stream) ? 1 : 0;
}

void dm_fsevent_watcher_flush(DMFSEventWatcher *watcher) {
    if (watcher && watcher->stream) FSEventStreamFlushSync(watcher->stream);
}

int dm_fsevent_watcher_drain(
    DMFSEventWatcher *watcher,
    DMFileChangeEvent *buffer,
    int capacity,
    int *had_gap
) {
    if (watcher == NULL || buffer == NULL || capacity <= 0) {
        return 0;
    }
    pthread_mutex_lock(&watcher->lock);
    int output_count = (int)(watcher->count < (size_t)capacity
        ? watcher->count
        : (size_t)capacity);
    for (int index = 0; index < output_count; index++) {
        size_t slot = (watcher->head + (size_t)index) % DM_FILE_EVENT_RING_CAPACITY;
        buffer[index] = watcher->events[slot];
    }
    watcher->head = (watcher->head + (size_t)output_count) % DM_FILE_EVENT_RING_CAPACITY;
    watcher->count -= (size_t)output_count;
    if (had_gap != NULL) {
        *had_gap = watcher->had_gap;
    }
    watcher->had_gap = 0;
    pthread_mutex_unlock(&watcher->lock);
    return output_count;
}

void dm_fsevent_watcher_force_gap(DMFSEventWatcher *watcher) {
    if (watcher == NULL) {
        return;
    }
    pthread_mutex_lock(&watcher->lock);
    watcher->had_gap = 1;
    pthread_mutex_unlock(&watcher->lock);
}

void dm_fsevent_watcher_destroy(DMFSEventWatcher *watcher) {
    if (watcher == NULL) {
        return;
    }
    if (watcher->stream != NULL) {
        FSEventStreamStop(watcher->stream);
        FSEventStreamInvalidate(watcher->stream);
        if (watcher->queue != NULL) {
            dispatch_sync(watcher->queue, ^{});
        }
        FSEventStreamRelease(watcher->stream);
    }
    if (watcher->queue != NULL) {
        dispatch_release(watcher->queue);
    }
    pthread_mutex_destroy(&watcher->lock);
    free(watcher->events);
    free(watcher);
}

static int64_t dm_optional_counter(CFDictionaryRef dictionary, CFStringRef key) {
    if (dictionary == NULL) {
        return -1;
    }

    CFTypeRef value = CFDictionaryGetValue(dictionary, key);
    if (value == NULL || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return -1;
    }

    int64_t result = 0;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &result) || result < 0) {
        return -1;
    }
    return result;
}

static uint64_t dm_dictionary_number(CFDictionaryRef dictionary, CFStringRef key) {
    int64_t value = dm_optional_counter(dictionary, key);
    return value < 0 ? 0 : (uint64_t)value;
}

static void dm_copy_registry_name(
    io_registry_entry_t service,
    char *destination,
    size_t capacity,
    uint64_t *media_capacity
) {
    destination[0] = '\0';

    io_registry_entry_t media = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildEntry(service, kIOServicePlane, &media) == KERN_SUCCESS) {
        io_name_t media_name = {0};
        if (IORegistryEntryGetName(media, media_name) == KERN_SUCCESS) {
            snprintf(destination, capacity, "%s", media_name);
        }
        CFTypeRef size_value = IORegistryEntryCreateCFProperty(
            media,
            CFSTR("Size"),
            kCFAllocatorDefault,
            0
        );
        if (size_value != NULL && CFGetTypeID(size_value) == CFNumberGetTypeID()) {
            int64_t size = 0;
            if (CFNumberGetValue((CFNumberRef)size_value, kCFNumberSInt64Type, &size) && size > 0) {
                *media_capacity = (uint64_t)size;
            }
        }
        if (size_value != NULL) {
            CFRelease(size_value);
        }
        IOObjectRelease(media);
    }

    if (destination[0] != '\0') {
        return;
    }

    CFTypeRef product = IORegistryEntrySearchCFProperty(
        service,
        kIOServicePlane,
        CFSTR("Product Name"),
        kCFAllocatorDefault,
        kIORegistryIterateParents | kIORegistryIterateRecursively
    );

    if (product != NULL && CFGetTypeID(product) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)product, destination, capacity, kCFStringEncodingUTF8);
    }
    if (product != NULL) {
        CFRelease(product);
    }

    if (destination[0] == '\0') {
        io_name_t registry_name = {0};
        if (IORegistryEntryGetName(service, registry_name) == KERN_SUCCESS) {
            snprintf(destination, capacity, "%s", registry_name);
        } else {
            snprintf(destination, capacity, "%s", "Physical storage");
        }
    }
}

static void dm_describe_disk(DMDiskIO *sample) {
    if (sample->bsd_name[0] == '\0') {
        return;
    }

    DASessionRef session = DASessionCreate(kCFAllocatorDefault);
    if (session == NULL) {
        return;
    }
    DADiskRef disk = DADiskCreateFromBSDName(
        kCFAllocatorDefault,
        session,
        sample->bsd_name
    );
    if (disk == NULL) {
        CFRelease(session);
        return;
    }
    CFDictionaryRef description = DADiskCopyDescription(disk);
    if (description != NULL) {
        sample->is_physical = 0;
        CFTypeRef protocol = CFDictionaryGetValue(
            description,
            kDADiskDescriptionDeviceProtocolKey
        );
        if (protocol != NULL && CFGetTypeID(protocol) == CFStringGetTypeID()) {
            char protocol_name[128] = {0};
            if (CFStringGetCString(
                (CFStringRef)protocol,
                protocol_name,
                sizeof(protocol_name),
                kCFStringEncodingUTF8
            )) {
                sample->is_physical = dm_disk_protocol_is_virtual(protocol_name) ? 0 : 1;
            }
        }
        CFRelease(description);
    }
    CFRelease(disk);
    CFRelease(session);
}

int dm_disk_protocol_is_virtual(const char *protocol_name) {
    if (protocol_name == NULL || protocol_name[0] == '\0') {
        return 1;
    }
    return strcasecmp(protocol_name, "Virtual Interface") == 0
        || strcasecmp(protocol_name, "Disk Image") == 0
        || strcasestr(protocol_name, "virtual") != NULL;
}

int dm_collect_process_io(DMProcessIO *buffer, int capacity) {
    if (buffer == NULL || capacity <= 0) {
        return 0;
    }

    int estimated_count = proc_listallpids(NULL, 0);
    if (estimated_count <= 0) {
        return 0;
    }

    int pid_capacity = estimated_count + 256;
    pid_t *pids = calloc((size_t)pid_capacity, sizeof(pid_t));
    if (pids == NULL) {
        return 0;
    }

    int pid_count = proc_listallpids(pids, pid_capacity * (int)sizeof(pid_t));
    if (pid_count <= 0) {
        free(pids);
        return 0;
    }
    int output_count = 0;
    mach_timebase_info_data_t timebase = {0};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) {
        timebase.numer = 1;
        timebase.denom = 1;
    }

    for (int index = 0; index < pid_count && output_count < capacity; index++) {
        pid_t pid = pids[index];
        if (pid <= 0) {
            continue;
        }

        struct rusage_info_v4 usage = {0};
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) {
            continue;
        }

        DMProcessIO sample = {0};
        sample.pid = pid;
        sample.start_abstime = usage.ri_proc_start_abstime;
        __uint128_t cpu_ticks = (__uint128_t)usage.ri_user_time + usage.ri_system_time;
        sample.cpu_time_ns = (uint64_t)(
            cpu_ticks * timebase.numer / timebase.denom
        );
        sample.bytes_read = usage.ri_diskio_bytesread;
        sample.bytes_written = usage.ri_diskio_byteswritten;
        sample.resident_memory_bytes = usage.ri_phys_footprint;

        proc_name(pid, sample.name, (uint32_t)sizeof(sample.name));
        if (sample.name[0] == '\0') {
            snprintf(sample.name, sizeof(sample.name), "PID %d", pid);
        }

        buffer[output_count++] = sample;
    }

    free(pids);
    return output_count;
}

int dm_collect_process_path(int32_t pid, char *buffer, int capacity) {
    if (pid <= 0 || buffer == NULL || capacity <= 1) {
        return 0;
    }
    buffer[0] = '\0';
    int count = proc_pidpath(pid, buffer, (uint32_t)capacity);
    if (count <= 0) {
        buffer[0] = '\0';
        return 0;
    }
    buffer[capacity - 1] = '\0';
    return count;
}

static uint64_t dm_elapsed_nanoseconds(struct timespec started) {
    struct timespec now = {0};
    clock_gettime(CLOCK_MONOTONIC, &now);
    uint64_t seconds = (uint64_t)(now.tv_sec - started.tv_sec);
    int64_t nanoseconds = now.tv_nsec - started.tv_nsec;
    uint64_t elapsed = seconds * 1000000000ULL;
    if (nanoseconds >= 0) {
        return elapsed + (uint64_t)nanoseconds;
    }
    return elapsed - 1000000000ULL + (uint64_t)(nanoseconds + 1000000000LL);
}

int dm_collect_open_files(
    int32_t pid,
    uint64_t expected_start_abstime,
    DMOpenFile *buffer,
    int capacity,
    uint64_t maximum_duration_nanoseconds,
    int *vnode_count,
    int *unreadable_count,
    int *budget_exhausted,
    int *error_code
) {
    if (vnode_count != NULL) {
        *vnode_count = 0;
    }
    if (unreadable_count != NULL) {
        *unreadable_count = 0;
    }
    if (error_code != NULL) {
        *error_code = 0;
    }
    if (budget_exhausted != NULL) {
        *budget_exhausted = 0;
    }
    if (pid <= 0 || buffer == NULL || capacity <= 0) {
        if (error_code != NULL) {
            *error_code = EINVAL;
        }
        return -1;
    }

    struct timespec started = {0};
    clock_gettime(CLOCK_MONOTONIC, &started);

    struct rusage_info_v4 initial_usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&initial_usage) != 0) {
        if (error_code != NULL) {
            *error_code = errno == 0 ? ESRCH : errno;
        }
        return -1;
    }
    if (initial_usage.ri_proc_start_abstime != expected_start_abstime) {
        if (error_code != NULL) {
            *error_code = ESRCH;
        }
        return -1;
    }
    if (maximum_duration_nanoseconds > 0
        && dm_elapsed_nanoseconds(started) >= maximum_duration_nanoseconds) {
        if (budget_exhausted != NULL) {
            *budget_exhausted = 1;
        }
        return 0;
    }

    int required_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (required_bytes <= 0) {
        if (error_code != NULL) {
            *error_code = errno == 0 ? EACCES : errno;
        }
        return -1;
    }
    if (maximum_duration_nanoseconds > 0
        && dm_elapsed_nanoseconds(started) >= maximum_duration_nanoseconds) {
        if (budget_exhausted != NULL) {
            *budget_exhausted = 1;
        }
        return 0;
    }

    size_t bounded_bytes = (size_t)capacity * sizeof(struct proc_fdinfo);
    struct proc_fdinfo *fds = calloc((size_t)capacity, sizeof(struct proc_fdinfo));
    if (fds == NULL) {
        if (error_code != NULL) {
            *error_code = ENOMEM;
        }
        return -1;
    }
    int actual_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, (int)bounded_bytes);
    if (actual_bytes <= 0) {
        if (error_code != NULL) {
            *error_code = errno == 0 ? EACCES : errno;
        }
        free(fds);
        return -1;
    }

    int fd_count = actual_bytes / (int)sizeof(struct proc_fdinfo);
    int output_count = 0;
    int observed_vnodes = 0;
    int observed_unreadable = 0;
    if (((size_t)required_bytes > bounded_bytes || (size_t)actual_bytes >= bounded_bytes)
        && budget_exhausted != NULL) {
        *budget_exhausted = 1;
    }
    for (int index = 0; index < fd_count; index++) {
        if (maximum_duration_nanoseconds > 0
            && dm_elapsed_nanoseconds(started) >= maximum_duration_nanoseconds) {
            if (budget_exhausted != NULL) {
                *budget_exhausted = 1;
            }
            break;
        }
        if (fds[index].proc_fdtype != PROX_FDTYPE_VNODE) {
            continue;
        }
        observed_vnodes++;
        if (output_count >= capacity) {
            continue;
        }

        struct vnode_fdinfowithpath details = {0};
        int detail_bytes = proc_pidfdinfo(
            pid,
            fds[index].proc_fd,
            PROC_PIDFDVNODEPATHINFO,
            &details,
            (int)sizeof(details)
        );
        if (maximum_duration_nanoseconds > 0
            && dm_elapsed_nanoseconds(started) >= maximum_duration_nanoseconds
            && budget_exhausted != NULL) {
            *budget_exhausted = 1;
        }
        if (detail_bytes != (int)sizeof(details)) {
            observed_unreadable++;
            continue;
        }

        DMOpenFile sample = {0};
        sample.pid = pid;
        sample.fd = fds[index].proc_fd;
        sample.open_flags = details.pfi.fi_openflags;
        sample.device = details.pvip.vip_vi.vi_stat.vst_dev;
        sample.inode = details.pvip.vip_vi.vi_stat.vst_ino;
        sample.vnode_type = details.pvip.vip_vi.vi_type;
        sample.file_size = details.pvip.vip_vi.vi_stat.vst_size;
        sample.file_blocks = details.pvip.vip_vi.vi_stat.vst_blocks;
        sample.link_count = details.pvip.vip_vi.vi_stat.vst_nlink;
        snprintf(sample.path, sizeof(sample.path), "%s", details.pvip.vip_path);
        if (sample.path[0] == '\0' && !(sample.vnode_type == VREG && sample.link_count == 0)) {
            observed_unreadable++;
            continue;
        }
        buffer[output_count++] = sample;
    }
    free(fds);

    struct rusage_info_v4 final_usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&final_usage) != 0
        || final_usage.ri_proc_start_abstime != expected_start_abstime) {
        if (error_code != NULL) {
            *error_code = ESRCH;
        }
        return -1;
    }
    if (maximum_duration_nanoseconds > 0
        && dm_elapsed_nanoseconds(started) >= maximum_duration_nanoseconds
        && budget_exhausted != NULL) {
        *budget_exhausted = 1;
    }

    if (vnode_count != NULL) {
        *vnode_count = observed_vnodes;
    }
    if (unreadable_count != NULL) {
        *unreadable_count = observed_unreadable;
    }
    return output_count;
}

int dm_file_descriptor_kind(
    int32_t pid,
    uint64_t expected_start_abstime,
    int32_t file_descriptor
) {
    if (pid <= 0 || file_descriptor < 0) {
        return -1;
    }

    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0
        || usage.ri_proc_start_abstime != expected_start_abstime) {
        return -1;
    }

    int required_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (required_bytes <= 0) {
        return -1;
    }
    size_t maximum_bytes = 8192 * sizeof(struct proc_fdinfo);
    size_t capacity = (size_t)required_bytes + 32 * sizeof(struct proc_fdinfo);
    if (capacity > maximum_bytes) {
        capacity = maximum_bytes;
    }
    struct proc_fdinfo *fds = calloc(1, capacity);
    if (fds == NULL) {
        return -1;
    }
    int actual_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, (int)capacity);
    if (actual_bytes <= 0) {
        free(fds);
        return -1;
    }

    int result = -1;
    int count = actual_bytes / (int)sizeof(struct proc_fdinfo);
    for (int index = 0; index < count; index++) {
        if (fds[index].proc_fd == file_descriptor) {
            result = fds[index].proc_fdtype == PROX_FDTYPE_VNODE ? 1 : 0;
            break;
        }
    }
    free(fds);

    struct rusage_info_v4 final_usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&final_usage) != 0
        || final_usage.ri_proc_start_abstime != expected_start_abstime) {
        return -1;
    }
    return result;
}

int dm_collect_disk_io(DMDiskIO *buffer, int capacity) {
    if (buffer == NULL || capacity <= 0) {
        return 0;
    }

    CFMutableDictionaryRef matching = IOServiceMatching(kIOBlockStorageDriverClass);
    if (matching == NULL) {
        return 0;
    }

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (status != KERN_SUCCESS) {
        return 0;
    }

    int output_count = 0;
    io_registry_entry_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL && output_count < capacity) {
        CFTypeRef statistics_value = IORegistryEntryCreateCFProperty(
            service,
            CFSTR(kIOBlockStorageDriverStatisticsKey),
            kCFAllocatorDefault,
            0
        );

        if (statistics_value != NULL && CFGetTypeID(statistics_value) == CFDictionaryGetTypeID()) {
            CFDictionaryRef statistics = (CFDictionaryRef)statistics_value;
            DMDiskIO sample = {0};

            IORegistryEntryGetRegistryEntryID(service, &sample.registry_id);
            sample.bytes_read = dm_dictionary_number(
                statistics,
                CFSTR(kIOBlockStorageDriverStatisticsBytesReadKey)
            );
            sample.bytes_written = dm_dictionary_number(
                statistics,
                CFSTR(kIOBlockStorageDriverStatisticsBytesWrittenKey)
            );
            int64_t reads = dm_optional_counter(statistics, CFSTR(kIOBlockStorageDriverStatisticsReadsKey));
            int64_t writes = dm_optional_counter(statistics, CFSTR(kIOBlockStorageDriverStatisticsWritesKey));
            sample.has_operation_counts = reads >= 0 && writes >= 0;
            if (sample.has_operation_counts) {
                sample.read_operations = (uint64_t)reads;
                sample.write_operations = (uint64_t)writes;
            }
            dm_copy_registry_name(
                service,
                sample.name,
                sizeof(sample.name),
                &sample.capacity
            );
            io_registry_entry_t media = IO_OBJECT_NULL;
            if (IORegistryEntryGetChildEntry(service, kIOServicePlane, &media) == KERN_SUCCESS) {
                CFTypeRef bsd_name = IORegistryEntryCreateCFProperty(
                    media,
                    CFSTR("BSD Name"),
                    kCFAllocatorDefault,
                    0
                );
                if (bsd_name != NULL && CFGetTypeID(bsd_name) == CFStringGetTypeID()) {
                    CFStringGetCString(
                        (CFStringRef)bsd_name,
                        sample.bsd_name,
                        sizeof(sample.bsd_name),
                        kCFStringEncodingUTF8
                    );
                }
                if (bsd_name != NULL) {
                    CFRelease(bsd_name);
                }
                IOObjectRelease(media);
            }
            dm_describe_disk(&sample);
            bool is_empty_placeholder = sample.bytes_read == 0
                && sample.bytes_written == 0
                && sample.read_operations == 0
                && sample.write_operations == 0
                && strcmp(sample.name, kIOBlockStorageDriverClass) == 0;
            if (!is_empty_placeholder) {
                buffer[output_count++] = sample;
            }
        }

        if (statistics_value != NULL) {
            CFRelease(statistics_value);
        }
        IOObjectRelease(service);
    }

    IOObjectRelease(iterator);
    return output_count;
}

int dm_collect_system_stats(DMSystemStats *stats) {
    if (stats == NULL) {
        return 0;
    }
    memset(stats, 0, sizeof(*stats));

    host_cpu_load_info_data_t cpu = {0};
    mach_msg_type_number_t cpu_count = HOST_CPU_LOAD_INFO_COUNT;
    kern_return_t cpu_status = host_statistics(
        mach_host_self(),
        HOST_CPU_LOAD_INFO,
        (host_info_t)&cpu,
        &cpu_count
    );
    if (cpu_status == KERN_SUCCESS) {
        stats->cpu_user_ticks = cpu.cpu_ticks[CPU_STATE_USER];
        stats->cpu_system_ticks = cpu.cpu_ticks[CPU_STATE_SYSTEM];
        stats->cpu_nice_ticks = cpu.cpu_ticks[CPU_STATE_NICE];
        stats->cpu_idle_ticks = cpu.cpu_ticks[CPU_STATE_IDLE];
    }

    vm_statistics64_data_t memory = {0};
    mach_msg_type_number_t memory_count = HOST_VM_INFO64_COUNT;
    kern_return_t memory_status = host_statistics64(
        mach_host_self(),
        HOST_VM_INFO64,
        (host_info64_t)&memory,
        &memory_count
    );
    vm_size_t page_size = 0;
    kern_return_t page_status = host_page_size(mach_host_self(), &page_size);
    uint64_t total_memory = 0;
    size_t total_memory_size = sizeof(total_memory);
    int total_status = sysctlbyname(
        "hw.memsize",
        &total_memory,
        &total_memory_size,
        NULL,
        0
    );
    if (memory_status == KERN_SUCCESS
        && page_status == KERN_SUCCESS
        && total_status == 0
        && page_size > 0
        && total_memory > 0) {
        uint64_t page_bytes = (uint64_t)page_size;
        uint64_t available_pages = memory.free_count + memory.speculative_count;
        uint64_t cached_pages = memory.inactive_count;
        uint64_t available_bytes = available_pages * page_bytes;
        if (available_bytes > total_memory) {
            available_bytes = total_memory;
        }
        uint64_t cached_bytes = cached_pages * page_bytes;
        uint64_t remaining_bytes = total_memory - available_bytes;
        if (cached_bytes > remaining_bytes) {
            cached_bytes = remaining_bytes;
        }
        uint64_t used_bytes = total_memory - available_bytes - cached_bytes;
        uint64_t compressed_bytes = memory.compressor_page_count * page_bytes;
        if (compressed_bytes > used_bytes) {
            compressed_bytes = used_bytes;
        }
        stats->memory_total_bytes = total_memory;
        stats->memory_available_bytes = available_bytes;
        stats->memory_cached_bytes = cached_bytes;
        stats->memory_compressed_bytes = compressed_bytes;
        stats->memory_used_bytes = used_bytes;
        stats->memory_stats_available = 1;
    }

    return cpu_status == KERN_SUCCESS;
}

int dm_collect_cpu_core_stats(DMCPUCoreStats *buffer, int capacity) {
    if (buffer == NULL || capacity <= 0) {
        return -1;
    }

    natural_t processor_count = 0;
    processor_info_array_t processor_info = NULL;
    mach_msg_type_number_t processor_info_count = 0;
    kern_return_t status = host_processor_info(
        mach_host_self(),
        PROCESSOR_CPU_LOAD_INFO,
        &processor_count,
        &processor_info,
        &processor_info_count
    );
    if (status != KERN_SUCCESS || processor_info == NULL) {
        return -1;
    }

    int output_count = (int)processor_count;
    if (output_count > capacity) {
        output_count = capacity;
    }
    processor_cpu_load_info_t load = (processor_cpu_load_info_t)processor_info;
    for (int index = 0; index < output_count; index++) {
        buffer[index].index = (uint32_t)index;
        buffer[index].user_ticks = load[index].cpu_ticks[CPU_STATE_USER];
        buffer[index].system_ticks = load[index].cpu_ticks[CPU_STATE_SYSTEM];
        buffer[index].nice_ticks = load[index].cpu_ticks[CPU_STATE_NICE];
        buffer[index].idle_ticks = load[index].cpu_ticks[CPU_STATE_IDLE];
    }

    vm_deallocate(
        mach_task_self(),
        (vm_address_t)processor_info,
        (vm_size_t)processor_info_count * sizeof(integer_t)
    );
    return output_count;
}

int dm_collect_network_interfaces(DMNetworkInterface *output, int capacity) {
    if (output == NULL || capacity <= 0) {
        return -1;
    }

    int mib[6] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t length = 0;
    if (sysctl(mib, 6, NULL, &length, NULL, 0) != 0 || length == 0) {
        return -1;
    }

    char *buffer = malloc(length);
    if (buffer == NULL) {
        return -1;
    }
    if (sysctl(mib, 6, buffer, &length, NULL, 0) != 0) {
        free(buffer);
        return -1;
    }

    int output_count = 0;
    char *cursor = buffer;
    char *end = buffer + length;
    while (cursor < end && output_count < capacity) {
        struct if_msghdr *header = (struct if_msghdr *)cursor;
        if (header->ifm_msglen == 0) {
            break;
        }
        if (header->ifm_type == RTM_IFINFO2) {
            struct if_msghdr2 *interface = (struct if_msghdr2 *)cursor;
            bool is_active = (interface->ifm_flags & IFF_UP) != 0;
            bool is_loopback = (interface->ifm_flags & IFF_LOOPBACK) != 0;
            bool is_external_transport = interface->ifm_data.ifi_type == IFT_ETHER
                || interface->ifm_data.ifi_type == IFT_PPP;
            if (is_active && !is_loopback && is_external_transport) {
                DMNetworkInterface sample = {0};
                sample.interface_index = interface->ifm_index;
                sample.bytes_in = interface->ifm_data.ifi_ibytes;
                sample.bytes_out = interface->ifm_data.ifi_obytes;
                if_indextoname(interface->ifm_index, sample.name);
                output[output_count++] = sample;
            }
        }
        cursor += header->ifm_msglen;
    }
    free(buffer);
    return output_count;
}

// Bulk metadata validation for the short window before FSEvents delivers
// writes. The caller treats errors and unsupported filesystems as cache misses.
#include <sys/attr.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

typedef struct __attribute__((packed, aligned(4))) {
    uint32_t length;
    attribute_set_t returned;
    attrreference_t name;
    struct timespec change;
    uint64_t file_id;
} DMStorageMetadata;

uint64_t dm_storage_stamp(uint64_t inode, int64_t seconds, int64_t nanos) {
    uint64_t value = inode * UINT64_C(0x9e3779b97f4a7c15) ^ (uint64_t)seconds;
    value ^= (uint64_t)nanos * UINT64_C(0xbf58476d1ce4e5b9);
    value = (value ^ (value >> 30)) * UINT64_C(0x94d049bb133111eb);
    return value ^ (value >> 27);
}

int dm_storage_directory_stamp(const char *path, uint64_t *stamp, uint64_t *count) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return 0;
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_CHGTIME | ATTR_CMN_FILEID;
    uint32_t buffer[8192];
    int entries;
    while ((entries = getattrlistbulk(fd, &attrs, buffer, sizeof(buffer), 0)) > 0) {
        size_t offset = 0;
        for (int i = 0; i < entries; ++i) {
            if (sizeof(buffer) - offset < sizeof(DMStorageMetadata)) goto invalid;
            const DMStorageMetadata *item = (const void *)((const char *)buffer + offset);
            if (item->length < sizeof(*item) || item->length > sizeof(buffer) - offset ||
                item->returned.commonattr != attrs.commonattr) goto invalid;
            *stamp += dm_storage_stamp(item->file_id, item->change.tv_sec, item->change.tv_nsec);
            ++*count;
            offset += item->length;
        }
    }
    close(fd);
    return entries == 0;
invalid:
    close(fd);
    return 0;
}
#include <dirent.h>

// Read common metadata in one syscall per batch. Do not assume a fixed-size
// record. macOS can omit file attributes for directories and package entries.
struct DMStorageReader {
    dev_t device;
    int fd, left, started, exhausted;
    DIR *fallback;
    size_t cursor;
    struct attrlist attrs;
    int64_t private_bytes;
    uint32_t buffer[16384];
};

DMStorageReader *dm_storage_open(const char *path, uint64_t device, uint64_t inode) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return NULL;
    struct stat s;
    if (fstat(fd, &s) || (uint64_t)s.st_dev != device || s.st_ino != inode) {
        close(fd);
        return NULL;
    }
    DMStorageReader *r = malloc(sizeof(*r));
    if (!r) { close(fd); return NULL; }
    r->device = s.st_dev;
    r->fd = fd;
    r->fallback = NULL;
    r->private_bytes = -1;
    r->left = r->started = r->exhausted = 0;
    r->attrs = (struct attrlist){.bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE |
                      ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_OWNERID | ATTR_CMN_FILEID,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE};
    return r;
}

void dm_storage_close(DMStorageReader *r) {
    if (r->fallback) closedir(r->fallback);
    else close(r->fd);
    free(r);
}

static int dm_storage_fill(DMStorageReader *r) {
    if (r->exhausted) return 0;
    if (!r->left && !r->fallback) {
        uint64_t flags = r->attrs.forkattr ? FSOPT_ATTR_CMN_EXTENDED : 0;
        int n = getattrlistbulk(r->fd, &r->attrs, r->buffer, sizeof(r->buffer), flags);
        if (n < 0 && !r->started && flags && (errno == ENOTSUP || errno == EINVAL)) {
            r->attrs.forkattr = 0;
            n = getattrlistbulk(r->fd, &r->attrs, r->buffer, sizeof(r->buffer), 0);
        }
        if (n == 0) { r->exhausted = 1; return 0; }
        if (n < 0) {
            if (r->started || !(r->fallback = fdopendir(r->fd))) return -1;
        } else {
            r->started = 1;
            r->cursor = 0;
            r->left = n;
        }
    }
    return 1;
}

static DMStorageReader *dm_storage_begin(const char *path, uint64_t device, uint64_t inode, uint32_t extra) {
    DMStorageReader *r = dm_storage_open(path, device, inode);
    if (r) r->attrs.forkattr = extra;
    if (r && dm_storage_fill(r) < 0) {
        dm_storage_close(r);
        return NULL;
    }
    return r;
}

DMStorageReader *dm_storage_prefetch(const char *path, uint64_t device, uint64_t inode) {
    return dm_storage_begin(path, device, inode, 0);
}

DMStorageReader *dm_storage_prefetch_private(const char *path, uint64_t device, uint64_t inode) {
    return dm_storage_begin(path, device, inode, ATTR_CMNEXT_PRIVATESIZE);
}

int64_t dm_storage_private_bytes(const DMStorageReader *r) {
    return r->private_bytes;
}

int dm_storage_next(DMStorageReader *r, struct stat *s, const char **name) {
    r->private_bytes = -1;
    int result = dm_storage_fill(r);
    if (result <= 0) return result;
    if (r->fallback) {
        for (;;) {
            errno = 0;
            struct dirent *entry = readdir(r->fallback);
            if (!entry) return errno ? -1 : 0;
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            *name = entry->d_name;
            return fstatat(r->fd, *name, s, AT_SYMLINK_NOFOLLOW) == 0 ? 1 : -2;
        }
    }
    unsigned char *start = (unsigned char *)r->buffer + r->cursor;
    size_t remaining = sizeof(r->buffer) - r->cursor;
    uint32_t length;
    if (remaining < sizeof(length)) return -1;
    memcpy(&length, start, sizeof(length));
    if (length > remaining || length < 4 + sizeof(attribute_set_t) + sizeof(attrreference_t)) return -1;
    r->left--;
    r->cursor += length;
    attribute_set_t got;
    memcpy(&got, start + 4, sizeof(got));
    if (!(got.commonattr & ATTR_CMN_NAME)) return -2;
    unsigned char *p = start + 4 + sizeof(got);
    attrreference_t ref;
    memcpy(&ref, p, sizeof(ref));
    if (ref.attr_dataoffset < (int)sizeof(ref) || !ref.attr_length ||
        (size_t)(p - start) + (size_t)ref.attr_dataoffset + ref.attr_length > length) return -2;
    *name = (const char *)(p + ref.attr_dataoffset);
    if ((*name)[ref.attr_length - 1] || !**name || strchr(*name, '/') ||
        !strcmp(*name, ".") || !strcmp(*name, "..")) return -2;
    p += sizeof(ref);
    if (got.commonattr == r->attrs.commonattr && got.fileattr == r->attrs.fileattr) {
        // Attributes are packed to 4 bytes, not native 64-bit alignment.
        uint32_t kind, links;
        off_t allocated;
#define DM_TAKE(field) do { if (p + sizeof(field) > start + length) return -2; \
        memcpy(&(field), p, sizeof(field)); p += sizeof(field); } while (0)
        DM_TAKE(kind);
        if (kind == VREG) {
            DM_TAKE(s->st_mtimespec);
            DM_TAKE(s->st_ctimespec);
            DM_TAKE(s->st_uid);
            DM_TAKE(s->st_ino);
            DM_TAKE(links);
            DM_TAKE(s->st_size);
            DM_TAKE(allocated);
            if (links && links <= UINT16_MAX && allocated >= 0 && !(allocated % 512)) {
                s->st_dev = r->device;
                s->st_mode = S_IFREG;
                s->st_nlink = (nlink_t)links;
                s->st_blocks = allocated / 512;
                if (got.forkattr == ATTR_CMNEXT_PRIVATESIZE) {
                    off_t exclusive;
                    DM_TAKE(exclusive);
                    if (exclusive >= 0 && exclusive <= allocated) r->private_bytes = exclusive;
                }
                return 1;
            }
        }
#undef DM_TAKE
    }
    return fstatat(r->fd, *name, s, AT_SYMLINK_NOFOLLOW) == 0 ? 1 : -2;
}

// Reject ambiguous ancestry, including multiple physical stores. The caller
// further limits the result to drivers classified as physical in this sample.
static uint64_t dm_single_storage_driver(io_registry_entry_t media) {
    io_registry_entry_t node = media;
    IOObjectRetain(node);
    uint64_t identity = 0;
    for (unsigned depth = 0; depth < 24; depth++) {
        if (IOObjectConformsTo(node, kIOBlockStorageDriverClass)) {
            if (IORegistryEntryGetRegistryEntryID(node, &identity) != KERN_SUCCESS) identity = 0;
            break;
        }
        io_iterator_t parents = IO_OBJECT_NULL;
        if (IORegistryEntryGetParentIterator(node, kIOServicePlane, &parents) != KERN_SUCCESS) break;
        io_registry_entry_t parent = IOIteratorNext(parents);
        io_registry_entry_t other = IOIteratorNext(parents);
        bool valid = parent && !other && IOIteratorIsValid(parents);
        IOObjectRelease(parents);
        if (other) IOObjectRelease(other);
        if (!valid) {
            if (parent) IOObjectRelease(parent);
            break;
        }
        IOObjectRelease(node);
        node = parent;
    }
    IOObjectRelease(node);
    return identity;
}

int dm_collect_volume_activity(DMVolumeActivity *buffer, int capacity) {
    if (!buffer || capacity <= 0) return 0;
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count <= 0 || count > 4096) return 0;
    struct statfs *mounts = calloc((size_t)count, sizeof(*mounts));
    if (!mounts) return 0;
    int found = getfsstat(mounts, (int)(count * sizeof(*mounts)), MNT_NOWAIT);
    int written = 0;
    for (int i = 0; i < found && i < count && written < capacity; i++) {
        const struct statfs *mount = &mounts[i];
        const char *path = mount->f_mntonname;
        if (!(mount->f_flags & MNT_LOCAL) || (mount->f_flags & MNT_RDONLY)
            || strncmp(mount->f_mntfromname, "/dev/disk", 9) != 0) continue;
        if (strcmp(path, "/System/Volumes/Data") && strcmp(path, "/System/Volumes/VM")
            && strncmp(path, "/Volumes/", 9) && strcmp(path, "/")) continue;
        const char *bsd = mount->f_mntfromname + 5;
        CFMutableDictionaryRef match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd);
        if (!match) continue;
        io_service_t media = IOServiceGetMatchingService(kIOMainPortDefault, match);
        if (!media) continue;
        DMVolumeActivity sample = {0};
        sample.driver_id = dm_single_storage_driver(media);
        struct statfs fresh;
        if (!sample.driver_id || IORegistryEntryGetRegistryEntryID(media, &sample.media_id) != KERN_SUCCESS
            || statfs(path, &fresh) != 0 || memcmp(&fresh.f_fsid, &mount->f_fsid, sizeof(fsid_t))
            || strcmp(fresh.f_mntfromname, mount->f_mntfromname) || strcmp(fresh.f_mntonname, path)
            || fresh.f_bsize == 0 || fresh.f_bavail > INT64_MAX / fresh.f_bsize) {
            IOObjectRelease(media);
            continue;
        }
        memcpy(&sample.mount_id, &fresh.f_fsid, sizeof(fresh.f_fsid));
        sample.available = (int64_t)(fresh.f_bavail * fresh.f_bsize);
        strlcpy(sample.name, strrchr(path, '/') + 1, sizeof(sample.name));
        strlcpy(sample.bsd_name, bsd, sizeof(sample.bsd_name));
        sample.block_writes = sample.metadata_writes = -1;
        if (IOObjectConformsTo(media, "AppleAPFSVolume")) {
            sample.apfs = 1;
            CFTypeRef stats = IORegistryEntryCreateCFProperty(media, CFSTR("Statistics"), NULL, 0);
            if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
                sample.block_writes = dm_optional_counter(stats, CFSTR("Bytes written to block device"));
                sample.metadata_writes = dm_optional_counter(stats, CFSTR("Metadata: Number of bytes written"));
            }
            if (stats) CFRelease(stats);
        }
        IOObjectRelease(media);
        buffer[written++] = sample;
    }
    free(mounts);
    return written;
}
