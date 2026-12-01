/*
   @file
   @author  Calvin Tee (collectskin.com)
   @author  Sudarshan S. Chawathe (eip10.org)
   @version 0.1

   @section License

   BSD; see comments in main source files for details.

   @section Description

   A FUSE-based filesystem using the Android ADB interface.

   @mainpage

   adbFS: A FUSE-based filesystem using the Android ADB interface.

   Usage: To mount use

   @code adbfs mountpoint @endcode

   where mountpoint is a suitable directory. To unmount, use

   @code fusermount -u mountpoint @endcode

   as usual for FUSE.

   The above assumes you have a fairly standard Android development
   setup, with adb in the path, busybox available on the Android
   device, etc.  Everything is very lightly tested and a work in
   progress.  Read the source and use with caution.

*/

/*
 *      Software License Agreement (BSD License)
 *
 *      Copyright (c) 2010-2011, Calvin Tee (collectskin.com)
 *
 *      2011-12-25 Updated by Sudarshan S. Chawathe (chaw@eip10.org).
 *                 Fixed some problems due to filenames with spaces.
 *                 Added comments and miscellaneous small changes.
 *
 *      All rights reserved.
 *
 *      Redistribution and use in source and binary forms, with or without
 *      modification, are permitted provided that the following conditions are
 *      met:
 *
 *      * Redistributions of source code must retain the above copyright
 *        notice, this list of conditions and the following disclaimer.
 *      * Redistributions in binary form must reproduce the above
 *        copyright notice, this list of conditions and the following disclaimer
 *        in the documentation and/or other materials provided with the
 *        distribution.
 *      * Neither the name of the  nor the names of its
 *        contributors may be used to endorse or promote products derived from
 *        this software without specific prior written permission.
 *
 *      THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 *      "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 *      LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 *      A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
 *      OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
 *      SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
 *      LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 *      DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 *      THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 *      (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 *      OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#define FUSE_USE_VERSION 26
#include "utils.h"
#include <unistd.h>

#include<stddef.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/statvfs.h>
#include <pwd.h>
#include <grp.h>
#include <mutex>
#include <memory>
#include <set>

void handler(int sig) {
  void *array[10];
  size_t size;

  // get void*'s for all entries on the stack
  size = backtrace(array, 10);

  // print out all the frames to stderr
  fprintf(stderr, "Error: signal %d:\n", sig);
  backtrace_symbols_fd(array, size, 2);
  exit(1);
}


using namespace std;

void shell_escape_command(string&);
void adb_shell_escape_command(string&);
queue<string> adb_push(const string&, const string&);
queue<string> adb_pull(const string&, const string&);
queue<string> adb_shell(const string&, bool);
queue<string> shell(const string&);

static const char PERMISSION_ERR_MSG[] = ": Permission denied";
static const char TOUCH_TOYBOX_GNU_DATE_ERR_MSG[] = "touch: bad '@";
static const char TOUCH_BUSYBOX_GNU_DATE_ERR_MSG[] = "touch: invalid date '@";



string tempDirPath;
map<string,fileCache> fileData;
// DroidMount: FUSE runs ops on several threads; the stat cache and the device must
// change atomically, or a getattr `ls` racing a create's `push` caches "no such file"
// and Finder aborts the copy with -43.
static std::recursive_mutex metaLock;
#define META_LOCK std::lock_guard<std::recursive_mutex> _metaGuard(metaLock)
void shell_escape_path(string &path);
// fileData key for a FUSE path (shell-escaped). getattr/readdir/open/readlink store
// under it; invalidateCache takes the raw FUSE path and maps it the same way.
static string cacheKey(const string& fusePath) {
    string k = fusePath;
    shell_escape_path(k);
    return k;
}
void invalidateCache(const string& path) {
    cout << "invalidate cache " << path << endl;
    META_LOCK;
    map<string, fileCache>::iterator it = fileData.find(cacheKey(path));
    if (it != fileData.end())
        fileData.erase(it);
}

map<int,bool> filePendingWrite;
// Own small lock (not META_LOCK) so per-chunk writes never wait on a getattr's ls.
static std::mutex pendingLock;
map<string,bool> fileTruncated;
bool touch_gnu_mode = true;

// DroidMount (lazy-reads): per-open state for read-only opens.
// Finder/Quick Look open files in a folder just to preview them, so read-only
// opens no longer adb-pull the whole file up front (see adb_open). Instead we
// remember the remote size, fetch only the ranges actually read (adb_read),
// and "upgrade" to a one-shot full pull once the client clearly wants the
// content. Keyed by the fd we hand back in fi->fh.
struct ReadOnlyState {
    long long size;     // remote size in bytes (-1 = unknown)
    bool pulled;        // full content fetched locally; serve via pullFd
    long long ddBytes;  // bytes served via dd range reads so far
    int pullFd;         // fd for the pulled file (-1 = none). adb pull
                        // REPLACES the temp file (new inode), so the fd from
                        // adb_open goes stale and must be re-opened.
};
static map<int, ReadOnlyState> roState;
static std::mutex roStateLock;

// One mutex per remote path, serializing adb_pull/push of the same file
// across concurrent FUSE threads (the libfuse 2 handler runs multithreaded).
static map<string, shared_ptr<mutex>> pullLocks;
static mutex pullLocksLock;

static shared_ptr<mutex> pullMutexFor(const string& path) {
    lock_guard<mutex> g(pullLocksLock);
    map<string, shared_ptr<mutex>>::iterator it = pullLocks.find(path);
    if (it == pullLocks.end())
        it = pullLocks.insert(make_pair(path, shared_ptr<mutex>(new mutex()))).first;
    return it->second;
}

/**
   Custom options
 */

struct adb_config {
    bool rescan;
    char *rootdir;   // NULL => "/" (whole device)
};

static struct fuse_opt adb_opts[] = {
    { "rescan", offsetof(struct adb_config, rescan), true },
    { "rootdir=%s", offsetof(struct adb_config, rootdir), -1 },
    FUSE_OPT_END
};

static struct adb_config adbfs_conf;

// DroidMount: prefix for all device paths. FUSE paths are relative to the
// mountpoint; the daemon serves them from <devRoot><fusePath> on the phone.
// Defaults to "/" (upstream behavior: whole device). DroidMount.app mounts
// with rootdir=/sdcard so the volume is the phone's user storage directly —
// at startup a symlink root is resolved (on most phones /sdcard points at
// /storage/emulated/0), because `ls -ld` on a symlink looks like "no file".
static string devRoot = "/";
static string devPath(const string& fusePath) {
    if (devRoot == "/") return fusePath;
    if (fusePath == "/") return devRoot;
    return devRoot + fusePath;
}

/**
   Return the result of executing the given command string, using
   exec_command, on the local host.

   @param command the command to execute.
   @see exec_command.
 */
queue<string> shell(const string& command)
{
    string actual_command;
    actual_command.assign(command);
    //shell_escape_command(actual_command);
    return exec_command(actual_command);
}

/**
   Return the result of executing the given command on the Android
   device using adb.

   The given string command is prefixed with "adb shell " to
   yield the adb command line.

   @param command the command to execute.
   @see exec_command.
   @todo perhaps avoid use of local shell to simplify escaping.
 */
queue<string> adb_shell(const string& command, bool getStderr = false)
{
    string actual_command;
    actual_command.assign(command);
    //adb_shell_escape_command(actual_command);
    actual_command.insert(0, "adb shell \"");
    actual_command.append("\"");
    if (getStderr) actual_command.append(" 2>&1");
    return exec_command(actual_command);
}

/**
   Modify, in place, the given string by escaping characters that are
   special to the shell.

   @param cmd the string to be escaped.
   @see adb_shell_escape_command.
   @todo check/simplify escaping.
 */
