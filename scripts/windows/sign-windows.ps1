#Requires -Version 7
<#
Windows Authenticode signing and verification helper for release.yml (WIN-CODESIGN-1).

Modes:
  InitCache    Create owner-only signing cache directory with SID-based ACL (no secrets).
  SignFiles    Validate signing env/vars, sign each target via JDK 21 @argfile + jsign.jar,
               and verify each target via Verify-SignedFile.
  VerifyFiles  Verify each target via signtool.exe (/all /pa /tw /v) and Get-AuthenticodeSignature
               against WIN_SIGN_CERT_SHA1 (or -ExpectedThumbprint). No signing secrets.
  WipeCache    Safely remove all 7 candidate jsign cache directories (refusing reparse points)
               and assert none remain.

Dot-sourcing this script imports all helper functions without running the CLI entrypoint.
#>
[CmdletBinding()]
param(
    [ValidateSet('', 'InitCache', 'SignFiles', 'VerifyFiles', 'WipeCache')][string]$Mode = '',
    [string]$JsignJar = '',
    [string]$CacheDir = '',
    [string[]]$Files = @(),
    [string]$ExpectedThumbprint = '',
    [AllowNull()][AllowEmptyString()][string]$ProgramName,
    [switch]$WipeCacheOnExit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-RawEnvSafe {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][AllowEmptyString()][string]$Value
    )
    if ($null -eq $Value) { return }
    if ($Value -cmatch "[\r\n\0]") {
        throw "error: $Name contains disallowed control characters (CR/LF/NUL)"
    }
}

function Write-WorkflowMask {
    param(
        [AllowNull()][AllowEmptyString()][string]$Value,
        [AllowNull()][IO.TextWriter]$Writer = $null
    )
    if ([string]::IsNullOrEmpty($Value)) { return }
    if ($Value -cmatch "[\r\n\0]") {
        throw 'error: refusing to emit workflow mask containing CR/LF/NUL'
    }
    $encoded = $Value.Replace('%', '%25')
    if ($null -eq $Writer) {
        [Console]::Out.WriteLine("::add-mask::$encoded")
        [Console]::Out.Flush()
    } else {
        $Writer.WriteLine("::add-mask::$encoded")
        $Writer.Flush()
    }
}

