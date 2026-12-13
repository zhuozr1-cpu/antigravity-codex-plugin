<#
.SYNOPSIS
  Portable, future-proof Windows runner for delegating tasks to OpenAI Codex CLI (`codex exec`)
  with native Git, SVN, non-VCS workspace support, and dynamic model/reasoning management.

.DESCRIPTION
  Auto-discovers `codex` across standalone CLI installs (.exe / .cmd / .ps1) and Codex
  Desktop App bundles, dynamically probes supported CLI flags from `--help`, dynamically
  reads available models and per-model reasoning levels from `$CODEX_HOME/models_cache.json`,
  supports skill-scoped or global default model/reasoning configuration, auto-detects
  workspace VCS (`git`, `svn`, or `none`), supports Git & SVN `review`, passes UTF-8
  prompts safely over stdin, enforces process-tree timeouts, parses JSONL events with
  schema tolerance, and emits clean JSON output.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('doctor', 'models', 'set-default', 'clear-default', 'exec', 'resume', 'review')]
    [string]$Mode,

    [string]$WorkDir = (Get-Location).Path,

    [ValidateSet('read-only', 'workspace-write', 'danger-full-access')]
    [string]$Sandbox = 'workspace-write',

    [string]$Prompt,
    [string]$PromptFile,
    [string]$SessionId,
    [switch]$LastSession,

    # Open strings (no hardcoded ValidateSet) so new future models and reasoning levels (e.g. ultra) work automatically
    [string]$Model,
    [string]$ReasoningEffort = '',

    # Model catalog & default config options
    [ValidateSet('skill', 'global')]
    [string]$Scope = 'skill',
    [switch]$IncludeHidden,

    [string]$OutputFile,
    [string]$JsonLogFile,
    [string[]]$Images = @(),
    [string[]]$ExtraArgs = @(),

    [switch]$SkipGitRepoCheck,
    [switch]$Ephemeral,
    [switch]$UseElevatedSandbox,

    # Review mode options (CommitSha also accepts SVN revision numbers like 1234 or r1234)
    [switch]$Uncommitted,
    [string]$BaseBranch,
    [string]$CommitSha,

    [int]$TimeoutSec = 600
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure UTF-8 I/O on Windows PowerShell 5.1+
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
try {
    [Console]::InputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
} catch {}
$OutputEncoding = $utf8NoBom

function Fail-Json {
    param(
        [string]$Message,
        [int]$ExitCode = 2
    )
    $errObj = [ordered]@{
        ok        = $false
        mode      = $Mode
        exit_code = $ExitCode
        error     = $Message
    }
    $errObj | ConvertTo-Json -Depth 4
    exit $ExitCode
}

function Quote-Arg {
    param([string]$Arg)
    if ($null -eq $Arg) { return '""' }
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    # Standard Windows CommandLineToArgvW escaping
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Join-ArgList {
    param([string[]]$ArgList)
    return (($ArgList | ForEach-Object { Quote-Arg $_ }) -join ' ')
}

function Get-CodexHomeDir {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
        return $env:CODEX_HOME
    }
    $homeDir = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) { $env:USERPROFILE } else { $HOME }
    return (Join-Path $homeDir '.codex')
}

function Read-ConfigTomlDefaults {
    param([string]$CodexHome)
    $result = [ordered]@{
        path             = Join-Path $CodexHome 'config.toml'
        exists           = $false
        model            = $null
        reasoning_effort = $null
    }
    if (-not (Test-Path -LiteralPath $result.path)) { return $result }
    $result.exists = $true
    try {
        $lines = [System.IO.File]::ReadAllLines($result.path, $utf8NoBom)
        foreach ($line in $lines) {
            $t = $line.Trim()
            # Stop at the first [table] section so we only read top-level defaults
            if ($t.StartsWith('[')) { break }
            if ($t.StartsWith('#') -or $t.Length -eq 0) { continue }
            $mModel = [regex]::Match($t, '^model\s*=\s*["'']([^"'']+)["'']')
            if ($mModel.Success) { $result.model = $mModel.Groups[1].Value }
            $mEff = [regex]::Match($t, '^model_reasoning_effort\s*=\s*["'']([^"'']+)["'']')
            if ($mEff.Success) { $result.reasoning_effort = $mEff.Groups[1].Value }
        }
    } catch {}
    return $result
}

