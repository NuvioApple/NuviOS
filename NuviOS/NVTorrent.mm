#import "NVTorrent.h"

#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_flags.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/error_code.hpp>

#include <atomic>
#include <map>
#include <memory>
#include <vector>
#include <algorithm>

#include <fcntl.h>
#include <unistd.h>

namespace lt = libtorrent;

/// How much past the bytes being read is asked for early, so playback rarely
/// catches up with the download. In bytes, because a piece is anything from
/// 256 KB to 16 MB.
static const std::int64_t kReadAheadBytes = 12 * 1024 * 1024;

@implementation NVTorrent {
    NSURL *_directory;
    std::unique_ptr<lt::session> _session;
    lt::torrent_handle _handle;
    std::shared_ptr<const lt::torrent_info> _info;
    NSLock *_lock;
    std::atomic<bool> _stopped;
    std::atomic<int> _selected;
    /// The open player connections, and the offset each is reading. Guarded by
    /// `_lock`, as is the number below.
    std::map<NSInteger, std::int64_t> _readers;
    NSInteger _lastReader;
    /// Goes up whenever the urgent pieces are thrown away, so a read that is
    /// still waiting knows to ask for its own again.
    std::atomic<int> _generation;
}

- (instancetype)initWithDirectory:(NSURL *)directory {
    self = [super init];
    if (!self) return nil;
    _directory = directory;
    _lock = [NSLock new];
    _stopped = false;
    _selected = -1;
    _lastReader = 0;
    _generation = 0;
    [[NSFileManager defaultManager] createDirectoryAtURL:directory
                             withIntermediateDirectories:YES attributes:nil error:nil];

    lt::settings_pack pack;
    pack.set_str(lt::settings_pack::user_agent, "NuviOS/1.0");
    pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:0");
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, true);
    pack.set_bool(lt::settings_pack::enable_upnp, true);
    pack.set_bool(lt::settings_pack::enable_natpmp, true);
    pack.set_str(lt::settings_pack::dht_bootstrap_nodes,
                 "router.bittorrent.com:6881,router.utorrent.com:6881,dht.transmissionbt.com:6881,dht.libtorrent.org:25401");

    // Getting going quickly matters more than being polite here: try many
    // peers at once, give up on dead ones fast, and ask every tracker.
    pack.set_int(lt::settings_pack::connections_limit, 300);
    pack.set_int(lt::settings_pack::connection_speed, 200);
    pack.set_int(lt::settings_pack::torrent_connect_boost, 200);
    pack.set_int(lt::settings_pack::peer_connect_timeout, 6);
    pack.set_int(lt::settings_pack::max_peerlist_size, 4000);
    pack.set_bool(lt::settings_pack::announce_to_all_trackers, true);
    pack.set_bool(lt::settings_pack::announce_to_all_tiers, true);
    pack.set_int(lt::settings_pack::request_timeout, 8);
    pack.set_int(lt::settings_pack::piece_timeout, 6);
    pack.set_int(lt::settings_pack::whole_pieces_threshold, 5);
    // Reaching the end of the file isn't being done with it: the viewer can
    // still jump back to a part that was never fetched.
    pack.set_bool(lt::settings_pack::close_redundant_connections, false);

    // The DHT's routing table, kept from last time, so peers are found in
    // seconds rather than after bootstrapping from nothing.
    lt::session_params params;
    NSData *saved = [NSData dataWithContentsOfURL:[NVTorrent stateURL]];
    if (saved.length > 0) {
        lt::error_code ignored;
        params = lt::read_session_params(lt::span<char const>(
            static_cast<char const *>(saved.bytes), static_cast<std::ptrdiff_t>(saved.length)));
    }
    params.settings = pack;
    _session = std::make_unique<lt::session>(std::move(params));
    return self;
}

+ (NSURL *)stateURL {
    NSURL *support = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                            inDomains:NSUserDomainMask].firstObject;
    NSURL *folder = [support URLByAppendingPathComponent:@"NuviOS" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return [folder URLByAppendingPathComponent:@"torrent-dht.bin"];
}

- (void)dealloc {
    [self stop];
}

