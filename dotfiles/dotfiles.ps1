function _dotfiles_home_dir {
    if ($env:USERPROFILE) { return $env:USERPROFILE }
    if ($env:HOME) { return $env:HOME }
    return $HOME
}

function _dotfiles_env_value([string]$Name) {
    $val = [Environment]::GetEnvironmentVariable($Name)
    if ($val) { return $val }
    $homeDir = _dotfiles_home_dir
    switch ($Name) {
        'HOME' { return $homeDir }
        'USERPROFILE' { return $homeDir }
        'APPDATA' { return (Join-Path $homeDir 'AppData\Roaming') }
        'LOCALAPPDATA' { return (Join-Path $homeDir 'AppData\Local') }
        'XDG_CONFIG_HOME' { return (Join-Path $homeDir '.config') }
        'ONEDRIVE' {
            foreach ($cand in @($env:ONEDRIVECOMMERCIAL, $env:ONEDRIVECONSUMER, (Join-Path $homeDir 'OneDrive'))) {
                if ($cand -and (Test-Path -LiteralPath $cand)) { return $cand }
            }
            return $null
        }
    }
    return $null
}

function _dotfiles_norm_path([string]$PathValue) {
    if (-not $PathValue) { return $PathValue }
    $p = $PathValue.Replace('/', '\')
    $full = [System.IO.Path]::GetFullPath($p)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) {
        $full = $full.TrimEnd('\')
    }
    return $full
}

function _dotfiles_paths_equal([string]$PathA, [string]$PathB) {
    if (-not $PathA -or -not $PathB) { return $false }
    $a = (_dotfiles_norm_path $PathA)
    $b = (_dotfiles_norm_path $PathB)
    return [string]::Equals($a, $b, [System.StringComparison]::OrdinalIgnoreCase)
}

function _dotfiles_expand_target([string]$RawTarget) {
    $homeDir = _dotfiles_home_dir
    $expanded = $RawTarget
    if ($expanded -eq '~') {
        $expanded = $homeDir
    } elseif ($expanded.StartsWith('~/') -or $expanded.StartsWith('~\')) {
        $expanded = Join-Path $homeDir $expanded.Substring(2)
    }
    $expanded = [regex]::Replace(
        $expanded,
        '\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)|%([A-Za-z_][A-Za-z0-9_]*)%',
        {
            param($m)
            $varName = if ($m.Groups[1].Success) { $m.Groups[1].Value } elseif ($m.Groups[2].Success) { $m.Groups[2].Value } else { $m.Groups[3].Value }
            $resolved = _dotfiles_env_value $varName
            if ($null -ne $resolved) { return $resolved }
            return $m.Value
        }
    )
    return (_dotfiles_norm_path $expanded)
}

function _dotfiles_resolve_source([string]$DotfilesDir, [string]$SrcSpec) {
    if ($SrcSpec -match '^(\$|%|~|[A-Za-z]:[\\/]|\\\\|/)') {
        return (_dotfiles_expand_target $SrcSpec)
    }
    return (_dotfiles_norm_path (Join-Path $DotfilesDir $SrcSpec))
}

function _dotfiles_find_manifest([string]$ManifestArg) {
    if ($ManifestArg) {
        $p = _dotfiles_expand_target $ManifestArg
        if (Test-Path -LiteralPath $p -PathType Container) {
            $p = Join-Path $p 'dotfiles.json'
        }
        return (_dotfiles_norm_path $p)
    }
    if ($env:DOTFILES) {
        return (_dotfiles_norm_path (Join-Path (_dotfiles_expand_target $env:DOTFILES) 'dotfiles.json'))
    }
    if (Test-Path variable:global:DOTFILES) {
        if ($global:DOTFILES) {
            return (_dotfiles_norm_path (Join-Path $global:DOTFILES 'dotfiles.json'))
        }
    }
    if (Test-Path variable:global:SPH_DIR) {
        if ($global:SPH_DIR) {
            $sibling = Join-Path (Split-Path -Parent $global:SPH_DIR) 'dotfiles\dotfiles.json'
            if (Test-Path -LiteralPath $sibling -PathType Leaf) {
                return (_dotfiles_norm_path $sibling)
            }
        }
    }
    return (_dotfiles_norm_path (Join-Path (_dotfiles_home_dir) 'src\dotfiles\dotfiles.json'))
}

function _dotfiles_find_gpg {
    $cmd = Get-Command gpg.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($gitCmd -and $gitCmd.Source) {
        $gitRoot = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
        $gitGpg = Join-Path $gitRoot 'usr\bin\gpg.exe'
        if (Test-Path -LiteralPath $gitGpg -PathType Leaf) { return $gitGpg }
    }
    foreach ($cand in @(
        "$env:LOCALAPPDATA\Programs\Git\usr\bin\gpg.exe",
        "$env:ProgramFiles\Git\usr\bin\gpg.exe",
        "$env:ProgramFiles\GnuPG\bin\gpg.exe",
        "${env:ProgramFiles(x86)}\GnuPG\bin\gpg.exe"
    )) {
        if ($cand -and (Test-Path -LiteralPath $cand -PathType Leaf)) { return $cand }
    }
    return $null
}

function _dotfiles_default_gpg_files([string]$RawTarget) {
    if ($RawTarget -match '(^|[\\/])\.ssh$') {
        return @('id_rsa', 'id_rsa.pub')
    }
    return @()
}

function _dotfiles_parse_manifest([string]$ManifestPath, [string]$TargetOs = 'win') {
    $validOs = @('win', 'wsl', 'ubu')
    $validMethods = @('hlink', 'junction', 'symlink', 'copy', 'gpg')
    $manifestFull = _dotfiles_norm_path $ManifestPath
    $dotfilesDir = Split-Path -Parent $manifestFull
    $rawJson = [System.IO.File]::ReadAllText($manifestFull, [System.Text.Encoding]::UTF8)
    if (-not $rawJson.Trim()) {
        return @()
    }
    $root = $rawJson | ConvertFrom-Json
    if (-not $root) {
        return @()
    }

    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($osProp in $root.PSObject.Properties) {
        $osName = $osProp.Name
        if ($validOs -notcontains $osName) {
            throw "Unsupported OS section '$osName' in $manifestFull"
        }
        if ($TargetOs -and $TargetOs -ne 'all' -and $osName -ne $TargetOs) {
            continue
        }
        foreach ($methodProp in $osProp.Value.PSObject.Properties) {
            $methodName = $methodProp.Name
            if ($validMethods -notcontains $methodName) {
                throw "Unsupported method '$osName.$methodName' in $manifestFull"
            }
            foreach ($entryProp in $methodProp.Value.PSObject.Properties) {
                $rawTarget = $entryProp.Name
                $spec = $entryProp.Value
                $srcRel = $null
                $sudo = $false
                $mode = $null
                $files = @()

                if ($spec -is [string]) {
                    $srcRel = $spec.Trim()
                } elseif ($null -ne $spec) {
                    if ($spec.PSObject.Properties['src']) {
                        $srcRel = ([string]$spec.src).Trim()
                    }
                    if ($spec.PSObject.Properties['sudo']) {
                        $sudo = [bool]$spec.sudo
                    }
                    if ($spec.PSObject.Properties['mode'] -and $null -ne $spec.mode) {
                        $mode = ([string]$spec.mode).Trim()
                    }
                    if ($spec.PSObject.Properties['files'] -and $null -ne $spec.files) {
                        $files = @($spec.files | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
                    }
                }
                if (-not $srcRel) {
                    throw "Missing 'src' for '$rawTarget' in $osName.$methodName"
                }
                if ($methodName -eq 'gpg' -and $files.Count -eq 0) {
                    $files = @(_dotfiles_default_gpg_files $rawTarget)
                }
                $entries.Add([PSCustomObject]@{
                    OsName     = $osName
                    Method     = $methodName
                    RawTarget  = $rawTarget
                    TargetPath = (_dotfiles_expand_target $rawTarget)
                    SrcRel     = $srcRel
                    SourcePath = (_dotfiles_resolve_source $dotfilesDir $srcRel)
                    Sudo       = $sudo
                    Mode       = $mode
                    Files      = $files
                })
            }
        }
    }
    return $entries.ToArray()
}

function _dotfiles_upsert_json([string]$ManifestPath, [string]$OsName, [string]$Method, [string]$TargetKey, [string]$SrcRel, [bool]$Sudo, [string]$Mode, [string[]]$Files = @()) {
    $root = [PSCustomObject]@{}
    if (Test-Path -LiteralPath $ManifestPath -PathType Leaf) {
        $txt = [System.IO.File]::ReadAllText($ManifestPath, [System.Text.Encoding]::UTF8)
        if ($txt.Trim()) {
            $root = $txt | ConvertFrom-Json
        }
    }
    if (-not $root.PSObject.Properties[$OsName]) {
        $root | Add-Member -NotePropertyName $OsName -NotePropertyValue ([PSCustomObject]@{})
    }
    $osObj = $root.$OsName
    if (-not $osObj.PSObject.Properties[$Method]) {
        $osObj | Add-Member -NotePropertyName $Method -NotePropertyValue ([PSCustomObject]@{})
    }
    $methodObj = $osObj.$Method

    $val = if ($Sudo -or $Mode -or ($Files -and $Files.Count -gt 0)) {
        $spec = [ordered]@{ src = $SrcRel }
        if ($Files -and $Files.Count -gt 0) { $spec['files'] = @($Files) }
        if ($Mode) { $spec['mode'] = $Mode }
        if ($Sudo) { $spec['sudo'] = $true }
        [PSCustomObject]$spec
    } else {
        $SrcRel
    }

    if ($methodObj.PSObject.Properties[$TargetKey]) {
        $methodObj.$TargetKey = $val
    } else {
        $methodObj | Add-Member -NotePropertyName $TargetKey -NotePropertyValue $val
    }

    $parent = Split-Path -Parent $ManifestPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $jsonOut = ($root | ConvertTo-Json -Depth 10).Replace("`r`n", "`n") + "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ManifestPath, $jsonOut, $utf8NoBom)
}

function _dotfiles_files_equal([string]$FileA, [string]$FileB) {
    $infoA = New-Object System.IO.FileInfo($FileA)
    $infoB = New-Object System.IO.FileInfo($FileB)
    if (-not $infoA.Exists -or -not $infoB.Exists) { return $false }
    if ($infoA.Length -ne $infoB.Length) { return $false }
    $hashA = (Get-FileHash -LiteralPath $FileA -Algorithm SHA256).Hash
    $hashB = (Get-FileHash -LiteralPath $FileB -Algorithm SHA256).Hash
    return ($hashA -eq $hashB)
}

function _dotfiles_resolve_peer_path([string]$RawPeer, [string]$ReferencePath) {
    $raw = $RawPeer
    if ($raw.StartsWith('\\?\UNC\')) {
        $raw = '\\' + $raw.Substring(8)
    } elseif ($raw.StartsWith('\\?\')) {
        $raw = $raw.Substring(4)
    }
    if ($raw.StartsWith('\') -and -not $raw.StartsWith('\\')) {
        $driveRoot = [System.IO.Path]::GetPathRoot((_dotfiles_norm_path $ReferencePath)).TrimEnd('\')
        $raw = $driveRoot + $raw
    } elseif (-not [System.IO.Path]::IsPathRooted($raw)) {
        $raw = Join-Path (Split-Path -Parent $ReferencePath) $raw
    }
    return (_dotfiles_norm_path $raw)
}

function _dotfiles_resolve_item_target($Item, [string]$DstPath) {
    $targets = @($Item.Target | Where-Object { $_ })
    if ($targets.Count -eq 0) { return $null }
    return (_dotfiles_resolve_peer_path ([string]$targets[0]) $DstPath)
}

function _dotfiles_epoch_seconds([string]$PathValue) {
    $it = Get-Item -LiteralPath $PathValue -Force -ErrorAction Stop
    return [DateTimeOffset]::new($it.LastWriteTimeUtc).ToUnixTimeSeconds()
}

function _dotfiles_inspect_entry($Entry) {
    $src = $Entry.SourcePath
    $dst = $Entry.TargetPath
    if (-not (Test-Path -LiteralPath $src)) {
        return @('MISSING-SRC', "source missing: $($Entry.SrcRel)")
    }

    $item = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue

    switch ($Entry.Method) {
        'hlink' {
            if (-not $item) { return @('MISSING', 'target missing') }
            if ($item.LinkType -in @('SymbolicLink', 'Junction')) {
                return @('WRONG-TYPE', 'target is a link/junction instead of hardlink')
            }
            if ($item.PSIsContainer) {
                return @('WRONG-TYPE', 'target is a directory')
            }
            if ($item.LinkType -eq 'HardLink') {
                foreach ($peer in @($item.Target)) {
                    if ($peer) {
                        $resolvedPeer = _dotfiles_resolve_peer_path ([string]$peer) $dst
                        if (_dotfiles_paths_equal $resolvedPeer $src) {
                            return @('OK', 'hardlink')
                        }
                    }
                }
            }
            $same = _dotfiles_files_equal $dst $src
            $detail = if ($same) { 'identical content' } else { 'modified content' }
            return @('BROKEN-HLINK', $detail)
        }
        'junction' {
            if (-not $item) { return @('MISSING', 'target missing') }
            if ($item.LinkType -in @('Junction', 'SymbolicLink')) {
                $resolved = _dotfiles_resolve_item_target $item $dst
                if ($resolved -and (_dotfiles_paths_equal $resolved $src)) {
                    return @('OK', 'junction')
                }
                return @('WRONG-TARGET', "points to $resolved")
            }
            return @('NOT-LINKED', 'unlinked path exists')
        }
        'symlink' {
            if (-not $item) { return @('MISSING', 'target missing') }
            if ($item.LinkType -eq 'SymbolicLink') {
                $resolved = _dotfiles_resolve_item_target $item $dst
                if ($resolved -and (_dotfiles_paths_equal $resolved $src)) {
                    return @('OK', 'symlink')
                }
                return @('WRONG-TARGET', "points to $resolved")
            }
            if ($item.LinkType -eq 'Junction') {
                return @('WRONG-TYPE', 'target is a junction instead of symlink')
            }
            return @('NOT-LINKED', 'unlinked path exists')
        }
        'copy' {
            if (-not $item) { return @('MISSING', 'target missing') }
            if ($item.LinkType -in @('SymbolicLink', 'Junction')) {
                return @('WRONG-TYPE', 'target is a link instead of copied file')
            }
            if ($item.PSIsContainer) {
                return @('WRONG-TYPE', 'target is a directory')
            }
            if (_dotfiles_files_equal $dst $src) {
                return @('OK', 'copy')
            }
            return @('DRIFTED', 'content differs')
        }
        'gpg' {
            if (-not $item -or -not $item.PSIsContainer) {
                return @('MISSING', 'target directory missing')
            }
            $gpgEpoch = _dotfiles_epoch_seconds $src
            $tracked = @($Entry.Files)
            if ($tracked.Count -eq 0) {
                $existing = @(Get-ChildItem -LiteralPath $dst -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin @('config', 'known_hosts', 'known_hosts.old', 'authorized_keys') })
                if ($existing.Count -eq 0) {
                    return @('MISSING', 'no extracted keys present')
                }
                foreach ($ef in $existing) {
                    $fEpoch = [DateTimeOffset]::new($ef.LastWriteTimeUtc).ToUnixTimeSeconds()
                    if ([Math]::Abs($fEpoch - $gpgEpoch) -gt 2) {
                        return @('DRIFTED', "date differs on $($ef.Name)")
                    }
                }
                return @('OK', 'gpg')
            }
            foreach ($relFile in $tracked) {
                $fp = Join-Path $dst $relFile
                $fi = Get-Item -LiteralPath $fp -Force -ErrorAction SilentlyContinue
                if (-not $fi) {
                    return @('MISSING', "missing $relFile")
                }
                if ($fi.LinkType -in @('SymbolicLink', 'Junction', 'HardLink')) {
                    return @('DRIFTED', "$relFile is a link instead of extracted key")
                }
                $fEpoch = [DateTimeOffset]::new($fi.LastWriteTimeUtc).ToUnixTimeSeconds()
                if ([Math]::Abs($fEpoch - $gpgEpoch) -gt 2) {
                    return @('DRIFTED', "date differs on $relFile")
                }
            }
            return @('OK', 'gpg')
        }
    }
    return @('INVALID', "unknown method $($Entry.Method)")
}

function _dotfiles_unique_backup([string]$DstPath) {
    $candidate = "$DstPath.bak"
    $idx = 1
    while (Test-Path -LiteralPath $candidate) {
        $candidate = "$DstPath.bak.$idx"
        $idx++
    }
    return $candidate
}

function _dotfiles_read_secret_plain([string]$PromptText) {
    $sec = Read-Host $PromptText -AsSecureString
    if (-not $sec) { return '' }
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function _dotfiles_run_gpg_with_passphrase([string]$GpgExe, [string]$Passphrase, [string[]]$GpgArgs) {
    $tmpBase = Join-Path ([System.IO.Path]::GetTempPath()) ("dotfiles_gpg_" + [guid]::NewGuid().ToString('N'))
    $pwFile = "$tmpBase.pw"
    $errFile = "$tmpBase.err"
    $gpgConf = Join-Path (Split-Path -Parent $GpgExe) 'gpgconf.exe'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($pwFile, $Passphrase, $utf8NoBom)
        $cleanArgs = @($GpgArgs | Where-Object { $_ -notin @('--batch', '--yes', '--no-tty', '--pinentry-mode', 'loopback', '--passphrase-fd', '0') })
        $allArgs = @('--batch', '--yes', '--no-tty', '--pinentry-mode', 'loopback', '--passphrase-file', $pwFile, '--logger-file', $errFile) + $cleanArgs
        & $GpgExe @allArgs >"$tmpBase.out" 2>"$tmpBase.serr"
        $rc = $LASTEXITCODE
        $errText = if (Test-Path -LiteralPath $errFile) { ([System.IO.File]::ReadAllText($errFile)).Trim() } else { '' }
        return @($rc, $errText)
    } finally {
        if (Test-Path -LiteralPath $gpgConf) {
            & $gpgConf --kill gpg-agent >$null 2>&1
        }
        Remove-Item -LiteralPath $pwFile, $errFile, "$tmpBase.out", "$tmpBase.serr" -Force -ErrorAction SilentlyContinue
    }
}

function _dotfiles_apply_gpg_entry($Entry, [bool]$AutoYes, [string]$Passphrase) {
    $gpgExe = _dotfiles_find_gpg
    if (-not $gpgExe) {
        return @($false, 'gpg.exe not found (install Git for Windows or GnuPG)')
    }
    $tarCmd = Get-Command tar.exe -ErrorAction SilentlyContinue
    if (-not $tarCmd) {
        return @($false, 'tar.exe not found')
    }

    $res = _dotfiles_inspect_entry $Entry
    $detail = $res[1]

    if (-not $AutoYes) {
        if (-not [Environment]::UserInteractive) {
            return @($true, 'SKIPPED (non-interactive)')
        }
        $ans = Read-Host "Extract '$($Entry.SrcRel)' into '$($Entry.RawTarget)' ($detail)? [y/N]"
        if ($ans -notmatch '^(?i)y(es)?$') {
            return @($true, 'SKIPPED')
        }
    }

    $pw = $Passphrase
    if (-not $pw) {
        if (-not [Environment]::UserInteractive) {
            return @($false, 'passphrase required in non-interactive mode')
        }
        $pw = _dotfiles_read_secret_plain "GPG passphrase for $($Entry.SrcRel)"
        if (-not $pw) {
            return @($false, 'empty GPG passphrase')
        }
    }

    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("dotfiles_gpg_" + [guid]::NewGuid().ToString('N'))
    $tmpTgz = Join-Path $tmpDir 'archive.tar.gz'
    $tmpOut = Join-Path $tmpDir 'extracted'
    New-Item -ItemType Directory -Path $tmpOut -Force | Out-Null

    try {
        $gpgRes = _dotfiles_run_gpg_with_passphrase $gpgExe $pw @(
            '--batch', '--yes', '--pinentry-mode', 'loopback', '--passphrase-fd', '0',
            '--decrypt', '-o', $tmpTgz, $Entry.SourcePath
        )
        if ($gpgRes[0] -ne 0) {
            return @($false, "GPG decryption failed: $($gpgRes[1])")
        }

        & $tarCmd.Source -xzf $tmpTgz -C $tmpOut 2>$null
        if ($LASTEXITCODE -ne 0) {
            return @($false, 'tar extraction failed')
        }

        $dst = $Entry.TargetPath
        if (-not (Test-Path -LiteralPath $dst -PathType Container)) {
            New-Item -ItemType Directory -Path $dst -Force | Out-Null
        }

        $extractedRoot = $tmpOut
        $topItems = @(Get-ChildItem -LiteralPath $tmpOut -Force)
        if ($topItems.Count -eq 1 -and $topItems[0].PSIsContainer -and $topItems[0].Name -in @('.ssh', 'ssh')) {
            $extractedRoot = $topItems[0].FullName
        }

        $srcStamp = (Get-Item -LiteralPath $Entry.SourcePath -Force).LastWriteTimeUtc
        $tracked = @($Entry.Files)
        $copiedCount = 0

        if ($tracked.Count -gt 0) {
            foreach ($relFile in $tracked) {
                $candFile = Join-Path $extractedRoot $relFile
                if (-not (Test-Path -LiteralPath $candFile -PathType Leaf)) {
                    $found = Get-ChildItem -LiteralPath $tmpOut -Filter (Split-Path -Leaf $relFile) -File -Recurse -Force -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($found) { $candFile = $found.FullName }
                }
                if (-not (Test-Path -LiteralPath $candFile -PathType Leaf)) {
                    return @($false, "archive missing expected file: $relFile")
                }
                $destFile = Join-Path $dst $relFile
                $destParent = Split-Path -Parent $destFile
                if ($destParent -and -not (Test-Path -LiteralPath $destParent)) {
                    New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                }
                if (Test-Path -LiteralPath $destFile) {
                    Remove-Item -LiteralPath $destFile -Force -ErrorAction Stop
                }
                Copy-Item -LiteralPath $candFile -Destination $destFile -Force -ErrorAction Stop
                (Get-Item -LiteralPath $destFile -Force).LastWriteTimeUtc = $srcStamp
                $copiedCount++
            }
        } else {
            Get-ChildItem -LiteralPath $extractedRoot -File -Force | ForEach-Object {
                if ($_.Name -notin @('config', 'known_hosts', 'known_hosts.old')) {
                    $destFile = Join-Path $dst $_.Name
                    if (Test-Path -LiteralPath $destFile) {
                        Remove-Item -LiteralPath $destFile -Force -ErrorAction Stop
                    }
                    Copy-Item -LiteralPath $_.FullName -Destination $destFile -Force -ErrorAction Stop
                    (Get-Item -LiteralPath $destFile -Force).LastWriteTimeUtc = $srcStamp
                    $copiedCount++
                }
            }
        }

        if ($copiedCount -eq 0) {
            return @($false, 'no files extracted from archive')
        }
        return @($true, 'APPLIED')
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function _dotfiles_apply_entry($Entry, [bool]$DryRun = $false, [bool]$AutoYes = $false, [string]$Passphrase = '') {
    $res = _dotfiles_inspect_entry $Entry
    $status = $res[0]
    $detail = $res[1]
    if ($status -eq 'OK') {
        return @($true, 'OK')
    }
    if ($status -eq 'MISSING-SRC') {
        return @($false, $detail)
    }
    if ($DryRun) {
        return @($true, "WOULD-APPLY ($status)")
    }
    if ($Entry.Method -eq 'gpg') {
        return (_dotfiles_apply_gpg_entry $Entry $AutoYes $Passphrase)
    }

    $src = $Entry.SourcePath
    $dst = $Entry.TargetPath
    $parent = Split-Path -Parent $dst
    $backup = $null

    try {
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
        }

        $item = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
        if ($item) {
            if ($item.LinkType -eq 'Junction') {
                [System.IO.Directory]::Delete($dst, $false)
            } elseif ($item.LinkType -eq 'SymbolicLink') {
                if ($item.PSIsContainer) {
                    [System.IO.Directory]::Delete($dst, $false)
                } else {
                    [System.IO.File]::Delete($dst)
                }
            } elseif ($Entry.Method -eq 'copy' -and -not $item.PSIsContainer) {
            } elseif ((-not $item.PSIsContainer) -and (Test-Path -LiteralPath $src -PathType Leaf) -and (_dotfiles_files_equal $dst $src)) {
                Remove-Item -LiteralPath $dst -Force -ErrorAction Stop
            } else {
                $backup = _dotfiles_unique_backup $dst
                Move-Item -LiteralPath $dst -Destination $backup -Force -ErrorAction Stop
            }
        }

        switch ($Entry.Method) {
            'hlink' {
                New-Item -ItemType HardLink -Path $dst -Value $src -Force -ErrorAction Stop | Out-Null
            }
            'junction' {
                if (-not (Test-Path -LiteralPath $src -PathType Container)) {
                    return @($false, "junction source is not a directory: $($Entry.SrcRel)")
                }
                New-Item -ItemType Junction -Path $dst -Value $src -Force -ErrorAction Stop | Out-Null
            }
            'symlink' {
                New-Item -ItemType SymbolicLink -Path $dst -Value $src -Force -ErrorAction Stop | Out-Null
            }
            'copy' {
                Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
            }
        }
        $msg = if ($backup) { "APPLIED (backup: $backup)" } else { 'APPLIED' }
        return @($true, $msg)
    } catch {
        return @($false, $_.Exception.Message)
    }
}

function _dotfiles_portable_target([string]$TargetAbs, [string]$ActiveOs) {
    $normTarget = _dotfiles_norm_path $TargetAbs
    if ($ActiveOs -eq 'win') {
        foreach ($varName in @('APPDATA', 'LOCALAPPDATA', 'ONEDRIVE')) {
            $base = _dotfiles_env_value $varName
            if ($base) {
                $normBase = (_dotfiles_norm_path $base) + '\'
                if ($normTarget.StartsWith($normBase, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $rel = $normTarget.Substring($normBase.Length).Replace('\', '/')
                    return "`$$varName/$rel"
                }
            }
        }
    }
    $homeBase = (_dotfiles_norm_path (_dotfiles_home_dir)) + '\'
    if ($normTarget.StartsWith($homeBase, [System.StringComparison]::OrdinalIgnoreCase)) {
        $relHome = $normTarget.Substring($homeBase.Length).Replace('\', '/')
        return "~/$relHome"
    }
    return $normTarget.Replace('\', '/')
}

function _dotfiles_default_src_rel([string]$PortableTarget, [string]$ActiveOs) {
    $cleaned = $PortableTarget
    foreach ($prefix in @('~/', '$APPDATA/', '$LOCALAPPDATA/', '/')) {
        if ($cleaned.StartsWith($prefix)) {
            $cleaned = $cleaned.Substring($prefix.Length)
            break
        }
    }
    $parts = @($cleaned.Split('/') | Where-Object { $_ })
    if ($parts.Count -gt 1 -and $parts[0].StartsWith('.') -and $parts[0].Length -gt 1) {
        $parts[0] = $parts[0].Substring(1)
    }
    $rel = ($parts -join '/')
    if ($ActiveOs -eq 'wsl' -and $PortableTarget.StartsWith('/etc/')) {
        $leaf = ($PortableTarget.Split('/'))[-1]
        $rel = "wsl/etc_$leaf"
    }
    return $rel
}

function dotfiles_apply {
    $manifestArg = $null
    $targetOs = 'win'
    $dryRun = $false
    $verboseOk = $false
    $autoYes = $false
    $passphrase = ''

    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        switch ($a) {
            '--os' { $i++; $targetOs = [string]$args[$i] }
            '--dry-run' { $dryRun = $true }
            '--verbose' { $verboseOk = $true }
            '-v' { $verboseOk = $true }
            '--yes' { $autoYes = $true }
            '-y' { $autoYes = $true }
            '--passphrase' { $i++; $passphrase = [string]$args[$i] }
            default {
                if (-not $manifestArg) { $manifestArg = $a }
            }
        }
    }

    try {
        $manifest = _dotfiles_find_manifest $manifestArg
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
            log_error "Manifest not found: $manifest"
            $global:LASTEXITCODE = 1
            return
        }
        $entries = @(_dotfiles_parse_manifest $manifest $targetOs)
        $failures = 0
        foreach ($entry in $entries) {
            $res = _dotfiles_apply_entry $entry $dryRun $autoYes $passphrase
            $ok = $res[0]
            $msg = $res[1]
            $section = "$($entry.OsName).$($entry.Method)"
            if (-not $ok) {
                $failures++
                log_error ("[ERROR] {0,-13} {1} -> {2} ({3})" -f $section, $entry.RawTarget, $entry.SrcRel, $msg)
            } elseif ($msg -ne 'OK' -or $verboseOk) {
                if ($msg -match '^([A-Z-]+)\s*(\(.+\))$') {
                    Write-Host ("[{0}] {1,-13} {2} -> {3} {4}" -f $Matches[1], $section, $entry.RawTarget, $entry.SrcRel, $Matches[2])
                } else {
                    Write-Host ("[{0}] {1,-13} {2} -> {3}" -f $msg, $section, $entry.RawTarget, $entry.SrcRel)
                }
            }
        }
        $global:LASTEXITCODE = if ($failures -gt 0) { 1 } else { 0 }
    } catch {
        log_error "dotfiles_apply: $($_.Exception.Message)"
        $global:LASTEXITCODE = 1
    }
}

function dotfiles_status {
    $manifestArg = $null
    $targetOs = 'win'

    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        switch ($a) {
            '--os' { $i++; $targetOs = [string]$args[$i] }
            default {
                if (-not $manifestArg) { $manifestArg = $a }
            }
        }
    }

    try {
        $manifest = _dotfiles_find_manifest $manifestArg
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
            log_error "Manifest not found: $manifest"
            $global:LASTEXITCODE = 1
            return
        }
        $entries = @(_dotfiles_parse_manifest $manifest $targetOs)
        if ($entries.Count -eq 0) {
            Write-Host "No entries configured for '$targetOs' in $manifest"
            $global:LASTEXITCODE = 0
            return
        }
        $unhealthy = 0
        foreach ($entry in $entries) {
            $res = _dotfiles_inspect_entry $entry
            $code = $res[0]
            $detail = $res[1]
            if ($code -ne 'OK') { $unhealthy++ }
            $section = "$($entry.OsName).$($entry.Method)"
            $suffix = if ($code -ne 'OK') { " ($detail)" } else { '' }
            Write-Host ("[{0}] {1,-13} {2} -> {3}{4}" -f $code, $section, $entry.RawTarget, $entry.SrcRel, $suffix)
        }
        $global:LASTEXITCODE = if ($unhealthy -gt 0) { 1 } else { 0 }
    } catch {
        log_error "dotfiles_status: $($_.Exception.Message)"
        $global:LASTEXITCODE = 1
    }
}

function dotfiles_save {
    $targetArg = $null
    $srcRel = $null
    $method = $null
    $targetOs = 'win'
    $mode = $null
    $sudo = $false
    $manifestArg = $null
    $passphrase = ''
    $filesList = @()

    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        switch ($a) {
            '--to' { $i++; $srcRel = [string]$args[$i] }
            '--method' { $i++; $method = [string]$args[$i] }
            '--os' { $i++; $targetOs = [string]$args[$i] }
            '--mode' { $i++; $mode = [string]$args[$i] }
            '--sudo' { $sudo = $true }
            '--manifest' { $i++; $manifestArg = [string]$args[$i] }
            '--passphrase' { $i++; $passphrase = [string]$args[$i] }
            '--files' { $i++; $filesList = @(([string]$args[$i]).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            default {
                if (-not $targetArg) { $targetArg = $a }
            }
        }
    }

    if (-not $targetArg) {
        log_error "Usage: dotfiles_save <target> [--to <rel_path>] [--method hlink|junction|symlink|copy|gpg]"
        $global:LASTEXITCODE = 1
        return
    }

    try {
        $manifest = _dotfiles_find_manifest $manifestArg
        $targetAbs = _dotfiles_expand_target $targetArg
        $item = Get-Item -LiteralPath $targetAbs -Force -ErrorAction SilentlyContinue
        if (-not $item) {
            throw "Target path does not exist: $targetAbs"
        }
        $portableKey = _dotfiles_portable_target $targetAbs $targetOs
        $dotfilesDir = Split-Path -Parent $manifest

        if (Test-Path -LiteralPath $manifest -PathType Leaf) {
            $existingEntries = @(_dotfiles_parse_manifest $manifest $targetOs | Where-Object { $_.RawTarget -eq $portableKey })
            if ($existingEntries.Count -gt 0) {
                if (-not $method) { $method = $existingEntries[0].Method }
                if (-not $srcRel) { $srcRel = $existingEntries[0].SrcRel }
                if ($filesList.Count -eq 0 -and $existingEntries[0].Files) { $filesList = @($existingEntries[0].Files) }
            }
        }

        $isDir = $item.PSIsContainer -and ($item.LinkType -notin @('Junction', 'SymbolicLink'))
        if (-not $method) {
            if ($targetOs -eq 'win') {
                $method = if ($isDir) { 'junction' } else { 'hlink' }
            } else {
                $method = if ($sudo) { 'copy' } else { 'symlink' }
            }
        }

        if ($method -eq 'gpg') {
            $gpgExe = _dotfiles_find_gpg
            if (-not $gpgExe) { throw 'gpg.exe not found (install Git for Windows or GnuPG)' }
            $tarCmd = Get-Command tar.exe -ErrorAction SilentlyContinue
            if (-not $tarCmd) { throw 'tar.exe not found' }

            $rel = if ($srcRel) { $srcRel.Replace('\', '/') } else { '$ONEDRIVE/dotfiles/ssh-backup.tar.gz.gpg' }
            $sourceAbs = _dotfiles_resolve_source $dotfilesDir $rel
            if ($filesList.Count -eq 0) {
                $filesList = @(_dotfiles_default_gpg_files $portableKey)
            }
            if ($filesList.Count -eq 0) {
                $filesList = @(Get-ChildItem -LiteralPath $targetAbs -File -Force | Where-Object { $_.Name -notin @('config', 'known_hosts', 'known_hosts.old', 'authorized_keys') } | ForEach-Object { $_.Name })
            }
            foreach ($f in $filesList) {
                if (-not (Test-Path -LiteralPath (Join-Path $targetAbs $f) -PathType Leaf)) {
                    throw "Missing key file to archive: $(Join-Path $targetAbs $f)"
                }
            }

            $pw = $passphrase
            if (-not $pw) {
                $pw = _dotfiles_read_secret_plain "GPG passphrase for $rel"
                $pw2 = _dotfiles_read_secret_plain "Confirm GPG passphrase"
                if (-not $pw) { throw 'Empty GPG passphrase' }
                if ($pw -ne $pw2) { throw 'Passphrases do not match' }
            }

            $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("dotfiles_gpg_save_" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
            $tmpTgz = Join-Path $tmpDir 'archive.tar.gz'
            try {
                & $tarCmd.Source -czf $tmpTgz -C $targetAbs @filesList
                if ($LASTEXITCODE -ne 0) { throw 'tar archive creation failed' }

                $srcParent = Split-Path -Parent $sourceAbs
                if ($srcParent -and -not (Test-Path -LiteralPath $srcParent)) {
                    New-Item -ItemType Directory -Path $srcParent -Force | Out-Null
                }
                $gpgRes = _dotfiles_run_gpg_with_passphrase $gpgExe $pw @(
                    '--batch', '--yes', '--pinentry-mode', 'loopback', '--passphrase-fd', '0',
                    '--symmetric', '--cipher-algo', 'AES256', '-o', $sourceAbs, $tmpTgz
                )
                if ($gpgRes[0] -ne 0) {
                    throw "GPG encryption failed: $($gpgRes[1])"
                }
                $srcStamp = (Get-Item -LiteralPath $sourceAbs -Force).LastWriteTimeUtc
                foreach ($f in $filesList) {
                    (Get-Item -LiteralPath (Join-Path $targetAbs $f) -Force).LastWriteTimeUtc = $srcStamp
                }
            } finally {
                Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            }

            _dotfiles_upsert_json $manifest $targetOs 'gpg' $portableKey $rel $false $null $filesList
            Write-Host ("[SAVED] {0,-13} {1} -> {2}" -f "$targetOs.gpg", $portableKey, $rel)
            $global:LASTEXITCODE = 0
            return
        }

        $rel = if ($srcRel) { $srcRel } else { _dotfiles_default_src_rel $portableKey $targetOs }
        if ($rel -notmatch '^(\$|%|~|[A-Za-z]:[\\/]|\\\\|/)') {
            $rel = $rel.Replace('\', '/').TrimStart('/')
        }
        $sourceAbs = _dotfiles_resolve_source $dotfilesDir $rel

        if (-not (Test-Path -LiteralPath $sourceAbs)) {
            $srcParent = Split-Path -Parent $sourceAbs
            if ($srcParent -and -not (Test-Path -LiteralPath $srcParent)) {
                New-Item -ItemType Directory -Path $srcParent -Force | Out-Null
            }
            if ($isDir) {
                Copy-Item -LiteralPath $targetAbs -Destination $sourceAbs -Recurse -Force -ErrorAction Stop
            } else {
                Copy-Item -LiteralPath $targetAbs -Destination $sourceAbs -Force -ErrorAction Stop
            }
        }

        _dotfiles_upsert_json $manifest $targetOs $method $portableKey $rel $sudo $mode

        if ($isDir -and ($method -in @('junction', 'symlink'))) {
            Remove-Item -LiteralPath $targetAbs -Recurse -Force -ErrorAction Stop
        }

        $entry = [PSCustomObject]@{
            OsName     = $targetOs
            Method     = $method
            RawTarget  = $portableKey
            TargetPath = $targetAbs
            SrcRel     = $rel
            SourcePath = $sourceAbs
            Sudo       = $sudo
            Mode       = $mode
            Files      = @()
        }
        $res = _dotfiles_apply_entry $entry $false
        if (-not $res[0]) {
            throw "Failed to link saved dotfile ${portableKey}: $($res[1])"
        }
        Write-Host ("[SAVED] {0,-13} {1} -> {2}" -f "$targetOs.$method", $portableKey, $rel)
        $global:LASTEXITCODE = 0
    } catch {
        log_error "dotfiles_save: $($_.Exception.Message)"
        $global:LASTEXITCODE = 1
    }
}
