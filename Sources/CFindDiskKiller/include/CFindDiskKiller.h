#ifndef CFINDDISKKILLER_H
#define CFINDDISKKILLER_H

#include <stdint.h>

#define DM_PROCESS_NAME_MAX 256
#define DM_PROCESS_PATH_MAX 4096
#define DM_DISK_NAME_MAX 256
#define DM_BSD_NAME_MAX 64
#define DM_INTERFACE_NAME_MAX 64
#define DM_OPEN_FILE_PATH_MAX 1024
#define DM_FILE_EVENT_PATH_MAX 1024

typedef struct {
    int32_t pid;
    uint64_t start_abstime;
    uint64_t cpu_time_ns;
    uint64_t bytes_read;
    uint64_t bytes_written;
    uint64_t resident_memory_bytes;
    char name[DM_PROCESS_NAME_MAX];
    char path[DM_PROCESS_PATH_MAX];
} DMProcessIO;

typedef struct {
    uint64_t registry_id;
    uint64_t bytes_read;
    uint64_t bytes_written;
    uint64_t read_operations;
    uint64_t write_operations;
    uint64_t capacity;
    uint8_t is_physical;
    uint8_t has_operation_counts;
    char name[DM_DISK_NAME_MAX];
    char bsd_name[DM_BSD_NAME_MAX];
} DMDiskIO;

typedef struct {
    uint64_t cpu_user_ticks;
    uint64_t cpu_system_ticks;
    uint64_t cpu_nice_ticks;
    uint64_t cpu_idle_ticks;
    uint64_t memory_total_bytes;
    uint64_t memory_used_bytes;
    uint64_t memory_cached_bytes;
    uint64_t memory_compressed_bytes;
    uint64_t memory_available_bytes;
    uint8_t memory_stats_available;
} DMSystemStats;

typedef struct {
    uint32_t index;
    uint64_t user_ticks;
    uint64_t system_ticks;
    uint64_t nice_ticks;
    uint64_t idle_ticks;
} DMCPUCoreStats;

typedef struct {
    uint32_t interface_index;
    uint64_t bytes_in;
    uint64_t bytes_out;
    char name[DM_INTERFACE_NAME_MAX];
} DMNetworkInterface;

typedef struct {
    int32_t pid;
    int32_t fd;
    uint32_t open_flags;
    uint32_t device;
    uint64_t inode;
    int32_t vnode_type;
    int64_t file_size;
    int64_t file_blocks;
    uint16_t link_count;
    char path[DM_OPEN_FILE_PATH_MAX];
} DMOpenFile;

typedef struct {
    uint64_t event_id;
    uint64_t flags;
    char path[DM_FILE_EVENT_PATH_MAX];
} DMFileChangeEvent;

typedef struct DMFSEventWatcher DMFSEventWatcher;

int dm_collect_process_io(DMProcessIO *buffer, int capacity);
int dm_collect_process_path(int32_t pid, char *buffer, int capacity);
typedef struct {
    uint64_t driver_id;
    uint64_t media_id;
    uint64_t mount_id;
    int64_t available;
    int64_t block_writes;
    int64_t metadata_writes;
    uint8_t apfs;
    char name[DM_DISK_NAME_MAX];
    char bsd_name[DM_BSD_NAME_MAX];
} DMVolumeActivity;

int dm_collect_volume_activity(DMVolumeActivity *buffer, int capacity);
int dm_collect_disk_io(DMDiskIO *buffer, int capacity);
int dm_collect_system_stats(DMSystemStats *stats);
int dm_collect_cpu_core_stats(DMCPUCoreStats *buffer, int capacity);
int dm_collect_network_interfaces(DMNetworkInterface *buffer, int capacity);
int dm_disk_protocol_is_virtual(const char *protocol_name);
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
);
int dm_file_descriptor_kind(
    int32_t pid,
    uint64_t expected_start_abstime,
    int32_t file_descriptor
);
DMFSEventWatcher *dm_fsevent_watcher_create(const char *root_path);
DMFSEventWatcher *dm_fsevent_watcher_create_paths(
    const char *const root_paths[],
    int path_count
);
int dm_fsevent_watcher_start(DMFSEventWatcher *watcher);
#include <sys/stat.h>
typedef struct DMStorageReader DMStorageReader;
DMStorageReader *dm_storage_open(const char *path, uint64_t expected_device, uint64_t expected_inode);
DMStorageReader *dm_storage_prefetch(const char *path, uint64_t expected_device, uint64_t expected_inode);
// Read private allocation in the same batch for supplemental roots. -1 if unavailable.
DMStorageReader *dm_storage_prefetch_private(const char *path, uint64_t expected_device, uint64_t expected_inode);
int64_t dm_storage_private_bytes(const DMStorageReader *reader);
// Names are valid until the next call. A negative result indicates an incomplete traversal.
int dm_storage_next(DMStorageReader *reader, struct stat *info, const char **name);
void dm_storage_close(DMStorageReader *reader);
uint64_t dm_storage_event_cursor(void);
int dm_storage_history_clean(const char *path, uint64_t cursor);
uint64_t dm_storage_stamp(uint64_t inode, int64_t seconds, int64_t nanos);
int dm_storage_directory_stamp(const char *path, uint64_t *stamp, uint64_t *count);
void dm_fsevent_watcher_flush(DMFSEventWatcher *watcher);
int dm_fsevent_watcher_drain(
    DMFSEventWatcher *watcher,
    DMFileChangeEvent *buffer,
    int capacity,
    int *had_gap
);
void dm_fsevent_watcher_force_gap(DMFSEventWatcher *watcher);
void dm_fsevent_watcher_destroy(DMFSEventWatcher *watcher);

#endif