- (BOOL)addMagnet:(NSString *)magnet {
    if (_stopped || !_session) return NO;
    lt::error_code ec;
    lt::add_torrent_params params = lt::parse_magnet_uri(std::string(magnet.UTF8String ?: ""), ec);
    if (ec) return NO;
    params.save_path = std::string(_directory.path.UTF8String);
    params.flags |= lt::torrent_flags::sequential_download;
    _handle = _session->add_torrent(std::move(params), ec);
    return !ec;
}

// MARK: Metadata

- (std::shared_ptr<const lt::torrent_info>)currentInfo {
    [_lock lock];
    if (!_info && _handle.is_valid()) {
        _info = _handle.torrent_file();
    }
    auto info = _info;
    [_lock unlock];
    return info;
}

- (BOOL)hasMetadata {
    return [self currentInfo] != nullptr;
}

- (NSArray<NSDictionary<NSString *, id> *> *)files {
    auto info = [self currentInfo];
    if (!info) return @[];
    const lt::file_storage &fs = info->files();
    NSMutableArray *list = [NSMutableArray arrayWithCapacity:fs.num_files()];
    for (int i = 0; i < fs.num_files(); i++) {
        lt::file_index_t index{i};
        [list addObject:@{
            @"path": [NSString stringWithUTF8String:fs.file_path(index).c_str()] ?: @"",
            @"size": @(fs.file_size(index)),
        }];
    }
    return list;
}

- (void)selectFile:(NSInteger)index {
    auto info = [self currentInfo];
    if (!info || index < 0 || index >= info->files().num_files()) return;
    _selected = (int)index;
    std::vector<lt::download_priority_t> priorities(info->files().num_files(), lt::dont_download);
    priorities[index] = lt::default_priority;
    _handle.prioritize_files(priorities);
    _handle.set_flags(lt::torrent_flags::sequential_download);
}

// MARK: Status

// libtorrent throws when the torrent is closed between the check and the call.
- (lt::torrent_status)status {
    try {
        return _handle.is_valid() ? _handle.status() : lt::torrent_status();
    } catch (...) {
        return lt::torrent_status();
    }
}

- (NSInteger)peers { return [self status].num_peers; }
- (NSInteger)seeds { return [self status].num_seeds; }
- (double)downloadRate { return [self status].download_payload_rate; }

- (double)progress {
    auto info = [self currentInfo];
    int selected = _selected;
    if (!info || selected < 0 || !_handle.is_valid()) return 0;
    lt::file_index_t index{selected};
    std::int64_t size = info->files().file_size(index);
    if (size <= 0) return 0;
    std::vector<std::int64_t> done;
    _handle.file_progress(done, lt::torrent_handle::piece_granularity);
    if (selected >= (int)done.size()) return 0;
    return std::min(1.0, (double)done[selected] / (double)size);
}

- (NSString *)errorMessage {
    lt::torrent_status status = [self status];
    if (status.errc) {
        return [NSString stringWithUTF8String:status.errc.message().c_str()];
    }
    return nil;
}

// MARK: Readers

- (NSInteger)beginReaderAt:(int64_t)offset {
    [_lock lock];
    NSInteger reader = ++_lastReader;
    _readers[reader] = offset;
    [_lock unlock];
    [self refocus];
    return reader;
}

- (void)endReader:(NSInteger)reader {
    [_lock lock];
    BOOL known = _readers.erase(reader) > 0;
    BOOL othersRemain = !_readers.empty();
    [_lock unlock];
    // With nobody left the last place still stands: a jump closes one
    // connection just before it opens the next.
    if (known && othersRemain) [self refocus];
}

/// Points the download at the newest open connection: a jump, or a look at the
/// index, is always the latest to open, and an older one that is still being
/// read keeps asking for its own pieces.
///
/// libtorrent's front-to-back mode always starts at the first piece it lacks,
/// whatever the priorities say, so the only way to start it further in is to
/// leave out what comes before. The urgent pieces go too: while any are
/// outstanding libtorrent keeps the requests it already has queued, and a jump
/// would wait behind all of them.
- (void)refocus {
    auto info = [self currentInfo];
    int selected = _selected;
    if (!info || selected < 0 || _stopped) return;
    const lt::file_index_t file{selected};
    const std::int64_t size = info->files().file_size(file);
    if (size <= 0) return;

    [_lock lock];
    try {
        if (!_readers.empty() && !_stopped && _handle.is_valid()) {
            std::int64_t newest = std::clamp<std::int64_t>(_readers.rbegin()->second, 0, size - 1);
            int floor = static_cast<int>(info->map_file(file, newest, 1).piece);
            int begin = static_cast<int>(info->map_file(file, 0, 1).piece);
            int end = static_cast<int>(info->map_file(file, size - 1, 1).piece);
            _handle.clear_piece_deadlines();
            std::vector<lt::download_priority_t> priorities(info->num_pieces(), lt::dont_download);
            for (int p = std::max(floor, begin); p <= end; p++) priorities[p] = lt::default_priority;
            _handle.prioritize_pieces(priorities);
            _generation++;
        }
    } catch (...) {
        // The torrent closed meanwhile; there is nothing left to point.
    }
    [_lock unlock];
}

