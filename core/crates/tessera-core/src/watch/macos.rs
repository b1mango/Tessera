use std::{
    ffi::{CStr, CString, OsStr, c_char, c_void},
    io,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    ptr,
    sync::Mutex,
};

use super::{Change, ChangeSet};

type Stream = *mut c_void;
type Queue = *mut c_void;
type CFRef = *const c_void;

const MUST_SCAN_SUBDIRS: u32 = 1;
const LOST_EVENTS: u32 = (1 << 1) | (1 << 2) | (1 << 3);
const HISTORY_DONE: u32 = 1 << 4;
const ROOT_CHANGED: u32 = 1 << 5;
const WATCH_VOLUME_CHANGES: u32 = (1 << 6) | (1 << 7);
const CREATE_WATCH_ROOT: u32 = 1 << 2;
const UTF8: u32 = 0x0800_0100;
const SINCE_NOW: u64 = u64::MAX;
const MAX_PENDING_PATHS: usize = 16_384;

#[repr(C)]
struct Context {
    version: isize,
    info: *mut c_void,
    retain: Option<unsafe extern "C" fn(*const c_void) -> *const c_void>,
    release: Option<unsafe extern "C" fn(*const c_void)>,
    describe: Option<unsafe extern "C" fn(*const c_void) -> CFRef>,
}

type Callback =
    unsafe extern "C" fn(CFRef, *mut c_void, usize, *mut c_void, *const u32, *const u64);

#[link(name = "CoreServices", kind = "framework")]
unsafe extern "C" {
    fn FSEventsGetCurrentEventId() -> u64;
    fn FSEventStreamCreate(
        allocator: CFRef,
        callback: Callback,
        context: *mut Context,
        paths: CFRef,
        since: u64,
        latency: f64,
        flags: u32,
    ) -> Stream;
    fn FSEventStreamSetDispatchQueue(stream: Stream, queue: Queue);
    fn FSEventStreamStart(stream: Stream) -> u8;
    fn FSEventStreamFlushSync(stream: Stream);
    fn FSEventStreamStop(stream: Stream);
    fn FSEventStreamInvalidate(stream: Stream);
    fn FSEventStreamRelease(stream: Stream);
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(allocator: CFRef, bytes: *const c_char, encoding: u32) -> CFRef;
    fn CFArrayCreate(
        allocator: CFRef,
        values: *const CFRef,
        count: isize,
        callbacks: *const c_void,
    ) -> CFRef;
    fn CFRelease(value: CFRef);
    static kCFTypeArrayCallBacks: [usize; 5];
}

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attributes: CFRef) -> Queue;
    fn dispatch_sync_f(queue: Queue, context: *mut c_void, work: extern "C" fn(*mut c_void));
    fn dispatch_release(object: Queue);
}

pub fn current_event_id() -> Option<u64> {
    // SAFETY: This daemon query has no pointer arguments or preconditions.
    let id = unsafe { FSEventsGetCurrentEventId() };
    (id > 0).then_some(id)
}

fn inside_ignored(path: &Path, ignored: &[PathBuf]) -> bool {
    ignored.iter().any(|root| path.starts_with(root))
}

fn suppress(
    path: Option<&Path>,
    flags: u32,
    self_filtered_root: bool,
    ignored: &[PathBuf],
) -> bool {
    !self_filtered_root
        && flags & (MUST_SCAN_SUBDIRS | LOST_EVENTS | ROOT_CHANGED | WATCH_VOLUME_CHANGES) == 0
        && path.is_some_and(|p| inside_ignored(p, ignored))
}

struct Pending {
    self_filtered_root: bool,
    ignored: Vec<PathBuf>,
    events: ChangeSet,
}

/// One live stream on a private serial queue. Poll and drop on the owning thread.
pub struct Watcher {
    stream: Stream,
    queue: Queue,
    pending: Box<Mutex<Pending>>,
}