void shell_escape_command(string& cmd)
{
    string_replacer(cmd,"\\","\\\\");
    string_replacer(cmd,"'","\\'");
    string_replacer(cmd,"`","\\`");
}

/**
   Modify, in place, the given string by escaping characters that are
   special to the adb shell.

   @param cmd the string to be escaped.
   @see shell_escape_command.
   @todo check/simplify escaping.
 */
void adb_shell_escape_command(string& cmd)
{
    string_replacer(cmd,"\\","\\\\");
    string_replacer(cmd,"(","\\(");
    string_replacer(cmd,")","\\)");
    string_replacer(cmd,"'","\\'");
    string_replacer(cmd,"`","\\`");
    string_replacer(cmd,"|","\\|");
    string_replacer(cmd,"&","\\&");
    string_replacer(cmd,";","\\;");
    string_replacer(cmd,"<","\\<");
    string_replacer(cmd,">","\\>");
    string_replacer(cmd,"*","\\*");
    string_replacer(cmd,"#","\\#");
    string_replacer(cmd,"%","\\%");
    string_replacer(cmd,"=","\\=");
    string_replacer(cmd,"~","\\~");
    string_replacer(cmd,"/[0;0m","");
    string_replacer(cmd,"/[1;32m","");
    string_replacer(cmd,"/[1;34m","");
    string_replacer(cmd,"/[1;36m","");
}

/**
   Modify, in place, the given path string by escaping special characters.

   @param path the string to modify.
   @see shell_escape_command.
   @todo check/simplify escaping.
 */
void shell_escape_path(string &path)
{
  string_replacer(path, "'", "'\\''");
  string_replacer(path, "\"", "\\\"");
}

// DroidMount (fast browsing): short-TTL cache of `ls -la` directory listings,
// keyed like fileData (escaped FUSE path). Finder re-lists a directory on
// focus changes, refreshes and back-navigation; serving those from a 2 s
// cache makes navigation instant while bounding staleness for changes made
// outside the mount (camera, media scanner, bulk transfers that bypass the
// mount). Mutations through the mount invalidate the affected parent
// immediately (invalidateParentListing).
static const time_t DIR_LISTING_TTL = 2;
struct DirListing {
    vector<string> lines;
    time_t at;
};
static map<string, DirListing> dirListings;
static mutex dirListingsLock;

static bool dirListingGet(const string& key, vector<string>& lines) {
    lock_guard<mutex> g(dirListingsLock);
    map<string, DirListing>::iterator it = dirListings.find(key);
    if (it == dirListings.end()) return false;
    if (time(NULL) - it->second.at >= DIR_LISTING_TTL) {
        dirListings.erase(it);
        return false;
    }
    lines = it->second.lines;
    return true;
}

static void dirListingPut(const string& key, const vector<string>& lines) {
    lock_guard<mutex> g(dirListingsLock);
    DirListing e;
    e.lines = lines;
    e.at = time(NULL);
    dirListings[key] = e;
}

// DroidMount (fast browsing): drop the cached listing of the PARENT of a FUSE
// path so the next readdir re-fetches from the device after a mutation.
// (The mutated entry's own fileData stat is handled by invalidateCache.)
static void invalidateParentListing(const string& path) {
    string parent;
    if (path.empty() || path == "/") {
        parent = "/";
    } else {
        size_t slash = path.find_last_of('/');
        parent = (slash == 0) ? "/" : path.substr(0, slash);
    }
    string key = parent;
    shell_escape_path(key);
    lock_guard<mutex> g(dirListingsLock);
    dirListings.erase(key);
}

/**
   Make a secure temporary directory for each mounted filesystem. Use with
   ANDROID_SERIAL environment variable to mount multiple phones at once.

   Also set up a callback to cleanup after ourselves on clean shutdown.
 */
void cleanupTmpDir(void) {
    string command = "rm -rf ";
    command.append(tempDirPath);
    shell(command);
}

void makeTmpDir(void) {
    char adbfsTemplate[]="/tmp/adbfs-XXXXXX";
    tempDirPath.assign(mkdtemp(adbfsTemplate));
    tempDirPath.append("/");
    atexit(&cleanupTmpDir);
}

/**
   Set a given string to an adb push or pull command with given paths.

   @param cmd string to which the adb command is written.
   @param push true for a push command, false for pull.
   @param local_path path on local host for push or pull command.
   @param remote_path path on remote device for push or pull command.
   @see adb_pull.
   @see adb_push.
 */
void adb_push_pull_cmd(string& cmd, const bool push,
		       const string& local_path, const string& remote_path)
{
    cmd.assign("adb ");
    cmd.append((push ? "push '" : "pull '"));
    cmd.append((push ? local_path : remote_path));
    cmd.append("' '");
    cmd.append((push ? remote_path : local_path));
    cmd.append("'");
}

/**
   Copy (using adb pull) a file from the Android device to the local
   host.

   @param remote_source Android-side file path to copy.
   @param local_destination local host-side destination path for copy.
   @return result of the "adb pull ..." executed using exec_command.
   @see adb_push.
   @see adb_push_pull_cmd.
   @todo perhaps avoid or simplify shell-escaping.
   @bug problems with files with spaces in filenames (adb bug?)
 */
queue<string> adb_pull(const string& remote_source,
		       const string& local_destination)
{
    string cmd;
    adb_push_pull_cmd(cmd, false, local_destination, remote_source);
    return exec_command(cmd);
}

/**
   Copy (using adb push) a file from the local host to the Android
   device. Very similar to adb_pull.

   @see adb_pull.
   @see adb_push_pull_cmd.
   @bug problems with files with spaces in filenames (adb bug?)
 */
queue<string> adb_push(const string& local_source,
		       const string& remote_destination)
{
    string cmd;
    adb_push_pull_cmd(cmd, true, local_source, remote_destination);
    // Note: no invalidateCache here — cache keys are FUSE paths (relative to
    // the mountpoint), while remote_destination is the full device path.
    // Callers invalidate the cache themselves.
    return exec_command(cmd);
}

/**
   Tells Android to rescan the remote file for media changes.
 */
queue<string> adb_rescan_file(const string& remote_path)
{
    string cmd;
    cmd.assign("am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d 'file://");
    cmd.append(remote_path);
    cmd.append("'");
    return adb_shell(cmd);
}

/**
   Tells Android to remove the remote directory from its media database.
 */
queue<string> adb_rescan_dir_removed(const string& remote_path)
{
    string cmd;
    cmd.assign("am broadcast -a android.intent.action.MEDIA_UNMOUNTED -d 'file://");
    cmd.append(remote_path);
    cmd.append("'");
    return adb_shell(cmd);
}

/**
   adbFS implementation of FUSE interface function fuse_operations.getattr.
   @todo check shell escaping.
 */



int strmode_to_rawmode(const string& str) {
    int fmode = 0;
    switch (str[0]) {
    case 's': fmode |= S_IFSOCK; break;
    case 'l': fmode |= S_IFLNK; break;
    case '-': fmode |= S_IFREG; break;
    case 'd': fmode |= S_IFDIR; break;
    case 'b': fmode |= S_IFBLK; break;
    case 'c': fmode |= S_IFCHR; break;
    case 'p': fmode |= S_IFIFO; break;
    }

    if (str[1] == 'r') fmode |= S_IRUSR;
    if (str[2] == 'w') fmode |= S_IWUSR;
    switch (str[3]) {
    case 'x': fmode |= S_IXUSR; break;
    case 's': fmode |= S_ISUID | S_IXUSR; break;
    case 'S': fmode |= S_ISUID; break;
    }

    if (str[4] == 'r') fmode |= S_IRGRP;
    if (str[5] == 'w') fmode |= S_IWGRP;
    switch (str[6]) {
    case 'x': fmode |= S_IXGRP; break;
    case 's': fmode |= S_ISGID | S_IXGRP; break;
    case 'S': fmode |= S_ISGID; break;
    }

    if (str[7] == 'r') fmode |= S_IROTH;
    if (str[8] == 'w') fmode |= S_IWOTH;
    switch (str[9]) {
    case 'x': fmode |= S_IXOTH; break;
    case 't': fmode |= S_ISVTX | S_IXOTH; break;
    case 'T': fmode |= S_ISVTX; break;
    }

    return fmode;

        // In octal,
        //     // 40XXX is folder, 100xxx is file
        //         // xxx is regular mode e.g. 755 = -rwxr-xr-x
        //

}