/// Notes how far a connection has got. False once it has been closed.
- (BOOL)reader:(NSInteger)reader isAt:(std::int64_t)offset {
    if (reader == 0) return YES;
    [_lock lock];
    auto found = _readers.find(reader);
    BOOL open = found != _readers.end();
    if (open) found->second = offset;
    [_lock unlock];
    return open;
}

// MARK: Reading

- (NSData *)readOffset:(int64_t)offset length:(NSInteger)length timeout:(double)timeout {
    return [self readOffset:offset length:length timeout:timeout reader:0];
}

- (NSData *)readOffset:(int64_t)offset length:(NSInteger)length timeout:(double)timeout reader:(NSInteger)reader {
    try {
        return [self waitForOffset:offset length:length timeout:timeout reader:reader];
    } catch (...) {
        // Closed while waiting: nothing more is coming.
        return nil;
    }
}

- (NSData *)waitForOffset:(int64_t)offset length:(NSInteger)length timeout:(double)timeout reader:(NSInteger)reader {
    auto info = [self currentInfo];
    int selected = _selected;
    if (!info || selected < 0 || _stopped || offset < 0 || length <= 0) return nil;

    lt::file_index_t file{selected};
    const lt::file_storage &fs = info->files();
    std::int64_t size = fs.file_size(file);
    if (offset >= size) return [NSData data];
    length = (NSInteger)std::min<std::int64_t>(length, size - offset);

    int first = static_cast<int>(info->map_file(file, offset, 1).piece);
    int last = static_cast<int>(info->map_file(file, offset + length - 1, 1).piece);
    int lastPiece = info->num_pieces() - 1;

    int ahead = (int)std::max<std::int64_t>(2, kReadAheadBytes / info->piece_length());

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    int asked = -1;
    for (;;) {
        if (_stopped || ![self reader:reader isAt:offset]) return nil;
        int generation = _generation;
        if (asked != generation) {
            // Ask for what is needed now, then a little ahead of it; and again
            // whenever another connection's jump has cleared the list.
            asked = generation;
            for (int p = first; p <= std::min(last + ahead, lastPiece); p++) {
                _handle.set_piece_deadline(lt::piece_index_t{p}, std::max(0, p - first) * 150);
            }
        }
        bool ready = true;
        for (int p = first; p <= last; p++) {
            if (!_handle.have_piece(lt::piece_index_t{p})) { ready = false; break; }
        }
        if (ready) break;
        if ([deadline timeIntervalSinceNow] <= 0) return nil;
        usleep(60 * 1000);
    }

    std::string path = std::string(_directory.path.UTF8String) + "/" + fs.file_path(file);
    int fd = open(path.c_str(), O_RDONLY);
    if (fd < 0) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:length];
    ssize_t got = pread(fd, data.mutableBytes, (size_t)length, (off_t)offset);
    close(fd);
    if (got <= 0) return nil;
    data.length = (NSUInteger)got;
    return data;
}

// MARK: Stop

- (void)stop {
    if (_stopped.exchange(true)) return;
    if (_session) {
        // Keep what the DHT learned for the next one.
        std::vector<char> state = lt::write_session_params_buf(
            _session->session_state(lt::session::save_dht_state), lt::save_state_flags_t::all());
        NSData *blob = [NSData dataWithBytes:state.data() length:state.size()];
        [blob writeToURL:[NVTorrent stateURL] atomically:YES];
        if (_handle.is_valid()) {
            _session->remove_torrent(_handle, lt::session::delete_files);
        }
        _session.reset();
    }
    [[NSFileManager defaultManager] removeItemAtURL:_directory error:nil];
}

@end
