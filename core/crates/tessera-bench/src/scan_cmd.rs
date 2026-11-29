use std::{
    error::Error,
    ffi::OsString,
    path::{Path, PathBuf},
    process::Command,
    time::Instant,
};

use tessera_core::scan::{ScanOptions, ScanStats, default_threads, process_footprint_bytes, scan};

pub const USAGE: &str =
    "Usage: tessera-bench scan <path> [--private-size] [--threads N] [--runs N] [--compare-du]";
const MIB: f64 = (1 << 20) as f64;

pub struct Args {
    path: PathBuf,
    options: ScanOptions,
    runs: usize,
    compare_du: bool,
}

impl Args {
    pub fn parse(mut args: impl Iterator<Item = OsString>) -> Result<Self, String> {
        let path = args.next().ok_or("Missing scan path.")?.into();
        let mut config = Self {
            path,
            options: ScanOptions::default(),
            runs: 1,
            compare_du: false,
        };
        while let Some(arg) = args.next() {
            match arg.to_str() {
                Some("--private-size") => config.options.use_private_size = true,
                Some("--threads") => {
                    config.options.threads = Some(positive_number(&mut args, "--threads")?)
                }
                Some("--runs") => config.runs = positive_number(&mut args, "--runs")?,
                Some("--compare-du") => config.compare_du = true,
                _ => return Err(format!("Invalid scan argument {arg:?}.")),
            }
        }
        Ok(config)
    }

    pub fn run(self) -> Result<(), Box<dyn Error>> {
        println!(
            "Scan {:?}: {} workers, private size {}",
            self.path,
            self.options.threads.unwrap_or_else(default_threads),
            if self.options.use_private_size {
                "on"
            } else {
                "off"
            }
        );
        let mut runs = Vec::new();
        for index in 1..=self.runs {
            let result = scan(&self.path, self.options)?;
            let footprint = process_footprint_bytes();
            print_statistics(&result.stats, footprint, index);
            runs.push(result.stats);
        }
        runs.sort_unstable_by(|first, second| first.elapsed_ms.total_cmp(&second.elapsed_ms));
        let upper = self.runs / 2;
        let lower = (self.runs - 1) / 2;
        let median_ms = (runs[lower].elapsed_ms + runs[upper].elapsed_ms) / 2.0;
        let median_files = (runs[lower].files as f64 + runs[upper].files as f64) / 2.0;
        println!(
            "Median: {median_ms:.2} ms, {:.0} files/s ({} run(s))",
            median_files * 1_000.0 / median_ms,
            self.runs
        );
        if self.compare_du {
            compare_du(&self.path, &runs[upper], median_ms)?;
        }
        Ok(())
    }
}

fn positive_number(args: &mut impl Iterator<Item = OsString>, flag: &str) -> Result<usize, String> {
    args.next()
        .and_then(|arg| arg.to_str()?.parse::<usize>().ok())
        .filter(|&n| n > 0)
        .ok_or_else(|| format!("{flag} requires a positive integer."))
}

fn print_statistics(stats: &ScanStats, footprint: Option<u64>, index: usize) {
    println!(
        "Run {index}: {:.2} ms, {:.0} files/s",
        stats.elapsed_ms,
        stats.files as f64 * 1_000.0 / stats.elapsed_ms
    );
    println!(
        "  nodes={} dirs={} files={} symlinks={} dataless_files={} hardlink_deduped={} permission_denied_dirs={}",
        stats.nodes,
        stats.dirs,
        stats.files,
        stats.symlinks,
        stats.dataless_files,
        stats.hardlink_deduped,
        stats.permission_denied_dirs
    );
    println!(
        "  alloc={} B ({:.2} MiB) logical={} B ({:.2} MiB)",
        stats.alloc_bytes,
        stats.alloc_bytes as f64 / MIB,
        stats.logical_bytes,
        stats.logical_bytes as f64 / MIB
    );
    if let Some(bytes) = stats.private_bytes {
        println!(
            "  private={} B ({:.2} MiB) allocated-size fallbacks={}",
            bytes,
            bytes as f64 / MIB,
            stats.private_size_fallbacks
        );
    }
    println!(
        "  {:.2} B/node, phys_footprint={}",
        stats.bytes_per_node,
        footprint.map_or_else(
            || "unavailable".to_owned(),
            |bytes| format!("{:.2} MiB", bytes as f64 / MIB)
        )
    );
    println!(
        "  followed_firmlinks={} skipped_mounts={} skipped_dataless_dirs={} skipped_entries={}",
        stats.followed_firmlinks,
        stats.skipped_mounts,
        stats.skipped_dataless_dirs,
        stats.skipped_entries
    );
}

fn compare_du(path: &Path, stats: &ScanStats, median_ms: f64) -> Result<(), Box<dyn Error>> {
    let path = path.canonicalize()?;
    let start = Instant::now();
    let output = Command::new("du").arg("-sk").arg("--").arg(path).output()?;
    let elapsed = start.elapsed().as_secs_f64() * 1_000.0;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let bytes = stdout
        .split_whitespace()
        .next()
        .and_then(|blocks| blocks.parse::<u64>().ok())
        .and_then(|blocks| blocks.checked_mul(1024))
        .ok_or_else(|| {
            format!(
                "du -sk returned no usable total (status {}).",
                output.status
            )
        })?;
    let stderr_lines = String::from_utf8_lossy(&output.stderr).lines().count();
    println!(
        "du -sk: {elapsed:.2} ms, {bytes} B ({:.2} MiB), status {}, diagnostics={stderr_lines}",
        bytes as f64 / MIB,
        output.status
    );
    println!(
        "  scan - du: {:+.2} ms, {:+} allocated B (du rounded to KiB)",
        median_ms - elapsed,
        i128::from(stats.alloc_bytes) - i128::from(bytes)
    );
    if let Some(private) = stats.private_bytes {
        println!(
            "  private - du: {:+} B (APFS private estimates exclude shared blocks where supported)",
            i128::from(private) - i128::from(bytes)
        );
    }
    println!(
        "  Scope/accounting: {} unreadable dirs, {} skipped mounts, {} dataless files, {} deduplicated hardlinks. Both count hardlinks once. Mounts, firmlinks, inaccessible entries, and filesystem block accounting can affect totals.",
        stats.permission_denied_dirs,
        stats.skipped_mounts,
        stats.dataless_files,
        stats.hardlink_deduped
    );
    if !output.status.success() {
        println!(
            "  du reported a partial total. Its exit status and diagnostics indicate incomplete coverage."
        );
    }
    Ok(())
}
