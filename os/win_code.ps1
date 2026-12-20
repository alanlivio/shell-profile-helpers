function _win_wsl_auto {
    param(
        [string]$executable,
        [string]$folder_path = (Get-Location).ProviderPath,
        [string[]]$extra_args
    )
    if ([string]::IsNullOrWhiteSpace($executable)) {
        return
    }
    if ([string]::IsNullOrWhiteSpace($folder_path)) {
        $folder_path = (Get-Location).ProviderPath
    }
    $is_unc = (Get-Location).ProviderPath.StartsWith('\\')
    if ($folder_path -like '-*') {
        if ($is_unc) { Push-Location $env:TEMP }
        try {
            & $executable $folder_path @extra_args
        } finally {
            if ($is_unc) { Pop-Location }
        }
        return
    }
    $resolved_path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($folder_path)
    if (Test-Path -LiteralPath $resolved_path -PathType Container) {
        $dir_name = Split-Path -Path $resolved_path -Leaf
        $preferred_ws = Join-Path -Path $resolved_path -ChildPath "$dir_name.code-workspace"
        if (Test-Path -LiteralPath $preferred_ws -PathType Leaf) {
            $resolved_path = $preferred_ws
        } else {
            $ws_file = Get-ChildItem -LiteralPath $resolved_path -Filter '*.code-workspace' -File -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1
            if ($ws_file) {
                $resolved_path = $ws_file.FullName
            }
        }
    }
    $is_file = if (Test-Path -LiteralPath $resolved_path) {
        Test-Path -LiteralPath $resolved_path -PathType Leaf
    } else {
        [System.IO.Path]::HasExtension($resolved_path)
    }
    if ($resolved_path -match '^\\\\wsl(?:\.localhost|\$)\\[^\\]+$') {
        $resolved_path += '\'
    }
    if ($is_unc) { Push-Location $env:TEMP }
    try {
        if ($resolved_path -match '^\\\\wsl(?:\.localhost|\$)\\([^\\]+)\\(.*)$') {
            $distro_name = $matches[1]
            $linux_path = '/' + ($matches[2] -replace '\\', '/')
            if ($is_file) {
                & $executable --file-uri "vscode-remote://wsl+$distro_name$linux_path" @extra_args
            } else {
                & $executable --folder-uri "vscode-remote://wsl+$distro_name$linux_path" @extra_args
            }
        } else {
            & $executable $resolved_path @extra_args
        }
    } finally {
        if ($is_unc) { Pop-Location }
    }
}

# -- code --

function _code_get_executable {
    $candidates = @(
        "$env:LOCALAPPDATA\Programs\Microsoft VS Code\bin\code.cmd",
        "$env:ProgramFiles\Microsoft VS Code\bin\code.cmd",
        "${env:ProgramFiles(x86)}\Microsoft VS Code\bin\code.cmd"
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }
    return $null
}

function code_install_extensions {
    param (
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)] [string[]]$extensions
    )
    $executable = _code_get_executable
    if (-not $executable) {
        return
    }
    $installed = @(& $executable --list-extensions)
    foreach ($ext in $extensions) {
        if ($installed -notcontains $ext) {
            & $executable --install-extension $ext
        }
    }
}

function code_install_extensions_from_txt {
    param([string]$path)
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path $path)) {
        return $false
    }
    $extensions = Get-Content $path | ForEach-Object { ($_ -split '#')[0].Trim() } | Where-Object { $_ }
    code_install_extensions -extensions $extensions
}

function code_wsl_auto {
    param(
        [Parameter(Position = 0)] [string]$folder_path = (Get-Location).ProviderPath,
        [Parameter(ValueFromRemainingArguments = $true)] [string[]]$extra_args
    )
    $executable = _code_get_executable
    if (-not $executable) {
        return
    }
    _win_wsl_auto -executable $executable -folder_path $folder_path -extra_args $extra_args
}

function code_alias_to_auto_open_wsl {
    if (-not [Environment]::UserInteractive) { return }
    $executable = _code_get_executable
    if ($executable) {
        Set-Alias -Name code -Value code_wsl_auto -Scope Global -Option AllScope -Force
    }
}

function code_win_modern_context_menu_add {
    param(
        [string]$name = "code_wsl_auto",
        [string]$title = "Open with Code (Auto WSL)",
        [string]$ps_function = "code_wsl_auto"
    )
    $icon = "$env:LOCALAPPDATA\Programs\Microsoft VS Code\Code.exe,0"
    win_modern_context_menu_add -name $name -title $title -ps_function $ps_function -icon $icon
}

function code_win_modern_context_menu_remove {
    param([string]$name = "code_wsl_auto")
    win_modern_context_menu_remove -name $name
}

# -- antigravity-ide --

function _antigravity_ide_get_executable {
    $candidates = @(
        "$env:LOCALAPPDATA\Programs\Antigravity IDE\bin\antigravity-ide.cmd",
        "$env:ProgramFiles\Antigravity IDE\bin\antigravity-ide.cmd",
        "${env:ProgramFiles(x86)}\Antigravity IDE\bin\antigravity-ide.cmd"
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }
    return $null
}

