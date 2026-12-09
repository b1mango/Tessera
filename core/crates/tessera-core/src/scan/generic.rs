use super::*;

pub(crate) fn configure_background_thread() {}

pub(crate) fn disable_file_cache(_: &std::fs::File) -> io::Result<()> {
    Ok(())
}

pub(super) struct Scanner;

impl Scanner {
    pub(super) fn new(_: &Path, _: &mut Entry, _: ScanOptions) -> io::Result<Self> {
        Ok(Self)
    }

    pub(super) fn read_dir(&self, job: &DirJob, batch: &mut Batch, cx: &Context) -> io::Result<()> {
        for dir_entry in fs::read_dir(&job.path)? {
            if cx.is_cancelled() {
                break;
            }
            let dir_entry = dir_entry?;
            let meta = match dir_entry.metadata() {
                Ok(meta) => meta,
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
            let mut entry = Entry::from_metadata(&meta);
            #[cfg(windows)]
            skip_directory_reparse_point(&meta, &mut entry);
            #[cfg(not(windows))]
            let _ = &mut entry;
            if entry.dev != job.dev {
                batch.stats.skipped_mounts += 1;
                continue;
            }
            batch.add(job, &dir_entry.file_name(), entry, cx)?;
        }
        Ok(())
    }
}

#[cfg(windows)]
fn skip_directory_reparse_point(meta: &Metadata, entry: &mut Entry) {
    use std::os::windows::fs::MetadataExt;
    // The stable standard library exposes attributes, but not volume or file
    // IDs on Windows. Treat junctions and other directory reparse points as leaves.
    const REPARSE_POINT: u32 = 0x400;
    if entry.kind == NodeKind::Directory && meta.file_attributes() & REPARSE_POINT != 0 {
        entry.kind = NodeKind::Symlink;
    }
}

pub(crate) fn open_regular(path: &Path) -> io::Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x00200000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    options.open(path)
}

pub(crate) fn opened_identity(file: &fs::File) -> io::Result<Option<FileIdentityInfo>> {
    let meta = file.metadata()?;
    #[cfg(unix)]
    {
        unix_identity(&meta)
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if !meta.is_file() || meta.file_attributes() & 0x400 != 0 {
            return Ok(None);
        }
        let info = winapi_util::file::information(file)?;
        Ok(Some(FileIdentityInfo {
            dev: info.volume_serial_number(),
            ino: info.file_index(),
            nlink: info.number_of_links(),
            logical_size: meta.len(),
            alloc_size: meta.len(),
            modified: meta.modified()?,
        }))
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = meta;
        Ok(None)
    }
}

pub(crate) fn inspect_regular_file(path: &Path) -> io::Result<Option<FileIdentityInfo>> {
    let meta = fs::symlink_metadata(path)?;
    #[cfg(unix)]
    {
        unix_identity(&meta)
    }
    #[cfg(not(unix))]
    {
        if !meta.is_file() {
            return Ok(None);
        }
        opened_identity(&open_regular(path)?)
    }
}

pub(crate) fn files_share_all_physical_extents(_: &Path, _: &Path, _: u64) -> io::Result<bool> {
    Ok(false)
}

pub(crate) fn first_physical_offset(_: &Path, _: FileIdentityInfo) -> io::Result<Option<u64>> {
    Ok(None)
}
