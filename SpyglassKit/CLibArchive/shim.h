// macOS ships libarchive (/usr/lib/libarchive.2.dylib, and libarchive.tbd in
// the SDK) but not its headers. These are the declarations Spyglass uses,
// as they appear in libarchive 3.x's archive.h and archive_entry.h; the
// library has kept them stable since 3.0.
#include <stdint.h>
#include <sys/types.h>
#include <time.h>

struct archive;
struct archive_entry;

#define ARCHIVE_EOF 1
#define ARCHIVE_OK 0
#define ARCHIVE_RETRY (-10)
#define ARCHIVE_WARN (-20)
#define ARCHIVE_FAILED (-25)
#define ARCHIVE_FATAL (-30)

#define AE_IFMT 0170000
#define AE_IFREG 0100000
#define AE_IFLNK 0120000
#define AE_IFDIR 0040000

#define ARCHIVE_FORMAT_RAR_V5 0x100000

typedef ssize_t archive_read_callback(struct archive *, void *client_data, const void **buffer);
typedef int64_t archive_skip_callback(struct archive *, void *client_data, int64_t request);
typedef int64_t archive_seek_callback(struct archive *, void *client_data, int64_t offset, int whence);

struct archive *archive_read_new(void);
int archive_read_free(struct archive *);

int archive_read_support_filter_bzip2(struct archive *);
int archive_read_support_filter_compress(struct archive *);
int archive_read_support_filter_gzip(struct archive *);
int archive_read_support_filter_lzip(struct archive *);
int archive_read_support_filter_lzma(struct archive *);
int archive_read_support_filter_xz(struct archive *);

int archive_read_support_format_7zip(struct archive *);
int archive_read_support_format_cab(struct archive *);
int archive_read_support_format_cpio(struct archive *);
int archive_read_support_format_lha(struct archive *);
int archive_read_support_format_rar(struct archive *);
int archive_read_support_format_rar5(struct archive *);
int archive_read_support_format_tar(struct archive *);
int archive_read_support_format_xar(struct archive *);

int archive_read_set_read_callback(struct archive *, archive_read_callback *);
int archive_read_set_seek_callback(struct archive *, archive_seek_callback *);
int archive_read_set_skip_callback(struct archive *, archive_skip_callback *);
int archive_read_set_callback_data(struct archive *, void *);
int archive_read_open1(struct archive *);

int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_skip(struct archive *);

/// Bytes through filter `n`: 0 is the decompressed stream the format
/// reads, -1 the raw bytes the read callback supplied.
int64_t archive_filter_bytes(struct archive *, int n);
int archive_format(struct archive *);
const char *archive_error_string(struct archive *);

const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_pathname_utf8(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
int archive_entry_size_is_set(struct archive_entry *);
time_t archive_entry_mtime(struct archive_entry *);
long archive_entry_mtime_nsec(struct archive_entry *);
int archive_entry_mtime_is_set(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);
const char *archive_entry_symlink_utf8(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
const char *archive_entry_hardlink_utf8(struct archive_entry *);
int archive_entry_is_encrypted(struct archive_entry *);