// Heuristic to determine whether the output of ls produced
// an actual file
bool is_valid_ls_output(const string& file) {
  /* The specific error messages we are looking for (from the android source)-
     (in listdir) "opendir failed, strerror"
     (in show_total_size) "stat failed on filename, strerror"
     (in listfile_size) "lstat 'filename' failed: strerror"

     Thus, we can abuse this a little and just make sure that the second
     character is either "r" or "-", and assume it's an error otherwise.

     To eliminate cases such as /rfile: no such file or directory from
     producing false-positives, we also check whether the first character
     is a slash

     It'd be really nice if we could actually take the strerrors and convert
     them back to codes, but I fear that involves undoing localization.
  */
  if (file[0] == '/') return false;
  if (file[1] != 'r' && file[1] != '-') return false;
  return true;
}

/* macOS AppleDouble sidecars ("._name"): Finder writes these next to every copy and
   treats failure as error -43. They are useless on Android, so swallow the ones
   created through this mount: they live only in appledoubleFakes (guarded by
   metaLock) as in-memory files. macOS keeps xattrs on this NFS mount in them, so
   their bytes are kept (until unlink/unmount; never on the phone): a 0-byte sidecar
   makes listxattr/getxattr fail and `cp` reports it. Real "._" files already on the
   phone are not in the map and behave like any other file. */
static map<string, string> appledoubleFakes;
static const size_t FAKE_MAX = 1 << 20;  // per-sidecar cap; bytes past it are dropped
static bool is_appledouble(const char *path) {
    const char *b = strrchr(path, '/');
    b = b ? b + 1 : path;
    return b[0] == '.' && b[1] == '_';
}
static bool is_swallowed(const char *path) {
    if (!is_appledouble(path)) return false;
    META_LOCK;
    return appledoubleFakes.count(path) != 0;
}
// create/mknod of a "._" path: record it as a fake instead of writing to the phone.
static bool swallow_new(const char *path) {
    if (!is_appledouble(path)) return false;
    META_LOCK;
    appledoubleFakes.emplace(path, string());
    return true;
}
#define SWALLOW(path, ret) if (is_swallowed(path)) return (ret)
// fi->fh of an open fake sidecar. fd ops check it, not the set: the fake may leave
// the set (unlink/rename) while still open, and fh 0 would hit a real fd.
#define FAKE_FH ((uint64_t)-1)

static int adb_getattr(const char *path, struct stat *stbuf)
{
    META_LOCK;
    if (is_swallowed(path)) {
        memset(stbuf, 0, sizeof(struct stat));
        stbuf->st_mode = S_IFREG | 0644;
        stbuf->st_nlink = 1;
        stbuf->st_size = appledoubleFakes[path].size();
        stbuf->st_uid = getuid();
        stbuf->st_gid = getgid();
        stbuf->st_atime = stbuf->st_mtime = stbuf->st_ctime = time(NULL);
        // macOS setxattr over NFS stores xattrs in this "._" file and rejects it
        // (EPERM) unless its owner matches the data file's: report that owner.
        string data(path);
        size_t b = data.rfind('/') + 1;
        data.erase(b, 2);
        struct stat dst;
        if (adb_getattr(data.c_str(), &dst) == 0) {
            stbuf->st_uid = dst.st_uid;
            stbuf->st_gid = dst.st_gid;
        }
        return 0;
    }
    cout << "adb_getattr" << endl;
    int res = 0;
    struct passwd * foruid;
    struct group * forgid;
    memset(stbuf, 0, sizeof(struct stat));
    queue<string> output;
    string path_string = cacheKey(path);   // cache key: FUSE path
    string dev = devPath(path);
    shell_escape_path(dev);           // device command: full device path
    // TODO /caching?
    //
    vector<string> output_chunk;
    if (fileData.find(path_string) ==  fileData.end()
	|| fileData[path_string].timestamp + 30 < time(NULL)) {
        string command = "ls -l -a -d '";
        command.append(dev);
        command.append("'");
        output = adb_shell(command, true);
        if (output.empty()) return -EAGAIN; /* no phone */
        // error format: "/sbin/healthd: Permission denied"
        if (
            output.front().length() > sizeof(PERMISSION_ERR_MSG) &&
            (!output.front().compare(output.front().length() - sizeof(PERMISSION_ERR_MSG) + 1,
                                    sizeof(PERMISSION_ERR_MSG) - 1, PERMISSION_ERR_MSG)))
        {
            fileData[path_string].statOutput.erase();
        } else {
            output_chunk = make_array(output.front());
            if (!is_valid_ls_output(output_chunk[0])) {
                // never cache "no such file": a create may be about to land
                fileData.erase(path_string);
                return -ENOENT;
            }
            fileData[path_string].statOutput = output.front();
        }
        fileData[path_string].timestamp = time(NULL);
    } else{
        output_chunk = make_array(fileData[path_string].statOutput);
        cout << "from cache " << path << "\n";
    }
    if (fileData[path_string].statOutput.empty()) {
        // return empty structure - file exists, but no info available
        stbuf->st_mode = S_IFREG;
        return res;
    }

    if(!is_valid_ls_output(output_chunk[0])) {
        return -ENOENT;
    }

    //
    // ls -lad explained
    // -rw-rw-r-- root     sdcard_rw   763362 2012-06-22 02:16 file.html
    //
    // Alternative
    // -rw-r--r--   1 root   root      5905 1970-01-01 01:00 ueventd.rc
    //stbuf->st_dev = atoi(output_chunk[1].c_str());     /* ID of device containing file */
    //
    // In octal,
    // 40XXX is folder, 100xxx is file
    // xxx is regular mode e.g. 755 = rwxr-xr-x
    //

    stbuf->st_ino = 1;      /* inode number, fake. */

    stbuf->st_mode = strmode_to_rawmode(output_chunk[0]); // | 0700

    int uid_offset = 0;

    stbuf->st_nlink = atoi(output_chunk[1].c_str());
    if (stbuf->st_nlink > 0) uid_offset = 1;
    else stbuf->st_nlink = 1;

    foruid = getpwnam(output_chunk[uid_offset + 1].c_str());
    if (foruid)
	    stbuf->st_uid = foruid->pw_uid;     /* user ID of owner */
    else
	    stbuf->st_uid = 98; /* 98 has been chosen (poorly) so that it doesn't map to anything */

    forgid = getgrnam(output_chunk[uid_offset + 2].c_str());
    if (forgid)
	    stbuf->st_gid = forgid->gr_gid;     /* group ID of owner */
    else
	    stbuf->st_gid = 98;

    //unsigned int device_id;
    //xtoi(output_chunk[6].c_str(),&device_id);
    //stbuf->st_rdev = device_id;    // device ID (if special file)

    int iDate;

    switch (stbuf->st_mode & S_IFMT) {
    case S_IFBLK:
    case S_IFCHR:
	    stbuf->st_rdev = atoi(output_chunk[uid_offset + 3].c_str()) * 256 +
                         atoi(output_chunk[uid_offset + 4].c_str());
	    stbuf->st_size = 0;
	    iDate = uid_offset + 5;
	    break;

	    break;

    case S_IFREG:
	    stbuf->st_size = atol(output_chunk[uid_offset + 3].c_str());    /* total size, in bytes */
	    iDate = uid_offset + 4;
	    break;

    default:
    case S_IFSOCK:
    case S_IFIFO:
    case S_IFLNK:
    case S_IFDIR:
	    stbuf->st_size = 0;
	    iDate = uid_offset + 3;
        if (output_chunk[iDate].find_first_of("-") == string::npos) ++iDate;
	    break;
    }

    // du calculates sizes based on number of 512b blocks
    stbuf->st_blksize = 512;
    stbuf->st_blocks = (stbuf->st_size + 256) / 512;

    //for (int k = 0; k < output_chunk.size(); ++k) cout << output_chunk[k] << " ";
    //cout << endl;

    vector<string> ymd = make_array(output_chunk[iDate], "-");
    vector<string> hm = make_array(output_chunk[iDate + 1], ":");


    //for (int k = 0; k < ymd.size(); ++k) cout << ymd[k] << " ";
    //cout << endl;
    //for (int k = 0; k <  hm.size(); ++k) cout <<  hm[k] << " ";
    //cout << endl;
    struct tm ftime;
    ftime.tm_year = atoi(ymd[0].c_str()) - 1900;
    ftime.tm_mon  = atoi(ymd[1].c_str()) - 1;
    ftime.tm_mday = atoi(ymd[2].c_str());
    ftime.tm_hour = atoi(hm[0].c_str());
    ftime.tm_min  = atoi(hm[1].c_str());
    ftime.tm_sec  = 0;
    ftime.tm_isdst = -1;
    time_t now = mktime(&ftime);
    //cout << "after mktime" << endl;

    //long now = time(0);

    stbuf->st_atime = now;   /* time of last access */
    //stbuf->st_atime = atol(output_chunk[11].c_str());   /* time of last access */
    stbuf->st_mtime = now;   /* time of last modification */
    //stbuf->st_mtime = atol(output_chunk[12].c_str());   /* time of last modification */
    stbuf->st_ctime = now;   /* time of last status change */
    //stbuf->st_ctime = atol(output_chunk[13].c_str());   /* time of last status change */
    return res;
}


