use std::{env, error::Error, process::ExitCode, time::Instant};

use tessera_core::{Layout, Tree};

mod scan_cmd;
mod verify_m2;

const USAGE: &str =
    "Usage: tessera-bench [--smoke | scan <dir> | verify-m2 <dir> | --version | -h | --help]";

fn main() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let command = args.next();
    let result = if command.as_deref().is_some_and(|command| command == "scan") {
        match scan_cmd::Args::parse(args) {
            Ok(config) => config.run(),
            Err(error) => {
                eprintln!("{error}\n{}", scan_cmd::USAGE);
                return ExitCode::from(2);
            }
        }
    } else {
        match (command.as_deref(), args.next()) {
            (None, None) => {
                println!("{USAGE}");
                Ok(())
            }
            (Some(arg), None) if arg == "--help" || arg == "-h" => {
                println!("{USAGE}\n\n--smoke    Compute and validate demo treemaps.");
                Ok(())
            }
            (Some(arg), Some(dir)) if arg == "verify-m2" && args.next().is_none() => {
                verify_m2::run(std::path::Path::new(&dir))
            }
            (Some(arg), None) if arg == "--version" => {
                println!("tessera-bench {}", env!("CARGO_PKG_VERSION"));
                Ok(())
            }
            (Some(arg), None) if arg == "--smoke" => smoke(),
            _ => {
                eprintln!("Invalid arguments.\n{USAGE}");
                return ExitCode::from(2);
            }
        }
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn smoke() -> Result<(), Box<dyn Error>> {
    const ITERATIONS: usize = 1_000;
    const CANVASES: [(f32, f32); 3] = [(1280.0, 720.0), (640.0, 900.0), (1920.0, 1080.0)];
    let tree = Tree::demo();
    let start = Instant::now();
    let mut rect_count = 0;
    for index in 0..ITERATIONS {
        let (width, height) = CANVASES[index % CANVASES.len()];
        let layout = Layout::compute(&tree, 0, width, height)?;
        if layout.rects().len() != tree.node_count() as usize {
            return Err(format!("layout {index} did not cover all demo nodes").into());
        }
        for rect in layout.rects() {
            let inside = rect.x >= 0.0
                && rect.y >= 0.0
                && rect.w > 0.0
                && rect.h > 0.0
                && f64::from(rect.x) + f64::from(rect.w) <= f64::from(width)
                && f64::from(rect.y) + f64::from(rect.h) <= f64::from(height);
            if !inside {
                return Err(
                    format!("node {} is out of bounds in layout {index}", rect.node).into(),
                );
            }
        }
        rect_count += layout.rects().len();
    }
    println!(
        "Smoke OK: {ITERATIONS} layouts, {rect_count} rectangles ({} per layout), {:.2} ms",
        tree.node_count(),
        start.elapsed().as_secs_f64() * 1000.0,
    );
    Ok(())
}