function Write-ConfigTomlDefaults {
    param(
        [string]$CodexHome,
        [string]$NewModel,
        [string]$NewEffort
    )
    $cfgPath = Join-Path $CodexHome 'config.toml'
    if (-not (Test-Path -LiteralPath $CodexHome)) {
        New-Item -ItemType Directory -Path $CodexHome -Force | Out-Null
    }
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $cfgPath) {
        foreach ($l in [System.IO.File]::ReadAllLines($cfgPath, $utf8NoBom)) {
            $lines.Add($l)
        }
    }

    # Locate top-level section boundary (before first [section])
    $firstSectionIdx = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim().StartsWith('[')) {
            $firstSectionIdx = $i
            break
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($NewModel)) {
        $safeM = $NewModel.Trim().Replace('\', '\\').Replace('"', '\"')
        $updated = $false
        for ($i = 0; $i -lt $firstSectionIdx; $i++) {
            if ($lines[$i].Trim() -match '^model\s*=') {
                $lines[$i] = "model = `"$safeM`""
                $updated = $true
                break
            }
        }
        if (-not $updated) {
            $lines.Insert($firstSectionIdx, "model = `"$safeM`"")
            $firstSectionIdx++
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($NewEffort)) {
        $safeE = $NewEffort.Trim().Replace('\', '\\').Replace('"', '\"')
        $updated = $false
        for ($i = 0; $i -lt $firstSectionIdx; $i++) {
            if ($lines[$i].Trim() -match '^model_reasoning_effort\s*=') {
                $lines[$i] = "model_reasoning_effort = `"$safeE`""
                $updated = $true
                break
            }
        }
        if (-not $updated) {
            $lines.Insert($firstSectionIdx, "model_reasoning_effort = `"$safeE`"")
            $firstSectionIdx++
        }
    }

    $content = ($lines.ToArray() -join "`n") + "`n"
    [System.IO.File]::WriteAllText($cfgPath, $content, $utf8NoBom)
    return $cfgPath
}

function Read-SkillDefaults {
    param([string]$CodexHome)
    $path = Join-Path $CodexHome 'agy-codex-defaults.json'
    $result = [ordered]@{
        path             = $path
        exists           = $false
        model            = $null
        reasoning_effort = $null
        updated_at       = $null
    }
    if (-not (Test-Path -LiteralPath $path)) { return $result }
    try {
        $obj = [System.IO.File]::ReadAllText($path, $utf8NoBom) | ConvertFrom-Json
        $result.exists = $true
        if ($obj.PSObject.Properties['model'] -and -not [string]::IsNullOrWhiteSpace([string]$obj.model)) {
            $result.model = [string]$obj.model
        }
        if ($obj.PSObject.Properties['reasoning_effort'] -and -not [string]::IsNullOrWhiteSpace([string]$obj.reasoning_effort)) {
            $result.reasoning_effort = [string]$obj.reasoning_effort
        }
        if ($obj.PSObject.Properties['updated_at'] -and -not [string]::IsNullOrWhiteSpace([string]$obj.updated_at)) {
            $result.updated_at = [string]$obj.updated_at
        }
    } catch {}
    return $result
}

function Get-EffectiveDefaults {
    param([string]$CodexHome)
    $globalDef = Read-ConfigTomlDefaults -CodexHome $CodexHome
    $skillDef  = Read-SkillDefaults -CodexHome $CodexHome

    $effModel = if ($skillDef.model) { $skillDef.model } elseif ($globalDef.model) { $globalDef.model } else { $null }
    $effModelSrc = if ($skillDef.model) { 'skill' } elseif ($globalDef.model) { 'codex-global' } else { 'codex-builtin' }

    $effEffort = if ($skillDef.reasoning_effort) { $skillDef.reasoning_effort } elseif ($globalDef.reasoning_effort) { $globalDef.reasoning_effort } else { $null }
    $effEffortSrc = if ($skillDef.reasoning_effort) { 'skill' } elseif ($globalDef.reasoning_effort) { 'codex-global' } else { 'codex-builtin' }

    return [ordered]@{
        model                   = $effModel
        model_source            = $effModelSrc
        reasoning_effort        = $effEffort
        reasoning_effort_source = $effEffortSrc
        skill_defaults          = $skillDef
        global_defaults         = $globalDef
    }
}

function Read-ModelsCatalog {
    param(
        [string]$CodexHome,
        [bool]$AllModels = $false
    )
    $cachePath = Join-Path $CodexHome 'models_cache.json'
    $catalog = [ordered]@{
        cache_path  = $cachePath
        cache_found = $false
        fetched_at  = $null
        total_count = 0
        models      = @()
    }
    if (-not (Test-Path -LiteralPath $cachePath)) { return $catalog }
    try {
        $raw = [System.IO.File]::ReadAllText($cachePath, $utf8NoBom) | ConvertFrom-Json
        $catalog.cache_found = $true
        if ($raw.PSObject.Properties['fetched_at']) { $catalog.fetched_at = [string]$raw.fetched_at }
        if ($raw.PSObject.Properties['models'] -and $raw.models) {
            $catalog.total_count = @($raw.models).Count
            $items = New-Object System.Collections.Generic.List[object]
            foreach ($m in $raw.models) {
                if ($null -eq $m -or -not $m.PSObject.Properties['slug'] -or [string]::IsNullOrWhiteSpace([string]$m.slug)) { continue }
                $vis = if ($m.PSObject.Properties['visibility']) { [string]$m.visibility } else { 'list' }
                if (-not $AllModels -and $vis -ne 'list') { continue }

                $efforts = New-Object System.Collections.Generic.List[object]
                if ($m.PSObject.Properties['supported_reasoning_levels'] -and $m.supported_reasoning_levels) {
                    foreach ($lv in $m.supported_reasoning_levels) {
                        if ($lv -is [string]) {
                            $efforts.Add([ordered]@{ effort = $lv; description = '' })
                        } elseif ($null -ne $lv -and $lv.PSObject.Properties['effort'] -and -not [string]::IsNullOrWhiteSpace([string]$lv.effort)) {
                            $efforts.Add([ordered]@{
                                effort      = [string]$lv.effort
                                description = if ($lv.PSObject.Properties['description']) { [string]$lv.description } else { '' }
                            })
                        }
                    }
                }
                $prio = if ($m.PSObject.Properties['priority'] -and $null -ne $m.priority) { [int]$m.priority } else { 999 }
                $items.Add([ordered]@{
                    slug                       = [string]$m.slug
                    display_name               = if ($m.PSObject.Properties['display_name'] -and -not [string]::IsNullOrWhiteSpace([string]$m.display_name)) { [string]$m.display_name } else { [string]$m.slug }
                    description                = if ($m.PSObject.Properties['description']) { [string]$m.description } else { '' }
                    visibility                 = $vis
                    priority                   = $prio
                    default_reasoning_level    = if ($m.PSObject.Properties['default_reasoning_level']) { [string]$m.default_reasoning_level } else { $null }
                    supported_reasoning_levels = $efforts.ToArray()
                })
            }
            if ($items.Count -gt 0) {
                $catalog.models = @($items | Sort-Object { $_.priority }, { $_.slug })
            } else {
                $catalog.models = @()
            }
        }
    } catch {}
    return $catalog
}

function Find-CodexBinary {
    $candidates = New-Object System.Collections.Generic.List[hashtable]

    # 1. Explicit environment override
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_BIN) -and (Test-Path -LiteralPath $env:CODEX_BIN)) {
        $candidates.Add(@{ path = (Resolve-Path -LiteralPath $env:CODEX_BIN).Path; source = 'env:CODEX_BIN' })
    }

    # 2. PATH lookup: prefer native .exe, then .cmd/.bat (avoid PowerShell picking npm's codex.ps1 over codex.cmd)
    $exeCmd = Get-Command 'codex.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($exeCmd -and $exeCmd.Source -and (Test-Path -LiteralPath $exeCmd.Source)) {
        $candidates.Add(@{ path = $exeCmd.Source; source = 'PATH:codex.exe' })
    }
    $cmdShim = Get-Command 'codex.cmd' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmdShim -and $cmdShim.Source -and (Test-Path -LiteralPath $cmdShim.Source)) {
        $candidates.Add(@{ path = $cmdShim.Source; source = 'PATH:codex.cmd' })
    }
    $anyCmd = Get-Command 'codex' -ErrorAction SilentlyContinue | Where-Object { $_.Source -and (Test-Path -LiteralPath $_.Source) } | Select-Object -First 1
    if ($anyCmd) {
        $src = $anyCmd.Source
        if ([System.IO.Path]::GetExtension($src).ToLowerInvariant() -eq '.ps1') {
            $siblingCmd = [System.IO.Path]::ChangeExtension($src, '.cmd')
            if (Test-Path -LiteralPath $siblingCmd) { $src = $siblingCmd }
        }
        $candidates.Add(@{ path = $src; source = 'PATH:codex' })
    }

    # 3. Windows Store Codex Desktop App (wildcard match for future package renames; prefer exact OpenAI.Codex & newest version)
    try {
        $pkgs = Get-AppxPackage -Name 'OpenAI.Codex*' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notlike '*Runtime*' } |
            Sort-Object @{ Expression = { $_.Name -eq 'OpenAI.Codex' }; Descending = $true }, @{ Expression = { $_.Version }; Descending = $true }
        foreach ($pkg in $pkgs) {
            if (-not $pkg.InstallLocation) { continue }
            $relCliPaths = @(
                'app\resources\codex.exe',
                'resources\codex.exe',
                'app\bin\codex.exe',
                'bin\codex.exe',
                'app\resources\bin\codex.exe'
            )
            foreach ($rel in $relCliPaths) {
                $storeBin = Join-Path $pkg.InstallLocation $rel
                if (Test-Path -LiteralPath $storeBin) {
                    $candidates.Add(@{ path = $storeBin; source = "WindowsApps:$($pkg.Name)" })
                    break
                }
            }
        }
    } catch {}

    # 4. ~/.codex/config.toml CODEX_CLI_PATH hint
    $codexHome = Get-CodexHomeDir
    $cfgPath = Join-Path $codexHome 'config.toml'
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfgText = [System.IO.File]::ReadAllText($cfgPath, $utf8NoBom)
            $m = [regex]::Match($cfgText, "CODEX_CLI_PATH\s*=\s*['""]([^'""]+)['""]")
            if ($m.Success) {
                $hintPath = $m.Groups[1].Value -replace '\\\\', '\'
                if (Test-Path -LiteralPath $hintPath) {
                    $candidates.Add(@{ path = $hintPath; source = 'config.toml:CODEX_CLI_PATH' })
                }
            }
        } catch {}
    }

    # 5. Common local installation paths (never match GUI app\Codex.exe)
    $commonPaths = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Codex\resources\codex.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Codex\app\resources\codex.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Codex\bin\codex.exe'),
        (Join-Path $env:USERPROFILE '.local\bin\codex.exe'),
        (Join-Path $env:USERPROFILE '.cargo\bin\codex.exe'),
        (Join-Path $env:APPDATA 'npm\codex.cmd'),
        (Join-Path $codexHome 'plugins\.plugin-appserver\codex.exe')
    )
    foreach ($p in $commonPaths) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            $candidates.Add(@{ path = $p; source = 'fallback' })
        }
    }

    if ($candidates.Count -gt 0) {
        return $candidates[0]
    }
    return $null
}

