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

function _dotfiles_parse_manifest([string]$ManifestPath, [string]$TargetOs = 'win') {
    $validOs = @('win', 'wsl', 'ubu')
    $validMethods = @('hlink', 'junction', 'symlink', 'copy')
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
                }
                if (-not $srcRel) {
                    throw "Missing 'src' for '$rawTarget' in $osName.$methodName"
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
                })
            }
        }
    }
    return $entries.ToArray()
}

function _dotfiles_upsert_json([string]$ManifestPath, [string]$OsName, [string]$Method, [string]$TargetKey, [string]$SrcRel, [bool]$Sudo, [string]$Mode) {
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

    $val = if ($Sudo -or $Mode) {
        $spec = [ordered]@{ src = $SrcRel }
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

function _dotfiles_apply_entry($Entry, [bool]$DryRun = $false) {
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
        foreach ($varName in @('APPDATA', 'LOCALAPPDATA')) {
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

    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        switch ($a) {
            '--os' { $i++; $targetOs = [string]$args[$i] }
            '--dry-run' { $dryRun = $true }
            '--verbose' { $verboseOk = $true }
            '-v' { $verboseOk = $true }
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
            $res = _dotfiles_apply_entry $entry $dryRun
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

    for ($i = 0; $i -lt $args.Count; $i++) {
        $a = [string]$args[$i]
        switch ($a) {
            '--to' { $i++; $srcRel = [string]$args[$i] }
            '--method' { $i++; $method = [string]$args[$i] }
            '--os' { $i++; $targetOs = [string]$args[$i] }
            '--mode' { $i++; $mode = [string]$args[$i] }
            '--sudo' { $sudo = $true }
            '--manifest' { $i++; $manifestArg = [string]$args[$i] }
            default {
                if (-not $targetArg) { $targetArg = $a }
            }
        }
    }

    if (-not $targetArg) {
        log_error "Usage: dotfiles_save <target> [--to <rel_path>] [--method hlink|junction|symlink|copy]"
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
        $isDir = $item.PSIsContainer -and ($item.LinkType -notin @('Junction', 'SymbolicLink'))
        if (-not $method) {
            if ($targetOs -eq 'win') {
                $method = if ($isDir) { 'junction' } else { 'hlink' }
            } else {
                $method = if ($sudo) { 'copy' } else { 'symlink' }
            }
        }

        $portableKey = _dotfiles_portable_target $targetAbs $targetOs
        $rel = if ($srcRel) { $srcRel } else { _dotfiles_default_src_rel $portableKey $targetOs }
        $rel = $rel.Replace('\', '/').TrimStart('/')
        $dotfilesDir = Split-Path -Parent $manifest
        $sourceAbs = _dotfiles_norm_path (Join-Path $dotfilesDir $rel)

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
