//! Versioned native snapshot. The little-endian payload is read directly into final storage.

use std::{
    env,
    fs::{self, File},
    io::{self, Read, Seek, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use bytemuck::Zeroable;
use thiserror::Error;

use crate::{Node, NodeKind, TS_RECT_FLAG_DIR, Tree, tree::NONE};

const MAGIC: &[u8; 8] = b"TSNAP001";
const VERSION: u32 = 1;
const HEADER_SIZE: usize = 64;
const CRC_OFFSET: usize = 56;
const MAX_ROOT_LEN: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SnapshotMetadata {
    pub volume_uuid: [u8; 16],
    pub event_id: u64,
    pub scanned_at: u64,
}

#[derive(Debug, Error)]
pub enum CacheError {
    #[error("incompatible or corrupt snapshot")]
    Incompatible,
    #[error("snapshot I/O: {0}")]
    Io(#[from] io::Error),
}

pub(crate) fn timestamp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs())
}

pub fn default_path(root: &Path) -> io::Result<PathBuf> {
    let base = if cfg!(target_os = "macos") {
        env::var_os("HOME").map(|home| PathBuf::from(home).join("Library/Caches"))
    } else if cfg!(windows) {
        env::var_os("LOCALAPPDATA").map(PathBuf::from)
    } else {
        env::var_os("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .or_else(|| env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))
    }
    .ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            "user cache directory is unavailable",
        )
    })?;
    let hash = root
        .as_os_str()
        .as_encoded_bytes()
        .iter()
        .fold(0xcbf29ce484222325u64, |hash, &byte| {
            (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3)
        });
    Ok(base
        .join("com.b1mango.tessera")
        .join(format!("{hash:016x}.tsnap")))
}

pub fn save(tree: &Tree, path: impl AsRef<Path>) -> Result<(), CacheError> {
    let path = path.as_ref();
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let root = tree
        .root_path()
        .to_str()
        .filter(|root| {
            tree.root_path().is_absolute() && !root.contains('\0') && root.len() <= MAX_ROOT_LEN
        })
        .ok_or(CacheError::Incompatible)?;
    if !cfg!(target_endian = "little") || tree.nodes.is_empty() || tree.incomplete {
        return Err(CacheError::Incompatible);
    }
    fs::create_dir_all(parent)?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    let mut header = [0; HEADER_SIZE];
    header[..8].copy_from_slice(MAGIC);
    header[8..12].copy_from_slice(&VERSION.to_le_bytes());
    header[12..16].copy_from_slice(&u32::from(tree.names_lossy).to_le_bytes());
    header[16..32].copy_from_slice(&tree.metadata.volume_uuid);
    header[32..40].copy_from_slice(&tree.metadata.event_id.to_le_bytes());
    header[40..48].copy_from_slice(&tree.metadata.scanned_at.to_le_bytes());
    header[48..52].copy_from_slice(&tree.node_count().to_le_bytes());
    header[52..56].copy_from_slice(&(tree.names.len() as u32).to_le_bytes());
    header[60..64].copy_from_slice(&(root.len() as u32).to_le_bytes());
    let nodes = bytemuck::cast_slice(&tree.nodes);
    let mut crc = crc32fast::Hasher::new();
    for block in [
        header.as_slice(),
        root.as_bytes(),
        nodes,
        tree.names.as_bytes(),
    ] {
        crc.update(block);
    }
    header[CRC_OFFSET..CRC_OFFSET + 4].copy_from_slice(&crc.finalize().to_le_bytes());
    file.write_all(&header)?;
    file.write_all(root.as_bytes())?;
    file.write_all(nodes)?;
    file.write_all(tree.names.as_bytes())?;
    file.as_file().sync_all()?;
    file.persist(path).map_err(|error| error.error)?;
    Ok(())
}

pub fn load(path: impl AsRef<Path>) -> Result<Tree, CacheError> {
    load_file(File::open(path)?)
}

/// Read without the unified buffer cache on macOS, for repeatable cold-load benchmarks.
#[doc(hidden)]
pub fn load_cold(path: impl AsRef<Path>) -> Result<Tree, CacheError> {
    let file = File::open(path)?;
    #[cfg(target_os = "macos")]
    crate::scan::disable_file_cache(&file)?;
    load_file(file)
}