function Find-SvnBinary {
    if (-not [string]::IsNullOrWhiteSpace($env:SVN_BIN) -and (Test-Path -LiteralPath $env:SVN_BIN)) {
        return (Resolve-Path -LiteralPath $env:SVN_BIN).Path
    }
    $cmd = Get-Command 'svn.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    $cmdShim = Get-Command 'svn.cmd' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmdShim -and $cmdShim.Source) { return $cmdShim.Source }
    $cmdAny = Get-Command 'svn' -ErrorAction SilentlyContinue | Where-Object { $_.Source -and (Test-Path -LiteralPath $_.Source) } | Select-Object -First 1
    if ($cmdAny) { return $cmdAny.Source }

    $common = @(
        'C:\Program Files\TortoiseSVN\bin\svn.exe',
        'C:\Program Files (x86)\TortoiseSVN\bin\svn.exe',
        'C:\Program Files\SlikSvn\bin\svn.exe',
        'C:\Program Files (x86)\SlikSvn\bin\svn.exe',
        'C:\Program Files\VisualSVN\bin\svn.exe',
        'C:\Program Files\Subversion\bin\svn.exe'
    )
    foreach ($p in $common) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Detect-Vcs {
    param([string]$StartDir)
    if ([string]::IsNullOrWhiteSpace($StartDir) -or -not (Test-Path -LiteralPath $StartDir -PathType Container)) {
        return @{ type = 'none'; root = $null }
    }
    $cur = (Resolve-Path -LiteralPath $StartDir).Path
    while (-not [string]::IsNullOrWhiteSpace($cur)) {
        # Nearest marker wins; .git may be a directory OR a file (worktree/submodule)
        if (Test-Path -LiteralPath (Join-Path $cur '.git')) {
            return @{ type = 'git'; root = $cur }
        }
        if (Test-Path -LiteralPath (Join-Path $cur '.svn')) {
            return @{ type = 'svn'; root = $cur }
        }
        $parent = Split-Path -Path $cur -Parent
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $cur) { break }
        $cur = $parent
    }
    return @{ type = 'none'; root = $null }
}

function Stop-ProcessTree {
    param([System.Diagnostics.Process]$Process)
    try {
        $tk = New-Object System.Diagnostics.ProcessStartInfo
        $tk.FileName = 'taskkill.exe'
        $tk.Arguments = "/PID $($Process.Id) /T /F"
        $tk.UseShellExecute = $false
        $tk.CreateNoWindow = $true
        $tk.RedirectStandardOutput = $true
        $tk.RedirectStandardError = $true
        $tkProc = [System.Diagnostics.Process]::Start($tk)
        $tkProc.WaitForExit(5000) | Out-Null
        $tkProc.Dispose()
    } catch {}
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
    } catch {}
}

function Invoke-NativeProcess {
    param(
        [string]$BinaryPath,
        [string[]]$ArgList,
        [string]$WorkingDirectory,
        [string]$StdinText,
        [int]$TimeoutSeconds,
        [string[]]$ExtraPathDirs = @(),
        [System.Text.Encoding]$StderrEncoding = $utf8NoBom
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $ext = [System.IO.Path]::GetExtension($BinaryPath).ToLowerInvariant()
    if ($ext -eq '.cmd' -or $ext -eq '.bat') {
        $psi.FileName = $env:ComSpec
        if ([string]::IsNullOrWhiteSpace($psi.FileName)) { $psi.FileName = 'cmd.exe' }
        $cmdLine = (Quote-Arg $BinaryPath) + ' ' + (Join-ArgList $ArgList)
        $psi.Arguments = '/d /s /c "' + $cmdLine + '"'
    } elseif ($ext -eq '.ps1') {
        $psi.FileName = 'powershell.exe'
        $payload = [System.Convert]::ToBase64String($utf8NoBom.GetBytes((@{ bin = $BinaryPath; argv = $ArgList } | ConvertTo-Json -Compress)))
        $cmdScript = "`$ProgressPreference = 'SilentlyContinue'; `$u8 = [System.Text.UTF8Encoding]::new(`$false); try { [Console]::InputEncoding = `$u8; [Console]::OutputEncoding = `$u8 } catch {}; `$OutputEncoding = `$u8; `$p = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('$payload')) | ConvertFrom-Json; `$a = @(`$p.argv); & `$p.bin @a; exit `$LASTEXITCODE"
        $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmdScript))
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    } else {
        $psi.FileName = $BinaryPath
        $psi.Arguments = Join-ArgList $ArgList
    }

    if ($WorkingDirectory -and (Test-Path -LiteralPath $WorkingDirectory)) {
        $psi.WorkingDirectory = (Resolve-Path -LiteralPath $WorkingDirectory).Path
    }

    $psi.UseShellExecute = $false
    if ($ExtraPathDirs.Count -gt 0) {
        $curPath = $psi.EnvironmentVariables['PATH']
        $toAdd = @()
        foreach ($d in $ExtraPathDirs) {
            if (-not [string]::IsNullOrWhiteSpace($d) -and (Test-Path -LiteralPath $d)) {
                if ([string]::IsNullOrEmpty($curPath) -or ($curPath -notlike "*$d*")) {
                    $toAdd += $d
                }
            }
        }
        if ($toAdd.Count -gt 0) {
            $psi.EnvironmentVariables['PATH'] = ($toAdd -join ';') + ';' + $curPath
        }
    }
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $StderrEncoding

    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        if ($null -ne $StdinText -and $StdinText.Length -gt 0) {
            $bytes = $utf8NoBom.GetBytes($StdinText)
            $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        }
        $proc.StandardInput.Close()

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        $timeoutMs = [Math]::Max(1, $TimeoutSeconds) * 1000
        $completed = $proc.WaitForExit($timeoutMs)
        $timedOut = -not $completed
        if ($timedOut) {
            Stop-ProcessTree -Process $proc
        } else {
            $proc.WaitForExit()
        }

        $stdoutText = ''
        $stderrText = ''
        try { $stdoutText = $stdoutTask.GetAwaiter().GetResult() } catch {}
        try { $stderrText = $stderrTask.GetAwaiter().GetResult() } catch {}

        $exitCode = if ($timedOut) { 124 } else { $proc.ExitCode }
        return @{
            exit_code = $exitCode
            timed_out = $timedOut
            stdout    = $stdoutText
            stderr    = $stderrText
        }
    } finally {
        $proc.Dispose()
    }
}