size_t find_nth(int n, const string& substr, const string& corpus) {
    size_t p = 0;
    while (n--) {
        if ((( p = corpus.find_first_of(substr, p) )) == string::npos) return string::npos;
        p = corpus.find_first_not_of(substr, p);
    }
    return p;
}


/**
   adbFS implementation of FUSE interface function fuse_operations.readdir.
   @todo check shell escaping.
 */
static int adb_readdir(const char *path, void *buf, fuse_fill_dir_t filler,
    off_t offset, struct fuse_file_info *fi)
{
    META_LOCK;
    (void) offset;
    (void) fi;
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string = cacheKey(path);     // cache key: FUSE path
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);   // device command: full device path

    // DroidMount: re-listings within the TTL come from cache (see the
    // DIR_LISTING_TTL block above). An empty reply means the phone is gone —
    // don't cache that, or files would vanish from the listing for 2 s.
    vector<string> lines;
    if (!dirListingGet(path_string, lines)) {
        string command = "ls -l -a '";
        command.append(dev_escaped);
        command.append("'");
        queue<string> output = adb_shell(command);
        if (!output.empty()) {
            while (!output.empty()) {
                lines.push_back(output.front());
                output.pop();
            }
            dirListingPut(path_string, lines);
        }
    }

    /* cannot tell between "no phone" and "empty directory" */
    cout << "found files: " << lines.size() << endl;
    for (size_t li = 0; li < lines.size(); ++li) {
        // skip lines too short to process (should not happen)
        if (lines[li].length() >= 3) {
            // we can get e.g. "permission denied" during listing, need to check every line separately
            if (!is_valid_ls_output(lines[li])) {
                // error format: "lstat '//efs' failed: Permission denied"
                if (
                     lines[li].length() > sizeof(PERMISSION_ERR_MSG) &&
                     (!lines[li].compare(lines[li].length() - sizeof(PERMISSION_ERR_MSG) + 1,
                                        sizeof(PERMISSION_ERR_MSG) - 1, PERMISSION_ERR_MSG))) {
                    size_t nameStart = lines[li].rfind("/") + 1;
                    const string& fname_l = lines[li].substr(nameStart, lines[li].find("' ") - nameStart);
                    cout << "Adding file:" << fname_l << ":" << endl;
                    filler(buf, fname_l.c_str(), NULL, 0);
                    const string& path_string_c = path_string
                        + (path_string == "/" ? "" : "/") + fname_l;

                    cout << "caching " << path_string_c << " = " << lines[li] <<  endl;
                    fileData[path_string_c].statOutput.erase();
                    fileData[path_string_c].timestamp = time(NULL);
                    cout << "cached " << endl;
                }
            } else {
                // Start of filename = `ls -la` time separator + 4
                size_t nameStart = lines[li].find_first_of(":") + 4;
                const string& fname_l = lines[li].substr(nameStart);
                const string fname_n = fname_l.substr(0, fname_l.find(" -> "));
                cout << "Adding file:" << fname_n <<":" << endl;
                filler(buf, fname_n.c_str(), NULL, 0);
                const string path_string_c = path_string
                    + (path_string == "/" ? "" : "/") + fname_n;

                cout << "caching " << path_string_c << " = " << lines[li] <<  endl;
                fileData[path_string_c].statOutput = lines[li];
                fileData[path_string_c].timestamp = time(NULL);
                cout << "cached " << endl;
            }
        }
    }
    cout << "done with found files" << endl;


    return 0;
}


static bool str_all_digits(const string& s) {
    if (s.empty()) return false;
    for (size_t i = 0; i < s.size(); ++i)
        if (!isdigit((unsigned char)s[i])) return false;
    return true;
}

// DroidMount (lazy-reads): read the size field out of an `ls -l -a -d` line.
// Layout: mode nlink owner group size date time name, but when the nlink
// column is 0 the owner/group pair shifts left (mirrors adb_getattr's
// uid_offset, which indexes the size as uid_offset + 3).
static long long parse_ls_size(const string& line) {
    if (!is_valid_ls_output(line)) return -1;
    vector<string> t = make_array(line);
    int uid_offset = 0;
    if (t.size() >= 2 && str_all_digits(t[1]) && atoi(t[1].c_str()) > 0)
        uid_offset = 1;
    size_t sizeIdx = (size_t)(3 + uid_offset);
    if (t.size() < sizeIdx + 1) return -1;
    if (!str_all_digits(t[sizeIdx])) return -1;
    return atoll(t[sizeIdx].c_str());
}

static bool parse_ls_is_dir(const string& line) {
    return is_valid_ls_output(line) && line[0] == 'd';
}

// DroidMount (lazy-reads) strategy thresholds.
//
// Files at or under FULL_PULL_MAX are pulled in full on first read: one adb
// call, then every subsequent read is a fast local pread. Above it we stay
// on dd range reads (cheap peeks: thumbnails / Quick Look of a big video)
// unless the client shows it really wants the content:
//   - a single read request of >= LARGE_READ (consumers read in big chunks), or
//   - cumulative dd bytes >= PULL_UPGRADE_AT (file must be <= PULL_UPGRADE_MAX).
static const long long FULL_PULL_MAX    = 32LL * 1024 * 1024;
static const long long LARGE_READ       = 128LL * 1024;
static const long long PULL_UPGRADE_MAX = 256LL * 1024 * 1024;
static const long long PULL_UPGRADE_AT  = 8LL * 1024 * 1024;
// Bound a single dd fetch so a huge read request can't blow up the buffer.
static const size_t   MAX_DD_FETCH      = 8 * 1024 * 1024;

