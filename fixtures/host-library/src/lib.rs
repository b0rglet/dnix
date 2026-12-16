//! A library whose build script links zlib through rust.hostLibraries.

include!(concat!(env!("OUT_DIR"), "/checksum.rs"));

/// The Adler-32 of a fixed string, computed by zlib in the build script.
#[no_mangle]
pub extern "C" fn dnix_host_library_checksum() -> u32 {
    CHECKSUM
}