function Probe-HelpCapabilities {
    param(
        [string]$BinaryPath,
        [string[]]$SubcommandArgs,
        [string]$WorkingDirectory
    )
    $caps = [ordered]@{
        probed                = $false
        has_config            = $true
        has_ask_for_approval  = $false
        has_approval_policy   = $false
        has_sandbox           = ($SubcommandArgs -notcontains 'resume')
        has_reasoning_effort  = $false
        has_color             = ($SubcommandArgs.Count -eq 1 -and $SubcommandArgs[0] -eq 'exec')
        has_skip_git_check    = $true
        has_ephemeral         = $true
        has_json              = $true
        has_output_last_msg   = $true
        has_image             = ($SubcommandArgs -notcontains 'review')
        has_review_subcommand = $true
    }
    try {
        $helpArgs = $SubcommandArgs + @('--help')
        $probeTimeout = [Math]::Min(5, [Math]::Max(1, $TimeoutSec))
        $hRes = Invoke-NativeProcess -BinaryPath $BinaryPath -ArgList $helpArgs -WorkingDirectory $WorkingDirectory -StdinText '' -TimeoutSeconds $probeTimeout
        $txt = ($hRes.stdout + "`n" + $hRes.stderr)
        if ($hRes.exit_code -eq 0 -and ($txt -match '(?i)Usage:|Options:')) {
            $caps.probed                = $true
            $caps.has_config            = [bool]($txt -match '(?m)(^|\s)(-c,\s*)?--config(\s|=|<|$)')
            $caps.has_ask_for_approval  = [bool]($txt -match '(?m)(^|\s)(-a,\s*)?--ask-for-approval(\s|=|<|$)')
            $caps.has_approval_policy   = [bool]($txt -match '(?m)(^|\s)--approval-policy(\s|=|<|$)')
            $caps.has_sandbox           = [bool]($txt -match '(?m)(^|\s)(-s,\s*)?--sandbox(\s|=|<|$)')
            $caps.has_reasoning_effort  = [bool]($txt -match '(?m)(^|\s)--reasoning-effort(\s|=|<|$)')
            $caps.has_color             = [bool]($txt -match '(?m)(^|\s)--color(\s|=|<|$)')
            $caps.has_skip_git_check    = [bool]($txt -match '(?m)(^|\s)--skip-git-repo-check(\s|$)')
            $caps.has_ephemeral         = [bool]($txt -match '(?m)(^|\s)--ephemeral(\s|$)')
            $caps.has_json              = [bool]($txt -match '(?m)(^|\s)--json(\s|$)')
            $caps.has_output_last_msg   = [bool]($txt -match '(?m)(^|\s)(-o,\s*)?--output-last-message(\s|=|<|$)')
            $caps.has_image             = [bool]($txt -match '(?m)(^|\s)(-i,\s*)?--image(\s|=|<|$)')
            $caps.has_review_subcommand = [bool]($txt -match '(?m)^\s+review\s+')
        }
    } catch {}
    return $caps
}

$codexHomeDir = Get-CodexHomeDir
$effDefaults = Get-EffectiveDefaults -CodexHome $codexHomeDir

# === MODE: models (dynamic catalog + active defaults) ===
if ($Mode -eq 'models') {
    $catalog = Read-ModelsCatalog -CodexHome $codexHomeDir -AllModels ([bool]$IncludeHidden)
    $out = [ordered]@{
        ok                = $true
        mode              = 'models'
        codex_home        = $codexHomeDir
        cache_found       = $catalog.cache_found
        fetched_at        = $catalog.fetched_at
        include_hidden    = [bool]$IncludeHidden
        total_cached      = $catalog.total_count
        effective_default = [ordered]@{
            model                   = $effDefaults.model
            model_source            = $effDefaults.model_source
            reasoning_effort        = $effDefaults.reasoning_effort
            reasoning_effort_source = $effDefaults.reasoning_effort_source
        }
        skill_defaults    = $effDefaults.skill_defaults
        global_defaults   = $effDefaults.global_defaults
        models            = $catalog.models
        note              = if (-not $catalog.cache_found) { 'models_cache.json not found yet; open Codex Desktop or run one `codex exec` turn to populate the live model list.' } else { $null }
    }
    $out | ConvertTo-Json -Depth 6
    exit 0
}

