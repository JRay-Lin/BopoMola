#Requires -Version 7
<#
Offline PowerShell 7 AST + behavioral security regression suite for scripts/windows/sign-windows.ps1
and .github/workflows/release.yml pwsh steps (WIN-CODESIGN-1).
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$SignScript = Join-Path $PSScriptRoot 'sign-windows.ps1'
$TestScript = $PSCommandPath
$ReleaseYml = Join-Path $Repo '.github\workflows\release.yml'

$script:passed = 0
$script:failed = 0

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if ($Condition) {
        $script:passed++
    } else {
        $script:failed++
        Write-Host "FAIL: $Message"
    }
}

function Assert-Throws {
    param(
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Message
    )
    $threw = $false
    $errMsg = ''
    try {
        & $Action
    } catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    if ($threw -and ($errMsg -match $Pattern)) {
        $script:passed++
    } elseif (-not $threw) {
        $script:failed++
        Write-Host "FAIL: $Message (did not throw)"
    } else {
        $script:failed++
        Write-Host "FAIL: $Message (threw '$errMsg', expected match '$Pattern')"
    }
}

# ---- 1. PowerShell 7 AST parse checks ----
Write-Host '=== 1. PowerShell 7 AST parse checks ==='
foreach ($scriptPath in @($SignScript, $TestScript)) {
    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
    $errList = @($parseErrors | Where-Object { $null -ne $_ })
    Assert-True ($errList.Count -eq 0) "AST parse $([IO.Path]::GetFileName($scriptPath)) has 0 errors (got $($errList.Count): $($errList -join '; '))"
}

# Extract every pwsh run: block from .github/workflows/release.yml and AST-parse each block.
function Get-ReleasePwshRunBlocks {
    param([Parameter(Mandatory)][string]$YmlPath)
    $lines = [IO.File]::ReadAllLines($YmlPath)
    $blocks = [Collections.Generic.List[pscustomobject]]::new()
    $curJob = ''
    $jobDefaultShell = ''
    $inDefaults = $false
    $inDefaultsRun = $false
    $stepName = ''
    $stepShell = ''

    $i = 0
    while ($i -lt $lines.Count) {
        $line = $lines[$i]
        if ($line -cmatch '^  ([A-Za-z0-9_-]+):\s*$') {
            $curJob = $Matches[1]
            $jobDefaultShell = ''
            $inDefaults = $false
            $inDefaultsRun = $false
            $stepName = ''
            $stepShell = ''
            $i++
            continue
        }
        if ($line -cmatch '^    defaults:\s*$') {
            $inDefaults = $true
            $inDefaultsRun = $false
            $i++
            continue
        }
        if ($inDefaults -and $line -cmatch '^      run:\s*$') {
            $inDefaultsRun = $true
            $i++
            continue
        }
        if ($inDefaultsRun -and $line -cmatch '^        shell:\s*(\S+)\s*$') {
            $jobDefaultShell = $Matches[1]
            $i++
            continue
        }
        if ($line -cmatch '^    [A-Za-z0-9_-]+:' -and $line -cnotmatch '^    defaults:') {
            $inDefaults = $false
            $inDefaultsRun = $false
        }
        if ($line -cmatch '^      - ') {
            $stepName = ''
            $stepShell = ''
            if ($line -cmatch '^      - name:\s*(.+?)\s*$') {
                $stepName = $Matches[1]
            }
        } elseif ($line -cmatch '^        name:\s*(.+?)\s*$') {
            $stepName = $Matches[1]
        } elseif ($line -cmatch '^        shell:\s*(\S+)\s*$') {
            $stepShell = $Matches[1]
        }

        if ($line -cmatch '^        run:\s*(.*)$') {
            $rhs = $Matches[1].Trim()
            $effectiveShell = if ($stepShell) { $stepShell } else { $jobDefaultShell }
            $code = ''
            if ($rhs -cmatch '^[|>][+-]?$') {
                $i++
                $bodyLines = [Collections.Generic.List[string]]::new()
                $baseIndent = -1
                while ($i -lt $lines.Count) {
                    $bl = $lines[$i]
                    if ($bl -cmatch '^\s*$') {
                        $bodyLines.Add('')
                        $i++
                        continue
                    }
                    if ($bl -cmatch '^( +)') {
                        $ind = $Matches[1].Length
                        if ($ind -le 8) { break }
                        if ($baseIndent -lt 0) { $baseIndent = $ind }
                        if ($ind -lt $baseIndent) { break }
                        $bodyLines.Add($bl.Substring($baseIndent))
                        $i++
                    } else {
                        break
                    }
                }
                $code = ($bodyLines -join "`n")
                if ($effectiveShell -ceq 'pwsh') {
                    $blocks.Add([pscustomobject]@{ Job = $curJob; Step = $stepName; Code = $code })
                }
                continue
            } else {
                $code = $rhs.Trim("'", '"')
                if ($effectiveShell -ceq 'pwsh') {
                    $blocks.Add([pscustomobject]@{ Job = $curJob; Step = $stepName; Code = $code })
                }
            }
        }
        $i++
    }
    return $blocks.ToArray()
}

