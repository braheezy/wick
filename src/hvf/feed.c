// macOS 27.2 SDK CoreServices/FSEvents.h (Create, FlushSync, Invalidate)
// and dispatch/queue.h (dispatch_sync_f). Used by the detector and Wick disk sessions.
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>

struct feed {
    FSEventStreamRef stream;
    dispatch_queue_t queue;
    void *sink;
    bool started;
};

extern void tree_event(void *, const char *, size_t);
static void receive(ConstFSEventStreamRef stream, void *context, size_t count,
                    void *paths, const FSEventStreamEventFlags flags[],
                    const FSEventStreamEventId ids[]) {
    struct feed *feed = context;
    const unsigned loss = kFSEventStreamEventFlagMustScanSubDirs |
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
        kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged |
        kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount;
    if (count > 256) return tree_event(feed->sink, NULL, 0);
    for (size_t i = 0; i < count; ++i) {
        const char *path = ((char **)paths)[i];
        if (flags[i] & loss) return tree_event(feed->sink, NULL, 0);
        tree_event(feed->sink, path, strnlen(path, PATH_MAX));
    }
}

static void joined(void *unused) {}

void feed_close(struct feed *feed) {
    if (feed->stream) {
        if (feed->started) FSEventStreamStop(feed->stream);
        FSEventStreamInvalidate(feed->stream);
        FSEventStreamRelease(feed->stream);
    }
    if (feed->queue) {
        dispatch_sync_f(feed->queue, NULL, joined);
        dispatch_release(feed->queue);
    }
    free(feed);
}

struct feed *feed_open(const char *path, void *sink) {
    struct feed *feed = calloc(1, sizeof(*feed));
    if (!feed) return NULL;
    feed->sink = sink;
    feed->queue = dispatch_queue_create("wisp.scale", DISPATCH_QUEUE_SERIAL);
    CFStringRef root = CFStringCreateWithFileSystemRepresentation(NULL, path);
    if (!root || !feed->queue) {
        if (root) CFRelease(root);
        goto fail;
    }
    CFArrayRef roots = CFArrayCreate(NULL, (const void **)&root, 1, &kCFTypeArrayCallBacks);
    CFRelease(root);
    if (!roots) goto fail;
    FSEventStreamContext ctx = { .info = feed };
    feed->stream = FSEventStreamCreate(NULL, receive, &ctx, roots,
        kFSEventStreamEventIdSinceNow, 0.001, kFSEventStreamCreateFlagFileEvents |
        kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer);
    CFRelease(roots);
    if (!feed->stream) goto fail;
    FSEventStreamSetDispatchQueue(feed->stream, feed->queue);
    feed->started = FSEventStreamStart(feed->stream);
    if (feed->started) return feed;
fail:
    feed_close(feed);
    return NULL;
}

void feed_flush(struct feed *feed, void *out, void (*take)(void *)) {
    FSEventStreamFlushSync(feed->stream);
    dispatch_sync_f(feed->queue, out, take);
}

// Exercise the callback and shutdown queue even without a working fseventsd.
struct replay {
    struct feed *feed;
    dispatch_semaphore_t entered;
    dispatch_semaphore_t resume;
};

static void replay_delivery(void *context) {
    struct replay *run = context;
    dispatch_semaphore_signal(run->entered);
    dispatch_semaphore_wait(run->resume, DISPATCH_TIME_FOREVER);
    const char *paths[] = {"/tree/pkg1/part0", "/tree/pkg1/part1", "/tree/pkg0"};
    FSEventStreamEventFlags flags[] = {0, 0, kFSEventStreamEventFlagKernelDropped};
    receive(NULL, run->feed, 3, paths, flags, NULL);
}

bool feed_test_cancel(void *sink) {
    struct feed *feed = calloc(1, sizeof(*feed));
    if (!feed) return false;
    feed->sink = sink;
    feed->queue = dispatch_queue_create("wisp.scale.test", DISPATCH_QUEUE_SERIAL);
    if (!feed->queue) {
        free(feed);
        return false;
    }
    struct replay run = {feed, dispatch_semaphore_create(0), dispatch_semaphore_create(0)};
    dispatch_async_f(feed->queue, &run, replay_delivery);
    bool entered = dispatch_semaphore_wait(run.entered,
        dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0;
    dispatch_semaphore_signal(run.resume);
    feed_close(feed);
    dispatch_release(run.entered);
    dispatch_release(run.resume);
    return entered;
}
