//! Link script for the Oboe backend.
//!
//! oboe-sys 0.6.1 compiles the bundled Oboe C++ sources into `liboboe-ext.a`
//! but (upstream disabled the block in its build.rs) never links the C++
//! runtime itself; rustc drives the link with plain `clang`, not `clang++`,
//! so without this script the final cdylib ships with unresolved `__cxa_*` /
//! typeinfo symbols and `dlopen` fails on device with "cannot locate symbol
//! __cxa_pure_virtual". scripts/build-android.ps1 packages the matching
//! libc++_shared.so into the APK's jniLibs.

use std::env;

fn main() {
    let target = env::var("TARGET").unwrap_or_default();
    if !target.contains("android") {
        return;
    }

    println!("cargo:rerun-if-changed=build.rs");
    // Dynamic kind: rustc forwards `-lc++_shared` to the NDK clang driver,
    // which resolves it from its own sysroot search path. Do NOT link
    // c++_static with a hand-added -L into the NDK sysroot: that directory
    // also holds libc.a, which would then shadow dynamic -lc and collide
    // with std's rust_eh_personality.
    println!("cargo:rustc-link-lib=dylib=c++_shared");
}
