#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One torrent being streamed: a private libtorrent session, one magnet, and
/// reads that wait for the pieces they need. Pure Objective-C on this side so
/// Swift can import it; the C++ lives in NVTorrent.mm.
@interface NVTorrent : NSObject

/// `directory` holds the downloaded pieces; it is wiped by `-stop`.
- (instancetype)initWithDirectory:(NSURL *)directory NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Starts fetching. Returns NO when the magnet can't be parsed.
- (BOOL)addMagnet:(NSString *)magnet;

/// True once the file list is known (the magnet's metadata has arrived).
@property (nonatomic, readonly) BOOL hasMetadata;

/// `[{ "path": String, "size": NSNumber }]`, in torrent order. Empty until
/// `hasMetadata`.
@property (nonatomic, readonly) NSArray<NSDictionary<NSString *, id> *> *files;

/// Downloads only this file, front to back.
- (void)selectFile:(NSInteger)index;

@property (nonatomic, readonly) NSInteger peers;
@property (nonatomic, readonly) NSInteger seeds;
/// Bytes per second.
@property (nonatomic, readonly) double downloadRate;
/// 0...1 of the selected file.
@property (nonatomic, readonly) double progress;
/// Why it can't continue, if it can't (disk full, bad torrent).
@property (nonatomic, readonly, nullable) NSString *errorMessage;

/// Bytes `[offset, offset + length)` of the selected file. Blocks until the
/// pieces arrive, asking for them first; returns nil if `timeout` seconds pass
/// with nothing, or if the torrent was stopped meanwhile. May return fewer
/// bytes than asked at the end of the file.
- (nullable NSData *)readOffset:(int64_t)offset length:(NSInteger)length timeout:(double)timeout;

/// Announces a player connection starting at `offset`, and returns its number
/// for `readOffset:length:timeout:reader:`. The download moves to where the
/// newest open connection is reading, rather than filling in the file from
/// its start.
- (NSInteger)beginReaderAt:(int64_t)offset;

/// The connection has gone. A read still waiting on its behalf returns nil at
/// once, and the pieces only it wanted stop being urgent.
- (void)endReader:(NSInteger)reader;

/// As `readOffset:length:timeout:`, for one announced connection.
- (nullable NSData *)readOffset:(int64_t)offset length:(NSInteger)length timeout:(double)timeout reader:(NSInteger)reader;

/// Stops everything, closes the session and deletes the downloaded data.
- (void)stop;

@end

NS_ASSUME_NONNULL_END