# === MODE: set-default ===
if ($Mode -eq 'set-default') {
    $Model = if ($null -ne $Model) { $Model.Trim() } else { '' }
    $ReasoningEffort = if ($null -ne $ReasoningEffort) { $ReasoningEffort.Trim() } else { '' }
    if ([string]::IsNullOrWhiteSpace($Model) -and [string]::IsNullOrWhiteSpace($ReasoningEffort)) {
        Fail-Json -Message "Mode 'set-default' requires at least -Model or -ReasoningEffort." -ExitCode 2
    }
    $warnings = New-Object System.Collections.Generic.List[string]
    $allCat = Read-ModelsCatalog -CodexHome $codexHomeDir -AllModels $true
    if ($allCat.cache_found -and $allCat.models.Count -gt 0) {
        $targetModel = if (-not [string]::IsNullOrWhiteSpace($Model)) { $Model } else { $effDefaults.model }
        $matchedModel = $allCat.models | Where-Object { $_.slug -ceq $targetModel } | Select-Object -First 1
        if (-not [string]::IsNullOrWhiteSpace($Model) -and -not $matchedModel) {
            $warnings.Add("Model '$Model' is not in current models_cache.json (fetched_at=$($allCat.fetched_at)). Saved anyway in case it is newly released.")
        }
        if (-not [string]::IsNullOrWhiteSpace($ReasoningEffort) -and $matchedModel) {
            $supported = @($matchedModel.supported_reasoning_levels | ForEach-Object { $_.effort })
            if ($supported.Count -gt 0 -and ($supported -cnotcontains $ReasoningEffort)) {
                $warnings.Add("Reasoning effort '$ReasoningEffort' is not listed for model '$($matchedModel.slug)' (supported: $($supported -join ', ')). Saved anyway.")
            }
        }
    }

    if (-not (Test-Path -LiteralPath $codexHomeDir)) {
        New-Item -ItemType Directory -Path $codexHomeDir -Force | Out-Null
    }

    $savedPath = $null
    if ($Scope -eq 'global') {
        $savedPath = Write-ConfigTomlDefaults -CodexHome $codexHomeDir -NewModel $Model -NewEffort $ReasoningEffort
        # If a skill-level override file exists, update matching fields (or clear) so global change takes effect immediately
        $skillPath = Join-Path $codexHomeDir 'agy-codex-defaults.json'
        if (Test-Path -LiteralPath $skillPath) {
            $curSkill = Read-SkillDefaults -CodexHome $codexHomeDir
            $nextSkill = [ordered]@{
                model            = if (-not [string]::IsNullOrWhiteSpace($Model)) { $null } else { $curSkill.model }
                reasoning_effort = if (-not [string]::IsNullOrWhiteSpace($ReasoningEffort)) { $null } else { $curSkill.reasoning_effort }
                updated_at       = (Get-Date).ToUniversalTime().ToString('o')
            }
            if ($null -eq $nextSkill.model -and $null -eq $nextSkill.reasoning_effort) {
                Remove-Item -LiteralPath $skillPath -Force -ErrorAction SilentlyContinue
            } else {
                [System.IO.File]::WriteAllText($skillPath, ($nextSkill | ConvertTo-Json -Depth 4), $utf8NoBom)
            }
        }
    } else {
        $skillPath = Join-Path $codexHomeDir 'agy-codex-defaults.json'
        $curSkill = Read-SkillDefaults -CodexHome $codexHomeDir
        $nextModel = if (-not [string]::IsNullOrWhiteSpace($Model)) { $Model } else { $curSkill.model }
        $nextEffort = if (-not [string]::IsNullOrWhiteSpace($ReasoningEffort)) { $ReasoningEffort } else { $curSkill.reasoning_effort }
        $payload = [ordered]@{
            model            = $nextModel
            reasoning_effort = $nextEffort
            updated_at       = (Get-Date).ToUniversalTime().ToString('o')
        }
        [System.IO.File]::WriteAllText($skillPath, ($payload | ConvertTo-Json -Depth 4), $utf8NoBom)
        $savedPath = $skillPath
    }

    $updatedEff = Get-EffectiveDefaults -CodexHome $codexHomeDir
    $out = [ordered]@{
        ok                = $true
        mode              = 'set-default'
        scope             = $Scope
        saved_path        = $savedPath
        effective_default = [ordered]@{
            model                   = $updatedEff.model
            model_source            = $updatedEff.model_source
            reasoning_effort        = $updatedEff.reasoning_effort
            reasoning_effort_source = $updatedEff.reasoning_effort_source
        }
        warnings          = $warnings.ToArray()
    }
    $out | ConvertTo-Json -Depth 5
    exit 0
}

# === MODE: clear-default (clears skill override so /codex inherits Codex config.toml) ===
if ($Mode -eq 'clear-default') {
    $skillPath = Join-Path $codexHomeDir 'agy-codex-defaults.json'
    $removed = $false
    if (Test-Path -LiteralPath $skillPath) {
        Remove-Item -LiteralPath $skillPath -Force
        $removed = $true
    }
    $updatedEff = Get-EffectiveDefaults -CodexHome $codexHomeDir
    $out = [ordered]@{
        ok                = $true
        mode              = 'clear-default'
        removed           = $removed
        effective_default = [ordered]@{
            model                   = $updatedEff.model
            model_source            = $updatedEff.model_source
            reasoning_effort        = $updatedEff.reasoning_effort
            reasoning_effort_source = $updatedEff.reasoning_effort_source
        }
    }
    $out | ConvertTo-Json -Depth 5
    exit 0
}

$found = Find-CodexBinary
$svnBin = Find-SvnBinary
$vcsInfo = Detect-Vcs -StartDir $WorkDir

if ($Mode -eq 'doctor') {
    $authFile = Join-Path $codexHomeDir 'auth.json'
    $hasAuthFile = Test-Path -LiteralPath $authFile
    $hasApiKey = -not [string]::IsNullOrWhiteSpace($env:OPENAI_API_KEY)
    $loginStatusOk = $false
    $loginStatusText = $null
    $version = $null
    $ok = $false
    $errMsg = $null
    $execCaps = $null
    $resumeCaps = $null

    if ($found) {
        $vRes = Invoke-NativeProcess -BinaryPath $found.path -ArgList @('--version') -WorkingDirectory $WorkDir -StdinText '' -TimeoutSeconds 15
        if ($vRes.exit_code -eq 0) {
            $version = ($vRes.stdout + $vRes.stderr).Trim()
            $authRes = Invoke-NativeProcess -BinaryPath $found.path -ArgList @('login', 'status') -WorkingDirectory $WorkDir -StdinText '' -TimeoutSeconds 15
            if ($authRes.exit_code -eq 0) {
                $loginStatusOk = $true
                $loginStatusText = ($authRes.stdout + $authRes.stderr).Trim()
            } else {
                $authRes2 = Invoke-NativeProcess -BinaryPath $found.path -ArgList @('auth', 'status') -WorkingDirectory $WorkDir -StdinText '' -TimeoutSeconds 15
                if ($authRes2.exit_code -eq 0) {
                    $loginStatusOk = $true
                    $loginStatusText = ($authRes2.stdout + $authRes2.stderr).Trim()
                }
            }
            $execCaps = Probe-HelpCapabilities -BinaryPath $found.path -SubcommandArgs @('exec') -WorkingDirectory $WorkDir
            $resumeCaps = Probe-HelpCapabilities -BinaryPath $found.path -SubcommandArgs @('exec', 'resume') -WorkingDirectory $WorkDir
            $ok = ($loginStatusOk -or $hasAuthFile -or $hasApiKey)
            if (-not $ok) {
                $errMsg = 'Codex binary found, but not authenticated (login status failed and neither ~/.codex/auth.json nor OPENAI_API_KEY was found). Run `codex login` or sign in to Codex Desktop App.'
            }
        } else {
            $errMsg = "Failed to query codex version (exit $($vRes.exit_code)): $($vRes.stderr.Trim())"
        }
    } else {
        $errMsg = 'Codex CLI not found. Install Codex CLI (`npm install -g @openai/codex`) or Codex Desktop App, or set CODEX_BIN.'
    }

    $report = [ordered]@{
        ok                = $ok
        os                = 'windows'
        codex_bin         = if ($found) { $found.path } else { $null }
        codex_source      = if ($found) { $found.source } else { $null }
        codex_version     = $version
        login_status_ok   = $loginStatusOk
        login_status      = $loginStatusText
        auth_file_found   = $hasAuthFile
        api_key_env_set   = $hasApiKey
        git_available     = [bool](Get-Command git -ErrorAction SilentlyContinue)
        svn_available     = [bool](-not [string]::IsNullOrWhiteSpace($svnBin))
        svn_bin           = $svnBin
        workdir_vcs       = $vcsInfo.type
        workdir_vcs_root  = $vcsInfo.root
        effective_default = [ordered]@{
            model                   = $effDefaults.model
            model_source            = $effDefaults.model_source
            reasoning_effort        = $effDefaults.reasoning_effort
            reasoning_effort_source = $effDefaults.reasoning_effort_source
        }
        capabilities      = if ($execCaps) {
            [ordered]@{
                exec   = $execCaps
                resume = $resumeCaps
            }
        } else { $null }
        error             = $errMsg
    }
    $report | ConvertTo-Json -Depth 5
    if (-not $ok) { exit 1 }
    exit 0
}

