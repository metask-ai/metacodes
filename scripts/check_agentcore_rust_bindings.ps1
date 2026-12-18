param(
    [string]$Bindgen = "bindgen"
)

$ErrorActionPreference = "Stop"
$expectedVersion = "bindgen 0.72.1"
$actualVersion = (& $Bindgen --version).Trim()
if ($actualVersion -ne $expectedVersion) {
    throw "AgentCore Rust bindings require $expectedVersion, got $actualVersion"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$header = Join-Path $repoRoot "sdk\metask\agentcore.h"
$bindgenIncludes = Join-Path $PSScriptRoot "agentcore_bindgen_include"
$checkedIn = Join-Path $repoRoot "sdk\rust\src\raw.rs"
$temporary = [System.IO.Path]::GetTempFileName()
try {
    & $Bindgen $header `
        --output $temporary `
        --allowlist-function '^metask_agentcore_get_api$' `
        --allowlist-type '^metask_agentcore_.*' `
        --allowlist-var '^METASK_AGENTCORE_.*' `
        --raw-line 'pub const METASK_AGENTCORE_CALLBACK_FLAG_DIAGNOSTIC_EVENTS: u64 = 1;' `
        --raw-line 'pub const METASK_AGENTCORE_CALLBACK_FLAG_EXTENDED_EVENTS: u64 = 2;' `
        --raw-line 'pub const METASK_AGENTCORE_CALLBACK_FLAG_BACKGROUND_HOST_TOOLS: u64 = 4;' `
        --raw-line 'pub const METASK_AGENTCORE_CALLBACK_FLAGS_ALL: u64 = 7;' `
        --formatter rustfmt `
        -- --target=x86_64-unknown-linux-gnu -std=c11 -nostdinc "-I$bindgenIncludes"
    if ($LASTEXITCODE -ne 0) {
        throw "bindgen failed with exit code $LASTEXITCODE"
    }
    $generated = [System.IO.File]::ReadAllText($temporary).Replace("`r`n", "`n")
    $expected = [System.IO.File]::ReadAllText($checkedIn).Replace("`r`n", "`n")
    if (-not [string]::Equals($generated, $expected, [System.StringComparison]::Ordinal)) {
        throw "sdk/rust/src/raw.rs is stale; regenerate it with bindgen 0.72.1"
    }
} finally {
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
}