fn load_file(mut file: File) -> Result<Tree, CacheError> {
    let mut header = [0; HEADER_SIZE];
    read(&mut file, &mut header)?;
    let mut parser = header.as_slice();
    if &take::<8>(&mut parser)? != MAGIC
        || u32::from_le_bytes(take(&mut parser)?) != VERSION
        || !cfg!(target_endian = "little")
    {
        return Err(CacheError::Incompatible);
    }
    let flags = u32::from_le_bytes(take(&mut parser)?);
    let volume_uuid = take(&mut parser)?;
    let event_id = u64::from_le_bytes(take(&mut parser)?);
    let scanned_at = u64::from_le_bytes(take(&mut parser)?);
    let count = u32::from_le_bytes(take(&mut parser)?) as usize;
    let names_len = u32::from_le_bytes(take(&mut parser)?) as usize;
    let expected_crc = u32::from_le_bytes(take(&mut parser)?);
    let root_len = u32::from_le_bytes(take(&mut parser)?) as usize;
    if flags > 1 || count == 0 || root_len == 0 || root_len > MAX_ROOT_LEN {
        return Err(CacheError::Incompatible);
    }
    let expected_len = HEADER_SIZE as u64
        + root_len as u64
        + count as u64 * size_of::<Node>() as u64
        + names_len as u64;
    if file.metadata()?.len() != expected_len {
        return Err(CacheError::Incompatible);
    }

    // Single allocation per payload, with no per-node decoding or payload copy.
    let mut tree = Tree::default();
    let mut root = vec![0; root_len];
    tree.nodes
        .try_reserve_exact(count)
        .map_err(io::Error::other)?;
    tree.nodes.resize(count, Node::zeroed());
    let mut names = Vec::new();
    names
        .try_reserve_exact(names_len)
        .map_err(io::Error::other)?;
    names.resize(names_len, 0);
    read(&mut file, &mut root)?;
    read(&mut file, bytemuck::cast_slice_mut(&mut tree.nodes))?;
    read(&mut file, &mut names)?;
    if file.stream_position()? != expected_len || file.metadata()?.len() != expected_len {
        return Err(CacheError::Incompatible);
    }
    header[CRC_OFFSET..CRC_OFFSET + 4].fill(0);
    let mut crc = crc32fast::Hasher::new();
    for block in [
        header.as_slice(),
        &root,
        bytemuck::cast_slice(&tree.nodes),
        &names,
    ] {
        crc.update(block);
    }
    if crc.finalize() != expected_crc {
        return Err(CacheError::Incompatible);
    }
    tree.names = String::from_utf8(names).map_err(|_| CacheError::Incompatible)?;
    tree.root = String::from_utf8(root)
        .map_err(|_| CacheError::Incompatible)?
        .into();
    tree.metadata = SnapshotMetadata {
        volume_uuid,
        event_id,
        scanned_at,
    };
    tree.names_lossy = flags != 0;
    if !tree.root.is_absolute()
        || tree.root.as_os_str().as_encoded_bytes().contains(&0)
        || !valid_tree(&tree)
    {
        return Err(CacheError::Incompatible);
    }
    if volume_uuid != [0; 16] && crate::scan::volume_uuid(&tree.root) != Some(volume_uuid) {
        return Err(CacheError::Incompatible);
    }
    Ok(tree)
}

fn take<const N: usize>(input: &mut &[u8]) -> Result<[u8; N], CacheError> {
    let (word, rest) = input.split_first_chunk().ok_or(CacheError::Incompatible)?;
    *input = rest;
    Ok(*word)
}

fn read(file: &mut File, bytes: &mut [u8]) -> Result<(), CacheError> {
    match file.read_exact(bytes) {
        Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => Err(CacheError::Incompatible),
        result => Ok(result?),
    }
}

