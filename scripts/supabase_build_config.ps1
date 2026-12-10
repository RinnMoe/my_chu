# Optional Debug configuration; never print configuration values.
function Get-SupabaseBuildConfig {
    param([string]$Path)
    $explicit = -not [string]::IsNullOrWhiteSpace($Path)
    $repoRoot = Split-Path -Parent $PSScriptRoot
    if (-not $explicit) { $Path = Join-Path $repoRoot '.local/supabase.json' }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        if ($explicit) { throw 'Supabase configuration file not found.' }
        return $null
    }
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    Push-Location $repoRoot
    try {
        & dart run (Join-Path $PSScriptRoot 'validate_supabase_build_config.dart') $resolved | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'Supabase configuration validation failed.' }
    } finally { Pop-Location }
    return $resolved
}