if (-not $found) {
    Fail-Json -Message 'Codex CLI binary not found. Run `-Mode doctor` for details.' -ExitCode 127
}

if (-not (Test-Path -LiteralPath $WorkDir -PathType Container)) {
    Fail-Json -Message "WorkDir does not exist or is not a directory: $WorkDir" -ExitCode 2
}
$resolvedWorkDir = (Resolve-Path -LiteralPath $WorkDir).Path
$vcsInfo = Detect-Vcs -StartDir $resolvedWorkDir
$vcsType = $vcsInfo.type

# Auto-enable --skip-git-repo-check for SVN and non-Git directories
$effectiveSkipGitCheck = [bool]$SkipGitRepoCheck -or ($vcsType -ne 'git')
$warnings = New-Object System.Collections.Generic.List[string]

# Resolve effective model & reasoning effort: Explicit CLI arg > Skill default > Codex global config.toml
$passModel = $null
$effModel = $effDefaults.model
$effModelSource = $effDefaults.model_source
if (-not [string]::IsNullOrWhiteSpace($Model)) {
    $passModel = $Model
    $effModel = $Model
    $effModelSource = 'explicit'
} elseif ($effDefaults.skill_defaults.model) {
    $passModel = $effDefaults.skill_defaults.model
}

$passEffort = $null
$effEffort = $effDefaults.reasoning_effort
$effEffortSource = $effDefaults.reasoning_effort_source
if (-not [string]::IsNullOrWhiteSpace($ReasoningEffort)) {
    $passEffort = $ReasoningEffort
    $effEffort = $ReasoningEffort
    $effEffortSource = 'explicit'
} elseif ($effDefaults.skill_defaults.reasoning_effort) {
    $passEffort = $effDefaults.skill_defaults.reasoning_effort
}

# Resolve prompt content
$promptText = $null
if (-not [string]::IsNullOrWhiteSpace($PromptFile)) {
    if (-not (Test-Path -LiteralPath $PromptFile)) {
        Fail-Json -Message "PromptFile does not exist: $PromptFile" -ExitCode 2
    }
    $promptText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $PromptFile).Path, $utf8NoBom)
} elseif (-not [string]::IsNullOrWhiteSpace($Prompt)) {
    $promptText = $Prompt
} elseif ($Mode -ne 'review') {
    Fail-Json -Message "Mode '$Mode' requires either -Prompt or -PromptFile." -ExitCode 2
}

# Prepare output report file
$tempOutputCreated = $false
if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    $OutputFile = Join-Path $env:TEMP ("codex-last-msg-" + [Guid]::NewGuid().ToString('N') + ".md")
    $tempOutputCreated = $true
} else {
    $outParent = Split-Path -Path $OutputFile -Parent
    if ($outParent -and -not (Test-Path -LiteralPath $outParent)) {
        New-Item -ItemType Directory -Path $outParent -Force | Out-Null
    }
}

# Build CLI arguments dynamically using runtime capability probing
$argsList = New-Object System.Collections.Generic.List[string]
$argsList.Add('exec')

$effectiveMode = $Mode
$caps = $null

