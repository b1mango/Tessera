use std::{
    cell::RefCell,
    ffi::{CStr, OsStr},
    fs::{File, OpenOptions},
    mem::MaybeUninit,
    os::{
        fd::AsRawFd,
        unix::{ffi::OsStrExt, fs::OpenOptionsExt},
    },
    path::Component,
    ptr,
};

use libc::*;

use super::{
    Batch, CLONE, Context, DATALESS, DirJob, Entry, NO_PERMISSION, NodeKind, Path, PathBuf,
    ScanOptions, fs, io,
};
use std::collections::HashSet;

const ATTR_CMN_ERROR: u32 = 0x20000000;
const ATTR_CMNEXT_CLONE_REFCNT: u32 = 0x00001000;

pub(super) const SF_DATALESS: u32 = 0x40000000;
const DATA_MOUNT: &str = "/System/Volumes/Data";
const BUFFER_SIZE: usize = 64 * 1024;

#[repr(align(8))]
struct BulkBuffer([u8; BUFFER_SIZE]);

thread_local! {
    static BUFFER: RefCell<BulkBuffer> = const { RefCell::new(BulkBuffer([0; BUFFER_SIZE])) };
}

pub(super) struct Scanner {
    root_dev: u64,
    root_is_apfs: bool,
    boot_root: bool,
    data_dev: Option<u64>,
    firmlinks: HashSet<PathBuf>,
}

impl Scanner {
    pub(super) fn new(path: &Path, root: &mut Entry, options: ScanOptions) -> io::Result<Self> {
        let (dev, apfs) = volume(path)?;
        root.dev = dev;
        if root.flags & DATALESS != 0 {
            root.alloc = 0;
        }
        let boot_root = path == Path::new("/");
        let mut result = Self {
            root_dev: root.dev,
            root_is_apfs: apfs,
            boot_root,
            data_dev: None,
            firmlinks: HashSet::new(),
        };
        if boot_root && options.follow_root_firmlinks {
            match volume(Path::new(DATA_MOUNT)) {
                Ok((data_dev, true)) if data_dev != root.dev => {
                    match fs::read_to_string("/usr/share/firmlinks") {
                        Ok(text) => {
                            result.firmlinks = parse_firmlinks(&text);
                            result.data_dev = Some(data_dev);
                        }
                        // Older systems and custom boot layouts may not have a list.
                        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                        Err(err) => return Err(err),
                    }
                }
                Ok(_) => {}
                Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                Err(err) => return Err(err),
            }
        }
        Ok(result)
    }

