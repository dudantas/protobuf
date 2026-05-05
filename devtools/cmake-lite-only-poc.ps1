param(
  [string]$CONFIG = $env:CONFIG,
  [string]$BUILD_TYPE = $env:BUILD_TYPE,
  [string]$CMAKE_GENERATOR = $env:CMAKE_GENERATOR,
  [string]$JOBS = $env:JOBS,
  [string]$PROTOBUF_LITE_POC_DIR = $env:PROTOBUF_LITE_POC_DIR
)

$ErrorActionPreference = "Continue"

if ([string]::IsNullOrWhiteSpace($CONFIG)) {
  $CONFIG = "Release"
}
if ([string]::IsNullOrWhiteSpace($BUILD_TYPE)) {
  $BUILD_TYPE = $CONFIG
}

function Convert-ToFullPath {
  param([Parameter(Mandatory = $true)][string]$Path)
  if ([System.IO.Path]::IsPathRooted($Path)) {
    return [System.IO.Path]::GetFullPath($Path)
  }
  return [System.IO.Path]::GetFullPath((Join-Path (Get-Location) $Path))
}

function Reset-Directory {
  param([Parameter(Mandatory = $true)][string]$Path)
  if (Test-Path -LiteralPath $Path) {
    Remove-Item -LiteralPath $Path -Recurse -Force
  }
  New-Item -ItemType Directory -Path $Path -Force | Out-Null
}

function New-SkippedStep {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$Reason
  )
  $script:Problems.Add("${Name} skipped: ${Reason}") | Out-Null
  return [ordered]@{
    name = $Name
    seconds = 0
    exit_code = $null
    success = $false
    skipped = $true
    log = ""
  }
}

function Invoke-PocStep {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$Command,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][string]$LogPath
  )

  Write-Host "==> $Name"
  $logDir = Split-Path -Parent $LogPath
  New-Item -ItemType Directory -Path $logDir -Force | Out-Null

  $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
  $exitCode = 0
  try {
    & $Command @Arguments *> $LogPath
    $exitCode = $LASTEXITCODE
    if ($null -eq $exitCode) {
      $exitCode = 0
    }
  } catch {
    $_ | Out-File -FilePath $LogPath -Append -Encoding utf8
    $exitCode = 1
  }
  $stopwatch.Stop()

  $success = ($exitCode -eq 0)
  if (-not $success) {
    $script:Problems.Add("${Name} failed with exit code ${exitCode}; see ${LogPath}") | Out-Null
  }

  return [ordered]@{
    name = $Name
    seconds = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 3)
    exit_code = $exitCode
    success = $success
    skipped = $false
    log = $LogPath
  }
}