if ($Mode -eq 'review' -and $vcsType -ne 'git') {
    if (-not [string]::IsNullOrWhiteSpace($BaseBranch)) {
        Fail-Json -Message "Review option -BaseBranch is only supported for Git repositories (detected VCS: $vcsType). For SVN use -Uncommitted or -CommitSha <revision>." -ExitCode 2
    }
    $Sandbox = 'read-only'
    $caps = Probe-HelpCapabilities -BinaryPath $found.path -SubcommandArgs @('exec') -WorkingDirectory $resolvedWorkDir
    $argsList.Add('-C')
    $argsList.Add($resolvedWorkDir)
    if ($caps.has_sandbox) {
        $argsList.Add('--sandbox')
        $argsList.Add('read-only')
    }
    if ($caps.has_color) {
        $argsList.Add('--color')
        $argsList.Add('never')
    }

    $reviewHeader = "# Independent Read-Only Code Review ($($vcsType.ToUpperInvariant()) Workspace)`n`n"
    $reviewHeader += "Do NOT modify any files. Review critically for correctness, edge cases, regressions, security, and error handling. Group findings by severity (Critical / Major / Minor) with file paths and line numbers; if no blocking issues exist, state NO_BLOCKING_ISSUES.`n"

    $contextBlock = ''
    if ($vcsType -eq 'svn') {
        if ($svnBin) {
            $maxDiffChars = 120000
            if (-not [string]::IsNullOrWhiteSpace($CommitSha)) {
                $rev = $CommitSha.Trim() -replace '^[rR]', ''
                $logRes = Invoke-NativeProcess -BinaryPath $svnBin -ArgList @('log', '-v', '-c', $rev) -WorkingDirectory $resolvedWorkDir -StdinText '' -TimeoutSeconds 30 -StderrEncoding ([System.Text.Encoding]::Default)
                $diffRes = Invoke-NativeProcess -BinaryPath $svnBin -ArgList @('diff', '-c', $rev) -WorkingDirectory $resolvedWorkDir -StdinText '' -TimeoutSeconds 60 -StderrEncoding ([System.Text.Encoding]::Default)
                if ($logRes.exit_code -ne 0 -or $diffRes.exit_code -ne 0) {
                    $svnErr = ("log exit=$($logRes.exit_code): $($logRes.stderr.Trim()); diff exit=$($diffRes.exit_code): $($diffRes.stderr.Trim())").Trim()
                    Fail-Json -Message "Failed to fetch SVN revision r${rev}: $svnErr" -ExitCode 1
                }
                $diffText = $diffRes.stdout
                if ($diffText.Length -gt $maxDiffChars) {
                    $diffText = $diffText.Substring(0, $maxDiffChars) + "`n... [diff truncated at $maxDiffChars chars; inspect files directly in workspace]"
                }
                $contextBlock = "`n## SVN Revision r$rev Log`n``````text`n$($logRes.stdout.Trim())`n```````n`n## SVN Revision r$rev Diff`n``````diff`n$($diffText.Trim())`n```````n"
            } else {
                $stRes = Invoke-NativeProcess -BinaryPath $svnBin -ArgList @('status') -WorkingDirectory $resolvedWorkDir -StdinText '' -TimeoutSeconds 30 -StderrEncoding ([System.Text.Encoding]::Default)
                $diffRes = Invoke-NativeProcess -BinaryPath $svnBin -ArgList @('diff') -WorkingDirectory $resolvedWorkDir -StdinText '' -TimeoutSeconds 60 -StderrEncoding ([System.Text.Encoding]::Default)
                if ($stRes.exit_code -ne 0 -or $diffRes.exit_code -ne 0) {
                    $svnErr = ("svn status exit=$($stRes.exit_code) stderr=$($stRes.stderr.Trim()); svn diff exit=$($diffRes.exit_code) stderr=$($diffRes.stderr.Trim())")
                    $warnings.Add("SVN CLI returned an error while collecting uncommitted diff ($svnErr); Codex will inspect workspace files directly.")
                    $contextBlock = "`nWARNING: Failed to collect SVN status/diff ($svnErr). Do NOT assume there are no changes — inspect workspace files directly in read-only mode and report if SVN metadata needs attention (e.g., svn upgrade).`n"
                } else {
                    $diffText = $diffRes.stdout
                    if ($diffText.Length -gt $maxDiffChars) {
                        $diffText = $diffText.Substring(0, $maxDiffChars) + "`n... [diff truncated at $maxDiffChars chars; inspect files directly in workspace]"
                    }
                    $contextBlock = "`n## SVN Status`n``````text`n$($stRes.stdout.Trim())`n```````n`n## SVN Uncommitted Diff`n``````diff`n$($diffText.Trim())`n```````n"
                    $contextBlock += "`nAlso inspect any untracked (? status) files listed in SVN Status directly in the workspace.`n"
                }
            }
        } else {
            if (-not [string]::IsNullOrWhiteSpace($CommitSha)) {
                Fail-Json -Message "Review option -CommitSha <revision> on an SVN working copy requires the svn CLI (not found in PATH or standard TortoiseSVN locations)." -ExitCode 2
            }
            $warnings.Add('SVN working copy detected, but svn CLI was not found in PATH or standard TortoiseSVN paths; Codex will inspect workspace files directly in read-only mode.')
            $contextBlock = "`nNote: This is an SVN working copy, but the svn CLI is not installed on this machine. Inspect the relevant workspace files directly in read-only mode.`n"
        }
    } else {
        $contextBlock = "`nNote: This directory is not under Git or SVN. Inspect the workspace files directly in read-only mode.`n"
    }

    if ([string]::IsNullOrWhiteSpace($promptText)) {
        $promptText = $reviewHeader + $contextBlock
    } else {
        $promptText = $reviewHeader + "`n## Custom Review Instructions`n" + $promptText + "`n" + $contextBlock
    }
    $effectiveMode = 'review-via-exec'
} elseif ($Mode -eq 'exec') {
    $caps = Probe-HelpCapabilities -BinaryPath $found.path -SubcommandArgs @('exec') -WorkingDirectory $resolvedWorkDir
    $argsList.Add('-C')
    $argsList.Add($resolvedWorkDir)
    if ($caps.has_sandbox) {
        $argsList.Add('--sandbox')
        $argsList.Add($Sandbox)
    } elseif ($caps.has_config) {
        $argsList.Add('-c')
        $argsList.Add("sandbox_mode=`"$Sandbox`"")
    }
    if ($caps.has_color) {
        $argsList.Add('--color')
        $argsList.Add('never')
    }
} elseif ($Mode -eq 'resume') {
    $caps = Probe-HelpCapabilities -BinaryPath $found.path -SubcommandArgs @('exec', 'resume') -WorkingDirectory $resolvedWorkDir
    $argsList.Add('resume')
    if ($caps.has_sandbox) {
        $argsList.Add('--sandbox')
        $argsList.Add($Sandbox)
    } elseif ($caps.has_config) {
        $argsList.Add('-c')
        $argsList.Add("sandbox_mode=`"$Sandbox`"")
    }
    if ($LastSession) {
        $argsList.Add('--last')
    } elseif (-not [string]::IsNullOrWhiteSpace($SessionId)) {
        # SessionId positional argument is added right before prompt
    } else {
        Fail-Json -Message "Mode 'resume' requires -SessionId <id> or -LastSession." -ExitCode 2
    }
} elseif ($Mode -eq 'review') {
    $Sandbox = 'read-only'
    $caps = Probe-HelpCapabilities -BinaryPath $found.path -SubcommandArgs @('exec', 'review') -WorkingDirectory $resolvedWorkDir
    $argsList.Add('review')
    if ($Uncommitted) {
        $argsList.Add('--uncommitted')
    }
    if (-not [string]::IsNullOrWhiteSpace($BaseBranch)) {
        $argsList.Add('--base')
        $argsList.Add($BaseBranch)
    }
    if (-not [string]::IsNullOrWhiteSpace($CommitSha)) {
        $argsList.Add('--commit')
        $argsList.Add($CommitSha)
    }
}

# Adaptive non-interactive approval & Windows sandbox flags
if ($caps.has_ask_for_approval) {
    $argsList.Add('--ask-for-approval')
    $argsList.Add('never')
} elseif ($caps.has_approval_policy) {
    $argsList.Add('--approval-policy')
    $argsList.Add('never')
} elseif ($caps.has_config) {
    $argsList.Add('-c')
    $argsList.Add('approval_policy="never"')
} else {
    $warnings.Add('Could not detect --ask-for-approval, --approval-policy, or -c/--config on this Codex CLI; relying on Codex default approval settings.')
}

if (-not $UseElevatedSandbox -and $Sandbox -ne 'danger-full-access' -and $caps.has_config) {
    $argsList.Add('-c')
    $argsList.Add('windows.sandbox="unelevated"')
}

if (-not [string]::IsNullOrWhiteSpace($passModel)) {
    $argsList.Add('-m')
    $argsList.Add($passModel)
}
if (-not [string]::IsNullOrWhiteSpace($passEffort)) {
    if ($caps.has_reasoning_effort) {
        $argsList.Add('--reasoning-effort')
        $argsList.Add($passEffort)
    } elseif ($caps.has_config) {
        $argsList.Add('-c')
        $argsList.Add("model_reasoning_effort=`"$passEffort`"")
    } else {
        $warnings.Add("Codex CLI does not advertise --reasoning-effort or -c/--config; ignoring reasoning effort '$passEffort'.")
    }
}
if ($effectiveSkipGitCheck -and $caps.has_skip_git_check) {
    $argsList.Add('--skip-git-repo-check')
}
if ($Ephemeral -and $caps.has_ephemeral) {
    $argsList.Add('--ephemeral')
}
if ($Images.Count -gt 0) {
    if (-not $caps.has_image -or $effectiveMode -eq 'review') {
        $warnings.Add('Current Codex subcommand does not support -Images; ignoring image attachments.')
    } else {
        foreach ($img in $Images) {
            if (-not [string]::IsNullOrWhiteSpace($img)) {
                $argsList.Add('-i')
                $argsList.Add($img)
            }
        }
    }
}

if ($caps.has_json) {
    $argsList.Add('--json')
}
if ($caps.has_output_last_msg) {
    $argsList.Add('-o')
    $argsList.Add($OutputFile)
}

foreach ($ea in $ExtraArgs) {
    if ($null -ne $ea -and $ea.Length -gt 0) {
        $argsList.Add($ea)
    }
}

# Positional arguments
if ($Mode -eq 'resume' -and -not $LastSession) {
    $argsList.Add($SessionId)
}
if ($null -ne $promptText -and $promptText.Length -gt 0) {
    $argsList.Add('-')
}

$extraPaths = @()
if ($svnBin) {
    $svnDir = Split-Path -Path $svnBin -Parent
    if ($svnDir) { $extraPaths += $svnDir }
}

$startTime = Get-Date
$res = Invoke-NativeProcess -BinaryPath $found.path -ArgList $argsList.ToArray() -WorkingDirectory $resolvedWorkDir -StdinText $promptText -TimeoutSeconds $TimeoutSec -ExtraPathDirs $extraPaths
$durationSec = [Math]::Round(((Get-Date) - $startTime).TotalSeconds, 2)

# Persist raw JSONL log if requested
if (-not [string]::IsNullOrWhiteSpace($JsonLogFile)) {
    $logParent = Split-Path -Path $JsonLogFile -Parent
    if ($logParent -and -not (Test-Path -LiteralPath $logParent)) {
        New-Item -ItemType Directory -Path $logParent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($JsonLogFile, $res.stdout, $utf8NoBom)
}

# Schema-resilient JSONL parser
$threadId = if ($Mode -eq 'resume' -and -not [string]::IsNullOrWhiteSpace($SessionId)) { $SessionId } else { $null }
$commandsExecuted = 0
$usage = $null
$errors = New-Object System.Collections.Generic.List[string]
$turnFailed = $false
$lastAgentMessage = $null
$sawJsonEvents = $false

foreach ($line in ($res.stdout -split "`r?`n")) {
    $trimmed = $line.Trim()
    if (-not $trimmed.StartsWith('{')) { continue }
    try {
        $ev = $trimmed | ConvertFrom-Json
        $sawJsonEvents = $true

        if ([string]::IsNullOrWhiteSpace($threadId)) {
            foreach ($idKey in @('thread_id', 'session_id', 'conversation_id')) {
                if ($ev.PSObject.Properties[$idKey] -and -not [string]::IsNullOrWhiteSpace([string]$ev.$idKey)) {
                    $threadId = [string]$ev.$idKey
                    break
                }
            }
            if ([string]::IsNullOrWhiteSpace($threadId) -and $ev.PSObject.Properties['thread'] -and $ev.thread -and $ev.thread.PSObject.Properties['id']) {
                $threadId = [string]$ev.thread.id
            } elseif ([string]::IsNullOrWhiteSpace($threadId) -and $ev.PSObject.Properties['session'] -and $ev.session -and $ev.session.PSObject.Properties['id']) {
                $threadId = [string]$ev.session.id
            }
        }

        $evType = if ($ev.PSObject.Properties['type']) { [string]$ev.type } else { '' }
        if ($evType -eq 'item.completed' -and $ev.PSObject.Properties['item'] -and $ev.item) {
            $itemType = if ($ev.item.PSObject.Properties['type']) { [string]$ev.item.type } else { '' }
            if ($itemType -in @('command_execution', 'shell_call', 'tool_call')) {
                $commandsExecuted++
            } elseif ($itemType -in @('agent_message', 'assistant_message', 'message')) {
                if ($ev.item.PSObject.Properties['text'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.item.text)) {
                    $lastAgentMessage = [string]$ev.item.text
                } elseif ($ev.item.PSObject.Properties['content'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.item.content)) {
                    $lastAgentMessage = [string]$ev.item.content
                }
            }
        } elseif ($evType -in @('turn.completed', 'session.completed', 'run.completed') -and $ev.PSObject.Properties['usage']) {
            $usage = $ev.usage
        } elseif ($evType -eq 'error' -and $ev.PSObject.Properties['message']) {
            $errors.Add([string]$ev.message)
        } elseif ($evType -in @('turn.failed', 'session.failed', 'run.failed')) {
            $turnFailed = $true
            if ($ev.PSObject.Properties['error'] -and $ev.error -and $ev.error.PSObject.Properties['message']) {
                $errors.Add([string]$ev.error.message)
            } elseif ($ev.PSObject.Properties['message']) {
                $errors.Add([string]$ev.message)
            } else {
                $errors.Add("Codex $evType event received.")
            }
        }
    } catch {}
}

$outputText = $null
if (Test-Path -LiteralPath $OutputFile) {
    $outputText = [System.IO.File]::ReadAllText($OutputFile, $utf8NoBom).Trim()
    if ($tempOutputCreated) {
        Remove-Item -LiteralPath $OutputFile -Force -ErrorAction SilentlyContinue
    }
}
$reportedOutputFile = if ($tempOutputCreated) { $null } else { $OutputFile }
if ([string]::IsNullOrWhiteSpace($outputText) -and -not [string]::IsNullOrWhiteSpace($lastAgentMessage)) {
    $outputText = $lastAgentMessage.Trim()
} elseif ([string]::IsNullOrWhiteSpace($outputText) -and -not $sawJsonEvents -and -not [string]::IsNullOrWhiteSpace($res.stdout)) {
    $outputText = $res.stdout.Trim()
}

$stderrTrimmed = if ($res.stderr) { $res.stderr.Trim() } else { '' }
$isOk = ($res.exit_code -eq 0 -and -not $res.timed_out -and -not $turnFailed)
$summary = [ordered]@{
    ok                              = $isOk
    mode                            = $Mode
    effective_mode                  = $effectiveMode
    effective_model                 = $effModel
    effective_model_source          = $effModelSource
    effective_reasoning_effort      = $effEffort
    effective_reasoning_source      = $effEffortSource
    vcs                             = $vcsType
    vcs_root                        = $vcsInfo.root
    skip_git_check                  = $effectiveSkipGitCheck
    exit_code                       = if ($turnFailed -and $res.exit_code -eq 0) { 1 } else { $res.exit_code }
    timed_out                       = $res.timed_out
    duration_sec                    = $durationSec
    codex_bin                       = $found.path
    workdir                         = $resolvedWorkDir
    sandbox                         = $Sandbox
    thread_id                       = $threadId
    commands_executed               = $commandsExecuted
    output_file                     = $reportedOutputFile
    json_log_file                   = if ([string]::IsNullOrWhiteSpace($JsonLogFile)) { $null } else { $JsonLogFile }
    last_message                    = $outputText
    usage                           = $usage
    warnings                        = $warnings.ToArray()
    errors                          = $errors.ToArray()
    stderr                          = if ($stderrTrimmed.Length -gt 2000) { $stderrTrimmed.Substring(0, 2000) + '... [truncated]' } else { $stderrTrimmed }
}

$summary | ConvertTo-Json -Depth 6
if (-not $summary.ok) {
    exit ([Math]::Max(1, [int]$summary.exit_code))
}
exit 0