    pub(super) fn read_dir(&self, job: &DirJob, batch: &mut Batch, cx: &Context) -> io::Result<()> {
        let fd = match OpenOptions::new()
            .read(true)
            .custom_flags(O_DIRECTORY | O_NOFOLLOW_ANY)
            .open(&job.path)
        {
            Ok(fd) => fd,
            Err(err) if job.id != 0 && err.raw_os_error() == Some(ELOOP) => {
                batch.stats.skipped_entries += 1;
                return Ok(());
            }
            Err(err) => return Err(err),
        };
        // Bulk attributes describe the underlying vnode of a mount or firmlink.
        // Check the opened directory's physical volume before reading children.
        let dev = fd_device(&fd)?;
        if dev != job.dev {
            if job.dev == self.root_dev
                && self.data_dev == Some(dev)
                && self.firmlinks.contains(&job.path)
            {
                batch.stats.followed_firmlinks += 1;
            } else {
                batch.stats.skipped_mounts += 1;
                return Ok(());
            }
        }
        let use_private_size = cx.options.use_private_size && self.root_is_apfs;
        let mut attrs = attrlist {
            bitmapcount: ATTR_BIT_MAP_COUNT,
            reserved: 0,
            commonattr: ATTR_CMN_RETURNED_ATTRS
                | ATTR_CMN_ERROR
                | ATTR_CMN_NAME
                | ATTR_CMN_DEVID
                | ATTR_CMN_OBJTYPE
                | ATTR_CMN_MODTIME
                | ATTR_CMN_FLAGS
                | ATTR_CMN_FILEID,
            volattr: 0,
            dirattr: ATTR_DIR_MOUNTSTATUS | ATTR_DIR_ALLOCSIZE,
            fileattr: ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH,
            forkattr: if use_private_size {
                ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONE_REFCNT
            } else {
                0
            },
        };
        let mut read_any = false;
        BUFFER.with_borrow_mut(|buffer| {
            loop {
                if cx.is_cancelled() {
                    return Ok(());
                }
                let options = FSOPT_RETURN_REALDEV
                    | if attrs.forkattr != 0 {
                        FSOPT_ATTR_CMN_EXTENDED
                    } else {
                        0
                    };
                // SAFETY: fd stays open, attrs is a Darwin attrlist and the aligned buffer is writable for its full length.
                let count = unsafe {
                    getattrlistbulk(
                        fd.as_raw_fd(),
                        ptr::from_mut(&mut attrs).cast(),
                        buffer.0.as_mut_ptr().cast(),
                        buffer.0.len(),
                        u64::from(options),
                    )
                };
                if count == 0 {
                    return Ok(());
                }
                if count < 0 {
                    let error = io::Error::last_os_error();
                    match error.raw_os_error() {
                        Some(EINTR) => continue,
                        Some(EINVAL | ENOTSUP) if !read_any && attrs.forkattr != 0 => {
                            attrs.forkattr = 0;
                            continue;
                        }
                        Some(ENOTSUP | ENOSYS) if !read_any => {
                            return self.read_dir_fallback(job, dev, batch, cx);
                        }
                        _ => return Err(error),
                    }
                }
                read_any = true;
                let mut remaining = buffer.0.as_slice();
                for _ in 0..count {
                    let length = Reader::new(remaining).u32().ok_or_else(invalid_record)? as usize;
                    if length < 24 || !length.is_multiple_of(8) || length > remaining.len() {
                        return Err(invalid_record());
                    }
                    let (record, rest) = remaining.split_at(length);
                    remaining = rest;
                    let record = Record::parse(record, dev).ok_or_else(invalid_record)?;
                    let Some(name) = record.name else {
                        batch.stats.skipped_entries += 1;
                        continue;
                    };
                    if self.skip_data_mount(&job.path, name)
                        || (record.is_mount && !self.is_firmlink(&job.path, name))
                    {
                        batch.stats.skipped_mounts += 1;
                        continue;
                    }
                    let mut entry = record.entry;
                    if record.error != 0 || record.needs_stat {
                        let path = job.path.join(name);
                        match fs::symlink_metadata(path) {
                            Ok(meta) => {
                                if record.needs_stat {
                                    let dev = entry.dev;
                                    entry = Entry::from_metadata(&meta);
                                    entry.dev = dev;
                                }
                            }
                            Err(err)
                                if matches!(
                                    err.kind(),
                                    io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied
                                ) =>
                            {
                                if entry.kind != NodeKind::Directory
                                    || err.kind() != io::ErrorKind::PermissionDenied
                                {
                                    batch.stats.skipped_entries += 1;
                                    continue;
                                }
                                entry.flags |= NO_PERMISSION;
                            }
                            Err(err) => return Err(err),
                        }
                    }
                    if entry.dev != dev && entry.kind != NodeKind::Directory {
                        batch.stats.skipped_mounts += 1;
                        continue;
                    }
                    // The actual volume of each directory is checked when its fd is opened.
                    if entry.kind == NodeKind::Directory {
                        entry.dev = dev;
                    }
                    batch.add(job, name, entry, cx)?;
                }
            }
        })
    }

    fn skip_data_mount(&self, parent: &Path, name: &OsStr) -> bool {
        self.boot_root && parent == Path::new("/System/Volumes") && name == "Data"
    }

    fn is_firmlink(&self, parent: &Path, name: &OsStr) -> bool {
        !self.firmlinks.is_empty() && self.firmlinks.contains(&parent.join(name))
    }

    fn read_dir_fallback(
        &self,
        job: &DirJob,
        dev: u64,
        batch: &mut Batch,
        cx: &Context,
    ) -> io::Result<()> {
        for child in fs::read_dir(&job.path)? {
            if cx.is_cancelled() {
                break;
            }
            let child = child?;
            let name = child.file_name();
            if self.skip_data_mount(&job.path, &name) {
                batch.stats.skipped_mounts += 1;
                continue;
            }
            let mut entry = match child.metadata() {
                Ok(meta) => Entry::from_metadata(&meta),
                Err(err)
                    if matches!(
                        err.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied
                    ) =>
                {
                    batch.stats.skipped_entries += 1;
                    continue;
                }
                Err(err) => return Err(err),
            };
            if entry.kind == NodeKind::Directory {
                entry.dev = dev;
            } else if entry.dev != dev {
                batch.stats.skipped_mounts += 1;
                continue;
            }
            batch.add(job, &name, entry, cx)?;
        }
        Ok(())
    }
}