/*
   adbFS implementation of fuse_operations.statfs.

   Added for DroidMount: without this the mounted volume reports 0 bytes free, so
   Finder/NFS refuse any copy *into* the phone with "not enough space available".
   We report /sdcard's real free/total space by parsing `df -k /sdcard` on the device.
   macOS calls statfs on the mount root (device "/"), whose filesystem is Android's
   tiny, always-full root partition — useless and misleading. The writable area this
   tool exists for is /sdcard, so we always report that. Columns are:
   Filesystem 1K-blocks Used Available [Use%] Mounted-on, so the numeric tokens are
   [total, used, available]; df -k blocks are 1 KiB.
 */
static struct statvfs statfs_cached;
static time_t statfs_cached_at = 0;
static bool statfs_cached_valid = false;
static mutex statfs_lock;

static int adb_statfs(const char *path, struct statvfs *stbuf) {
    (void)path;   // always report /sdcard, regardless of which path was queried
    memset(stbuf, 0, sizeof(struct statvfs));

    // DroidMount: Finder/NFS probe free space often; `df` is one adb spawn,
    // so serve a short-TTL cache instead of hitting the device every call.
    {
        lock_guard<mutex> g(statfs_lock);
        if (statfs_cached_valid && time(NULL) - statfs_cached_at < 5) {
            *stbuf = statfs_cached;
            return 0;
        }
    }

    queue<string> output = adb_shell("df -k /sdcard");

    unsigned long long total_k = 0, avail_k = 0;
    while (!output.empty()) {
        string line = output.front(); output.pop();
        vector<string> cols = make_array(line);
        vector<unsigned long long> nums;
        for (size_t i = 0; i < cols.size(); ++i) {
            string t = cols[i];
            if (!t.empty() && t[t.size() - 1] == '%') t = t.substr(0, t.size() - 1);
            if (str_all_digits(t)) nums.push_back(strtoull(t.c_str(), NULL, 10));
        }
        if (nums.size() >= 3) { total_k = nums[0]; avail_k = nums[2]; break; }
    }

    if (total_k == 0) {
        // Couldn't parse df: advertise a large volume so writes aren't blocked.
        total_k = 64ULL * 1024 * 1024;   // 64 GiB
        avail_k = 32ULL * 1024 * 1024;   // 32 GiB
    }

    stbuf->f_bsize   = 1024;             // df -k => 1 KiB blocks
    stbuf->f_frsize  = 1024;
    stbuf->f_blocks  = (fsblkcnt_t)total_k;
    stbuf->f_bfree   = (fsblkcnt_t)avail_k;
    stbuf->f_bavail  = (fsblkcnt_t)avail_k;
    stbuf->f_namemax = 255;

    {
        lock_guard<mutex> g(statfs_lock);
        statfs_cached = *stbuf;
        statfs_cached_at = time(NULL);
        statfs_cached_valid = true;
    }
    return 0;
}

/*
   adbFS implementation of fuse_operations.create.

   Added for FUSE-T compatibility (DroidMount): FUSE-T's NFS backend issues a
   `create` call for new files instead of synthesizing it from mknod+open the
   way macFUSE does. Without this, opening a non-existent file for write fell
   through adb_open's "file not found" path and returned -ENOENT (surfaced to
   the user as EACCES). Here we create the local temp file, hand back its fd,
   and push an empty file so it exists on the device immediately; subsequent
   writes go to fi->fh and adb_flush pushes the final contents.
 */
static int adb_create(const char *path, mode_t mode, struct fuse_file_info *fi)
{
    META_LOCK;
    if (swallow_new(path)) { fi->fh = FAKE_FH; return 0; }
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    string filehandle_path = local_path_string;

    // Create (or truncate) the local backing file and keep it open for writes.
    int fd = open(filehandle_path.c_str(), O_CREAT | O_RDWR | O_TRUNC, mode | S_IRUSR | S_IWUSR);
    if (fd == -1)
        return -errno;
    fi->fh = fd;
    {
        lock_guard<mutex> g(pendingLock);
        filePendingWrite[fd] = true;
    }

    // Make the file exist on the device now (empty); flush will push contents.
    shell_escape_path(path_string);
    shell_escape_path(local_path_string);
    string dev = devPath(path);
    shell_escape_path(dev);
    adb_push(local_path_string, dev);
    adb_shell("sync");
    invalidateCache(string(path));
    invalidateParentListing(path);

    return 0;
}

static int adb_open(const char *path, struct fuse_file_info *fi)
{
    if (is_swallowed(path)) { fi->fh = FAKE_FH; return 0; }
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);

    string filehandle_path = local_path_string;

    path_string.assign(path);
    shell_escape_path(path_string);
    shell_escape_path(local_path_string);

    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    cout << "-- adb_open --" << path_string << " " << local_path_string << "\n";
    bool truncated;
    {
        META_LOCK;
        truncated = fileTruncated[path_string];
        if (truncated) fileTruncated[path_string] = false;
        // DroidMount: the flag means "the local copy is already truncated, use it".
        // If that copy is gone (released), take the normal device path instead.
        struct stat lst;
        if (truncated && stat(filehandle_path.c_str(), &lst) != 0) truncated = false;
    }
    if (!truncated){
        queue<string> output;
        string command = "ls -l -a -d '";
        command.append(dev_escaped);
        command.append("'");
        // DroidMount (fast browsing): a read-only open may ride on a fresh
        // cached stat (30 s TTL, populated by readdir/getattr) and skip the
        // `ls` adb spawn entirely — Finder opens files to inspect/preview
        // them, and every such open used to cost a device round trip.
        // Write opens always verify against the device (they pull current
        // content into the temp file).
        if ((fi->flags & O_ACCMODE) == O_RDONLY) {
            META_LOCK;
            map<string,fileCache>::iterator it = fileData.find(path_string);
            if (it != fileData.end() && !it->second.statOutput.empty()
                && it->second.timestamp + 30 >= time(NULL)) {
                output.push(it->second.statOutput);
            }
        }
        if (output.empty()) {
            cout << command<<"\n";
            output = adb_shell(command);
        }
        if (output.empty())
            return -EIO;
        vector<string> output_chunk = make_array(output.front());
        if (!is_valid_ls_output(output_chunk[0])) {
          return -ENOENT;
        }
        if ((fi->flags & O_ACCMODE) != O_RDONLY) {
            // Serialize per-path pulls so two concurrent opens of the same
            // file can't clobber each other's temp copy.
            shared_ptr<mutex> pl = pullMutexFor(path);
            lock_guard<mutex> plock(*pl);
            adb_pull(dev_escaped, local_path_string);
        } else {
            // Finder often opens files just to inspect or preview them. Keep
            // read-only opens cheap: no pull here; adb_read fetches only the
            // requested ranges (dd), upgrading to a full pull when the
            // client clearly wants the content.
            if (parse_ls_is_dir(output.front()))
                return -EISDIR;
            int fd = open(filehandle_path.c_str(), O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR);
            if (fd == -1)
                return -errno;
            {
                lock_guard<mutex> g(roStateLock);
                ReadOnlyState st;
                st.size = parse_ls_size(output.front());
                st.pulled = false;
                st.ddBytes = 0;
                st.pullFd = -1;
                roState[fd] = st;
            }
            fi->fh = fd;
            fi->direct_io = 1;
            return 0;
        }
    }

    fi->fh = open(filehandle_path.c_str(), fi->flags);
    if (fi->fh == -1)
        return -errno;

    return 0;
}