impl Watcher {
    pub fn start(root: &Path, since_event_id: u64) -> io::Result<Self> {
        let path = CString::new(root.as_os_str().as_bytes())?;
        let now = current_event_id();
        let history_lost = since_event_id == 0 || now.is_none_or(|now| since_event_id > now);
        let since = if history_lost {
            SINCE_NOW
        } else {
            since_event_id
        };
        let ignored = std::env::home_dir()
            .into_iter()
            .flat_map(|home| {
                [
                    home.join("Library/Caches/com.b1mango.tessera"),
                    home.join("Library/Caches/Tessera"),
                    home.join("Library/Logs/Tessera"),
                ]
            })
            .collect::<Vec<_>>();
        let mut pending = Box::new(Mutex::new(Pending {
            self_filtered_root: inside_ignored(root, &ignored),
            ignored,
            events: ChangeSet {
                event_id: if history_lost {
                    now.unwrap_or(0)
                } else {
                    since_event_id
                },
                history_done: history_lost,
                history_lost,
                ..ChangeSet::default()
            },
        }));
        let mut context = Context {
            version: 0,
            info: ptr::from_mut(&mut *pending).cast(),
            retain: None,
            release: None,
            describe: None,
        };
        // SAFETY: The input is NUL-terminated. The returned CF object is owned by this call.
        let string = unsafe { CFStringCreateWithCString(ptr::null(), path.as_ptr(), UTF8) };
        if string.is_null() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid FSEvents path",
            ));
        }
        // SAFETY: string is a live CFString. The array uses standard CF retain/release callbacks.
        let paths = unsafe {
            CFArrayCreate(
                ptr::null(),
                &string,
                1,
                ptr::addr_of!(kCFTypeArrayCallBacks).cast(),
            )
        };
        // SAFETY: Release our owned CFString reference; the array retains its own reference.
        unsafe { CFRelease(string) };
        if paths.is_null() {
            return Err(io::Error::other(
                "could not allocate the FSEvents path list",
            ));
        }
        // SAFETY: paths is a valid CFArray, Create copies Context, and info points at stable boxed state through stream invalidation.
        let stream = unsafe {
            FSEventStreamCreate(
                ptr::null(),
                receive,
                &mut context,
                paths,
                since,
                0.5,
                CREATE_WATCH_ROOT,
            )
        };
        // SAFETY: Create has consumed the path list as needed, so release our CF reference.
        unsafe { CFRelease(paths) };
        if stream.is_null() {
            return Err(io::Error::other("could not create FSEvent stream"));
        }
        // SAFETY: A static C label and null attributes create a private serial queue.
        let queue =
            unsafe { dispatch_queue_create(c"com.b1mango.tessera.fsevents".as_ptr(), ptr::null()) };
        if queue.is_null() {
            // SAFETY: This stream was created successfully and was never scheduled.
            unsafe { FSEventStreamRelease(stream) };
            return Err(io::Error::other("could not create FSEvents queue"));
        }
        // SAFETY: The stream and serial queue are both live. Only this owner schedules and starts them.
        let started = unsafe {
            FSEventStreamSetDispatchQueue(stream, queue);
            FSEventStreamStart(stream) != 0
        };
        if !started {
            close(stream, queue, false);
            return Err(io::Error::other("could not start FSEvent stream"));
        }
        Ok(Self {
            stream,
            queue,
            pending,
        })
    }

    pub fn poll(&self, flush: bool) -> ChangeSet {
        if flush {
            // SAFETY: The stream is live and started. The caller is never on its private queue.
            unsafe { FSEventStreamFlushSync(self.stream) };
        }
        let mut pending = lock(&self.pending);
        let events = &mut pending.events;
        if !events.history_done {
            // Keep the replay atomic from the consumer's perspective.
            return ChangeSet::default();
        }
        let checkpoint = ChangeSet {
            event_id: events.event_id,
            history_done: true,
            ..ChangeSet::default()
        };
        std::mem::replace(events, checkpoint)
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        close(self.stream, self.queue, true);
    }
}

fn close(stream: Stream, queue: Queue, started: bool) {
    extern "C" fn barrier(_: *mut c_void) {}
    // SAFETY: The stream was scheduled on this owned queue. Invalidate unschedules it;
    // the serial barrier waits for any in-flight callbacks before releasing the stream and queue.
    unsafe {
        if started {
            FSEventStreamStop(stream);
        }
        FSEventStreamInvalidate(stream);
        dispatch_sync_f(queue, ptr::null_mut(), barrier);
        FSEventStreamRelease(stream);
        dispatch_release(queue);
    }
}

fn lock(mutex: &Mutex<Pending>) -> std::sync::MutexGuard<'_, Pending> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

unsafe extern "C" fn receive(
    _: CFRef,
    context: *mut c_void,
    count: usize,
    paths: *mut c_void,
    flags: *const u32,
    ids: *const u64,
) {
    if count == 0 {
        return;
    }
    // SAFETY: Context points to the live boxed Mutex owned until after queue shutdown. Apple supplies
    // count entries in each callback array. Without UseCFTypes the paths are NUL-terminated C strings.
    let (pending, paths, flags, ids) = unsafe {
        (
            &*context.cast::<Mutex<Pending>>(),
            std::slice::from_raw_parts(paths.cast::<*const c_char>(), count),
            std::slice::from_raw_parts(flags, count),
            std::slice::from_raw_parts(ids, count),
        )
    };
    let mut pending = lock(pending);
    let Pending {
        events,
        ignored,
        self_filtered_root,
    } = &mut *pending;
    for ((&path, &flags), &id) in paths.iter().zip(flags).zip(ids) {
        if flags & HISTORY_DONE != 0 {
            events.history_done = true;
            if flags & !HISTORY_DONE == 0 {
                continue;
            }
        }
        if flags & ROOT_CHANGED != 0 {
            events.root_changed = true;
        }
        // Never discard stream integrity signals, even on an excluded path. Skip
        // ordinary self-writes before advancing the checkpoint: a checkpoint-only
        // update would otherwise clone the tree and trigger another cache save.
        let path = (!path.is_null()).then(|| {
            // SAFETY: Non-null FSEvents paths are NUL-terminated and live until callback return.
            Path::new(OsStr::from_bytes(
                unsafe { CStr::from_ptr(path) }.to_bytes(),
            ))
        });
        if suppress(path, flags, *self_filtered_root, ignored) {
            continue;
        }
        if flags & LOST_EVENTS != 0 || events.changes.len() >= MAX_PENDING_PATHS {
            events.history_lost = true;
            events.changes.clear();
        }
        if flags & (1 << 3) != 0 {
            events.event_id = id;
        } else {
            events.event_id = events.event_id.max(id);
        }
        if events.history_lost || events.root_changed {
            continue;
        }
        let Some(path) = path else { continue };
        events.changes.push(Change {
            path: path.to_owned(),
            recursive: flags & (MUST_SCAN_SUBDIRS | WATCH_VOLUME_CHANGES) != 0,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn explicit_cache_root_and_integrity_events_are_visible() {
        let cache = Path::new("/Users/example/Library/Caches/com.b1mango.tessera");
        let ignored = [cache.to_owned()];
        let child = cache.join("snapshots");
        for root in [cache, child.as_path()] {
            assert!(!suppress(
                Some(&child),
                0,
                inside_ignored(root, &ignored),
                &ignored
            ));
        }
        assert!(suppress(Some(&child), 0, false, &ignored));
        for flag in [MUST_SCAN_SUBDIRS, LOST_EVENTS, ROOT_CHANGED] {
            assert!(!suppress(Some(&child), flag, false, &ignored));
        }
    }
}