fn valid_tree(tree: &Tree) -> bool {
    // Each node after root needs exactly one incoming sibling/child edge.
    let nodes = tree.nodes();
    let mut linked = vec![false; nodes.len()];
    if nodes[0].parent != NONE
        || nodes[0].next_sibling != NONE
        || nodes[0].kind() != NodeKind::Directory
    {
        return false;
    }
    for (id, node) in nodes.iter().enumerate() {
        if (id != 0 && node.parent as usize >= id)
            || node.kind > 3
            || node.category >= 10
            || node.reserved != 0
            || usize::from(node.rule) > crate::classify::rules().len()
            || (node.kind() == NodeKind::Directory)
                != (node.flags & u16::from(TS_RECT_FLAG_DIR) != 0)
            || (node.first_child != NONE && node.kind() != NodeKind::Directory)
        {
            return false;
        }
        let Some(name) = tree.node_name(node) else {
            return false;
        };
        if name.is_empty()
            || name.contains('\0')
            || (id != 0
                && (matches!(name, "." | "..")
                    || name.contains('/')
                    || cfg!(windows) && name.contains('\\')))
        {
            return false;
        }
        if node.first_child != NONE {
            let child = node.first_child as usize;
            if child >= nodes.len()
                || nodes[child].parent as usize != id
                || nodes[child].alloc_size > node.alloc_size
                || std::mem::replace(&mut linked[child], true)
            {
                return false;
            }
        }
        if node.next_sibling != NONE {
            let sibling = node.next_sibling as usize;
            if sibling >= nodes.len()
                || nodes[sibling].parent != node.parent
                || nodes[sibling].alloc_size > node.alloc_size
                || (nodes[sibling].alloc_size == node.alloc_size
                    && (tree.node_name(&nodes[sibling]), sibling) <= (Some(name), id))
                || std::mem::replace(&mut linked[sibling], true)
            {
                return false;
            }
        }
    }
    linked[1..].iter().all(|&value| value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_links_and_utf8_ranges_fail_even_with_valid_checksum() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("tree.tsnap");
        let mut tree = Tree::demo();
        tree.root = dir.path().canonicalize().unwrap();
        let valid = tree.clone();
        tree.nodes[1].next_sibling = 1;
        save(&tree, &file).unwrap();
        assert!(matches!(load(&file), Err(CacheError::Incompatible)));
        let mut tree = valid;
        tree.nodes[1].name_offset = u32::MAX;
        save(&tree, &file).unwrap();
        assert!(matches!(load(&file), Err(CacheError::Incompatible)));
        tree.incomplete = true;
        assert!(matches!(save(&tree, &file), Err(CacheError::Incompatible)));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn volume_identity_is_verified() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("tree.tsnap");
        let mut tree = crate::scan::scan(dir.path(), crate::scan::ScanOptions::default())
            .unwrap()
            .tree;
        assert_ne!(tree.metadata.volume_uuid, [0; 16]);
        save(&tree, &file).unwrap();
        assert_eq!(load(&file).unwrap().metadata(), tree.metadata());
        tree.metadata.volume_uuid[0] ^= 1;
        save(&tree, &file).unwrap();
        assert!(matches!(load(&file), Err(CacheError::Incompatible)));
    }

    #[test]
    fn snapshot_roundtrip_and_incompatible_files() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("tree.tsnap");
        let mut tree = Tree::demo();
        tree.root = dir.path().canonicalize().unwrap();
        tree.metadata.event_id = 41;
        tree.metadata.scanned_at = 32;
        save(&tree, &file).unwrap();
        let copy = load(&file).unwrap();
        assert_eq!(tree.nodes(), copy.nodes());
        assert_eq!(tree.names, copy.names);
        assert_eq!(tree.metadata(), copy.metadata());
        assert_eq!(tree.root_path(), copy.root_path());
        assert_eq!(
            crate::Layout::compute(&tree, 0, 800.0, 600.0)
                .unwrap()
                .rects(),
            crate::Layout::compute(&copy, 0, 800.0, 600.0)
                .unwrap()
                .rects()
        );
        let bytes = fs::read(&file).unwrap();
        for offset in [0, 8, 32, bytes.len() - 1] {
            let mut corrupt = bytes.clone();
            corrupt[offset] ^= 1;
            fs::write(&file, corrupt).unwrap();
            assert!(matches!(load(&file), Err(CacheError::Incompatible)));
        }
        fs::write(&file, &bytes[..bytes.len() - 7]).unwrap();
        assert!(matches!(load(&file), Err(CacheError::Incompatible)));
    }
}