static int adb_read(const char *path, char *buf, size_t size, off_t offset,
    struct fuse_file_info *fi)
{
    if (fi->fh == FAKE_FH) {
        META_LOCK;
        auto it = appledoubleFakes.find(path);
        if (it == appledoubleFakes.end() || offset >= (off_t)it->second.size()) return 0;
        size_t n = min(size, it->second.size() - (size_t)offset);
        memcpy(buf, it->second.data() + offset, n);
        return (int)n;
    }
    if ((fi->flags & O_ACCMODE) == O_RDONLY) {
        if (offset < 0)
            return -EINVAL;
        if (size == 0)
            return 0;

        // Per-open state registered by adb_open (fd in fi->fh).
        ReadOnlyState st;
        st.size = -1; st.pulled = false; st.ddBytes = 0; st.pullFd = -1;
        {
            lock_guard<mutex> g(roStateLock);
            map<int, ReadOnlyState>::iterator it = roState.find(fi->fh);
            if (it != roState.end()) st = it->second;
        }

        // Clamp the request to EOF when the size is known: no adb spawn at all
        // for reads past end of file.
        if (st.size >= 0) {
            if ((long long)offset >= st.size) return 0;
            if ((long long)size > st.size - offset)
                size = (size_t)(st.size - offset);
            if (size == 0) return 0;
        }

        string local_path_string = tempDirPath;
        string local_key = path;
        string_replacer(local_key, "/", "-");
        local_path_string += local_key;

        // Decide: one-shot full pull (fast from then on) or a cheap dd range
        // read? Small files always pull; a big single read means the client is
        // consuming the content; a client that has dd-fetched a lot upgrades.
        if (!st.pulled) {
            bool fullPull = false;
            if (st.size >= 0 && st.size <= FULL_PULL_MAX)
                fullPull = true;
            else if (size >= LARGE_READ)
                fullPull = true;
            else if (st.size > 0 && st.size <= PULL_UPGRADE_MAX && st.ddBytes >= PULL_UPGRADE_AT)
                fullPull = true;

            if (fullPull) {
                string remote_escaped(devPath(path));
                string local_escaped = local_path_string;
                shell_escape_path(remote_escaped);
                shell_escape_path(local_escaped);
                shared_ptr<mutex> pl = pullMutexFor(path);
                lock_guard<mutex> plock(*pl);
                // Another opener may have pulled this very file while we
                // waited for the per-path lock; reuse it instead of re-pulling.
                struct stat l;
                bool ready = false;
                if (stat(local_path_string.c_str(), &l) == 0) {
                    ready = (st.size >= 0) ? (l.st_size == st.size)
                                           : (l.st_size > 0);
                }
                if (!ready) {
                    adb_pull(remote_escaped, local_escaped);
                    ready = false;
                    if (stat(local_path_string.c_str(), &l) == 0) {
                        ready = (st.size >= 0) ? (l.st_size == st.size)
                                               : (l.st_size > 0);
                    }
                }
                // adb pull replaces the temp file with a new inode, so the
                // fd from adb_open is stale; re-open for serving reads.
                if (ready && st.pullFd < 0)
                    st.pullFd = open(local_path_string.c_str(), O_RDONLY);
                // Pull failed (device vanished, I/O error): fall through to dd,
                // which serves whatever the device has right now.
                st.pulled = ready && st.pullFd >= 0;
                {
                    lock_guard<mutex> g(roStateLock);
                    roState[fi->fh] = st;
                }
            }
        }

        if (st.pulled) {
            int res = pread(st.pullFd, buf, size, offset);
            if (res == -1) res = -errno;
            return res;
        }

        // Cheap path: fetch just the requested range with dd. One adb spawn
        // per read, but only the bytes actually wanted cross the wire.
        const size_t block_size = 4096;
        size_t fetch = (size > MAX_DD_FETCH) ? MAX_DD_FETCH : size;
        unsigned long long start_block = (unsigned long long)offset / block_size;
        size_t block_offset = (size_t)offset % block_size;
        size_t blocks = (block_offset + fetch + block_size - 1) / block_size;

        string remote_path(devPath(path));
        // Quote the device path for the Android shell, then quote that whole
        // script for the Mac shell which launches adb.
        string device_quoted = "'";
        for (size_t i = 0; i < remote_path.size(); ++i) {
            if (remote_path[i] == '\'') device_quoted += "'\\''";
            else device_quoted += remote_path[i];
        }
        device_quoted += "'";
        ostringstream script;
        script << "dd if=" << device_quoted << " bs=" << block_size
               << " skip=" << start_block << " count=" << blocks << " 2>/dev/null";
        string script_quoted = "'";
        for (size_t i = 0; i < script.str().size(); ++i) {
            if (script.str()[i] == '\'') script_quoted += "'\\''";
            else script_quoted += script.str()[i];
        }
        script_quoted += "'";
        string command = "adb exec-out sh -c ";
        command += script_quoted;

        FILE *pipe = popen(command.c_str(), "r");
        if (!pipe)
            return -errno;
        vector<char> chunk(blocks * block_size);
        size_t bytes = fread(chunk.data(), 1, chunk.size(), pipe);
        int status = pclose(pipe);
        if (bytes <= block_offset)
            return status == 0 ? 0 : -EIO;
        size_t available = bytes - block_offset;
        size_t copied = available < fetch ? available : fetch;
        memcpy(buf, chunk.data() + block_offset, copied);
        {
            lock_guard<mutex> g(roStateLock);
            map<int, ReadOnlyState>::iterator it = roState.find(fi->fh);
            if (it != roState.end())
                it->second.ddBytes += (long long)copied;
        }
        return (int)copied;
    }

    int fd;
    int res;
    fd = fi->fh; //open(local_path_string.c_str(), O_RDWR);
    if(fd == -1)
        return -errno;
    res = pread(fd, buf, size, offset);
    //close(fd);
    if(res == -1)
        res = -errno;

    return res;
}

static int adb_write(const char *path, const char *buf, size_t size, off_t offset, struct fuse_file_info *fi) {
    if (fi->fh == FAKE_FH) {
        META_LOCK;
        auto it = appledoubleFakes.find(path);
        if (it != appledoubleFakes.end() && offset >= 0 && (size_t)offset + size <= FAKE_MAX) {
            if (it->second.size() < (size_t)offset + size) it->second.resize(offset + size);
            it->second.replace(offset, size, buf, size);
        }
        return (int)size;
    }
    //string path_string;
    //string local_path_string;
    //path_string.assign(path);
    //shell_escape_path(path_string);

    int fd = fi->fh; //open(local_path_string.c_str(), O_CREAT|O_RDWR|O_TRUNC);

    {
        lock_guard<mutex> g(pendingLock);
        filePendingWrite[fd] = true;
    }

    int res = pwrite(fd, buf, size, offset);
    //close(fd);
    //adb_push(local_path_string,path_string);
    //adb_shell("sync");
    if (res == -1)
        res = -errno;
    return res;
}


static int adb_flush(const char *path, struct fuse_file_info *fi) {
    if (fi->fh == FAKE_FH) return 0;
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    shell_escape_path(path_string);
    shell_escape_path(local_path_string);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    int flags = fi->flags;
    int fd = fi->fh;
    cout << "flag is: "<< flags <<"\n";
    // META_LOCK only around the cache/pending-map changes, never across the push:
    // getattr/readdir must not stall for the length of a large transfer.
    bool pending = false;
    {
        META_LOCK;
        invalidateCache(string(path));
        {
            lock_guard<mutex> g(pendingLock);
            map<int, bool>::iterator it = filePendingWrite.find(fd);
            if (it != filePendingWrite.end() && it->second) {
                pending = true;
                it->second = false;
            }
        }
        if (pending) invalidateParentListing(path);
    }
    if (pending) {
        {
            shared_ptr<mutex> pl = pullMutexFor(path);
            lock_guard<mutex> plock(*pl);
            adb_push(local_path_string, dev_escaped);
            adb_shell("sync");
        }
        if (adbfs_conf.rescan) adb_rescan_file(dev);
        // A getattr during the push may have cached a partial size.
        META_LOCK;
        invalidateCache(string(path));
        invalidateParentListing(path);
    }
    return 0;
}

