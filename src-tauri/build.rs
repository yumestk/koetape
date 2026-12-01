use std::{env, path::PathBuf, process::Command};

fn xcrun_output(args: &[&str]) -> String {
    let output = Command::new("xcrun")
        .args(args)
        .output()
        .expect("run xcrun");
    assert!(
        output.status.success(),
        "xcrun failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout)
        .expect("xcrun output")
        .trim()
        .into()
}

fn main() {
    let arch = match env::var("TARGET").expect("Rust target").as_str() {
        "aarch64-apple-darwin" => "arm64",
        "x86_64-apple-darwin" => "x86_64",
        _ => panic!("KoeTape currently builds for macOS only"),
    };
    let sources = [
        "../Sources/Capture.swift",
        "../Sources/TrackWriter.swift",
        "../Sources/RecordingSession.swift",
        "RecorderBridge.swift",
        "RecordingLibrary.swift",
        "LibraryPlayback.swift",
    ];
    for source in sources {
        println!("cargo:rerun-if-changed={source}");
    }
    println!("cargo:rerun-if-env-changed=DEVELOPER_DIR");
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo output directory"));
    let sdk = xcrun_output(&["--sdk", "macosx", "--show-sdk-path"]);
    let swiftc = PathBuf::from(xcrun_output(&["--sdk", "macosx", "--find", "swiftc"]));
    let status = Command::new(&swiftc)
        .args(["-sdk", &sdk, "-target", &format!("{arch}-apple-macosx14.2")])
        .args([
            "-swift-version",
            "5",
            "-warnings-as-errors",
            "-O",
            "-whole-module-optimization",
        ])
        .args([
            "-parse-as-library",
            "-emit-library",
            "-static",
            "-module-name",
            "InterviewRecorder",
            "-o",
        ])
        .arg(out.join("libinterview_recorder.a"))
        .arg("-module-cache-path")
        .arg(out.join("SwiftModuleCache"))
        .args(sources)
        .status()
        .expect("run swiftc");
    assert!(status.success(), "Swift recorder build failed");

    let swift_libs = swiftc.parent().unwrap().join("../lib/swift/macosx");
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-search=native={}", swift_libs.display());
    println!("cargo:rustc-link-search=native={sdk}/usr/lib/swift");
    println!("cargo:rustc-link-lib=static=interview_recorder");
    println!("cargo:rustc-link-lib=dylib=swiftCore");
    for framework in [
        "AppKit",
        "AVFoundation",
        "AudioToolbox",
        "CoreAudio",
        "Accelerate",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
    tauri_build::build();
}