fn parse_firmlinks(text: &str) -> HashSet<PathBuf> {
    let mut sources = HashSet::new();
    let mut targets = HashSet::new();
    for line in text.lines() {
        let Some((source, target)) = line.split_once('\t') else {
            continue;
        };
        let source = Path::new(source);
        let target = Path::new(target);
        if !source.is_absolute()
            || source == Path::new("/")
            || source.starts_with(DATA_MOUNT)
            || source
                .components()
                .any(|c| matches!(c, Component::ParentDir))
            || target.as_os_str().is_empty()
            || !target
                .components()
                .all(|c| matches!(c, Component::Normal(_)))
            || sources.contains(source)
        {
            continue;
        }
        if targets.insert(target) {
            sources.insert(source.into());
        }
    }
    sources
}

fn invalid_record() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid getattrlistbulk record")
}

struct Reader<'a> {
    remaining: &'a [u8],
}

impl<'a> Reader<'a> {
    fn new(remaining: &'a [u8]) -> Self {
        Self { remaining }
    }

    #[inline]
    fn bytes<const N: usize>(&mut self) -> Option<[u8; N]> {
        let (value, remaining) = self.remaining.split_first_chunk()?;
        self.remaining = remaining;
        Some(*value)
    }

    #[inline]
    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_ne_bytes(self.bytes()?))
    }

    #[inline]
    fn u64(&mut self) -> Option<u64> {
        Some(u64::from_ne_bytes(self.bytes()?))
    }

    #[inline]
    fn size(&mut self) -> Option<u64> {
        Some(i64::from_ne_bytes(self.bytes()?).max(0) as u64)
    }
}

struct Record<'a> {
    name: Option<&'a OsStr>,
    entry: Entry,
    is_mount: bool,
    error: u32,
    needs_stat: bool,
}