static int adb_release(const char *path, struct fuse_file_info *fi) {
    if (fi->fh == FAKE_FH) return 0;
    // just like in the other functions
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    // untouched
    int fd = fi->fh;
    {
        lock_guard<mutex> g(pendingLock);
        map<int, bool>::iterator pending = filePendingWrite.find(fd);
        if (pending != filePendingWrite.end())
            filePendingWrite.erase(pending);
    }
    if (fd >= 0) {
        int pullFd = -1;
        {
            lock_guard<mutex> g(roStateLock);
            map<int, ReadOnlyState>::iterator it = roState.find(fd);
            if (it != roState.end()) pullFd = it->second.pullFd;
            roState.erase(fd);
        }
        if (pullFd >= 0) close(pullFd);
        if (close(fd) == -1)
            return -errno;
    }

    // remove local copy, and with it any "use the truncated local copy" flag
    // (a truncate during a write would otherwise make the next open use the
    // deleted copy: ENOENT on read-after-write).
    {
        META_LOCK;
        fileTruncated.erase(cacheKey(path));
    }
    unlink(local_path_string.c_str());
    return 0;
}

static int adb_access(const char *path, int mask) {
    //###cout << "###access[path=" << path << "]" <<  endl;
    return 0;
}

static int adb_utimens(const char *path, const struct timespec ts[2]) {
    META_LOCK;
    SWALLOW(path, 0);
    // A "._" name not in the fake set may be a fake dropped while open; `touch`
    // would then create a real file on the phone. Only touch "._" files that exist.
    if (is_appledouble(path)) {
        struct stat st;
        if (adb_getattr(path, &st) != 0) return 0;
    }
    string path_string;
    path_string.assign(path);

    shell_escape_path(path_string);

    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    bool set_atime = true;
    bool set_mtime = true;
    struct timespec atime = ts[0];
    struct timespec mtime = ts[1];

    // Handle UTIME_NOW / UTIME_OMIT
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    if (ts[0].tv_nsec == UTIME_NOW) {
        atime = now;
    } else if (ts[0].tv_nsec == UTIME_OMIT) {
        set_atime = false;
    }
    if (ts[1].tv_nsec == UTIME_NOW) {
        mtime = now;
    } else if (ts[1].tv_nsec == UTIME_OMIT) {
        set_mtime = false;
    }

    if (!set_atime && !set_mtime)
        return 0;
    string command = "";
    if (set_atime) {
        command.append("touch -a -d ");
        command.append(format_touch_time(atime, touch_gnu_mode));
        command.append(" '");
        command.append(dev_escaped);
        command.append("'");
        if (set_mtime)
            command.append(" && ");
    }
    if (set_mtime) {
        command.append("touch -m -d ");
        command.append(format_touch_time(mtime, touch_gnu_mode));
        command.append(" '");
        command.append(dev_escaped);
        command.append("'");
    }
    cout << command<<"\n";
    queue<string> output;
    output = adb_shell(command, true);
    if (!output.empty()) {
        string front = output.front();
        while (!output.empty()) {
            cout << output.front() << "\n";
            output.pop();
        }
        bool date_failed = front.length() > sizeof(TOUCH_TOYBOX_GNU_DATE_ERR_MSG)
                && !front.compare(0, sizeof(TOUCH_TOYBOX_GNU_DATE_ERR_MSG) - 1, TOUCH_TOYBOX_GNU_DATE_ERR_MSG);
        date_failed = date_failed || (front.length() > sizeof(TOUCH_BUSYBOX_GNU_DATE_ERR_MSG)
                && !front.compare(0, sizeof(TOUCH_BUSYBOX_GNU_DATE_ERR_MSG) - 1, TOUCH_BUSYBOX_GNU_DATE_ERR_MSG));

        if (date_failed) {
            if (!touch_gnu_mode)
                return -ENOSYS;

            cout << "Touch doesn't seems to support GNU dates with nanoseconds support. Switching to legacy mode.\n";
            touch_gnu_mode = false;
            return adb_utimens(path, ts);
        }
    }

    // If we forgot to mount -o rescan then we can remount and touch to trigger the scan.
    if (adbfs_conf.rescan) adb_rescan_file(dev);

    // The listing shows mtime; a changed timestamp makes the cached parent
    // listing stale.
    invalidateParentListing(path);

    return 0;
}

static int adb_truncate(const char *path, off_t size) {
    {
        META_LOCK;
        auto it = appledoubleFakes.find(path);
        if (it != appledoubleFakes.end()) {
            if (size >= 0 && (size_t)size <= FAKE_MAX) it->second.resize(size);
            return 0;
        }
    }
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);
    string local_path_string_escaped = local_path_string;
    shell_escape_path(path_string);
    shell_escape_path(local_path_string_escaped);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);


    queue<string> output;
    cout << "adb_truncate" << endl;
    string command = "ls -l -a -d '";
    command.append(dev_escaped);
    command.append("'");
    cout << command << "\n";
    // Per-path mutex (not META_LOCK) serializes the pull + local truncate against
    // other pulls/pushes of this file without blocking metadata ops.
    int res;
    {
        shared_ptr<mutex> pl = pullMutexFor(path);
        lock_guard<mutex> plock(*pl);
        output = adb_shell(command);
        if (output.empty()) return -EIO;
        vector<string> output_chunk = make_array(output.front());
        if (output_chunk[0][0] == '/'){
            adb_pull(dev_escaped,local_path_string_escaped);
        }
        cout << "truncate[path=" << local_path_string << "][size=" << size << "]" << endl;
        res = truncate(local_path_string.c_str(),size);
        if (res == -1) res = -errno;
    }

    {
        META_LOCK;
        fileTruncated[path_string] = true;
        invalidateCache(string(path));
        invalidateParentListing(path);
    }

    return res;
}

/* Android has no xattrs; accept sets silently so Finder/cp -p copies don't fail. */
static int adb_setxattr(const char *, const char *, const char *, size_t, int, uint32_t) { return 0; }
static int adb_getxattr(const char *, const char *, char *, size_t, uint32_t) { return -ENOATTR; }
static int adb_listxattr(const char *, char *, size_t) { return 0; }
static int adb_removexattr(const char *, const char *) { return 0; }

/* Android storage has no real owner/mode/flags; accept these silently so Finder's
   post-create SETATTR doesn't fail (ENOSYS) and abort the copy before any data is written. */
static int adb_chmod(const char *, mode_t) { return 0; }
static int adb_chown(const char *, uid_t, gid_t) { return 0; }
static int adb_setts(const char *, const struct timespec *) { return 0; }
static int adb_chflags(const char *, uint32_t) { return 0; }

static int adb_mknod(const char *path, mode_t mode, dev_t rdev) {
    META_LOCK;
    if (swallow_new(path)) return 0;
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    cout << "mknod for " << local_path_string << "\n";
    mknod(local_path_string.c_str(),mode, rdev);

    shell_escape_path(path_string);
    shell_escape_path(local_path_string);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    adb_push(local_path_string,dev_escaped);
    adb_shell("sync");

    invalidateCache(string(path));
    invalidateParentListing(path);

    return 0;
}

static int adb_mkdir(const char *path, mode_t mode) {
    META_LOCK;
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    shell_escape_path(path_string);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    string command;
    command.assign("mkdir '");
    command.append(dev_escaped);
    command.append("'");
    adb_shell(command);
    invalidateCache(string(path));
    invalidateParentListing(path);
    return 0;
}

