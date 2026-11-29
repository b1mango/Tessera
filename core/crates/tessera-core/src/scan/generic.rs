use super::*;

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