function Remove-SecretFromText {
    param(
        [AllowNull()][AllowEmptyString()][string]$Text,
        [AllowNull()][string[]]$Secrets
    )
    if ([string]::IsNullOrEmpty($Text) -or $null -eq $Secrets -or $Secrets.Count -eq 0) {
        return $Text
    }
    $clean = $Text
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $unique = [Collections.Generic.List[string]]::new()
    foreach ($s in $Secrets) {
        if (-not [string]::IsNullOrEmpty($s) -and $seen.Add($s)) {
            $unique.Add($s)
        }
    }
    $ordered = @($unique | Sort-Object -Property Length -Descending)
    foreach ($secret in $ordered) {
        $pattern = [regex]::Escape($secret)
        $clean = [regex]::Replace($clean, $pattern, '[REDACTED]', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }
    return $clean
}

function Clear-SigningEnvironment {
    foreach ($varName in @(
        'WIN_SIGN_EMAIL',
        'WIN_SIGN_TOTP_SECRET',
        'WIN_SIGN_CARD',
        'WIN_SIGN_STOREPASS',
        'WIN_SIGN_PROGRAM_NAME_B64',
        'JAVA_TOOL_OPTIONS',
        '_JAVA_OPTIONS',
        'JDK_JAVA_OPTIONS',
        '_JAVA_LAUNCHER_DEBUG',
        'CLASSPATH'
    )) {
        Remove-Item -LiteralPath "Env:$varName" -ErrorAction SilentlyContinue
    }
}

function Test-ValidatedProgramName {
    param(
        [AllowNull()][AllowEmptyString()][string]$ProgramName
    )
    if ($null -eq $ProgramName -or [string]::IsNullOrWhiteSpace($ProgramName)) {
        throw 'error: ProgramName must not be null, empty, or whitespace-only'
    }
    if ($ProgramName.Length -lt 1 -or $ProgramName.Length -gt 128) {
        throw "error: ProgramName length must be between 1 and 128 UTF-16 code units (got $($ProgramName.Length))"
    }
    if ($ProgramName.StartsWith('-')) {
        throw 'error: ProgramName must not start with a hyphen (-)'
    }
    foreach ($c in $ProgramName.ToCharArray()) {
        [int]$code = [int]$c
        if ($code -lt 0x20 -or $code -eq 0x7F -or ($code -ge 0x80 -and $code -le 0x9F)) {
            throw 'error: ProgramName contains disallowed control character'
        }
        if ([char]::IsSurrogate($c)) {
            throw 'error: ProgramName contains disallowed UTF-16 surrogate character'
        }
        if ($code -eq 0x2028 -or $code -eq 0x2029 -or [Globalization.CharUnicodeInfo]::GetUnicodeCategory($c) -eq [Globalization.UnicodeCategory]::Format) {
            throw 'error: ProgramName contains disallowed line/paragraph separator or Unicode format character'
        }
    }
    return $ProgramName
}

function ConvertTo-ProgramNameBase64 {
    param(
        [AllowNull()][AllowEmptyString()][string]$ProgramName
    )
    $validated = Test-ValidatedProgramName -ProgramName $ProgramName
    [byte[]]$utf8Bytes = [Text.UTF8Encoding]::new($false).GetBytes($validated)
    return [Convert]::ToBase64String($utf8Bytes)
}

function Resolve-JsignNameLauncherPath {
    param(
        [AllowNull()][AllowEmptyString()][string]$LauncherPath = ''
    )
    $candidate = if ([string]::IsNullOrWhiteSpace($LauncherPath)) {
        Join-Path $PSScriptRoot 'JsignNameLauncher.java'
    } else {
        $LauncherPath
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "error: JsignNameLauncher.java not found: $candidate"
    }
    if (Test-IsReparsePoint -Path $candidate) {
        throw "error: refusing to use reparse point as JsignNameLauncher.java: $candidate"
    }
    $resolved = (Resolve-Path -LiteralPath $candidate).Path
    if (Test-IsReparsePoint -Path $resolved) {
        throw "error: refusing to use reparse point as JsignNameLauncher.java: $resolved"
    }
    if ($resolved -cnotmatch '^[\x20-\x7E]+$') {
        throw 'error: JsignNameLauncher path must contain only printable 7-bit ASCII characters'
    }
    if ($resolved.StartsWith('-')) {
        throw 'error: JsignNameLauncher path must not start with a hyphen (-)'
    }
    if (-not $resolved.EndsWith('.java', [StringComparison]::Ordinal)) {
        throw 'error: JsignNameLauncher path must end with .java (case-sensitive)'
    }
    return $resolved
}

function Test-ValidatedStoreType {
    param([AllowNull()][AllowEmptyString()][string]$StoreType)
    if ([string]::IsNullOrEmpty($StoreType)) {
        throw 'error: WIN_SIGN_STORETYPE is empty'
    }
    Assert-RawEnvSafe -Name 'WIN_SIGN_STORETYPE' -Value $StoreType
    if ($StoreType -cnotmatch '^[A-Z][A-Z0-9_]{2,31}$') {
        throw 'error: WIN_SIGN_STORETYPE must match ^[A-Z][A-Z0-9_]{2,31}$'
    }
    return $StoreType
}

function Test-ValidatedThumbprint {
    param([AllowNull()][AllowEmptyString()][string]$Thumbprint)
    if ([string]::IsNullOrEmpty($Thumbprint)) {
        throw 'error: WIN_SIGN_CERT_SHA1 is empty'
    }
    Assert-RawEnvSafe -Name 'WIN_SIGN_CERT_SHA1' -Value $Thumbprint
    if ($Thumbprint -cnotmatch '^[0-9A-Fa-f]{40}$') {
        throw 'error: WIN_SIGN_CERT_SHA1 must be exactly 40 hexadecimal characters'
    }
    return $Thumbprint.ToUpperInvariant()
}

function Test-ValidatedTsaUrls {
    param([AllowNull()][AllowEmptyString()][string]$RawUrls)
    if ([string]::IsNullOrEmpty($RawUrls)) {
        throw 'error: WIN_SIGN_TSA_URLS is empty'
    }
    Assert-RawEnvSafe -Name 'WIN_SIGN_TSA_URLS' -Value $RawUrls
    if ($RawUrls -match '\s' -or $RawUrls -cmatch '[\x00-\x1F\x7F]') {
        throw 'error: WIN_SIGN_TSA_URLS must not contain whitespace or control characters'
    }
    $parts = @($RawUrls.Split(','))
    if ($parts.Count -lt 1 -or $parts.Count -gt 4) {
        throw "error: WIN_SIGN_TSA_URLS must contain between 1 and 4 comma-separated URLs (got $($parts.Count))"
    }
    $validated = [Collections.Generic.List[string]]::new()
    foreach ($u in $parts) {
        if ([string]::IsNullOrEmpty($u)) {
            throw 'error: WIN_SIGN_TSA_URLS contains an empty entry'
        }
        if ($u.StartsWith('-')) {
            throw 'error: WIN_SIGN_TSA_URLS entry must not start with a flag prefix'
        }
        if ($u -cnotmatch '^https?://') {
            throw 'error: WIN_SIGN_TSA_URLS entry must use lowercase http:// or https:// scheme'
        }
        if ($u -cmatch '[@?#\\]') {
            throw 'error: WIN_SIGN_TSA_URLS entry contains disallowed URL component (@, ?, #, or backslash)'
        }
        if ($u -cnotmatch '^https?://[A-Za-z0-9.-]+(?::(?:80|443))?(?:/[A-Za-z0-9._~/-]*)?$') {
            throw 'error: WIN_SIGN_TSA_URLS entry does not match strict domain-only URL syntax'
        }
        [Uri]$uri = $null
        if (-not [Uri]::TryCreate($u, [UriKind]::Absolute, [ref]$uri)) {
            throw 'error: WIN_SIGN_TSA_URLS entry is not a valid absolute URI'
        }
        if ($uri.Scheme -cnotin @('http', 'https')) {
            throw 'error: WIN_SIGN_TSA_URLS entry scheme must be http or https'
        }
        if (-not $uri.IsDefaultPort) {
            throw 'error: WIN_SIGN_TSA_URLS entry must use the default port for its scheme'
        }
        if (-not [string]::IsNullOrEmpty($uri.UserInfo) -or -not [string]::IsNullOrEmpty($uri.Query) -or -not [string]::IsNullOrEmpty($uri.Fragment)) {
            throw 'error: WIN_SIGN_TSA_URLS entry must not include userinfo, query, or fragment'
        }
        if ($uri.HostNameType -ne [UriHostNameType]::Dns) {
            throw 'error: WIN_SIGN_TSA_URLS entry must use a DNS hostname, not an IP literal'
        }
        $hostLower = $uri.IdnHost.ToLowerInvariant()
        [Net.IPAddress]$parsedIp = $null
        if ([Net.IPAddress]::TryParse($hostLower, [ref]$parsedIp)) {
            throw 'error: WIN_SIGN_TSA_URLS entry must not be an IP address'
        }
        if ($hostLower -ceq 'localhost' -or $hostLower.EndsWith('.localhost') -or $hostLower.EndsWith('.local') -or $hostLower.EndsWith('.internal')) {
            throw 'error: WIN_SIGN_TSA_URLS entry hostname is in a forbidden local/internal domain'
        }
        if ($hostLower -cnotmatch '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\.[a-z]{2,63}$') {
            throw 'error: WIN_SIGN_TSA_URLS entry hostname must be a valid domain with an alphabetic TLD'
        }
        if ($u -cmatch '(^|/)\.\.(/|$)' -or $uri.AbsolutePath -cmatch '(^|/)\.\.(/|$)') {
            throw 'error: WIN_SIGN_TSA_URLS entry path must not contain .. segments'
        }
        $validated.Add($u)
    }
    return ($validated -join ',')
}

function Read-SigningConfig {
    param(
        [AllowNull()][IO.TextWriter]$MaskWriter = $null
    )
    $rawEmail = $env:WIN_SIGN_EMAIL
    $rawSeed = $env:WIN_SIGN_TOTP_SECRET
    $rawCard = $env:WIN_SIGN_CARD
    $rawCertSha1 = $env:WIN_SIGN_CERT_SHA1
    $rawStoreType = $env:WIN_SIGN_STORETYPE
    $rawTsaUrls = $env:WIN_SIGN_TSA_URLS

    # Clear raw secret and JVM injection env vars immediately before any validation can throw.
    Clear-SigningEnvironment

    # Step 1: Reject CR/LF/NUL on raw inputs BEFORE emitting any ::add-mask:: command.
    Assert-RawEnvSafe -Name 'WIN_SIGN_EMAIL' -Value $rawEmail
    Assert-RawEnvSafe -Name 'WIN_SIGN_TOTP_SECRET' -Value $rawSeed
    Assert-RawEnvSafe -Name 'WIN_SIGN_CARD' -Value $rawCard
    Assert-RawEnvSafe -Name 'WIN_SIGN_CERT_SHA1' -Value $rawCertSha1
    Assert-RawEnvSafe -Name 'WIN_SIGN_STORETYPE' -Value $rawStoreType
    Assert-RawEnvSafe -Name 'WIN_SIGN_TSA_URLS' -Value $rawTsaUrls

    # Step 2: Emit ::add-mask:: immediately for all secret forms before any further processing.
    $maskList = [Collections.Generic.List[string]]::new()
    $seedNorm = if ($null -ne $rawSeed) { ($rawSeed -replace '[ \t-]+', '').ToUpperInvariant() } else { '' }
    $emailEsc = if (-not [string]::IsNullOrEmpty($rawEmail)) { [Uri]::EscapeDataString($rawEmail) } else { '' }
    $storepass = if (-not [string]::IsNullOrEmpty($rawEmail) -and -not [string]::IsNullOrEmpty($seedNorm)) { "$rawEmail|$seedNorm" } else { '' }

    foreach ($secretCandidate in @($rawSeed, $seedNorm, $rawEmail, $emailEsc, $storepass, $rawCard)) {
        if (-not [string]::IsNullOrEmpty($secretCandidate) -and -not $maskList.Contains($secretCandidate)) {
            Write-WorkflowMask -Value $secretCandidate -Writer $MaskWriter
            $maskList.Add($secretCandidate)
        }
    }

    # Step 3: Enforce strict formats (never interpolating secret values into error messages).
    if ([string]::IsNullOrEmpty($rawEmail) -or $rawEmail -cnotmatch '^[^|\s\x00-\x1F\x7F]+@[^|\s\x00-\x1F\x7F]+$') {
        throw 'error: WIN_SIGN_EMAIL is empty or does not match required email format'
    }
    if ([string]::IsNullOrEmpty($seedNorm) -or $seedNorm -cnotmatch '^[A-Z2-7]{16,}={0,6}$') {
        throw 'error: WIN_SIGN_TOTP_SECRET is empty or is not a valid Base32 secret'
    }
    $certSha1 = Test-ValidatedThumbprint -Thumbprint $rawCertSha1
    $storeType = Test-ValidatedStoreType -StoreType $rawStoreType
    $tsaUrls = Test-ValidatedTsaUrls -RawUrls $rawTsaUrls

    $card = $null
    if (-not [string]::IsNullOrEmpty($rawCard)) {
        if ($rawCard -cnotmatch '^[0-9]{16}$') {
            throw 'error: WIN_SIGN_CARD must be exactly 16 ASCII digits when provided'
        }
        $card = $rawCard
    }

    return [pscustomobject]@{
        Email     = $rawEmail
        SeedNorm  = $seedNorm
        StorePass = "$rawEmail|$seedNorm"
        CertSha1  = $certSha1
        Card      = $card
        StoreType = $storeType
        TsaUrls   = $tsaUrls
        Secrets   = $maskList.ToArray()
    }
}

function Format-JavaArgFileToken {
    param([Parameter(Mandatory)][string]$Token)
    if ($Token -cmatch "[\r\n\0]") {
        throw 'error: @argfile token contains disallowed CR/LF/NUL'
    }
    # JDK JEP 293: inside double quotes, backslash is an escape character (\ -> \\, " -> \").
    $escaped = $Token.Replace('\', '\\').Replace('"', '\"')
    return '"' + $escaped + '"'
}

function New-JsignArgFile {
    param(
        [Parameter(Mandatory)][string]$CacheDir,
        [Parameter(Mandatory)][string]$JsignJar,
        [Parameter(Mandatory)][pscustomobject]$Config,
        [Parameter(Mandatory)][string[]]$TargetFiles,
        [AllowNull()][AllowEmptyString()][string]$LauncherPath = ''
    )
    if ($TargetFiles.Count -lt 1) {
        throw 'error: New-JsignArgFile requires at least one target file'
    }
    $tokens = [Collections.Generic.List[string]]::new()
    $tokens.Add("-Djsign.cachedir=$CacheDir")
    if ([string]::IsNullOrEmpty($LauncherPath)) {
        $tokens.Add('-jar')
        $tokens.Add($JsignJar)
    } else {
        if ($JsignJar -cnotmatch '^[\x20-\x7E]+$' -or $JsignJar.StartsWith('-')) {
            throw 'error: JsignJar path must be printable 7-bit ASCII and must not start with a hyphen (-)'
        }
        if ($JsignJar.Contains([IO.Path]::PathSeparator) -or $JsignJar.Contains(';') -or $JsignJar.Contains('*')) {
            throw 'error: JsignJar path contains disallowed classpath separator or asterisk (*)'
        }
        if ($JsignJar.Contains(':')) {
            if ($JsignJar -cnotmatch '^[A-Za-z]:\\' -or $JsignJar.IndexOf(':', 2) -ge 0) {
                throw 'error: JsignJar path contains disallowed colon outside Windows drive prefix'
            }
        }
        if ($LauncherPath -cnotmatch '^[\x20-\x7E]+$' -or $LauncherPath.StartsWith('-') -or -not $LauncherPath.EndsWith('.java', [StringComparison]::Ordinal)) {
            throw 'error: LauncherPath must be printable 7-bit ASCII, not start with a hyphen (-), and end with .java'
        }
        $tokens.Add('-cp')
        $tokens.Add($JsignJar)
        $tokens.Add('--source')
        $tokens.Add('21')
        $tokens.Add($LauncherPath)
    }
    $tokens.Add('--storetype')
    $tokens.Add($Config.StoreType)
    $tokens.Add('--storepass')
    $tokens.Add('env:WIN_SIGN_STOREPASS')
    $tokens.Add('--alias')
    $tokens.Add($Config.CertSha1)
    if (-not [string]::IsNullOrEmpty($Config.Card)) {
        $tokens.Add('--keystore')
        $tokens.Add($Config.Card)
    }
    $tokens.Add('--alg')
    $tokens.Add('SHA-256')
    $tokens.Add('--tsmode')
    $tokens.Add('RFC3161')
    $tokens.Add('--tsaurl')
    $tokens.Add($Config.TsaUrls)
    foreach ($f in $TargetFiles) {
        if ($f.StartsWith('-')) {
            throw "error: target file path must not start with '-': $f"
        }
        $tokens.Add($f)
    }

    $lines = [Collections.Generic.List[string]]::new()
    foreach ($t in $tokens) {
        $lines.Add((Format-JavaArgFileToken -Token $t))
    }
    $argFile = Join-Path $CacheDir ('jsign-' + [Guid]::NewGuid().ToString('N') + '.args')
    [IO.File]::WriteAllText($argFile, ($lines -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
    return $argFile
}

function Test-IsReparsePoint {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $attrs = [IO.File]::GetAttributes($Path)
    return (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Assert-TreeHasNoReparsePoints {
    param([Parameter(Mandatory)][string]$RootPath)
    if (-not (Test-Path -LiteralPath $RootPath)) { return }
    if (Test-IsReparsePoint -Path $RootPath) {
        throw "error: refusing to follow reparse point at $RootPath"
    }
    $attrs = [IO.File]::GetAttributes($RootPath)
    if (($attrs -band [IO.FileAttributes]::Directory) -eq 0) { return }
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push($RootPath)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
            if (Test-IsReparsePoint -Path $entry) {
                throw "error: refusing to follow nested reparse point at $entry"
            }
            $ea = [IO.File]::GetAttributes($entry)
            if (($ea -band [IO.FileAttributes]::Directory) -ne 0) {
                $stack.Push($entry)
            }
        }
    }
}

function Initialize-SigningCacheDir {
    param([Parameter(Mandatory)][string]$CacheDir)
    if ([string]::IsNullOrWhiteSpace($CacheDir)) {
        throw 'error: CacheDir must not be empty'
    }
    $full = [IO.Path]::GetFullPath($CacheDir)
    if (Test-Path -LiteralPath $full) {
        Assert-TreeHasNoReparsePoints -RootPath $full
        Remove-Item -LiteralPath $full -Recurse -Force
    }
    New-Item -ItemType Directory -Path $full -Force | Out-Null
    if (Test-IsReparsePoint -Path $full) {
        throw "error: created cache directory is unexpectedly a reparse point: $full"
    }
    if ($IsWindows) {
        $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        if ($userSid -cnotmatch '^S-1-[0-9-]+$') {
            throw 'error: could not resolve valid current user SID for cache ACL'
        }
        $global:LASTEXITCODE = 0
        $icaclsOut = @(& icacls $full /inheritance:r /grant:r "*${userSid}:(OI)(CI)F" /grant:r "*S-1-5-18:(OI)(CI)F" 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "error: icacls failed (exit $LASTEXITCODE) on ${full}: $($icaclsOut -join ' ')"
        }
    }
    return $full
}

function Get-CandidateCacheDirs {
    param([AllowNull()][AllowEmptyString()][string]$CacheDir = '')
    $raw = [Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($CacheDir)) {
        $raw.Add($CacheDir)
    } elseif (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        $raw.Add((Join-Path $env:RUNNER_TEMP 'jsign-cache'))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $raw.Add((Join-Path $env:LOCALAPPDATA 'cache\jsign'))
        $raw.Add((Join-Path $env:LOCALAPPDATA 'jsign'))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $raw.Add((Join-Path $env:USERPROFILE '.cache\jsign'))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $raw.Add((Join-Path $env:APPDATA 'jsign'))
    }
    $raw.Add((Join-Path (Get-Location).Path '.cache\jsign'))
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_WORKSPACE)) {
        $raw.Add((Join-Path $env:GITHUB_WORKSPACE '.cache\jsign'))
    }

    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $result = [Collections.Generic.List[string]]::new()
    foreach ($p in $raw) {
        $full = [IO.Path]::GetFullPath($p)
        if ($seen.Add($full)) {
            $result.Add($full)
        }
    }
    return $result.ToArray()
}

function Clear-SigningCacheDirs {
    param(
        [AllowNull()][AllowEmptyString()][string]$CacheDir = '',
        [AllowNull()][string[]]$CandidateDirs = $null
    )
    $dirs = @(if ($null -ne $CandidateDirs -and $CandidateDirs.Count -gt 0) {
        $CandidateDirs | ForEach-Object { [IO.Path]::GetFullPath($_) }
    } else {
        Get-CandidateCacheDirs -CacheDir $CacheDir
    })
    $errors = [Collections.Generic.List[string]]::new()
    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        try {
            Assert-TreeHasNoReparsePoints -RootPath $d
            Remove-Item -LiteralPath $d -Recurse -Force
        } catch {
            $errors.Add($_.Exception.Message)
        }
    }
    foreach ($d in $dirs) {
        if (Test-Path -LiteralPath $d) {
            $errors.Add("error: cache directory still exists after wipe: $d")
        }
    }
    if ($errors.Count -gt 0) {
        throw ($errors -join '; ')
    }
}

function Find-SignTool {
    param([AllowNull()][AllowEmptyString()][string]$KitsBinRoot = '')
    $root = $KitsBinRoot
    if ([string]::IsNullOrWhiteSpace($root)) {
        $pf86 = ${env:ProgramFiles(x86)}
        if ([string]::IsNullOrWhiteSpace($pf86)) {
            throw 'error: ProgramFiles(x86) is not set; cannot locate signtool.exe'
        }
        $root = Join-Path $pf86 'Windows Kits\10\bin'
    }
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw "error: Windows Kits bin directory not found: $root"
    }
    $verDirs = @(
        Get-ChildItem -LiteralPath $root -Directory |
            Where-Object { $_.Name -cmatch '^\d+\.\d+\.\d+\.\d+$' } |
            Sort-Object -Property { [version]$_.Name } -Descending
    )
    foreach ($dir in $verDirs) {
        $candidate = Join-Path $dir.FullName 'x64\signtool.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }
    throw "error: signtool.exe not found under $root"
}

function Test-SignToolVerifyOutput {
    param(
        [Parameter(Mandatory)][int]$ExitCode,
        [AllowNull()][AllowEmptyString()][string]$Output,
        [Parameter(Mandatory)][string]$ExpectedThumbprint,
        [Parameter(Mandatory)][string]$FileLabel
    )
    $want = Test-ValidatedThumbprint -Thumbprint $ExpectedThumbprint
    if ($ExitCode -ne 0) {
        throw "error: signtool verify failed for $FileLabel (exit $ExitCode)"
    }
    $norm = if ($null -eq $Output) { '' } else { ($Output -replace "`r`n", "`n") -replace "`r", "`n" }
    if ($norm -notmatch '(?m)^\s*Hash of file \(sha256\):\s*[0-9A-Fa-f]{64}\s*$') {
        throw "error: signtool verify output for $FileLabel is missing SHA-256 file digest"
    }
    if ($norm -notmatch '(?m)^\s*Signature Index:\s*0\b') {
        throw "error: signtool verify output for $FileLabel is missing Signature Index: 0"
    }
    if ($norm -match '(?m)^\s*Signature Index:\s*[1-9]\d*\b') {
        throw "error: signtool verify output for $FileLabel contains unexpected secondary signature (Signature Index >= 1)"
    }
    if ($norm -notmatch '(?m)^\s*The signature is timestamped:\s*\S+') {
        throw "error: signtool verify output for $FileLabel is missing timestamp confirmation"
    }
    if ($norm -notmatch '(?m)^\s*Timestamp Verified by:\s*$') {
        throw "error: signtool verify output for $FileLabel is missing Timestamp Verified by section"
    }
    $chainMatch = [regex]::Match(
        $norm,
        '(?ms)^\s*Signing Certificate Chain:\s*\n(?<chain>.*?)^\s*The signature is timestamped:'
    )
    if (-not $chainMatch.Success) {
        throw "error: signtool verify output for $FileLabel is missing Signing Certificate Chain section"
    }
    $chainHashes = @([regex]::Matches($chainMatch.Groups['chain'].Value, '(?m)^\s*SHA1 hash:\s*([0-9A-Fa-f]{40})\s*$'))
    if ($chainHashes.Count -lt 1) {
        throw "error: signtool verify output for $FileLabel has no SHA1 hash entries in Signing Certificate Chain"
    }
    $leafHash = $chainHashes[$chainHashes.Count - 1].Groups[1].Value.ToUpperInvariant()
    if ($leafHash -cne $want) {
        throw "error: signtool leaf signer SHA1 hash mismatch for $FileLabel (got $leafHash, expected $want)"
    }
}

function Test-AuthenticodeSignatureResult {
    param(
        [AllowNull()][object]$Signature,
        [Parameter(Mandatory)][string]$ExpectedThumbprint,
        [Parameter(Mandatory)][string]$FileLabel
    )
    $want = Test-ValidatedThumbprint -Thumbprint $ExpectedThumbprint
    if ($null -eq $Signature) {
        throw "error: Get-AuthenticodeSignature returned null for $FileLabel"
    }
    $statusStr = [string]$Signature.Status
    if ($statusStr -cne 'Valid') {
        throw "error: Get-AuthenticodeSignature status for $FileLabel is '$statusStr', expected 'Valid'"
    }
    if ($null -eq $Signature.SignerCertificate -or [string]::IsNullOrEmpty($Signature.SignerCertificate.Thumbprint)) {
        throw "error: Get-AuthenticodeSignature missing SignerCertificate for $FileLabel"
    }
    $gotThumb = $Signature.SignerCertificate.Thumbprint.ToUpperInvariant()
    if ($gotThumb -cne $want) {
        throw "error: Get-AuthenticodeSignature thumbprint mismatch for $FileLabel (got $gotThumb, expected $want)"
    }
    if ($null -eq $Signature.TimeStamperCertificate) {
        throw "error: Get-AuthenticodeSignature missing TimeStamperCertificate for $FileLabel"
    }
}

function Initialize-OpusAsn1Types {
    if (-not ('System.Security.Cryptography.Pkcs.SignedCms' -as [type])) {
        Add-Type -AssemblyName System.Security.Cryptography.Pkcs
    }
    if (-not ('System.Formats.Asn1.AsnReader' -as [type])) {
        Add-Type -AssemblyName System.Formats.Asn1
    }
}

function Initialize-Crypt32OpusNative {
    if (-not ('ShanjieWinSign.Crypt32OpusNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace ShanjieWinSign
{
    public static class Crypt32OpusNative
    {
        private const uint CERT_QUERY_OBJECT_FILE = 1u;
        private const uint CERT_QUERY_CONTENT_PKCS7_SIGNED_EMBED = 10u;
        private const uint CERT_QUERY_CONTENT_FLAG_PKCS7_SIGNED_EMBED = 0x00000400u;
        private const uint CERT_QUERY_FORMAT_BINARY = 1u;
        private const uint CERT_QUERY_FORMAT_FLAG_BINARY = 0x00000002u;
        private const uint CMSG_ENCODED_MESSAGE = 29u;
        private const uint MAX_CMS_BYTES = 16777216u;

        [DllImport("crypt32.dll", EntryPoint = "CryptQueryObject", ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CryptQueryObject(
            uint dwObjectType,
            [MarshalAs(UnmanagedType.LPWStr)] string pvObject,
            uint dwExpectedContentTypeFlags,
            uint dwExpectedFormatTypeFlags,
            uint dwFlags,
            out uint pdwMsgAndCertEncodingType,
            out uint pdwContentType,
            out uint pdwFormatType,
            out IntPtr phCertStore,
            out IntPtr phMsg,
            IntPtr ppvContext);

        [DllImport("crypt32.dll", EntryPoint = "CryptMsgGetParam", ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CryptMsgGetParam(
            IntPtr hCryptMsg,
            uint dwParamType,
            uint dwIndex,
            [Out] byte[] pvData,
            ref uint pcbData);

        [DllImport("crypt32.dll", EntryPoint = "CryptMsgClose", ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CryptMsgClose(IntPtr hCryptMsg);

        [DllImport("crypt32.dll", EntryPoint = "CertCloseStore", ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CertCloseStore(IntPtr hCertStore, uint dwFlags);

        public static byte[] ReadEmbeddedPkcs7(string filePath)
        {
            if (string.IsNullOrEmpty(filePath))
            {
                throw new ArgumentException("filePath must not be empty", "filePath");
            }
            uint encodingType = 0u;
            uint contentType = 0u;
            uint formatType = 0u;
            IntPtr hCertStore = IntPtr.Zero;
            IntPtr hMsg = IntPtr.Zero;
            try
            {
                bool ok = CryptQueryObject(
                    CERT_QUERY_OBJECT_FILE,
                    filePath,
                    CERT_QUERY_CONTENT_FLAG_PKCS7_SIGNED_EMBED,
                    CERT_QUERY_FORMAT_FLAG_BINARY,
                    0u,
                    out encodingType,
                    out contentType,
                    out formatType,
                    out hCertStore,
                    out hMsg,
                    IntPtr.Zero);
                if (!ok)
                {
                    int err = Marshal.GetLastWin32Error();
                    throw new InvalidOperationException("CryptQueryObject failed (Win32 error " + err + " / 0x" + err.ToString("X8") + ")");
                }
                if (contentType != CERT_QUERY_CONTENT_PKCS7_SIGNED_EMBED)
                {
                    throw new InvalidOperationException("Unexpected CryptQueryObject content type: " + contentType);
                }
                if (formatType != CERT_QUERY_FORMAT_BINARY)
                {
                    throw new InvalidOperationException("Unexpected CryptQueryObject format type: " + formatType);
                }
                if (hMsg == IntPtr.Zero)
                {
                    throw new InvalidOperationException("CryptQueryObject returned null HCRYPTMSG");
                }

                uint cbData = 0u;
                if (!CryptMsgGetParam(hMsg, CMSG_ENCODED_MESSAGE, 0u, null, ref cbData))
                {
                    int err = Marshal.GetLastWin32Error();
                    throw new InvalidOperationException("CryptMsgGetParam size query failed (Win32 error " + err + " / 0x" + err.ToString("X8") + ")");
                }
                if (cbData < 1u || cbData > MAX_CMS_BYTES)
                {
                    throw new InvalidOperationException("Embedded PKCS#7 size out of bounds: " + cbData);
                }

                byte[] buf = new byte[cbData];
                uint cbRead = cbData;
                if (!CryptMsgGetParam(hMsg, CMSG_ENCODED_MESSAGE, 0u, buf, ref cbRead))
                {
                    int err = Marshal.GetLastWin32Error();
                    throw new InvalidOperationException("CryptMsgGetParam read failed (Win32 error " + err + " / 0x" + err.ToString("X8") + ")");
                }
                if (cbRead != cbData)
                {
                    throw new InvalidOperationException("CryptMsgGetParam read length mismatch: got " + cbRead + ", expected " + cbData);
                }
                return buf;
            }
            finally
            {
                if (hMsg != IntPtr.Zero)
                {
                    CryptMsgClose(hMsg);
                }
                if (hCertStore != IntPtr.Zero)
                {
                    CertCloseStore(hCertStore, 0u);
                }
            }
        }
    }
}
'@
    }
}

function Get-SpcSpOpusProgramNameFromCmsBytes {
    param(
        [Parameter(Mandatory)][byte[]]$CmsBytes,
        [Parameter(Mandatory)][string]$ExpectedThumbprint
    )
    Initialize-OpusAsn1Types
    $want = Test-ValidatedThumbprint -Thumbprint $ExpectedThumbprint
    if ($null -eq $CmsBytes -or $CmsBytes.Length -lt 1) {
        throw 'error: embedded PKCS#7 CMS bytes are empty'
    }
    $cms = [Security.Cryptography.Pkcs.SignedCms]::new()
    $cms.Decode($CmsBytes)

    $contentOid = if ($null -ne $cms.ContentInfo -and $null -ne $cms.ContentInfo.ContentType) {
        $cms.ContentInfo.ContentType.Value
    } else {
        ''
    }
    if ($contentOid -cne '1.3.6.1.4.1.311.2.1.4') {
        throw "error: Authenticode CMS ContentType OID mismatch (got '$contentOid', expected '1.3.6.1.4.1.311.2.1.4')"
    }
    if ($cms.SignerInfos.Count -ne 1) {
        throw "error: expected exactly 1 CMS SignerInfo, found $($cms.SignerInfos.Count)"
    }
    $signer = $cms.SignerInfos[0]
    if ($null -eq $signer.Certificate -or [string]::IsNullOrEmpty($signer.Certificate.Thumbprint)) {
        throw 'error: CMS SignerInfo is missing embedded leaf certificate'
    }
    $gotThumb = $signer.Certificate.Thumbprint.ToUpperInvariant()
    if ($gotThumb -cne $want) {
        throw "error: CMS SignerInfo leaf certificate thumbprint mismatch (got $gotThumb, expected $want)"
    }
    foreach ($ua in $signer.UnsignedAttributes) {
        if ($null -ne $ua.Oid -and $ua.Oid.Value -ceq '1.3.6.1.4.1.311.2.4.1') {
            throw 'error: Authenticode CMS contains disallowed nested signature attribute (1.3.6.1.4.1.311.2.4.1)'
        }
    }

    $opusAttrs = [Collections.Generic.List[object]]::new()
    foreach ($sa in $signer.SignedAttributes) {
        if ($null -ne $sa.Oid -and $sa.Oid.Value -ceq '1.3.6.1.4.1.311.2.1.12') {
            $opusAttrs.Add($sa)
        }
    }
    if ($opusAttrs.Count -ne 1) {
        throw "error: expected exactly 1 SPC_SP_OPUS_INFO signed attribute (1.3.6.1.4.1.311.2.1.12), found $($opusAttrs.Count)"
    }
    $opusAttr = $opusAttrs[0]
    if ($opusAttr.Values.Count -ne 1) {
        throw "error: expected exactly 1 value in SPC_SP_OPUS_INFO signed attribute, found $($opusAttr.Values.Count)"
    }
    [byte[]]$rawAttrValue = $opusAttr.Values[0].RawData
    if ($null -eq $rawAttrValue -or $rawAttrValue.Length -lt 2) {
        throw 'error: SPC_SP_OPUS_INFO signed attribute DER value is empty'
    }

    $outerReader = [Formats.Asn1.AsnReader]::new([ReadOnlyMemory[byte]]::new($rawAttrValue), [Formats.Asn1.AsnEncodingRules]::DER)
    $seq = $outerReader.ReadSequence()
    if ($outerReader.HasData) {
        throw 'error: SPC_SP_OPUS_INFO contains trailing bytes after outer SEQUENCE'
    }

    $seenProgramName = $false
    $seenMoreInfo = $false
    $programName = $null
    while ($seq.HasData) {
        $tag = $seq.PeekTag()
        if ($tag.TagClass -ne [Formats.Asn1.TagClass]::ContextSpecific -or -not $tag.IsConstructed) {
            throw "error: SPC_SP_OPUS_INFO contains disallowed tag class=$($tag.TagClass) value=$($tag.TagValue) constructed=$($tag.IsConstructed)"
        }
        if ($tag.TagValue -eq 0) {
            if ($seenProgramName) {
                throw 'error: SPC_SP_OPUS_INFO contains duplicate programName [0] field'
            }
            if ($seenMoreInfo) {
                throw 'error: SPC_SP_OPUS_INFO programName [0] must appear before moreInfo [1]'
            }
            $seenProgramName = $true
            $progReader = $seq.ReadSequence($tag)
            if (-not $progReader.HasData) {
                throw 'error: SPC_SP_OPUS_INFO programName [0] is empty'
            }
            $strTag = $progReader.PeekTag()
            if ($strTag.TagClass -ne [Formats.Asn1.TagClass]::ContextSpecific -or $strTag.IsConstructed) {
                throw "error: SpcString must be a primitive context-specific tag (got class=$($strTag.TagClass) value=$($strTag.TagValue) constructed=$($strTag.IsConstructed))"
            }
            if ($strTag.TagValue -eq 0) {
                [byte[]]$strBytes = $progReader.ReadOctetString($strTag)
                if ($null -eq $strBytes -or $strBytes.Length -lt 2 -or ($strBytes.Length % 2) -ne 0) {
                    throw 'error: SpcString BMPString must have non-zero even byte length'
                }
                $decoded = [Text.Encoding]::BigEndianUnicode.GetString($strBytes)
                foreach ($ch in $decoded.ToCharArray()) {
                    if ([char]::IsSurrogate($ch) -or [int]$ch -eq 0) {
                        throw 'error: SpcString BMPString contains disallowed surrogate or NUL code unit'
                    }
                }
                $programName = $decoded
            } elseif ($strTag.TagValue -eq 1) {
                [byte[]]$strBytes = $progReader.ReadOctetString($strTag)
                if ($null -eq $strBytes -or $strBytes.Length -lt 1) {
                    throw 'error: SpcString IA5String must be non-empty'
                }
                foreach ($b in $strBytes) {
                    if ($b -eq 0 -or $b -gt 0x7F) {
                        throw 'error: SpcString IA5String contains disallowed NUL or non-ASCII byte'
                    }
                }
                $programName = [Text.Encoding]::ASCII.GetString($strBytes)
            } else {
                throw "error: SpcString contains unexpected context-specific tag [$($strTag.TagValue)]"
            }
            if ($progReader.HasData) {
                throw 'error: SPC_SP_OPUS_INFO programName [0] contains trailing bytes'
            }
        } elseif ($tag.TagValue -eq 1) {
            if ($seenMoreInfo) {
                throw 'error: SPC_SP_OPUS_INFO contains duplicate moreInfo [1] field'
            }
            $seenMoreInfo = $true
            $moreReader = $seq.ReadSequence($tag)
            if (-not $moreReader.HasData) {
                throw 'error: SPC_SP_OPUS_INFO moreInfo [1] is empty'
            }
            $null = $moreReader.ReadEncodedValue()
            if ($moreReader.HasData) {
                throw 'error: SPC_SP_OPUS_INFO moreInfo [1] contains trailing bytes'
            }
        } else {
            throw "error: SPC_SP_OPUS_INFO contains unexpected field tag [$($tag.TagValue)]"
        }
    }

    if (-not $seenProgramName -or $null -eq $programName) {
        throw 'error: SPC_SP_OPUS_INFO is missing required programName [0] field'
    }
    return $programName
}

function Get-AuthenticodeProgramName {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedThumbprint
    )
    $want = Test-ValidatedThumbprint -Thumbprint $ExpectedThumbprint
    if (-not $IsWindows) {
        throw 'error: Get-AuthenticodeProgramName requires Windows (crypt32.dll)'
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "error: signed file not found: $Path"
    }
    if (Test-IsReparsePoint -Path $Path) {
        throw "error: refusing to inspect reparse point: $Path"
    }
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    Initialize-Crypt32OpusNative
    [byte[]]$cmsBytes = [ShanjieWinSign.Crypt32OpusNative]::ReadEmbeddedPkcs7($resolved)
    return (Get-SpcSpOpusProgramNameFromCmsBytes -CmsBytes $cmsBytes -ExpectedThumbprint $want)
}

function Format-Utf16HexCodeUnits {
    param(
        [AllowNull()][AllowEmptyString()][string]$Value
    )
    if ($null -eq $Value) { return '<null>' }
    if ($Value.Length -eq 0) { return '<empty>' }
    return ((@($Value.ToCharArray() | ForEach-Object { '{0:x4}' -f [int]$_ })) -join ' ')
}

function Test-AuthenticodeProgramName {
    param(
        [AllowNull()][AllowEmptyString()][string]$ActualProgramName,
        [AllowNull()][AllowEmptyString()][string]$ExpectedProgramName,
        [Parameter(Mandatory)][string]$FileLabel
    )
    $want = Test-ValidatedProgramName -ProgramName $ExpectedProgramName
    if ($null -eq $ActualProgramName -or $ActualProgramName -cne $want) {
        $gotHex = Format-Utf16HexCodeUnits -Value $ActualProgramName
        $wantHex = Format-Utf16HexCodeUnits -Value $want
        throw "error: Authenticode SPC_SP_OPUS_INFO programName mismatch for $FileLabel (got=[$gotHex], expected=[$wantHex])"
    }
}

function Verify-SignedFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedThumbprint,
        [AllowNull()][AllowEmptyString()][string]$SignToolPath = '',
        [AllowNull()][AllowEmptyString()][string]$ExpectedProgramName
    )
    $want = Test-ValidatedThumbprint -Thumbprint $ExpectedThumbprint
    $hasExpectedProgramName = $PSBoundParameters.ContainsKey('ExpectedProgramName')
    $wantProgramName = $null
    if ($hasExpectedProgramName) {
        $wantProgramName = Test-ValidatedProgramName -ProgramName $ExpectedProgramName
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "error: signed file not found: $Path"
    }
    if (Test-IsReparsePoint -Path $Path) {
        throw "error: refusing to verify reparse point: $Path"
    }
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $signtool = if ([string]::IsNullOrWhiteSpace($SignToolPath)) { Find-SignTool } else { $SignToolPath }

    $global:LASTEXITCODE = 0
    $stOut = @(& $signtool verify /all /pa /tw /v $resolved 2>&1)
    $stRc = $LASTEXITCODE
    $stText = ($stOut | ForEach-Object { "$_" }) -join "`n"
    Test-SignToolVerifyOutput -ExitCode $stRc -Output $stText -ExpectedThumbprint $want -FileLabel $resolved

    $sig = Get-AuthenticodeSignature -LiteralPath $resolved
    Test-AuthenticodeSignatureResult -Signature $sig -ExpectedThumbprint $want -FileLabel $resolved

    if ($hasExpectedProgramName) {
        $actualProgramName = Get-AuthenticodeProgramName -Path $resolved -ExpectedThumbprint $want
        Test-AuthenticodeProgramName -ActualProgramName $actualProgramName -ExpectedProgramName $wantProgramName -FileLabel $resolved
        Write-Host "Verified signature: $([IO.Path]::GetFileName($resolved)) thumbprint=$want tsa=ok opus_name=ok"
    } else {
        Write-Host "Verified signature: $([IO.Path]::GetFileName($resolved)) thumbprint=$want tsa=ok"
    }
}

function Invoke-JsignFile {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$JsignJar,
        [Parameter(Mandatory)][string]$CacheDir,
        [Parameter(Mandatory)][pscustomobject]$Config,
        [AllowNull()][AllowEmptyString()][string]$ProgramName,
        [AllowNull()][AllowEmptyString()][string]$LauncherPath = '',
        [AllowNull()][scriptblock]$JavaRunner = $null
    )
    $hasProgramName = $PSBoundParameters.ContainsKey('ProgramName')
    $programNameB64 = $null
    $resolvedLauncher = ''
    if ($hasProgramName) {
        $programNameB64 = ConvertTo-ProgramNameBase64 -ProgramName $ProgramName
        $resolvedLauncher = Resolve-JsignNameLauncherPath -LauncherPath $LauncherPath
    }
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "error: target file to sign not found: $FilePath"
    }
    if (Test-IsReparsePoint -Path $FilePath) {
        throw "error: refusing to sign reparse point: $FilePath"
    }
    $resolvedFile = (Resolve-Path -LiteralPath $FilePath).Path
    $argFile = if ($hasProgramName) {
        New-JsignArgFile -CacheDir $CacheDir -JsignJar $JsignJar -Config $Config -TargetFiles @($resolvedFile) -LauncherPath $resolvedLauncher
    } else {
        New-JsignArgFile -CacheDir $CacheDir -JsignJar $JsignJar -Config $Config -TargetFiles @($resolvedFile)
    }
    $javaOut = @()
    $javaRc = -1
    $cleanupErr = $null
    try {
        $env:WIN_SIGN_STOREPASS = $Config.StorePass
        if ($hasProgramName) {
            $env:WIN_SIGN_PROGRAM_NAME_B64 = $programNameB64
        } else {
            Remove-Item -LiteralPath Env:WIN_SIGN_PROGRAM_NAME_B64 -ErrorAction SilentlyContinue
        }
        if ($null -eq $JavaRunner) {
            $global:LASTEXITCODE = 0
            $javaOut = @(& java "@$argFile" 2>&1)
            $javaRc = $LASTEXITCODE
        } else {
            $runRes = & $JavaRunner $argFile
            $javaRc = [int]$runRes.ExitCode
            $javaOut = @($runRes.Output)
        }
    } finally {
        Remove-Item -LiteralPath Env:WIN_SIGN_STOREPASS -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath Env:WIN_SIGN_PROGRAM_NAME_B64 -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $argFile) {
            try {
                Remove-Item -LiteralPath $argFile -Force -ErrorAction Stop
            } catch {
                $cleanupErr = $_.Exception.Message
            }
            if ((Test-Path -LiteralPath $argFile) -and [string]::IsNullOrEmpty($cleanupErr)) {
                $cleanupErr = "argfile still exists after Remove-Item: $argFile"
            }
        }
    }
    $scrubbed = Remove-SecretFromText -Text (($javaOut | ForEach-Object { "$_" }) -join "`n") -Secrets $Config.Secrets
    if (-not [string]::IsNullOrWhiteSpace($scrubbed)) {
        Write-Host $scrubbed
    }
    if ($javaRc -ne 0) {
        if (-not [string]::IsNullOrEmpty($cleanupErr)) {
            $safeCleanupErr = Remove-SecretFromText -Text $cleanupErr -Secrets $Config.Secrets
            Write-Host "warning: failed to remove signing argfile after jsign failure: $safeCleanupErr"
        }
        throw "error: jsign failed for $([IO.Path]::GetFileName($resolvedFile)) (exit $javaRc): $scrubbed"
    }
    if (-not [string]::IsNullOrEmpty($cleanupErr)) {
        $safeCleanupErr = Remove-SecretFromText -Text $cleanupErr -Secrets $Config.Secrets
        throw "error: failed to delete signing argfile after signing $([IO.Path]::GetFileName($resolvedFile)): $safeCleanupErr"
    }
    return $resolvedFile
}

function Invoke-SignWindowsMain {
    param(
        [Parameter(Mandatory)][string]$Mode,
        [string]$JsignJar = '',
        [string]$CacheDir = '',
        [string[]]$Files = @(),
        [string]$ExpectedThumbprint = '',
        [AllowNull()][AllowEmptyString()][string]$ProgramName,
        [switch]$WipeCacheOnExit
    )
    $hasProgramName = $PSBoundParameters.ContainsKey('ProgramName')
    $validatedProgramName = $null
    if ($hasProgramName) {
        $validatedProgramName = Test-ValidatedProgramName -ProgramName $ProgramName
    }
    switch ($Mode) {
        'InitCache' {
            $dir = Initialize-SigningCacheDir -CacheDir $CacheDir
            Write-Host "Initialized owner-only signing cache: $dir"
        }
        'WipeCache' {
            Clear-SigningCacheDirs -CacheDir $CacheDir
            Write-Host 'Wiped all candidate signing cache directories'
        }
        'VerifyFiles' {
            $thumb = if (-not [string]::IsNullOrWhiteSpace($ExpectedThumbprint)) {
                $ExpectedThumbprint
            } else {
                $env:WIN_SIGN_CERT_SHA1
            }
            $validatedThumb = Test-ValidatedThumbprint -Thumbprint $thumb
            if ($null -eq $Files -or $Files.Count -lt 1) {
                throw 'error: -Mode VerifyFiles requires at least one path in -Files'
            }
            $signtool = Find-SignTool
            foreach ($f in $Files) {
                if ($hasProgramName) {
                    Verify-SignedFile -Path $f -ExpectedThumbprint $validatedThumb -SignToolPath $signtool -ExpectedProgramName $validatedProgramName
                } else {
                    Verify-SignedFile -Path $f -ExpectedThumbprint $validatedThumb -SignToolPath $signtool
                }
            }
        }
        'SignFiles' {
            if ($null -eq $Files -or $Files.Count -lt 1) {
                throw 'error: -Mode SignFiles requires at least one path in -Files'
            }
            if ([string]::IsNullOrWhiteSpace($JsignJar) -or -not (Test-Path -LiteralPath $JsignJar -PathType Leaf) -or (Test-IsReparsePoint -Path $JsignJar)) {
                throw 'error: -JsignJar must point to an existing regular jsign.jar file'
            }
            if ([string]::IsNullOrWhiteSpace($CacheDir) -or -not (Test-Path -LiteralPath $CacheDir -PathType Container) -or (Test-IsReparsePoint -Path $CacheDir)) {
                throw 'error: -CacheDir must point to an existing non-reparse directory'
            }
            $resolvedJar = (Resolve-Path -LiteralPath $JsignJar).Path
            $resolvedCache = (Resolve-Path -LiteralPath $CacheDir).Path
            try {
                $config = Read-SigningConfig
                $signtool = Find-SignTool
                foreach ($f in $Files) {
                    if ($hasProgramName) {
                        $signedPath = Invoke-JsignFile -FilePath $f -JsignJar $resolvedJar -CacheDir $resolvedCache -Config $config -ProgramName $validatedProgramName
                        Verify-SignedFile -Path $signedPath -ExpectedThumbprint $config.CertSha1 -SignToolPath $signtool -ExpectedProgramName $validatedProgramName
                    } else {
                        $signedPath = Invoke-JsignFile -FilePath $f -JsignJar $resolvedJar -CacheDir $resolvedCache -Config $config
                        Verify-SignedFile -Path $signedPath -ExpectedThumbprint $config.CertSha1 -SignToolPath $signtool
                    }
                }
            } finally {
                Clear-SigningEnvironment
                if ($WipeCacheOnExit) {
                    Clear-SigningCacheDirs -CacheDir $resolvedCache
                }
            }
        }
        default {
            throw "error: -Mode must be one of InitCache, SignFiles, VerifyFiles, WipeCache (got '$Mode')"
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $mainParams = @{
        Mode               = $Mode
        JsignJar           = $JsignJar
        CacheDir           = $CacheDir
        Files              = $Files
        ExpectedThumbprint = $ExpectedThumbprint
        WipeCacheOnExit    = $WipeCacheOnExit.IsPresent
    }
    if ($PSBoundParameters.ContainsKey('ProgramName')) {
        $mainParams['ProgramName'] = $ProgramName
    }
    Invoke-SignWindowsMain @mainParams
}