function antigravity_ide_install_extensions {
    param(
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)] [string[]]$extensions
    )
    $executable = _antigravity_ide_get_executable
    if (-not $executable) {
        return
    }
    $installed = @(& $executable --list-extensions)
    foreach ($ext in $extensions) {
        if ($installed -notcontains $ext) {
            & $executable --install-extension $ext
        }
    }
}

function antigravity_ide_install_extensions_from_txt {
    param([string]$path)
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path $path)) {
        return $false
    }
    $extensions = Get-Content $path | ForEach-Object { ($_ -split '#')[0].Trim() } | Where-Object { $_ }
    antigravity_ide_install_extensions -extensions $extensions
}

function antigravity_ide_uninstall_extension_all {
    $executable = _antigravity_ide_get_executable
    if (-not $executable) {
        return
    }
    $prev_count = -1
    while ($true) {
        $installed = @(& $executable --list-extensions 2>$null | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[^\s]+\.[^\s]+$' })
        if ($installed.Count -eq 0 -or $installed.Count -eq $prev_count) {
            break
        }
        $prev_count = $installed.Count
        $cli_args = foreach ($ext in $installed) { '--uninstall-extension'; $ext }
        & $executable @cli_args
    }
}

function antigravity_ide_open_wsl_auto {
    param(
        [Parameter(Position = 0)] [string]$folder_path = (Get-Location).ProviderPath,
        [Parameter(ValueFromRemainingArguments = $true)] [string[]]$extra_args
    )
    $executable = _antigravity_ide_get_executable
    if (-not $executable) {
        return
    }
    _win_wsl_auto -executable $executable -folder_path $folder_path -extra_args $extra_args
}

function antigravity_ide_alias_to_open_wsl_auto {
    if (-not [Environment]::UserInteractive) { return }
    $executable = _antigravity_ide_get_executable
    if ($executable) {
        Set-Alias -Name antigravity-ide -Value antigravity_ide_open_wsl_auto -Scope Global -Option AllScope -Force
    }
}

function antigravity_ide_win_modern_context_menu_add {
    param(
        [string]$name = "antigravity_ide_open_wsl_auto",
        [string]$title = "Open with Antigravity IDE (Auto WSL)",
        [string]$ps_function = "antigravity_ide_open_wsl_auto"
    )
    $icon = "$env:LOCALAPPDATA\Programs\Antigravity IDE\Antigravity IDE.exe,0"
    win_modern_context_menu_add -name $name -title $title -ps_function $ps_function -icon $icon
}

function antigravity_ide_win_modern_context_menu_remove {
    param([string]$name = "antigravity_ide_open_wsl_auto")
    win_modern_context_menu_remove -name $name
}

function antigravity_ide_fix_menu_start {
    $shortcut_path = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Antigravity IDE\Antigravity IDE.lnk"
    if (-not (Test-Path -LiteralPath $shortcut_path)) {
        return
    }
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($shortcut_path)
    $clean_args = ($sc.Arguments -replace '(?:^|\s)--no-sandbox(?=\s|$)', '').Trim()
    $new_args = if ($clean_args) { "--no-sandbox $clean_args" } else { "--no-sandbox" }
    if ($sc.Arguments -ne $new_args) {
        $sc.Arguments = $new_args
        $sc.Save()
    }
}

function antigravity_ide_shortcut_default_open_wsl {
    param(
        [string]$distro = "",
        [string]$folder_path = ""
    )
    if ([string]::IsNullOrWhiteSpace($distro)) {
        if (Get-Command wsl_get_default -ErrorAction SilentlyContinue) {
            $distro = (wsl_get_default | Select-Object -First 1)
        }
        if ([string]::IsNullOrWhiteSpace($distro)) {
            $distro = "Ubuntu"
        }
    }
    $wsl_arg = if (-not [string]::IsNullOrWhiteSpace($folder_path)) {
        $linux_path = if ($folder_path.StartsWith('/')) { $folder_path } else { "/$folder_path" }
        "--folder-uri vscode-remote://wsl+$distro$linux_path"
    } else {
        "--remote wsl+$distro"
    }
    $shortcut_paths = @(
        "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Antigravity IDE\Antigravity IDE.lnk",
        "$env:APPDATA\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\Antigravity IDE.lnk",
        "$env:USERPROFILE\Desktop\Antigravity IDE.lnk"
    )
    $sh = New-Object -ComObject WScript.Shell
    foreach ($shortcut_path in $shortcut_paths) {
        if (-not (Test-Path -LiteralPath $shortcut_path)) {
            continue
        }
        $sc = $sh.CreateShortcut($shortcut_path)
        $clean_args = ($sc.Arguments -replace '(?:^|\s)--remote\s+wsl\+[^\s]+', '' -replace '(?:^|\s)--folder-uri\s+"?vscode-remote://wsl\+[^\s"]+"?', '').Trim()
        $new_args = if ($clean_args) { "$clean_args $wsl_arg" } else { $wsl_arg }
        if ($sc.Arguments -ne $new_args) {
            $sc.Arguments = $new_args
            $sc.Save()
        }
    }
}
