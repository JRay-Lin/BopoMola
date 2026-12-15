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
        'JAVA_TOOL_OPTIONS',
        '_JAVA_OPTIONS',
        'JDK_JAVA_OPTIONS',
        'CLASSPATH'
    )) {
        Remove-Item -LiteralPath "Env:$varName" -ErrorAction SilentlyContinue
    }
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
        [Parameter(Mandatory)][string[]]$TargetFiles
    )
    if ($TargetFiles.Count -lt 1) {
        throw 'error: New-JsignArgFile requires at least one target file'
    }
    $tokens = [Collections.Generic.List[string]]::new()
    $tokens.Add("-Djsign.cachedir=$CacheDir")
    $tokens.Add('-jar')
    $tokens.Add($JsignJar)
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

function Verify-SignedFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedThumbprint,
        [AllowNull()][AllowEmptyString()][string]$SignToolPath = ''
    )
    $want = Test-ValidatedThumbprint -Thumbprint $ExpectedThumbprint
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
    Write-Host "Verified signature: $([IO.Path]::GetFileName($resolved)) thumbprint=$want tsa=ok"
}

function Invoke-JsignFile {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$JsignJar,
        [Parameter(Mandatory)][string]$CacheDir,
        [Parameter(Mandatory)][pscustomobject]$Config,
        [AllowNull()][scriptblock]$JavaRunner = $null
    )
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "error: target file to sign not found: $FilePath"
    }
    if (Test-IsReparsePoint -Path $FilePath) {
        throw "error: refusing to sign reparse point: $FilePath"
    }
    $resolvedFile = (Resolve-Path -LiteralPath $FilePath).Path
    $argFile = New-JsignArgFile -CacheDir $CacheDir -JsignJar $JsignJar -Config $Config -TargetFiles @($resolvedFile)
    $javaOut = @()
    $javaRc = -1
    $cleanupErr = $null
    $env:WIN_SIGN_STOREPASS = $Config.StorePass
    try {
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
        [switch]$WipeCacheOnExit
    )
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
                Verify-SignedFile -Path $f -ExpectedThumbprint $validatedThumb -SignToolPath $signtool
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
                    $signedPath = Invoke-JsignFile -FilePath $f -JsignJar $resolvedJar -CacheDir $resolvedCache -Config $config
                    Verify-SignedFile -Path $signedPath -ExpectedThumbprint $config.CertSha1 -SignToolPath $signtool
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
    Invoke-SignWindowsMain -Mode $Mode -JsignJar $JsignJar -CacheDir $CacheDir -Files $Files -ExpectedThumbprint $ExpectedThumbprint -WipeCacheOnExit:$WipeCacheOnExit
}