impl<'a> Record<'a> {
    fn parse(bytes: &'a [u8], default_dev: u64) -> Option<Self> {
        let mut reader = Reader::new(bytes.get(4..)?);
        let common = reader.u32()?;
        let _volume = reader.u32()?;
        let dir = reader.u32()?;
        let file = reader.u32()?;
        let extended = reader.u32()?;
        let error = if common & ATTR_CMN_ERROR != 0 {
            reader.u32()?
        } else {
            0
        };
        let name = if common & ATTR_CMN_NAME != 0 {
            let reference = bytes.len() - reader.remaining.len();
            let offset = i32::from_ne_bytes(reader.bytes()?);
            let length = reader.u32()? as usize;
            let start = reference.checked_add_signed(offset as isize)?;
            let name = bytes
                .get(start..start.checked_add(length)?)?
                .strip_suffix(&[0])?;
            if name.is_empty()
                || name == b"."
                || name == b".."
                || name.contains(&b'/')
                || name.contains(&0)
            {
                return None;
            }
            Some(OsStr::from_bytes(name))
        } else {
            None
        };
        let dev = if common & ATTR_CMN_DEVID != 0 {
            u64::from(reader.u32()?)
        } else {
            default_dev
        };
        let kind = if common & ATTR_CMN_OBJTYPE != 0 {
            // Darwin enum vtype in sys/vnode.h.
            match reader.u32()? {
                1 => NodeKind::File,
                2 => NodeKind::Directory,
                5 => NodeKind::Symlink,
                _ => NodeKind::Other,
            }
        } else {
            NodeKind::Other
        };
        let mtime = if common & ATTR_CMN_MODTIME != 0 {
            let seconds = i64::from_ne_bytes(reader.bytes()?);
            let _nanos = reader.u64()?;
            seconds.clamp(0, i64::from(u32::MAX)) as u32
        } else {
            0
        };
        let mut flags = 0;
        if common & ATTR_CMN_FLAGS != 0 && reader.u32()? & SF_DATALESS != 0 {
            flags |= DATALESS;
        }
        let inode = if common & ATTR_CMN_FILEID != 0 {
            reader.u64()?
        } else {
            0
        };
        let is_mount =
            dir & ATTR_DIR_MOUNTSTATUS != 0 && reader.u32()? & DIR_MNTSTATUS_MNTPOINT != 0;
        let mut alloc = if dir & ATTR_DIR_ALLOCSIZE != 0 {
            reader.size()?
        } else {
            0
        };
        let nlink = if file & ATTR_FILE_LINKCOUNT != 0 {
            reader.u32()?
        } else {
            1
        };
        if file & ATTR_FILE_ALLOCSIZE != 0 {
            alloc = reader.size()?;
        }
        let logical = if file & ATTR_FILE_DATALENGTH != 0 {
            reader.size()?
        } else {
            0
        };
        let private = if extended & ATTR_CMNEXT_PRIVATESIZE != 0 {
            Some(reader.size()?)
        } else {
            None
        };
        let cloned = extended & ATTR_CMNEXT_CLONE_REFCNT != 0 && reader.u32()? > 1;
        if cloned && kind == NodeKind::File {
            flags |= CLONE;
        }
        let private =
            private.filter(|&size| kind == NodeKind::File && (size > 0 || cloned || alloc == 0));
        let needs_stat = common & ATTR_CMN_OBJTYPE == 0
            || (kind == NodeKind::File
                && (file & (ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
                    != ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH
                    || (nlink > 1 && common & ATTR_CMN_FILEID == 0)));
        Some(Self {
            name,
            is_mount,
            error,
            needs_stat,
            entry: Entry {
                kind,
                dev,
                inode,
                nlink,
                alloc,
                logical,
                private,
                flags,
                mtime,
            },
        })
    }
}

pub(super) fn volume(path: &Path) -> io::Result<(u64, bool)> {
    let path = std::ffi::CString::new(path.as_os_str().as_bytes())?;
    let mut info = MaybeUninit::<statfs>::uninit();
    // SAFETY: path is NUL-terminated and info points to writable storage for one Darwin statfs.
    let status = unsafe { statfs(path.as_ptr(), info.as_mut_ptr()) };
    if status != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: A successful statfs completed the output struct.
    let info = unsafe { info.assume_init() };
    // SAFETY: Darwin fills f_fstypename with a NUL-terminated filesystem name.
    let name = unsafe { CStr::from_ptr(info.f_fstypename.as_ptr()) };
    Ok((device(&info), name.to_bytes() == b"apfs"))
}

pub(super) fn volume_uuid(path: &Path) -> io::Result<[u8; 16]> {
    let path = std::ffi::CString::new(path.as_os_str().as_bytes())?;
    let mut attrs = attrlist {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: 0,
        volattr: ATTR_VOL_INFO | ATTR_VOL_UUID,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut data = [0u32; 5];
    // SAFETY: The path is NUL-terminated and data provides storage for the Darwin length and volume UUID.
    let status = unsafe {
        getattrlist(
            path.as_ptr(),
            ptr::from_mut(&mut attrs).cast(),
            data.as_mut_ptr().cast(),
            size_of_val(&data),
            0,
        )
    };
    if status != 0 {
        return Err(io::Error::last_os_error());
    }
    if data[0] != 20 {
        return Err(invalid_record());
    }
    let mut uuid = [0; 16];
    for (part, word) in uuid.chunks_exact_mut(4).zip(&data[1..]) {
        part.copy_from_slice(&word.to_ne_bytes());
    }
    Ok(uuid)
}

fn fd_device(fd: &File) -> io::Result<u64> {
    let mut info = MaybeUninit::<statfs>::uninit();
    // SAFETY: fd is live and info points to writable storage for one Darwin statfs.
    let status = unsafe { fstatfs(fd.as_raw_fd(), info.as_mut_ptr()) };
    if status != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: A successful fstatfs completed the output struct.
    let info = unsafe { info.assume_init() };
    Ok(device(&info))
}

fn device(info: &statfs) -> u64 {
    // libc leaves fsid_t's two i32 fields private. XNU's VFS assigns the
    // physical device to the first word, including for APFS volume groups.
    // SAFETY: fsid_t is exactly two initialized native-endian i32 words and the read is unaligned.
    u64::from(unsafe { ptr::from_ref(&info.f_fsid).cast::<u32>().read_unaligned() })
}

pub(super) fn performance_cores() -> Option<usize> {
    let mut cores = 0u32;
    let mut size = size_of::<u32>();
    // SAFETY: the sysctl name is NUL-terminated, and cores and size are writable with the specified sizes.
    let result = unsafe {
        sysctlbyname(
            c"hw.perflevel0.physicalcpu".as_ptr(),
            ptr::from_mut(&mut cores).cast(),
            &mut size,
            ptr::null_mut(),
            0,
        )
    };
    (result == 0 && size == size_of::<u32>() && cores > 0).then_some(cores as usize)
}

#[allow(deprecated)] // libc exposes the Darwin mach_task_self() macro as this symbol.
pub(super) fn process_footprint_bytes() -> Option<u64> {
    // mach/task_info.h: TASK_VM_INFO rev1 ends at phys_footprint, word 18.
    const TASK_VM_INFO: task_flavor_t = 22;
    const WORDS: usize = 19;
    let mut info = [0u64; WORDS];
    let mut count = (size_of::<[u64; WORDS]>() / size_of::<natural_t>()) as mach_msg_type_number_t;
    // SAFETY: mach_task_self_ is the current task's kernel port. info is aligned and writable for exactly count natural_t words.
    let result = unsafe {
        task_info(
            mach_task_self_,
            TASK_VM_INFO,
            info.as_mut_ptr().cast(),
            &mut count,
        )
    };
    (result == KERN_SUCCESS && count as usize * size_of::<natural_t>() >= size_of::<[u64; WORDS]>())
        .then_some(info[WORDS - 1])
}

pub(crate) fn configure_background_thread() {
    // Darwin <sys/resource.h>; setiopolicy_np is not exposed by libc.
    unsafe extern "C" {
        fn setiopolicy_np(
            kind: libc::c_int,
            scope: libc::c_int,
            policy: libc::c_int,
        ) -> libc::c_int;
    }
    const IOPOL_TYPE_DISK: i32 = 0;
    const IOPOL_SCOPE_THREAD: i32 = 1;
    const IOPOL_THROTTLE: i32 = 3;
    // SAFETY: Both calls accept scalar constants and affect only the calling thread.
    unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0);
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE);
    }
}

