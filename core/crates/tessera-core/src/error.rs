use thiserror::Error;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum LayoutError {
    #[error("layout root {0} is out of range")]
    InvalidRoot(u32),
    #[error("layout width and height must be finite and positive")]
    InvalidCanvas,
    #[error("minimum rectangle side must be finite and nonnegative")]
    InvalidMinSize,
}
