# CMake lite-only runtime PoC

This document describes an experimental CMake proof of concept for building and
installing only the C++ lite runtime target, `protobuf::libprotobuf-lite`.

## Motivation

Some downstream projects generate C++ sources with `option optimize_for =
LITE_RUNTIME` and use `protoc` only as a host build tool. Their target runtime
only needs `protobuf::libprotobuf-lite`, but the current CMake build groups
`libprotobuf-lite` and `libprotobuf` under `protobuf_BUILD_PROTOBUF_BINARIES`.
That makes package-manager builds compile and install the full runtime even when
the target consumer only links lite.

The goal of this PoC is to separate the runtime library switches while keeping
the upstream defaults unchanged.

## Added options

The PoC adds these CMake options:

```cmake
option(protobuf_BUILD_LIBPROTOBUF "Build libprotobuf" ON)
option(protobuf_BUILD_LIBPROTOBUF_LITE "Build libprotobuf-lite" ON)
```

Defaults remain compatible with the current upstream behavior. A normal CMake
configure still builds both runtime libraries unless the caller opts out.

The PoC validates unsupported combinations early. In particular:

- `protobuf_BUILD_PROTOC_BINARIES=ON` requires `protobuf_BUILD_LIBPROTOBUF=ON`.
- `protobuf_BUILD_LIBPROTOC=ON` requires `protobuf_BUILD_LIBPROTOBUF=ON`.
- `protobuf_BUILD_LIBPROTOC=ON` currently requires `protobuf_BUILD_LIBUPB=ON`
  because the current CMake `libprotoc` target links `libupb`.
- `protobuf_BUILD_TESTS=ON` and `protobuf_BUILD_CONFORMANCE=ON` require both
  full and lite runtimes in this PoC.

## Running the automation

Run the PowerShell automation from any directory inside the repository:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\devtools\cmake-lite-only-poc.ps1
```

The script detects the repository root with Git and writes generated files to
`build-lite-poc/` by default.

Supported environment variables:

- `CONFIG`, default `Release`.
- `BUILD_TYPE`, default matching `CONFIG`.
- `CMAKE_GENERATOR`, optional CMake generator.
- `JOBS`, optional parallel build job count.
- `PROTOBUF_LITE_POC_DIR`, optional output directory for generated build,
  install, consumer, and report files.

If `CMAKE_GENERATOR=Ninja` is requested but Ninja is unavailable, the script
prints a warning in the report and falls back to the CMake default generator.
For Visual Studio and other multi-config generators, it uses:

```powershell
cmake --build <build-dir> --config $env:CONFIG
cmake --install <build-dir> --config $env:CONFIG
```

On MSVC, the generated consumer test uses the static runtime library to match
the default static Protobuf build.

## Manual commands

Default build:

```powershell
cmake -S . -B build-lite-poc/default-build `
  -DCMAKE_BUILD_TYPE=Release `
  -Dprotobuf_BUILD_TESTS=OFF

cmake --build build-lite-poc/default-build --config Release --parallel
cmake --install build-lite-poc/default-build --prefix build-lite-poc/default-install --config Release
```

Lite-only build:

```powershell
cmake -S . -B build-lite-poc/lite-only-build `
  -DCMAKE_BUILD_TYPE=Release `
  -Dprotobuf_BUILD_TESTS=OFF `
  -Dprotobuf_BUILD_CONFORMANCE=OFF `
  -Dprotobuf_BUILD_EXAMPLES=OFF `
  -Dprotobuf_BUILD_PROTOC_BINARIES=OFF `
  -Dprotobuf_BUILD_LIBPROTOC=OFF `
  -Dprotobuf_BUILD_LIBUPB=OFF `
  -Dprotobuf_BUILD_LIBPROTOBUF=OFF `
  -Dprotobuf_BUILD_LIBPROTOBUF_LITE=ON

cmake --build build-lite-poc/lite-only-build --config Release --parallel
cmake --install build-lite-poc/lite-only-build --prefix build-lite-poc/lite-only-install --config Release
```

## Success criteria

The lite-only install should contain:

- headers installed by the existing Protobuf CMake install logic;
- the `libprotobuf-lite` library;
- CMake package files that export `protobuf::libprotobuf-lite`;
- `protobuf-lite.pc`, when pkg-config generation is available.

The lite-only install should not contain:

- `libprotobuf`;
- `protobuf::libprotobuf`;
- `libprotoc`;
- `protobuf::libprotoc`;
- `protoc`;
- `libupb`;
- `protobuf.pc`.

The primary consumer contract is CONFIG mode:

```cmake
find_package(protobuf CONFIG REQUIRED)
target_link_libraries(app PRIVATE protobuf::libprotobuf-lite)
```

MODULE-compatible variables are best-effort only. Consumers that require the
legacy `${Protobuf_LIBRARIES}` full runtime variable are outside the lite-only
scope for this PoC.

## Reports and telemetry

The automation writes:

- `build-lite-poc/report/report.md`
- `build-lite-poc/report/telemetry.json`
- `build-lite-poc/report/default-file-list.txt`
- `build-lite-poc/report/lite-only-file-list.txt`
- `build-lite-poc/report/default-size.txt`
- `build-lite-poc/report/lite-only-size.txt`
- per-step logs under `build-lite-poc/report/logs/`

The script continues after failures, records the failing command logs, and exits
with a non-zero status if any required step fails.

## Limitations

- This PoC does not minimize installed headers. Header installation intentionally
  follows the existing CMake install behavior.
- This PoC does not change Bazel files.
- This PoC does not change C++ runtime sources.
- pkg-config is validated, but CONFIG-mode CMake consumption is the primary
  acceptance criterion.
- The current CMake `libprotoc` target links `libupb`, so this PoC rejects
  `protobuf_BUILD_LIBPROTOC=ON` with `protobuf_BUILD_LIBUPB=OFF`.

## Package manager relevance

Package managers such as vcpkg can use separate runtime options to avoid
building and installing the full C++ runtime for target packages that only link
`protobuf::libprotobuf-lite`. A host `protoc` can still be supplied separately
by the package manager or build environment.