$pwshBlocks = @(Get-ReleasePwshRunBlocks -YmlPath $ReleaseYml)
Assert-True ($pwshBlocks.Count -ge 12) "extracted at least 12 pwsh run blocks from release.yml (got $($pwshBlocks.Count))"
foreach ($blk in $pwshBlocks) {
    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseInput($blk.Code, [ref]$tokens, [ref]$parseErrors)
    $errList = @($parseErrors | Where-Object { $null -ne $_ })
    Assert-True ($errList.Count -eq 0) "AST parse release.yml [$($blk.Job) / $($blk.Step)] has 0 errors (got $($errList.Count): $($errList -join '; '))"
}

# ---- 2. Dot-source sign-windows.ps1 and test validation & masking ----
Write-Host '=== 2. Validation, masking, and env hygiene ==='
. $SignScript

$ValidEmail = 'signer+ci@example.invalid'
$ValidSeedRaw = 'jbsw y3dp-ehpk 3pxp'
$ValidSeedNorm = 'JBSWY3DPEHPK3PXP'
$ValidThumb = '0123456789abcdef0123456789abcdef01234567'
$SampleCard = '1234567890123456'
$ValidStoreType = 'CLOUDKMS'
$ValidTsa = 'https://tsa-a.example.invalid/ts,https://tsa-b.example.invalid/ts'

function Set-ValidTestEnv {
    param([bool]$WithCard = $true)
    $env:WIN_SIGN_EMAIL = $ValidEmail
    $env:WIN_SIGN_TOTP_SECRET = $ValidSeedRaw
    $env:WIN_SIGN_CERT_SHA1 = $ValidThumb
    $env:WIN_SIGN_STORETYPE = $ValidStoreType
    $env:WIN_SIGN_TSA_URLS = $ValidTsa
    if ($WithCard) {
        $env:WIN_SIGN_CARD = $SampleCard
    } else {
        Remove-Item Env:WIN_SIGN_CARD -ErrorAction SilentlyContinue
    }
    $env:JAVA_TOOL_OPTIONS = '-Xmx1m'
    $env:_JAVA_OPTIONS = '-Xmx1m'
    $env:JDK_JAVA_OPTIONS = '-Xmx1m'
    $env:CLASSPATH = 'C:\evil'
}