function Get-RelativeFileList {
  param([Parameter(Mandatory = $true)][string]$BasePath)
  if (-not (Test-Path -LiteralPath $BasePath)) {
    return @()
  }
  $baseFull = [System.IO.Path]::GetFullPath($BasePath).TrimEnd('\', '/')
  $prefix = $baseFull + [System.IO.Path]::DirectorySeparatorChar
  $comparison = [System.StringComparison]::OrdinalIgnoreCase
  $files = Get-ChildItem -LiteralPath $BasePath -Recurse -File -Force | Sort-Object FullName
  $relative = foreach ($file in $files) {
    $full = [System.IO.Path]::GetFullPath($file.FullName)
    if ($full.StartsWith($prefix, $comparison)) {
      $full.Substring($prefix.Length).Replace('\', '/')
    } else {
      $full.Replace('\', '/')
    }
  }
  return @($relative)
}

function Write-FileList {
  param(
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [Parameter(Mandatory = $true)][string]$OutputPath
  )
  $files = Get-RelativeFileList -BasePath $InstallDir
  $files | Set-Content -Path $OutputPath -Encoding utf8
  return @($files)
}

function Get-InstallSizeKb {
  param([Parameter(Mandatory = $true)][string]$InstallDir)
  if (-not (Test-Path -LiteralPath $InstallDir)) {
    return 0
  }
  $measure = Get-ChildItem -LiteralPath $InstallDir -Recurse -File -Force |
    Measure-Object -Property Length -Sum
  if ($null -eq $measure.Sum) {
    return 0
  }
  return [int][Math]::Ceiling($measure.Sum / 1KB)
}

function Test-LibraryArtifact {
  param(
    [string[]]$Files = @(),
    [Parameter(Mandatory = $true)][string]$BaseName
  )
  if ($null -eq $Files) {
    $Files = @()
  }
  foreach ($file in $Files) {
    $name = [System.IO.Path]::GetFileName($file)
    switch ($BaseName) {
      "protobuf" {
        if ($name -match '^(lib)?protobufd?\.(a|lib|dll|dylib)$' -or $name -match '^(lib)?protobufd?\.so(\..*)?$') {
          return $true
        }
      }
      "protobuf-lite" {
        if ($name -match '^(lib)?protobuf-lited?\.(a|lib|dll|dylib)$' -or $name -match '^(lib)?protobuf-lited?\.so(\..*)?$') {
          return $true
        }
      }
      "protoc" {
        if ($name -match '^(lib)?protocd?\.(a|lib|dll|dylib)$' -or $name -match '^(lib)?protocd?\.so(\..*)?$') {
          return $true
        }
      }
      "upb" {
        if ($name -match '^(lib)?upbd?\.(a|lib|dll|dylib)$' -or $name -match '^(lib)?upbd?\.so(\..*)?$') {
          return $true
        }
      }
    }
  }
  return $false
}

function Test-ToolArtifact {
  param(
    [string[]]$Files = @(),
    [Parameter(Mandatory = $true)][string]$ToolName
  )
  if ($null -eq $Files) {
    $Files = @()
  }
  foreach ($file in $Files) {
    $name = [System.IO.Path]::GetFileName($file)
    if ($name -eq $ToolName -or $name -eq "${ToolName}.exe") {
      return $true
    }
  }
  return $false
}

function Test-PkgConfigArtifact {
  param(
    [string[]]$Files = @(),
    [Parameter(Mandatory = $true)][string]$FileName
  )
  if ($null -eq $Files) {
    $Files = @()
  }
  foreach ($file in $Files) {
    if ($file -eq "lib/pkgconfig/${FileName}" -or $file -eq "pkgconfig/${FileName}" -or $file.EndsWith("/pkgconfig/${FileName}")) {
      return $true
    }
  }
  return $false
}

function Get-Highlights {
  param([string[]]$Files = @())
  if ($null -eq $Files) {
    $Files = @()
  }
  $highlights = $Files | Where-Object {
    ($_ -match '(^|/)(bin|lib|pkgconfig|cmake/protobuf)/') -and
    ($_ -match 'protobuf|protoc|upb|utf8')
  }
  return @($highlights)
}

function Format-StepSeconds {
  param([Parameter(Mandatory = $true)]$Step)
  if ($Step.success) {
    return ("{0:N3}s" -f [double]$Step.seconds)
  }
  if ($Step.skipped) {
    return "skipped"
  }
  return "failed"
}

function Format-Bool {
  param([bool]$Value)
  if ($Value) { return "yes" }
  return "no"
}

function Get-CacheValue {
  param(
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [Parameter(Mandatory = $true)][string]$Key
  )
  $cache = Join-Path $BuildDir "CMakeCache.txt"
  if (-not (Test-Path -LiteralPath $cache)) {
    return ""
  }
  $pattern = "^" + [Regex]::Escape($Key) + "(:[^=]*)?=(.*)$"
  foreach ($line in Get-Content -LiteralPath $cache) {
    if ($line -match $pattern) {
      return $Matches[2]
    }
  }
  return ""
}

function Invoke-Variant {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [Parameter(Mandatory = $true)][string[]]$ConfigureDefines
  )

  Reset-Directory -Path $BuildDir
  Reset-Directory -Path $InstallDir

  $configureArgs = @("-S", $Root, "-B", $BuildDir) + $GeneratorArgs + @("-DCMAKE_BUILD_TYPE=${BUILD_TYPE}") + $ConfigureDefines
  $configure = Invoke-PocStep -Name "${Name}: configure" -Command "cmake" -Arguments $configureArgs -LogPath (Join-Path $LogDir "${Name}-configure.log")

  if ($configure.success) {
    $buildArgs = @("--build", $BuildDir, "--config", $CONFIG, "--parallel")
    if (-not [string]::IsNullOrWhiteSpace($JOBS)) {
      $buildArgs += $JOBS
    }
    $build = Invoke-PocStep -Name "${Name}: build" -Command "cmake" -Arguments $buildArgs -LogPath (Join-Path $LogDir "${Name}-build.log")
  } else {
    $build = New-SkippedStep -Name "${Name}: build" -Reason "configure failed"
  }

  if ($build.success) {
    $installArgs = @("--install", $BuildDir, "--prefix", $InstallDir, "--config", $CONFIG)
    $install = Invoke-PocStep -Name "${Name}: install" -Command "cmake" -Arguments $installArgs -LogPath (Join-Path $LogDir "${Name}-install.log")
  } else {
    $install = New-SkippedStep -Name "${Name}: install" -Reason "build failed"
  }

  $fileListPath = Join-Path $ReportDir "${Name}-file-list.txt"
  $files = @(Write-FileList -InstallDir $InstallDir -OutputPath $fileListPath)
  $sizeKb = Get-InstallSizeKb -InstallDir $InstallDir
  $sizePath = Join-Path $ReportDir "${Name}-size.txt"
  "${sizeKb}" | Set-Content -Path $sizePath -Encoding utf8

  $success = $configure.success -and $build.success -and $install.success
  return [ordered]@{
    name = $Name
    build_dir = $BuildDir
    install_dir = $InstallDir
    configure = $configure
    build = $build
    install = $install
    install_size_kb = $sizeKb
    file_count = $files.Count
    file_list = $fileListPath
    size_file = $sizePath
    has_libprotobuf = (Test-LibraryArtifact -Files $files -BaseName "protobuf")
    has_libprotobuf_lite = (Test-LibraryArtifact -Files $files -BaseName "protobuf-lite")
    has_libprotoc = (Test-LibraryArtifact -Files $files -BaseName "protoc")
    has_protoc = (Test-ToolArtifact -Files $files -ToolName "protoc")
    has_libupb = (Test-LibraryArtifact -Files $files -BaseName "upb")
    has_protobuf_pc = (Test-PkgConfigArtifact -Files $files -FileName "protobuf.pc")
    has_protobuf_lite_pc = (Test-PkgConfigArtifact -Files $files -FileName "protobuf-lite.pc")
    success = $success
    highlights = (Get-Highlights -Files $files)
  }
}

function Write-ConsumerSource {
  param([Parameter(Mandatory = $true)][string]$ConsumerDir)
  Reset-Directory -Path $ConsumerDir
  @'
cmake_minimum_required(VERSION 3.16)
if(POLICY CMP0091)
  cmake_policy(SET CMP0091 NEW)
endif()
project(protobuf_lite_consumer CXX)

find_package(protobuf CONFIG REQUIRED)

add_executable(protobuf_lite_consumer main.cc)
target_link_libraries(protobuf_lite_consumer PRIVATE protobuf::libprotobuf-lite)
target_compile_features(protobuf_lite_consumer PRIVATE cxx_std_17)
if(MSVC)
  set_property(TARGET protobuf_lite_consumer PROPERTY
    MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()
'@ | Set-Content -Path (Join-Path $ConsumerDir "CMakeLists.txt") -Encoding utf8
  @'
#include <google/protobuf/message_lite.h>
#include <google/protobuf/stubs/common.h>

int main() {
  google::protobuf::ShutdownProtobufLibrary();
  return 0;
}
'@ | Set-Content -Path (Join-Path $ConsumerDir "main.cc") -Encoding utf8
}

function Write-TargetCheckSource {
  param([Parameter(Mandatory = $true)][string]$CheckDir)
  Reset-Directory -Path $CheckDir
  @'
cmake_minimum_required(VERSION 3.16)
project(protobuf_lite_target_check CXX)

find_package(protobuf CONFIG REQUIRED)

if(NOT TARGET protobuf::libprotobuf-lite)
  message(FATAL_ERROR "protobuf::libprotobuf-lite was not exported")
endif()

if(TARGET protobuf::libprotobuf)
  message(FATAL_ERROR "protobuf::libprotobuf should not be exported in lite-only mode")
endif()
'@ | Set-Content -Path (Join-Path $CheckDir "CMakeLists.txt") -Encoding utf8
}

function Invoke-ConsumerTests {
  param(
    [Parameter(Mandatory = $true)]$LiteVariant,
    [Parameter(Mandatory = $true)][string]$ConsumerRoot
  )

  $notes = New-Object System.Collections.Generic.List[string]
  if (-not $LiteVariant.install.success) {
    $script:Problems.Add("consumer tests skipped: lite-only install failed") | Out-Null
    return [ordered]@{
      configure = (New-SkippedStep -Name "consumer: configure" -Reason "lite-only install failed")
      build = (New-SkippedStep -Name "consumer: build" -Reason "consumer configure skipped")
      target_check = (New-SkippedStep -Name "consumer: target check" -Reason "lite-only install failed")
      success = $false
      target_lite_found = $false
      target_full_absent = $false
      notes = @("lite-only install failed")
    }
  }

  $consumerSource = Join-Path $ConsumerRoot "source"
  $consumerBuild = Join-Path $ConsumerRoot "build"
  $targetCheckSource = Join-Path $ConsumerRoot "target-check"
  $targetCheckBuild = Join-Path $ConsumerRoot "target-check-build"
  Write-ConsumerSource -ConsumerDir $consumerSource
  Reset-Directory -Path $consumerBuild
  Write-TargetCheckSource -CheckDir $targetCheckSource
  Reset-Directory -Path $targetCheckBuild

  $commonArgs = $GeneratorArgs + @("-DCMAKE_BUILD_TYPE=${BUILD_TYPE}", "-DCMAKE_PREFIX_PATH=$($LiteVariant.install_dir)")

  $consumerConfigureArgs = @("-S", $consumerSource, "-B", $consumerBuild) + $commonArgs
  $consumerConfigure = Invoke-PocStep -Name "consumer: configure" -Command "cmake" -Arguments $consumerConfigureArgs -LogPath (Join-Path $LogDir "consumer-configure.log")

  if ($consumerConfigure.success) {
    $consumerBuildArgs = @("--build", $consumerBuild, "--config", $CONFIG, "--parallel")
    if (-not [string]::IsNullOrWhiteSpace($JOBS)) {
      $consumerBuildArgs += $JOBS
    }
    $consumerBuildStep = Invoke-PocStep -Name "consumer: build" -Command "cmake" -Arguments $consumerBuildArgs -LogPath (Join-Path $LogDir "consumer-build.log")
  } else {
    $consumerBuildStep = New-SkippedStep -Name "consumer: build" -Reason "consumer configure failed"
  }

  $targetCheckArgs = @("-S", $targetCheckSource, "-B", $targetCheckBuild) + $commonArgs
  $targetCheck = Invoke-PocStep -Name "consumer: target check" -Command "cmake" -Arguments $targetCheckArgs -LogPath (Join-Path $LogDir "consumer-target-check.log")

  if ($targetCheck.success) {
    $notes.Add("protobuf::libprotobuf-lite found; protobuf::libprotobuf absent") | Out-Null
  }

  $success = $consumerConfigure.success -and $consumerBuildStep.success -and $targetCheck.success
  return [ordered]@{
    configure = $consumerConfigure
    build = $consumerBuildStep
    target_check = $targetCheck
    success = $success
    target_lite_found = $targetCheck.success
    target_full_absent = $targetCheck.success
    notes = @($notes)
  }
}

function Add-HighlightLines {
  param(
    [Parameter(Mandatory = $true)]$Lines,
    [Parameter(Mandatory = $true)][string]$Title,
    [Parameter(Mandatory = $true)]$Variant
  )
  $Lines.Add("## ${Title}") | Out-Null
  if ($Variant.highlights.Count -eq 0) {
    $Lines.Add("") | Out-Null
    $Lines.Add("No protobuf-related install highlights were found.") | Out-Null
    $Lines.Add("") | Out-Null
    return
  }
  $Lines.Add("") | Out-Null
  foreach ($item in $Variant.highlights) {
    $Lines.Add(('- `{0}`' -f $item)) | Out-Null
  }
  $Lines.Add("") | Out-Null
}

function Write-Report {
  param(
    [Parameter(Mandatory = $true)]$DefaultVariant,
    [Parameter(Mandatory = $true)]$LiteVariant,
    [Parameter(Mandatory = $true)]$Consumer,
    [Parameter(Mandatory = $true)][string]$ReportPath,
    [Parameter(Mandatory = $true)][string]$TelemetryPath
  )

  $overallSuccess = $DefaultVariant.success -and $LiteVariant.success -and $Consumer.success
  $compiler = Get-CacheValue -BuildDir $DefaultVariant.build_dir -Key "CMAKE_CXX_COMPILER"
  if ([string]::IsNullOrWhiteSpace($compiler)) {
    $compiler = "unknown"
  }

  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add("# Protobuf CMake lite-only PoC report") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add("## Summary") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add(('- git commit: `{0}`' -f $GitCommit)) | Out-Null
  $lines.Add("- platform: ${Platform}") | Out-Null
  $lines.Add(('- compiler: `{0}`' -f $compiler)) | Out-Null
  $lines.Add("- CMake version: ${CMakeVersion}") | Out-Null
  $lines.Add("- generator: ${GeneratorUsed}") | Out-Null
  $lines.Add("- build type: ${BUILD_TYPE}") | Out-Null
  $lines.Add("- config: ${CONFIG}") | Out-Null
  $lines.Add("- status: $(if ($overallSuccess) { "PASS" } else { "FAIL" })") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add("## Build matrix") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add("| Variant | Configure | Build | Install | Size KB | libprotobuf | libprotobuf-lite | libprotoc | protoc | libupb | protobuf.pc | protobuf-lite.pc | Result |") | Out-Null
  $lines.Add("| ------- | --------: | ----: | ------: | ------: | ----------: | ---------------: | --------: | -----: | -----: | ----------: | ---------------: | ------ |") | Out-Null
  foreach ($variant in @($DefaultVariant, $LiteVariant)) {
    $lines.Add("| $($variant.name) | $(Format-StepSeconds $variant.configure) | $(Format-StepSeconds $variant.build) | $(Format-StepSeconds $variant.install) | $($variant.install_size_kb) | $(Format-Bool $variant.has_libprotobuf) | $(Format-Bool $variant.has_libprotobuf_lite) | $(Format-Bool $variant.has_libprotoc) | $(Format-Bool $variant.has_protoc) | $(Format-Bool $variant.has_libupb) | $(Format-Bool $variant.has_protobuf_pc) | $(Format-Bool $variant.has_protobuf_lite_pc) | $(if ($variant.success) { "PASS" } else { "FAIL" }) |") | Out-Null
  }
  $lines.Add("") | Out-Null

  Add-HighlightLines -Lines $lines -Title "Default file highlights" -Variant $DefaultVariant
  Add-HighlightLines -Lines $lines -Title "Lite-only file highlights" -Variant $LiteVariant

  $lines.Add("## Consumer test") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add("- config result: $(if ($Consumer.configure.success) { "PASS" } else { "FAIL" })") | Out-Null
  $lines.Add("- build result: $(if ($Consumer.build.success) { "PASS" } else { "FAIL" })") | Out-Null
  $lines.Add(('- target `protobuf::libprotobuf-lite` found: {0}' -f (Format-Bool $Consumer.target_lite_found))) | Out-Null
  $lines.Add(('- target `protobuf::libprotobuf` absent: {0}' -f (Format-Bool $Consumer.target_full_absent))) | Out-Null
  foreach ($note in $Consumer.notes) {
    $lines.Add("- note: ${note}") | Out-Null
  }
  $lines.Add("") | Out-Null

  $lines.Add("## Problems found") | Out-Null
  $lines.Add("") | Out-Null
  if ($Problems.Count -eq 0) {
    $lines.Add("- None.") | Out-Null
  } else {
    foreach ($problem in $Problems) {
      $lines.Add("- ${problem}") | Out-Null
    }
  }
  $lines.Add("") | Out-Null

  $lines.Add("## Warnings") | Out-Null
  $lines.Add("") | Out-Null
  if ($Warnings.Count -eq 0) {
    $lines.Add("- None.") | Out-Null
  } else {
    foreach ($warning in $Warnings) {
      $lines.Add("- ${warning}") | Out-Null
    }
  }
  $lines.Add("") | Out-Null

  $lines.Add("## Upstreamability assessment") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add("- default behavior preserved: $(if ($DefaultVariant.success -and $DefaultVariant.has_libprotobuf -and $DefaultVariant.has_libprotobuf_lite) { "yes" } else { "needs review" })") | Out-Null
  $lines.Add("- install/export correct for lite-only CONFIG mode: $(if ($LiteVariant.success -and $Consumer.success) { "yes" } else { "needs work" })") | Out-Null
  $lines.Add("- pkg-config correct: $(if ($LiteVariant.has_protobuf_lite_pc -and -not $LiteVariant.has_protobuf_pc) { "yes" } else { "needs review" })") | Out-Null
  $lines.Add("- consumer CONFIG works: $(if ($Consumer.success) { "yes" } else { "no" })") | Out-Null
  $lines.Add('- current CMake libprotoc target links libupb, so this PoC rejects `protobuf_BUILD_LIBPROTOC=ON` with `protobuf_BUILD_LIBUPB=OFF`.') | Out-Null
  $lines.Add('- MODULE-compatible variables are best-effort; consumers requiring `${Protobuf_LIBRARIES}` full runtime are out of scope for lite-only.') | Out-Null
  $lines.Add("") | Out-Null

  $lines.Add("## Next steps") | Out-Null
  $lines.Add("") | Out-Null
  $lines.Add("- Review the diff and generated report before preparing any upstream issue or PR.") | Out-Null
  $lines.Add("- Run the same PoC on Linux/Ninja for faster iteration and on Windows/MSVC for package export coverage.") | Out-Null
  $lines.Add('- Suggested commit command, if the review accepts the result: `git add CMakeLists.txt cmake devtools docs && git commit -m "cmake: add experimental lite-only runtime build"`') | Out-Null
  $lines.Add("") | Out-Null

  $lines | Set-Content -Path $ReportPath -Encoding utf8

  $telemetry = [ordered]@{
    git_commit = $GitCommit
    platform = $Platform
    cmake_version = $CMakeVersion
    generator = $GeneratorUsed
    build_type = $BUILD_TYPE
    config = $CONFIG
    variants = [ordered]@{
      default = [ordered]@{
        configure_seconds = $DefaultVariant.configure.seconds
        build_seconds = $DefaultVariant.build.seconds
        install_seconds = $DefaultVariant.install.seconds
        install_size_kb = $DefaultVariant.install_size_kb
        file_count = $DefaultVariant.file_count
        has_libprotobuf = $DefaultVariant.has_libprotobuf
        has_libprotobuf_lite = $DefaultVariant.has_libprotobuf_lite
        has_libprotoc = $DefaultVariant.has_libprotoc
        has_protoc = $DefaultVariant.has_protoc
        has_libupb = $DefaultVariant.has_libupb
        has_protobuf_pc = $DefaultVariant.has_protobuf_pc
        has_protobuf_lite_pc = $DefaultVariant.has_protobuf_lite_pc
        success = $DefaultVariant.success
      }
      lite_only = [ordered]@{
        configure_seconds = $LiteVariant.configure.seconds
        build_seconds = $LiteVariant.build.seconds
        install_seconds = $LiteVariant.install.seconds
        install_size_kb = $LiteVariant.install_size_kb
        file_count = $LiteVariant.file_count
        has_libprotobuf = $LiteVariant.has_libprotobuf
        has_libprotobuf_lite = $LiteVariant.has_libprotobuf_lite
        has_libprotoc = $LiteVariant.has_libprotoc
        has_protoc = $LiteVariant.has_protoc
        has_libupb = $LiteVariant.has_libupb
        has_protobuf_pc = $LiteVariant.has_protobuf_pc
        has_protobuf_lite_pc = $LiteVariant.has_protobuf_lite_pc
        success = $LiteVariant.success
      }
    }
    consumer = [ordered]@{
      success = $Consumer.success
      target_lite_found = $Consumer.target_lite_found
      target_full_absent = $Consumer.target_full_absent
      notes = $Consumer.notes
    }
    problems = @($Problems)
    warnings = @($Warnings)
  }
  $telemetry | ConvertTo-Json -Depth 10 | Set-Content -Path $TelemetryPath -Encoding utf8
}

$rootOutput = & git rev-parse --show-toplevel 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($rootOutput)) {
  Write-Error "Unable to detect repository root with git rev-parse --show-toplevel."
  exit 2
}
$Root = (Resolve-Path $rootOutput.Trim()).Path

if ([string]::IsNullOrWhiteSpace($PROTOBUF_LITE_POC_DIR)) {
  $OutRoot = Join-Path $Root "build-lite-poc"
} else {
  $OutRoot = Convert-ToFullPath -Path $PROTOBUF_LITE_POC_DIR
}

$DefaultBuild = Join-Path $OutRoot "default-build"
$DefaultInstall = Join-Path $OutRoot "default-install"
$LiteBuild = Join-Path $OutRoot "lite-only-build"
$LiteInstall = Join-Path $OutRoot "lite-only-install"
$ConsumerRoot = Join-Path $OutRoot "consumer"
$ReportDir = Join-Path $OutRoot "report"
$LogDir = Join-Path $ReportDir "logs"

New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null
Reset-Directory -Path $ReportDir
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

$Problems = New-Object System.Collections.Generic.List[string]
$Warnings = New-Object System.Collections.Generic.List[string]

$GeneratorArgs = @()
if (-not [string]::IsNullOrWhiteSpace($CMAKE_GENERATOR)) {
  if ($CMAKE_GENERATOR -match '^Ninja' -and -not (Get-Command ninja -ErrorAction SilentlyContinue)) {
    $Warnings.Add("CMAKE_GENERATOR=${CMAKE_GENERATOR} requested but ninja was not found; using CMake default generator.") | Out-Null
    $GeneratorUsed = "CMake default (requested ${CMAKE_GENERATOR}, ninja not found)"
    Remove-Item Env:CMAKE_GENERATOR -ErrorAction SilentlyContinue
  } else {
    $GeneratorArgs = @("-G", $CMAKE_GENERATOR)
    $GeneratorUsed = $CMAKE_GENERATOR
  }
} else {
  $GeneratorUsed = "CMake default"
}

$GitCommit = (& git -C $Root rev-parse HEAD).Trim()
$cmakeVersionLine = (& cmake --version | Select-Object -First 1)
$CMakeVersion = ($cmakeVersionLine -replace '^cmake version ', '').Trim()
try {
  $Platform = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
} catch {
  $Platform = [System.Environment]::OSVersion.VersionString
}

Write-Host "Repository: $Root"
Write-Host "Output:     $OutRoot"
Write-Host "Generator:  $GeneratorUsed"
Write-Host "Config:     $CONFIG"

$defaultDefines = @(
  "-Dprotobuf_BUILD_TESTS=OFF"
)

$liteDefines = @(
  "-Dprotobuf_BUILD_TESTS=OFF",
  "-Dprotobuf_BUILD_CONFORMANCE=OFF",
  "-Dprotobuf_BUILD_EXAMPLES=OFF",
  "-Dprotobuf_BUILD_PROTOC_BINARIES=OFF",
  "-Dprotobuf_BUILD_LIBPROTOC=OFF",
  "-Dprotobuf_BUILD_LIBUPB=OFF",
  "-Dprotobuf_BUILD_LIBPROTOBUF=OFF",
  "-Dprotobuf_BUILD_LIBPROTOBUF_LITE=ON"
)

$defaultVariant = Invoke-Variant -Name "default" -BuildDir $DefaultBuild -InstallDir $DefaultInstall -ConfigureDefines $defaultDefines
$liteVariant = Invoke-Variant -Name "lite-only" -BuildDir $LiteBuild -InstallDir $LiteInstall -ConfigureDefines $liteDefines
$consumer = Invoke-ConsumerTests -LiteVariant $liteVariant -ConsumerRoot $ConsumerRoot

$reportPath = Join-Path $ReportDir "report.md"
$telemetryPath = Join-Path $ReportDir "telemetry.json"
Write-Report -DefaultVariant $defaultVariant -LiteVariant $liteVariant -Consumer $consumer -ReportPath $reportPath -TelemetryPath $telemetryPath

Write-Host "Report:     $reportPath"
Write-Host "Telemetry:  $telemetryPath"

if ($Problems.Count -gt 0 -or -not ($defaultVariant.success -and $liteVariant.success -and $consumer.success)) {
  exit 1
}
exit 0