/// Avoid filling the unified buffer cache with a sequential, one-pass read.
pub(crate) fn disable_file_cache(file: &File) -> io::Result<()> {
    // SAFETY: The file descriptor remains open, and F_NOCACHE expects one integer argument.
    let result = unsafe { fcntl(file.as_raw_fd(), F_NOCACHE, 1) };
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

// symlink_metadata and File::metadata issue lstat and fstat respectively.
pub(crate) fn inspect_regular_file(path: &Path) -> io::Result<Option<super::FileIdentityInfo>> {
    super::unix_identity(&fs::symlink_metadata(path)?)
}

pub(crate) fn open_regular(path: &Path) -> io::Result<File> {
    use std::os::fd::FromRawFd;
    // Darwin rejects combining O_NOFOLLOW_ANY with O_NOFOLLOW. Anchor the parent separately.
    let parent = path.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let name = std::ffi::CString::new(
        path.file_name()
            .ok_or(io::ErrorKind::InvalidInput)?
            .as_bytes(),
    )?;
    let parent = OpenOptions::new()
        .read(true)
        .custom_flags(O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        .open(parent)?;
    // SAFETY: The parent descriptor is live, name is a NUL-terminated single component, and no mode is required.
    let fd = unsafe {
        openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: Successful openat returns a uniquely owned descriptor transferred to File.
    Ok(unsafe { File::from_raw_fd(fd) })
}

pub(crate) fn opened_identity(fd: &File) -> io::Result<Option<super::FileIdentityInfo>> {
    super::unix_identity(&fd.metadata()?)
}

fn physical_extent(fd: &File, offset: i64, length: i64) -> io::Result<Option<(i64, i64)>> {
    let mut extent = log2phys {
        l2p_flags: 0,
        l2p_contigbytes: length,
        l2p_devoffset: offset,
    };
    // SAFETY: fd is live and the Darwin packed in/out record is initialized and writable.
    if unsafe { fcntl(fd.as_raw_fd(), F_LOG2PHYS_EXT, &mut extent) } == -1 {
        let err = io::Error::last_os_error();
        return match err.raw_os_error() {
            Some(ENOTSUP | EINVAL) => Ok(None),
            _ => Err(err),
        };
    }
    Ok(Some((extent.l2p_devoffset, extent.l2p_contigbytes)))
}

/// An index key only. A matching first extent still requires verifying the entire file.
pub(crate) fn first_physical_offset(
    path: &Path,
    expected: super::FileIdentityInfo,
) -> io::Result<Option<u64>> {
    let file = open_regular(path)?;
    if opened_identity(&file)? != Some(expected) {
        return Err(io::Error::other("file changed"));
    }
    let first = physical_extent(&file, 0, 1)?;
    Ok(first
        .and_then(|(offset, length)| (length > 0).then(|| u64::try_from(offset).ok()).flatten()))
}

pub(crate) fn files_share_all_physical_extents(
    a: &Path,
    b: &Path,
    expected_len: u64,
) -> io::Result<bool> {
    let (a, b) = (open_regular(a)?, open_regular(b)?);
    let (Some(left), Some(right)) = (opened_identity(&a)?, opened_identity(&b)?) else {
        return Ok(false);
    };
    if expected_len == 0
        || left.dev != right.dev
        || left.logical_size != expected_len
        || right.logical_size != expected_len
    {
        return Ok(false);
    }
    let end = i64::try_from(expected_len).map_err(io::Error::other)?;
    let mut offset = 0;
    while offset < end {
        let remaining = end - offset;
        let (Some((ap, al)), Some((bp, bl))) = (
            physical_extent(&a, offset, remaining)?,
            physical_extent(&b, offset, remaining)?,
        ) else {
            return Ok(false);
        };
        let step = al.min(bl).min(remaining);
        if ap < 0 || ap != bp || step <= 0 {
            return Ok(false);
        }
        offset += step;
    }
    Ok(opened_identity(&a)? == Some(left) && opened_identity(&b)? == Some(right))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dataless_bulk_record_keeps_logical_size_but_counts_no_blocks() {
        // Darwin record with a data fork that reports blocks despite SF_DATALESS.
        let mut bytes = Vec::new();
        for word in [
            64u32,
            ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS,
            0,
            0,
            ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH,
            0,
            36,
            4,
            1,
            SF_DATALESS,
            1,
            4096,
            0,
            8192,
            0,
        ] {
            bytes.extend(word.to_ne_bytes());
        }
        bytes.extend(b"obj\0");
        let record = Record::parse(&bytes, 1).unwrap();
        assert_eq!(record.entry.flags, DATALESS);
        assert_eq!(record.entry.alloc, 4096);
        assert_eq!(record.entry.logical, 8192);

        let scanner = Scanner {
            root_dev: 1,
            root_is_apfs: true,
            boot_root: false,
            data_dev: None,
            firmlinks: HashSet::new(),
        };
        let cx = Context {
            options: ScanOptions {
                use_private_size: true,
                ..ScanOptions::default()
            },
            platform: scanner,
            hardlinks: Default::default(),
            cancelled: None,
            output: std::sync::Mutex::new(super::super::Output {
                tree: Default::default(),
                stats: Default::default(),
                error: None,
            }),
        };
        let mut batch = Batch::default();
        batch
            .add(
                &DirJob {
                    id: 0,
                    path: "/".into(),
                    dev: 1,
                    classification: crate::classify::Classification::DEFAULT,
                },
                record.name.unwrap(),
                record.entry,
                &cx,
            )
            .unwrap();
        assert_eq!(batch.stats.dataless_files, 1);
        assert_eq!(batch.stats.private_bytes, Some(0));
        let node = &batch.tree.nodes()[0];
        assert_eq!(node.flags, DATALESS);
        assert_eq!(node.alloc_size, 0);
        assert_eq!(node.logical_size, 8192);
    }

    #[test]
    fn firmlink_sources_are_deduplicated_and_data_mount_is_excluded() {
        let map = parse_firmlinks(concat!(
            "/Users\tUsers\n/Applications\tApplications\n/Users\tUsers\n",
            "/UserAlias\tUsers\n/System/Library/Caches\tSystem/Library/Caches\n",
            "/System/Volumes/Data\tHidden\n/System/Volumes/Data/Alias\tAlias\n",
            "/Bad\t../Users\n/Absolute\t/Users\ninvalid\n",
        ));
        assert_eq!(
            map,
            ["/Users", "/Applications", "/System/Library/Caches"]
                .map(PathBuf::from)
                .into()
        );
        let scanner = Scanner {
            root_dev: 1,
            root_is_apfs: true,
            boot_root: true,
            data_dev: Some(2),
            firmlinks: map,
        };
        assert!(scanner.is_firmlink(Path::new("/"), OsStr::new("Users")));
        assert!(scanner.skip_data_mount(Path::new("/System/Volumes"), OsStr::new("Data")));
        assert!(!scanner.skip_data_mount(Path::new("/elsewhere"), OsStr::new("Data")));
    }
}