static int adb_rename(const char *from, const char *to) {
    META_LOCK;
    if (is_swallowed(from)) {
        // Fake sidecar: nothing on the phone to move; the fake follows the rename.
        string bytes = appledoubleFakes[from];
        appledoubleFakes.erase(from);
        if (is_appledouble(to)) appledoubleFakes[to] = bytes;
        return 0;
    }
    // A real file now takes this name on the phone.
    appledoubleFakes.erase(to);
    string local_from_string,local_to_string = tempDirPath;

    string from_string = string(from), to_string = string(to);


    local_from_string.append(from);
    local_to_string.append(to);

    shell_escape_path(local_from_string);
    shell_escape_path(local_to_string);

    shell_escape_path(from_string);
    shell_escape_path(to_string);


    string dev_from = devPath(from);
    string dev_to = devPath(to);
    string dev_from_escaped = dev_from;
    string dev_to_escaped = dev_to;
    shell_escape_path(dev_from_escaped);
    shell_escape_path(dev_to_escaped);

    string command = "mv '";
    command.append(dev_from_escaped);
    command.append("' '");
    command.append(dev_to_escaped);
    command.append("'");
    cout << "Renaming " << from << " to " << to <<"\n";
    adb_shell(command);
    if (adbfs_conf.rescan) {
        adb_rescan_file(dev_from);
        adb_rescan_file(dev_to);
    }
    invalidateCache(string(from));
    invalidateCache(string(to));
    invalidateParentListing(from);
    invalidateParentListing(to);
    return 0;
}

static int adb_rmdir(const char *path) {
    META_LOCK;
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    shell_escape_path(path_string);
    shell_escape_path(local_path_string);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    string command = "rmdir '";
    command.append(dev_escaped);
    command.append("'");
    adb_shell(command);
    if (adbfs_conf.rescan) adb_rescan_dir_removed(dev);
    invalidateCache(string(path));
    invalidateParentListing(path);

    //rmdir(local_path_string.c_str());
    return 0;
}

static int adb_unlink(const char *path) {
    META_LOCK;
    if (is_swallowed(path)) {
        appledoubleFakes.erase(path);
        return 0;
    }
    string path_string;
    string local_path_string;
    path_string.assign(path);
    local_path_string = tempDirPath;
    string_replacer(path_string,"/","-");
    local_path_string.append(path_string);
    path_string.assign(path);

    shell_escape_path(path_string);
    shell_escape_path(local_path_string);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    string command = "rm '";
    command.append(dev_escaped);
    command.append("'");
    adb_shell(command);
    if (adbfs_conf.rescan) adb_rescan_file(dev);
    invalidateCache(string(path));
    invalidateParentListing(path);
    unlink(local_path_string.c_str());
    return 0;
}

static int adb_readlink(const char *path, char *buf, size_t size)
{
    cout << "adb_readlink" << endl;
    string path_string = cacheKey(path);
    string dev = devPath(path);
    string dev_escaped = dev;
    shell_escape_path(dev_escaped);

    queue<string> output;

    // get the number of slashes in the path
    int num_slashes, ii;
    for (num_slashes = ii = 0; ii < strlen(path); ii++)
        if (path[ii] == '/')
            num_slashes++;
    if (num_slashes >= 1) num_slashes--;

    // fileData under META_LOCK, never held across the adb call.
    string res;
    bool fresh;
    {
        META_LOCK;
        map<string,fileCache>::iterator it = fileData.find(path_string);
        fresh = it != fileData.end() && it->second.timestamp + 30 >= time(NULL);
        if (fresh) res = it->second.statOutput;
    }
    if (!fresh) {
        string command = "ls -l -a -d '";
        command.append(dev_escaped);
        command.append("'");
        output = adb_shell(command);
        if (output.empty())
            return -EINVAL;
        // error format: "/sbin/healthd: Permission denied"

        if ((output.front().length() > sizeof(PERMISSION_ERR_MSG)) &&
           (!output.front().compare(output.front().length() - sizeof(PERMISSION_ERR_MSG) + 1,
                                    sizeof(PERMISSION_ERR_MSG) - 1, PERMISSION_ERR_MSG)))
        {
            res.erase();
        } else {
            res = output.front();
        }
        META_LOCK;
        fileData[path_string].statOutput = res;
        fileData[path_string].timestamp = time(NULL);
    } else{
        cout << "from cache " << path << "\n";
    }
    if (res.empty()) {
        // file exists, but no info available
        return -EINVAL;
    }
    if (!is_valid_ls_output(res)) {
      return -ENOENT;
    }
    cout << "adb_readlink " << res << endl;
    size_t pos = res.find(" -> ");
    if(pos == string::npos)
       return -EINVAL;
    pos+=4;
    size_t my_size = res.size();
    buf[0] = 0;
    if (res[pos] == '/') {
	    while(res[pos] == '/')
		    ++pos;
	    my_size += 3 * num_slashes - pos;
	    if(my_size >= size)
		    return -ENOSYS;
	    for (;num_slashes;num_slashes--) {
		    strncat(buf,"../",size);
	    }
    }
    if(my_size >= size)
	    return -ENOSYS;
    strncat(buf, res.c_str() + pos,size);
    return 0;
}

/**
   Main struct for FUSE interface.
 */
static struct fuse_operations adbfs_oper;

/**
   Set up the fuse_operations struct adbfs_oper using above adb_*
   functions and then call fuse_main to manage things.

   @see fuse_main in fuse.h.
 */
int main(int argc, char *argv[])
{
    signal(SIGSEGV, handler);   // install our handler
    makeTmpDir();
    memset(&adbfs_oper, 0, sizeof(adbfs_oper));
    adbfs_oper.readdir= adb_readdir;
    adbfs_oper.getattr= adb_getattr;
    adbfs_oper.access= adb_access;
    adbfs_oper.open= adb_open;
    adbfs_oper.create = adb_create;
    adbfs_oper.statfs = adb_statfs;
    adbfs_oper.flush = adb_flush;
    adbfs_oper.release = adb_release;
    adbfs_oper.read= adb_read;
    adbfs_oper.write = adb_write;
    adbfs_oper.utimens = adb_utimens;
    adbfs_oper.truncate = adb_truncate;
    adbfs_oper.mknod = adb_mknod;
    adbfs_oper.chmod = adb_chmod;
    adbfs_oper.chown = adb_chown;
    adbfs_oper.setbkuptime = adb_setts;
    adbfs_oper.setchgtime = adb_setts;
    adbfs_oper.setcrtime = adb_setts;
    adbfs_oper.chflags = adb_chflags;
    adbfs_oper.setxattr = adb_setxattr;
    adbfs_oper.getxattr = adb_getxattr;
    adbfs_oper.listxattr = adb_listxattr;
    adbfs_oper.removexattr = adb_removexattr;
    adbfs_oper.mkdir = adb_mkdir;
    adbfs_oper.rename = adb_rename;
    adbfs_oper.rmdir = adb_rmdir;
    adbfs_oper.unlink = adb_unlink;
    adbfs_oper.readlink = adb_readlink;
    adb_shell("ls");

    struct fuse_args args = FUSE_ARGS_INIT(argc, argv);
    memset(&adbfs_conf, 0, sizeof(adbfs_conf));
    fuse_opt_parse(&args, &adbfs_conf, adb_opts, NULL);

    // DroidMount: mount <rootdir> as the volume root (default: whole device).
    if (adbfs_conf.rootdir) {
        devRoot = adbfs_conf.rootdir;
        while (devRoot.size() > 1 && devRoot[devRoot.size() - 1] == '/')
            devRoot.erase(devRoot.size() - 1);
        if (!devRoot.empty() && devRoot[0] != '/')
            devRoot = "/" + devRoot;
        if (devRoot != "/") {
            // /sdcard is a symlink on most phones; `ls -ld` on a symlink would
            // look like "no such file" to the rest of the daemon, so resolve
            // to the real directory (e.g. /storage/emulated/0).
            queue<string> out = adb_shell("readlink -f '" + devRoot + "'");
            if (!out.empty() && !out.front().empty() &&
                out.front()[0] == '/' && out.front() != devRoot) {
                devRoot = out.front();
            }
        }
        cout << "adbfs serving rootdir: " << devRoot << "\n";
    }

    return fuse_main(args.argc, args.argv, &adbfs_oper, NULL);
}
