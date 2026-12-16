// Calls zlib while building, so the build script links a C library that
// only the build machine runs: the case rust.hostLibraries exists for. The
// result is the same on every machine, so the library is too.
fn main() {
    let input = b"dnix host library fixture";
    let checksum = unsafe {
        libz_sys::adler32(1, input.as_ptr(), input.len() as libz_sys::uInt)
    } as u32;
    let out = std::env::var("OUT_DIR").unwrap();
    std::fs::write(
        format!("{out}/checksum.rs"),
        format!("const CHECKSUM: u32 = {checksum};\n"),
    )
    .unwrap();
    println!("cargo:rerun-if-changed=build.rs");
}