try {
    # Positive: with card
    Set-ValidTestEnv -WithCard $true
    $sw = [IO.StringWriter]::new()
    $cfg = Read-SigningConfig -MaskWriter $sw
    $masks = $sw.ToString()
    Assert-True ($cfg.Email -ceq $ValidEmail) 'Read-SigningConfig accepts valid email'
    Assert-True ($cfg.SeedNorm -ceq $ValidSeedNorm) 'Read-SigningConfig normalizes spaced Base32 seed'
    Assert-True ($cfg.StorePass -ceq "$ValidEmail|$ValidSeedNorm") 'Read-SigningConfig builds email|seed storepass'
    Assert-True ($cfg.CertSha1 -ceq $ValidThumb.ToUpperInvariant()) 'Read-SigningConfig uppercases thumbprint'
    Assert-True ($cfg.Card -ceq $SampleCard) 'Read-SigningConfig accepts 16-digit card'
    Assert-True ($cfg.StoreType -ceq $ValidStoreType) 'Read-SigningConfig accepts valid storetype'
    Assert-True ($cfg.TsaUrls -ceq $ValidTsa) 'Read-SigningConfig accepts valid TSA list'
    Assert-True ($masks.Contains("::add-mask::$ValidSeedRaw")) 'masks raw seed'
    Assert-True ($masks.Contains("::add-mask::$ValidSeedNorm")) 'masks normalized seed'
    Assert-True ($masks.Contains("::add-mask::$ValidEmail")) 'masks email'
    Assert-True ($masks.Contains("::add-mask::$([Uri]::EscapeDataString($ValidEmail).Replace('%', '%25'))")) 'masks URL-escaped email with %25 workflow command encoding'
    Assert-True ($masks.Contains("::add-mask::$ValidEmail|$ValidSeedNorm")) 'masks storepass'
    Assert-True ($masks.Contains("::add-mask::$SampleCard")) 'masks card'
    $swPct = [IO.StringWriter]::new()
    Write-WorkflowMask -Value 'tok%25val%end' -Writer $swPct
    Assert-True ($swPct.ToString().Contains('::add-mask::tok%2525val%25end')) 'Write-WorkflowMask escapes % as %25 for GitHub Actions workflow commands'
    foreach ($cleared in @('WIN_SIGN_EMAIL', 'WIN_SIGN_TOTP_SECRET', 'WIN_SIGN_CARD', 'WIN_SIGN_STOREPASS', 'JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS', 'JDK_JAVA_OPTIONS', 'CLASSPATH')) {
        Assert-True (-not (Test-Path -LiteralPath "Env:$cleared")) "Read-SigningConfig cleared Env:$cleared"
    }

    # Positive: without card
    Set-ValidTestEnv -WithCard $false
    $sw2 = [IO.StringWriter]::new()
    $cfgNoCard = Read-SigningConfig -MaskWriter $sw2
    Assert-True ($null -eq $cfgNoCard.Card) 'Read-SigningConfig allows omitted WIN_SIGN_CARD'

    # Real [Console]::Out emission check in child pwsh process
    $pwshExe = (Get-Process -Id $PID).Path
    $childOut = & $pwshExe -NoProfile -Command ". '$SignScript'; Write-WorkflowMask -Value 'MASK_CHECK_TOKEN_42'"
    $childText = ($childOut | Out-String)
    Assert-True ($childText.Contains('::add-mask::MASK_CHECK_TOKEN_42')) 'Write-WorkflowMask emits directly to Console.Out'

    # Hostile CR/LF rejected via Env: BEFORE emitting ANY ::add-mask:: (Win32 SetEnvironmentVariableW
    # truncates at embedded NUL, so NUL is verified directly in memory immediately below).
    foreach ($badChar in @("`r", "`n")) {
        foreach ($badField in @('WIN_SIGN_EMAIL', 'WIN_SIGN_TOTP_SECRET', 'WIN_SIGN_CARD')) {
            Set-ValidTestEnv -WithCard $true
            Set-Item -LiteralPath "Env:$badField" -Value ("abc" + $badChar + "def")
            $swBad = [IO.StringWriter]::new()
            Assert-Throws { $null = Read-SigningConfig -MaskWriter $swBad } 'disallowed control characters' "rejects control char in $badField"
            Assert-True ([string]::IsNullOrEmpty($swBad.ToString())) "emits zero ::add-mask:: lines when $badField has control char"
        }
    }
    foreach ($badField in @('WIN_SIGN_EMAIL', 'WIN_SIGN_TOTP_SECRET', 'WIN_SIGN_CARD')) {
        Assert-Throws { Assert-RawEnvSafe -Name $badField -Value ("abc`0def") } 'disallowed control characters' "Assert-RawEnvSafe rejects embedded NUL in $badField"
    }
    $swNul = [IO.StringWriter]::new()
    Assert-Throws { Write-WorkflowMask -Value ("tok`0en") -Writer $swNul } 'containing CR/LF/NUL' 'Write-WorkflowMask rejects embedded NUL'
    Assert-True ([string]::IsNullOrEmpty($swNul.ToString())) 'Write-WorkflowMask emits zero lines on embedded NUL'
    Assert-Throws { $null = Format-JavaArgFileToken -Token ("bad`0token") } 'disallowed CR/LF/NUL' 'Format-JavaArgFileToken rejects embedded NUL'

    # Hostile email, seed, thumbprint, card, storetype
    foreach ($badEmail in @('', 'no-at-sign', 'a|b@example.invalid', 'a b@example.invalid', "a`tb@example.invalid")) {
        Set-ValidTestEnv -WithCard $false
        $env:WIN_SIGN_EMAIL = $badEmail
        Assert-Throws { $null = Read-SigningConfig -MaskWriter ([IO.StringWriter]::new()) } 'WIN_SIGN_EMAIL' "rejects hostile email '$badEmail'"
    }
    foreach ($badSeed in @('', 'SHORT', '0189018901890189', 'JBSWY3DPEHPK3PXP=======', 'JBSWY3DPEHPK3PX!')) {
        Set-ValidTestEnv -WithCard $false
        $env:WIN_SIGN_TOTP_SECRET = $badSeed
        Assert-Throws { $null = Read-SigningConfig -MaskWriter ([IO.StringWriter]::new()) } 'WIN_SIGN_TOTP_SECRET' "rejects hostile seed '$badSeed'"
    }
    foreach ($badThumb in @('', '0123456789abcdef0123456789abcdef0123456', '0123456789abcdef0123456789abcdef012345678', 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz')) {
        Assert-Throws { $null = Test-ValidatedThumbprint -Thumbprint $badThumb } 'WIN_SIGN_CERT_SHA1' "rejects hostile thumbprint '$badThumb'"
    }
    $arabicDigitsCard = ([string][char]0x0660) * 16
    foreach ($rejectCard in @('123456789012345', '12345678901234567', '123456789012345a', '--keystore', $arabicDigitsCard)) {
        Set-ValidTestEnv -WithCard $true
        $env:WIN_SIGN_CARD = $rejectCard
        Assert-Throws { $null = Read-SigningConfig -MaskWriter ([IO.StringWriter]::new()) } 'WIN_SIGN_CARD' "rejects hostile card '$rejectCard'"
    }
    foreach ($badStore in @('', 'AB', 'cloudkms', '-CLOUDKMS', '1CLOUDKMS', 'CLOUD-KMS', 'CLOUD KMS', ('A' * 33))) {
        Assert-Throws { $null = Test-ValidatedStoreType -StoreType $badStore } 'WIN_SIGN_STORETYPE' "rejects hostile storetype '$badStore'"
    }

    # Hostile TSA URLs (SEC-09 SSRF & flag injection)
    $hostileTsas = @(
        '',
        'https://tsa-a.example.invalid/ts, https://tsa-b.example.invalid/ts',
        'https://tsa-a.example.invalid/ts,',
        ',https://tsa-a.example.invalid/ts',
        'https://tsa-a.example.invalid/ts,,https://tsa-b.example.invalid/ts',
        'https://a.example.invalid,https://b.example.invalid,https://c.example.invalid,https://d.example.invalid,https://e.example.invalid',
        'ftp://tsa.example.invalid/ts',
        'HTTPS://tsa.example.invalid/ts',
        '--storepass',
        'http://127.0.0.1/ts',
        'http://169.254.169.254/latest/meta-data',
        'http://[::1]/ts',
        'http://localhost/ts',
        'https://sub.localhost/ts',
        'https://tsa.local/ts',
        'https://tsa.internal/ts',
        'https://user@tsa.example.invalid/ts',
        'https://tsa.example.invalid/ts?a=1',
        'https://tsa.example.invalid/ts#frag',
        'https://tsa.example.invalid:8443/ts',
        'http://tsa.example.invalid:443/ts',
        'https://tsa.123/ts',
        'https://tsa.example.invalid/../secret'
    )
    foreach ($badTsa in $hostileTsas) {
        Assert-Throws { $null = Test-ValidatedTsaUrls -RawUrls $badTsa } 'WIN_SIGN_TSA_URLS' "rejects hostile TSA URL '$badTsa'"
    }
    Assert-True ((Test-ValidatedTsaUrls -RawUrls 'http://tsa.example.invalid/ts') -ceq 'http://tsa.example.invalid/ts') 'accepts single http domain TSA URL'
    Assert-True ((Test-ValidatedTsaUrls -RawUrls 'https://tsa.example.invalid:443/ts') -ceq 'https://tsa.example.invalid:443/ts') 'accepts default port 443 on https TSA URL'

    # ---- 3. JDK 21 JEP 293 @argfile escaping, secret isolation, and finally cleanup ----
    Write-Host '=== 3. JDK 21 @argfile generation, escaping, and finally cleanup ==='
    $tokEscaped = Format-JavaArgFileToken -Token 'C:\Work\ci admin\temp\my "dir"\file.dll'
    Assert-True ($tokEscaped -ceq '"C:\\Work\\ci admin\\temp\\my \"dir\"\\file.dll"') "JEP 293 escapes backslashes and quotes (got $tokEscaped)"
    Assert-Throws { $null = Format-JavaArgFileToken -Token "bad`ntoken" } 'disallowed CR/LF/NUL' 'Format-JavaArgFileToken rejects newline'

    $testRoot = Join-Path ([IO.Path]::GetTempPath()) ('shanjie-sign-test-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    try {
        $cacheDir = Initialize-SigningCacheDir -CacheDir (Join-Path $testRoot 'jsign-cache')
        $fakeJar = Join-Path $testRoot 'jsign.jar'
        $fakePe = Join-Path $testRoot 'sample.dll'
        [IO.File]::WriteAllText($fakeJar, 'jar', [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($fakePe, 'pe', [Text.UTF8Encoding]::new($false))

        # Test argfile with card
        $af1 = New-JsignArgFile -CacheDir $cacheDir -JsignJar $fakeJar -Config $cfg -TargetFiles @($fakePe)
        $af1Text = [IO.File]::ReadAllText($af1)
        Assert-True ($af1Text.Contains('"--storepass"') -and $af1Text.Contains('"env:WIN_SIGN_STOREPASS"')) 'argfile uses env:WIN_SIGN_STOREPASS'
        Assert-True (-not $af1Text.Contains($cfg.StorePass) -and -not $af1Text.Contains($cfg.Email) -and -not $af1Text.Contains($cfg.SeedNorm)) 'argfile never contains storepass/email/seed'
        Assert-True ($af1Text.Contains('"--keystore"') -and $af1Text.Contains("`"$SampleCard`"")) 'argfile carries optional --keystore card'
        Assert-True (-not ($af1Text -match '"(--debug|-d|-Djavax\.net\.debug)"')) 'argfile never passes debug flags'
        $escapedBackslashJar = $fakeJar.Replace('\', '\\')
        Assert-True ($af1Text.Contains("`"$escapedBackslashJar`"")) 'argfile escapes Windows backslashes in jar path'
        Remove-Item -LiteralPath $af1 -Force

        # Test argfile without card
        $af2 = New-JsignArgFile -CacheDir $cacheDir -JsignJar $fakeJar -Config $cfgNoCard -TargetFiles @($fakePe)
        $af2Text = [IO.File]::ReadAllText($af2)
        Assert-True (-not $af2Text.Contains('"--keystore"')) 'argfile omits --keystore when WIN_SIGN_CARD is unset'
        Remove-Item -LiteralPath $af2 -Force

        # Test Invoke-JsignFile tightly scopes WIN_SIGN_STOREPASS, deletes argfile in finally, and scrubs secrets on error
        $capturedArgFilePath = ''
        $seenStorePassDuringCall = ''
        Assert-Throws {
            $null = Invoke-JsignFile -FilePath $fakePe -JsignJar $fakeJar -CacheDir $cacheDir -Config $cfg -JavaRunner {
                param($af)
                $script:capturedArgFilePath = $af
                $script:seenStorePassDuringCall = $env:WIN_SIGN_STOREPASS
                return [pscustomobject]@{
                    ExitCode = 1
                    Output   = @("auth failed for $($cfg.StorePass) card=$SampleCard email=$([Uri]::EscapeDataString($ValidEmail))")
                }
            }
        } 'jsign failed.*\[REDACTED\]' 'Invoke-JsignFile throws scrubbed output on non-zero exit'
        Assert-True ($script:seenStorePassDuringCall -ceq $cfg.StorePass) 'WIN_SIGN_STOREPASS was set during java call'
        Assert-True (-not (Test-Path -LiteralPath Env:WIN_SIGN_STOREPASS)) 'WIN_SIGN_STOREPASS was cleared in finally after failure'
        Assert-True (-not [string]::IsNullOrEmpty($script:capturedArgFilePath) -and -not (Test-Path -LiteralPath $script:capturedArgFilePath)) 'argfile was deleted in finally after failure'

        # Argfile delete failure on exit 0 must fail Invoke-JsignFile (not return signed path)
        if ($IsWindows) {
            $script:lockedHandle = $null
            $script:lockedArgFile = ''
            try {
                Assert-Throws {
                    $null = Invoke-JsignFile -FilePath $fakePe -JsignJar $fakeJar -CacheDir $cacheDir -Config $cfg -JavaRunner {
                        param($af)
                        $script:lockedArgFile = $af
                        $script:lockedHandle = [IO.File]::Open($af, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
                        return [pscustomobject]@{
                            ExitCode = 0
                            Output   = @('Signed OK')
                        }
                    }
                } 'failed to delete signing argfile' 'Invoke-JsignFile fails if argfile cannot be deleted after signing'
            } finally {
                if ($null -ne $script:lockedHandle) {
                    $script:lockedHandle.Dispose()
                    $script:lockedHandle = $null
                }
                if (-not [string]::IsNullOrEmpty($script:lockedArgFile) -and (Test-Path -LiteralPath $script:lockedArgFile)) {
                    Remove-Item -LiteralPath $script:lockedArgFile -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # Direct scrub check: no secret leaks in scrubbed output
        $rawErr = "err $($cfg.StorePass) $($cfg.SeedNorm) $($cfg.Email) $([Uri]::EscapeDataString($cfg.Email)) $SampleCard"
        $scrubbedErr = Remove-SecretFromText -Text $rawErr -Secrets $cfg.Secrets
        foreach ($s in $cfg.Secrets) {
            Assert-True (-not $scrubbedErr.Contains($s)) "Remove-SecretFromText removes secret length $($s.Length)"
        }

        # Live java @argfile test when java is available on PATH
        $javaCmd = Get-Command java -ErrorAction SilentlyContinue
        if ($null -ne $javaCmd) {
            $probeArgFile = Join-Path $cacheDir 'java-probe.args'
            $probeLine1 = Format-JavaArgFileToken -Token ('-Dshanjie.probe.path=' + $cacheDir)
            $probeLine2 = Format-JavaArgFileToken -Token '-version'
            [IO.File]::WriteAllText($probeArgFile, "$probeLine1`n$probeLine2`n", [Text.UTF8Encoding]::new($false))
            try {
                $global:LASTEXITCODE = 0
                $null = & java "@$probeArgFile" 2>&1
                Assert-True ($LASTEXITCODE -eq 0) "live java @argfile parsed escaped Windows path cleanly (exit $LASTEXITCODE)"
            } finally {
                Remove-Item -LiteralPath $probeArgFile -Force -ErrorAction SilentlyContinue
            }
        } else {
            Write-Host 'NOTE: java not on PATH; skipped live java @argfile parse probe'
        }

        # ---- 4. Owner-ACL and junction-safe cache wipe (SEC-04) ----
        Write-Host '=== 4. Owner-ACL and junction-safe cache wipe ==='
        if ($IsWindows) {
            $acl = Get-Acl -LiteralPath $cacheDir
            Assert-True ($acl.AreAccessRulesProtected) 'cacheDir disables ACL inheritance'
            $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $ruleSids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value })
            Assert-True ($ruleSids -contains $userSid) 'cacheDir ACL grants current user SID'
            Assert-True ($ruleSids -contains 'S-1-5-18') 'cacheDir ACL grants SYSTEM (S-1-5-18)'
            Assert-True (-not ($ruleSids -contains 'S-1-1-0') -and -not ($ruleSids -contains 'S-1-5-32-545') -and -not ($ruleSids -contains 'S-1-5-11')) 'cacheDir ACL excludes Everyone, BUILTIN Users, and Authenticated Users'
        }

        # Normal wipe removes populated cache directory
        [IO.File]::WriteAllText((Join-Path $cacheDir 'token.cache'), 'dummy', [Text.UTF8Encoding]::new($false))
        Clear-SigningCacheDirs -CandidateDirs @($cacheDir)
        Assert-True (-not (Test-Path -LiteralPath $cacheDir)) 'Clear-SigningCacheDirs removes populated normal cache directory'

        # Junction safety test (under RUNNER_TEMP if available, else temp dir)
        $junctionBase = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP) -and (Test-Path -LiteralPath $env:RUNNER_TEMP -PathType Container)) {
            Join-Path $env:RUNNER_TEMP ('shanjie-junc-test-' + [Guid]::NewGuid().ToString('N'))
        } else {
            Join-Path $testRoot 'junc-test'
        }
        $victimDir = Join-Path $junctionBase 'victim'
        $canaryFile = Join-Path $victimDir 'canary.txt'
        $junctionPath = Join-Path $junctionBase 'jsign-cache-junction'
        $normalSibling = Join-Path $junctionBase 'jsign-cache-normal'
        New-Item -ItemType Directory -Path $victimDir -Force | Out-Null
        New-Item -ItemType Directory -Path $normalSibling -Force | Out-Null
        [IO.File]::WriteAllText($canaryFile, 'do-not-delete', [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $normalSibling 'tok'), 'erase-me', [Text.UTF8Encoding]::new($false))
        try {
            if ($IsWindows) {
                $null = New-Item -ItemType Junction -Path $junctionPath -Target $victimDir
            } else {
                $null = New-Item -ItemType SymbolicLink -Path $junctionPath -Target $victimDir
            }
            Assert-Throws { $null = Initialize-SigningCacheDir -CacheDir $junctionPath } 'reparse point' 'Initialize-SigningCacheDir refuses reparse point/junction'
            Assert-Throws { Clear-SigningCacheDirs -CandidateDirs @($junctionPath, $normalSibling) } 'reparse point' 'Clear-SigningCacheDirs refuses to follow junction'
            Assert-True (Test-Path -LiteralPath $canaryFile -PathType Leaf) 'junction target canary.txt remains untouched'
            Assert-True (-not (Test-Path -LiteralPath $normalSibling)) 'normal sibling cache dir was still wiped despite junction error'
        } finally {
            if (Test-Path -LiteralPath $junctionPath) {
                [IO.Directory]::Delete($junctionPath, $false)
            }
            if (Test-Path -LiteralPath $junctionBase) {
                Remove-Item -LiteralPath $junctionBase -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        # ---- 5. Find-SignTool [version] descending sort (SEC-06) ----
        Write-Host '=== 5. Find-SignTool [version] sort & Verify-SignedFile checks ==='
        $fakeKits = Join-Path $testRoot 'kits-bin'
        foreach ($v in @('10.0.9999.0', '10.0.22621.0', '10.0.26100.0', '10.0.100000.0', 'not-a-version')) {
            $x64Dir = Join-Path $fakeKits "$v\x64"
            New-Item -ItemType Directory -Path $x64Dir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $x64Dir 'signtool.exe'), 'stub', [Text.UTF8Encoding]::new($false))
        }
        $foundSt = Find-SignTool -KitsBinRoot $fakeKits
        Assert-True ($foundSt -like '*10.0.100000.0*signtool.exe') "Find-SignTool sorts by [version] descending (picked $foundSt)"

        # ---- 6. Test-SignToolVerifyOutput & Test-AuthenticodeSignatureResult (SEC-06) ----
        $rootHash = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        $interHash = 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'
        $leafHash = $ValidThumb.ToUpperInvariant()
        $goodOut = @"
Verifying: C:\build\sample.dll

Signature Index: 0 (Primary Signature)
Hash of file (sha256): 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

Signing Certificate Chain:
    Issued to: Root CA
    Issued by: Root CA
    Expires:   Fri Jan 01 00:00:00 2038
    SHA1 hash: $rootHash

        Issued to: Intermediate CA
        Issued by: Root CA
        Expires:   Fri Jan 01 00:00:00 2035
        SHA1 hash: $interHash

            Issued to: Example Signer
            Issued by: Intermediate CA
            Expires:   Fri Jan 01 00:00:00 2030
            SHA1 hash: $leafHash

The signature is timestamped: Tue Dec 15 12:00:00 2026
Timestamp Verified by:
    Issued to: TSA Root
    Issued by: TSA Root
    Expires:   Fri Jan 01 00:00:00 2038
    SHA1 hash: CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
"@
        Test-SignToolVerifyOutput -ExitCode 0 -Output $goodOut -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll'
        $script:passed++

        # Hostile: exit code 2 (warning/untrusted) must be rejected
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 2 -Output $goodOut -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'exit 2' 'rejects signtool exit code 2'
        # Hostile: exit code 1
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 1 -Output $goodOut -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'exit 1' 'rejects signtool exit code 1'
        # Hostile: SHA-1 only
        $sha1Only = $goodOut -replace 'Hash of file \(sha256\):', 'Hash of file (sha1):'
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 0 -Output $sha1Only -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'SHA-256' 'rejects SHA-1-only signature'
        # Hostile: dual signature (Signature Index: 1)
        $dualSig = $goodOut + "`nSignature Index: 1 (Secondary Signature)`n"
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 0 -Output $dualSig -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'secondary signature' 'rejects dual Signature Index: 1'
        # Hostile: missing Signature Index: 0
        $noIdx0 = $goodOut -replace 'Signature Index: 0 \(Primary Signature\)', ''
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 0 -Output $noIdx0 -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'Signature Index: 0' 'rejects missing Signature Index: 0'
        # Hostile: wrong leaf thumbprint (even when intermediate matches expected!)
        $wrongLeafExplicit = $goodOut.Replace("SHA1 hash: $interHash", "SHA1 hash: $leafHash").Replace("SHA1 hash: $leafHash`r`n`r`nThe signature", "SHA1 hash: DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD`r`n`r`nThe signature").Replace("SHA1 hash: $leafHash`n`nThe signature", "SHA1 hash: DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD`n`nThe signature")
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 0 -Output $wrongLeafExplicit -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'leaf signer SHA1 hash mismatch' 'rejects wrong leaf thumbprint even if intermediate matches'
        # Hostile: missing timestamp line
        $noTs = $goodOut -replace 'The signature is timestamped:.*', ''
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 0 -Output $noTs -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'timestamp' 'rejects missing timestamp confirmation'
        # Hostile: missing Timestamp Verified by:
        $noTsVer = $goodOut -replace 'Timestamp Verified by:', ''
        Assert-Throws { Test-SignToolVerifyOutput -ExitCode 0 -Output $noTsVer -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll' } 'Timestamp Verified by' 'rejects missing Timestamp Verified by section'

        # Authenticode signature object checks
        $goodSigObj = [pscustomobject]@{
            Status                 = 'Valid'
            SignerCertificate      = [pscustomobject]@{ Thumbprint = $ValidThumb }
            TimeStamperCertificate = [pscustomobject]@{ Thumbprint = 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC' }
        }
        Test-AuthenticodeSignatureResult -Signature $goodSigObj -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll'
        $script:passed++

        Assert-Throws {
            Test-AuthenticodeSignatureResult -Signature ([pscustomobject]@{ Status = 'NotSigned'; SignerCertificate = $goodSigObj.SignerCertificate; TimeStamperCertificate = $goodSigObj.TimeStamperCertificate }) -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll'
        } 'expected ''Valid''' 'rejects Authenticode Status != Valid'
        Assert-Throws {
            Test-AuthenticodeSignatureResult -Signature ([pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Thumbprint = 'EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE' }; TimeStamperCertificate = $goodSigObj.TimeStamperCertificate }) -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll'
        } 'thumbprint mismatch' 'rejects Authenticode wrong thumbprint'
        Assert-Throws {
            Test-AuthenticodeSignatureResult -Signature ([pscustomobject]@{ Status = 'Valid'; SignerCertificate = $goodSigObj.SignerCertificate; TimeStamperCertificate = $null }) -ExpectedThumbprint $ValidThumb -FileLabel 'sample.dll'
        } 'TimeStamperCertificate' 'rejects Authenticode null TimeStamperCertificate'
    } finally {
        if (Test-Path -LiteralPath $testRoot) {
            Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
} finally {
    Clear-SigningEnvironment
    Remove-Item Env:WIN_SIGN_CERT_SHA1, Env:WIN_SIGN_STORETYPE, Env:WIN_SIGN_TSA_URLS -ErrorAction SilentlyContinue
}

Write-Host "test-sign-windows: $($script:passed) passed, $($script:failed) failed"
if ($script:failed -ne 0) {
    exit 1
}
exit 0
