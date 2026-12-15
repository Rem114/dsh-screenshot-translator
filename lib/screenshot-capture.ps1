#requires -Version 5.1
<#
.SYNOPSIS
Persistent Windows screenshot selection helper for the DSH control panel.

.DESCRIPTION
The helper owns a global hotkey and a small WinForms message loop. It captures
the physical virtual desktop before showing its own overlay, lets the user drag
a rectangle, saves a PNG, and emits line-delimited JSON events on stdout.
Diagnostics are written only to helper.log inside StateDir.

Protocol stdout:
  {"type":"ready","hotkey":"Ctrl+Alt+D"}
  {"type":"hotkey","hotkey":"Ctrl+Alt+Shift+F11"} (runtime re-registration)
  {"type":"capture","id":"...","path":"...","width":N,"height":N}
  {"type":"exit"}

State files:
  helper-config.json     {"hotkey":"Ctrl+Alt+D","showBubble":true}
  capture-request.json   {"id":"request-id"} (optional host-initiated capture)
  helper-control.json    {"action":"exit"} or {"action":"hotkey","hotkey":"..."}
  helper-exit            Empty sentinel file (also accepts "exit" and "exit.control")
  result-window-state.json  Last user-selected result width and height in DIP
  <id>.request.json      Metadata written after a successful selection
  result-<id>.json       Written by the host after analysis
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$StateDir,

    [ValidateNotNullOrEmpty()]
    [string]$Hotkey = 'Ctrl+Alt+D'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::OutputEncoding = $script:Utf8NoBom
    $OutputEncoding = $script:Utf8NoBom
} catch {
    # Console encoding changes can be unavailable when no console is attached.
}

if (-not [System.IO.Path]::IsPathRooted($StateDir)) {
    $StateDir = Join-Path (Get-Location).ProviderPath $StateDir
}
$script:StateDir = [System.IO.Path]::GetFullPath($StateDir)
$script:LogPath = Join-Path $script:StateDir 'helper.log'
$script:ConfigPath = Join-Path $script:StateDir 'helper-config.json'
$script:ControlPath = Join-Path $script:StateDir 'helper-control.json'
$script:CaptureRequestPath = Join-Path $script:StateDir 'capture-request.json'
$script:ResultWindowStatePath = Join-Path $script:StateDir 'result-window-state.json'
$script:ClipboardPending = @{}
$script:LookupUri = $null
$script:LookupSecret = [string]$env:DSH_TRANSLATOR_IPC_KEY
$lookupPort = 0
if ($script:LookupSecret -cmatch '^[a-f0-9]{64}$' -and [int]::TryParse($env:DSH_TRANSLATOR_IPC_PORT, [ref]$lookupPort) -and $lookupPort -ge 1 -and $lookupPort -le 65535) {
    $script:LookupUri = [uri]('http://127.0.0.1:{0}/word-lookup' -f $lookupPort)
}
$env:DSH_TRANSLATOR_IPC_KEY = $null
$env:DSH_TRANSLATOR_IPC_PORT = $null

$script:ShuttingDown = $false
$script:ExitEmitted = $false
$script:HotkeyWindow = $null
$script:HotkeyRegistered = $false
$script:ActiveHotkey = $null
$script:ActiveBinding = $null
$script:ShowBubble = $true
$script:HoverLookupEnabled = $true
$script:SelectionLookupEnabled = $true
$script:ResultFontScale = 110
$script:ConfigSignature = $null
$script:ControlSignature = $null
$script:CaptureRequestSignature = $null
$script:SelectionForm = $null
$script:SelectionState = $null
$script:ResultWindows = @{}
$script:ResultPending = @{}
$script:ResultErrorSignatures = @{}
$script:ApplicationContext = $null
$script:HousekeepingTimer = $null

try {
    [System.IO.Directory]::CreateDirectory($script:StateDir) | Out-Null
} catch {
    [Console]::Error.WriteLine("Unable to create screenshot state directory: $($_.Exception.Message)")
    exit 1
}

function Write-Log {
    param(
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO',
        [string]$Message,
        [System.Exception]$Exception
    )

    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('o'), $Level, (([string]$Message) -replace "`r`n|`n|`r", ' | ')
    if ($null -ne $Exception) {
        $exceptionText = $Exception.ToString() -replace "`r`n|`n|`r", ' | '
        $line = '{0} :: {1}' -f $line, $exceptionText
    }

    try {
        [System.IO.File]::AppendAllText($script:LogPath, $line + [Environment]::NewLine, $script:Utf8NoBom)
    } catch {
        # Logging must never interfere with the protocol or UI.
    }
}

function Write-ProtocolEvent {
    param([System.Collections.IDictionary]$Payload)

    if ($script:ExitEmitted) {
        return
    }

    try {
        $json = $Payload | ConvertTo-Json -Compress -Depth 6
        [Console]::Out.WriteLine($json)
        [Console]::Out.Flush()
    } catch {
        Write-Log -Level ERROR -Message 'Failed to write a protocol event.' -Exception $_.Exception
    }
}

function Get-ObjectProperty {
    param(
        $InputObject,
        [string]$Name
    )

    if ($null -eq $InputObject) {
        return $null
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Get-ObjectPropertyAny {
    param(
        $InputObject,
        [string[]]$Names
    )

    foreach ($name in @($Names)) {
        $value = Get-ObjectProperty -InputObject $InputObject -Name $name
        if ($null -ne $value) { return $value }
    }
    return $null
}

function Get-FileSignature {
    param([string]$Path)

    try {
        $item = [System.IO.FileInfo]::new($Path)
        if (-not $item.Exists) {
            return $null
        }
        return '{0}:{1}' -f $item.LastWriteTimeUtc.Ticks, $item.Length
    } catch {
        return $null
    }
}

function Read-Utf8JsonFile {
    param([string]$Path)

    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $reader = [System.IO.StreamReader]::new($stream, $script:Utf8NoBom, $true)
        $text = $reader.ReadToEnd()
        if ([string]::IsNullOrWhiteSpace($text)) {
            throw "JSON file is empty: $Path"
        }
        return ConvertFrom-Json -InputObject $text
    } finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        } elseif ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Write-Utf8JsonFileAtomic {
    param(
        [string]$Path,
        $Value
    )

    $directory = [System.IO.Path]::GetDirectoryName($Path)
    [System.IO.Directory]::CreateDirectory($directory) | Out-Null
    $temporaryPath = '{0}.{1}.tmp' -f $Path, [Guid]::NewGuid().ToString('N')
    $backupPath = '{0}.{1}.bak' -f $Path, [Guid]::NewGuid().ToString('N')
    $json = $Value | ConvertTo-Json -Depth 8
    try {
        [System.IO.File]::WriteAllText($temporaryPath, $json, $script:Utf8NoBom)
        if ([System.IO.File]::Exists($Path)) {
            [System.IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
        } else {
            [System.IO.File]::Move($temporaryPath, $Path)
        }
    } finally {
        try {
            if ([System.IO.File]::Exists($temporaryPath)) {
                [System.IO.File]::Delete($temporaryPath)
            }
            if ([System.IO.File]::Exists($backupPath)) {
                [System.IO.File]::Delete($backupPath)
            }
        } catch {
            # A leftover temp or backup file is harmless and can be inspected later.
        }
    }
}

function Consume-Utf8JsonFile {
    param([string]$Path)

    if (-not [System.IO.File]::Exists($Path)) {
        return $null
    }

    $consumedPath = '{0}.{1}.consumed' -f $Path, [Guid]::NewGuid().ToString('N')
    try {
        # Rename first so exactly one poll can claim a command. The host can then
        # publish the next command without an old action being processed twice.
        [System.IO.File]::Move($Path, $consumedPath)
    } catch {
        if (-not [System.IO.File]::Exists($Path)) {
            return $null
        }
        throw
    }

    try {
        return Read-Utf8JsonFile -Path $consumedPath
    } finally {
        try {
            [System.IO.File]::Delete($consumedPath)
        } catch {
            Write-Log -Level WARN -Message "Could not delete consumed control file $consumedPath." -Exception $_.Exception
        }
    }
}

function ConvertTo-SafeDisplayText {
    param($Value)

    if ($null -eq $Value) {
        return ''
    }

    $text = [string]$Value
    return ($text -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
}

function Limit-DisplayText {
    param(
        $Value,
        [int]$MaximumLength = 200000
    )

    $text = ConvertTo-SafeDisplayText $Value
    if ($MaximumLength -lt 1 -or $text.Length -le $MaximumLength) {
        return $text
    }
    return $text.Substring(0, $MaximumLength)
}

function ConvertTo-SafeSingleLineText {
    param(
        $Value,
        [int]$MaximumLength = 500
    )

    $text = Limit-DisplayText -Value $Value -MaximumLength $MaximumLength
    return ($text -replace '\s+', ' ').Trim()
}

function Get-ResultArrayProperty {
    param(
        $InputObject,
        [string]$Name
    )

    $value = Get-ObjectProperty -InputObject $InputObject -Name $Name
    if ($null -eq $value) {
        return @()
    }
    return @($value)
}

function ConvertTo-ResultModelOptions {
    param([object[]]$Entries = @())

    $options = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry -or $options.Count -ge 100) { continue }
        $provider = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'provider'
        ) -MaximumLength 200
        $model = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'model'
        ) -MaximumLength 200
        $providerName = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'providerName'
        ) -MaximumLength 200
        $name = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'name'
        ) -MaximumLength 300
        if ([string]::IsNullOrWhiteSpace($provider) -or [string]::IsNullOrWhiteSpace($model)) {
            continue
        }
        $key = ('{0}|{1}' -f $provider, $model).ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$options.Add([pscustomobject]@{
            Provider = $provider
            ProviderName = if ([string]::IsNullOrWhiteSpace($providerName)) {
                $provider
            } else {
                $providerName
            }
            Model = $model
            Name = if ([string]::IsNullOrWhiteSpace($name)) { $model } else { $name }
        })
    }
    return $options.ToArray()
}

function Get-ResultPropertyPath {
    param(
        $InputObject,
        [string]$Path
    )

    $current = $InputObject
    foreach ($segment in @($Path -split '\.')) {
        $current = Get-ObjectProperty -InputObject $current -Name $segment
        if ($null -eq $current) { return $null }
    }
    return $current
}

function Get-ResultModelSelectionValue {
    param(
        $InputObject,
        [string[]]$Names = @()
    )

    foreach ($name in @($Names)) {
        $value = Get-ResultPropertyPath -InputObject $InputObject -Path $name
        $text = ConvertTo-SafeSingleLineText -Value $value -MaximumLength 300
        if (-not [string]::IsNullOrWhiteSpace($text)) {
            return $text
        }
    }
    return ''
}

function Get-FirstDisplayText {
    param([object[]]$Values)

    foreach ($value in @($Values)) {
        $text = Limit-DisplayText $value
        if (-not [string]::IsNullOrWhiteSpace($text)) {
            return $text.Trim()
        }
    }
    return ''
}

function Test-WindowsDarkApps {
    try {
        $personalize = Get-ItemProperty `
            -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
            -Name 'AppsUseLightTheme' `
            -ErrorAction Stop
        return [int]$personalize.AppsUseLightTheme -eq 0
    } catch {
        return $false
    }
}

function Get-CardPalette {
    if (Test-WindowsDarkApps) {
        return @{
            Surface      = [System.Drawing.Color]::FromArgb(30, 34, 42)
            SurfaceMuted = [System.Drawing.Color]::FromArgb(37, 43, 53)
            Header       = [System.Drawing.Color]::FromArgb(35, 40, 49)
            Border       = [System.Drawing.Color]::FromArgb(69, 80, 96)
            Primary      = [System.Drawing.Color]::FromArgb(96, 165, 250)
            PrimaryHover = [System.Drawing.Color]::FromArgb(59, 130, 246)
            PrimarySoft  = [System.Drawing.Color]::FromArgb(31, 58, 95)
            Text         = [System.Drawing.Color]::FromArgb(241, 245, 249)
            TextMuted    = [System.Drawing.Color]::FromArgb(174, 185, 201)
            TextFaint    = [System.Drawing.Color]::FromArgb(132, 146, 164)
            Hover        = [System.Drawing.Color]::FromArgb(51, 61, 75)
            Pressed      = [System.Drawing.Color]::FromArgb(60, 72, 88)
            Success      = [System.Drawing.Color]::FromArgb(74, 222, 128)
            Warning      = [System.Drawing.Color]::FromArgb(251, 191, 36)
            Error        = [System.Drawing.Color]::FromArgb(248, 113, 113)
            DictionaryHeadword   = [System.Drawing.Color]::FromArgb(212, 212, 212)
            DictionaryReading    = [System.Drawing.Color]::FromArgb(196, 196, 196)
            DictionaryChinese    = [System.Drawing.Color]::FromArgb(212, 212, 212)
            DictionaryExample    = [System.Drawing.Color]::FromArgb(212, 212, 212)
            DictionarySection    = [System.Drawing.Color]::FromArgb(139, 199, 245)
            DictionaryPattern    = [System.Drawing.Color]::FromArgb(69, 169, 164)
            DictionaryJapaneseExample = [System.Drawing.Color]::FromArgb(134, 239, 172)
            DictionaryJapaneseTranslation = [System.Drawing.Color]::FromArgb(147, 197, 253)
            DictionaryPosFill    = [System.Drawing.Color]::FromArgb(86, 86, 86)
            DictionaryPosText    = [System.Drawing.Color]::FromArgb(241, 241, 241)
            DictionarySourceFill = [System.Drawing.Color]::FromArgb(144, 87, 173)
            DictionarySourceText = [System.Drawing.Color]::FromArgb(241, 241, 241)
        }
    }
    return @{
        Surface      = [System.Drawing.Color]::FromArgb(255, 255, 255)
        SurfaceMuted = [System.Drawing.Color]::FromArgb(248, 250, 252)
        Header       = [System.Drawing.Color]::FromArgb(248, 250, 252)
        Border       = [System.Drawing.Color]::FromArgb(220, 229, 240)
        Primary      = [System.Drawing.Color]::FromArgb(37, 99, 235)
        PrimaryHover = [System.Drawing.Color]::FromArgb(29, 78, 216)
        PrimarySoft  = [System.Drawing.Color]::FromArgb(239, 246, 255)
        Text         = [System.Drawing.Color]::FromArgb(31, 41, 55)
        TextMuted    = [System.Drawing.Color]::FromArgb(100, 116, 139)
        TextFaint    = [System.Drawing.Color]::FromArgb(148, 163, 184)
        Hover        = [System.Drawing.Color]::FromArgb(238, 243, 249)
        Pressed      = [System.Drawing.Color]::FromArgb(226, 232, 240)
        Success      = [System.Drawing.Color]::FromArgb(21, 128, 61)
        Warning      = [System.Drawing.Color]::FromArgb(180, 83, 9)
        Error        = [System.Drawing.Color]::FromArgb(180, 35, 24)
        DictionaryHeadword   = [System.Drawing.Color]::FromArgb(0, 0, 0)
        DictionaryReading    = [System.Drawing.Color]::FromArgb(51, 51, 51)
        DictionaryChinese    = [System.Drawing.Color]::FromArgb(0, 0, 0)
        DictionaryExample    = [System.Drawing.Color]::FromArgb(51, 51, 51)
        DictionarySection    = [System.Drawing.Color]::FromArgb(0, 120, 215)
        DictionaryPattern    = [System.Drawing.Color]::FromArgb(0, 127, 122)
        DictionaryJapaneseExample = [System.Drawing.Color]::FromArgb(36, 102, 63)
        DictionaryJapaneseTranslation = [System.Drawing.Color]::FromArgb(37, 83, 137)
        DictionaryPosFill    = [System.Drawing.Color]::FromArgb(86, 86, 86)
        DictionaryPosText    = [System.Drawing.Color]::FromArgb(255, 255, 255)
        DictionarySourceFill = [System.Drawing.Color]::FromArgb(170, 102, 204)
        DictionarySourceText = [System.Drawing.Color]::FromArgb(255, 255, 255)
    }
}

function Set-ResultWindowTopMost {
    param([System.Windows.Forms.Form]$Form)

    if ($null -eq $Form -or $Form.IsDisposed) { return }
    try {
        # HWND_TOPMOST with NOMOVE|NOSIZE|NOACTIVATE. Reapplying this after
        # companion cards appear keeps the main DSH translation visible even
        # when the foreground application also uses a topmost window.
        [void][DshCapture.NativeMethods]::SetWindowPos(
            $Form.Handle,
            [IntPtr]::new(-1),
            0,
            0,
            0,
            0,
            0x0001 -bor 0x0002 -bor 0x0010
        )
    } catch {
        Write-Log -Level WARN -Message "Unable to keep result window $($Form.Text) topmost." -Exception $_.Exception
    }
}

function New-CardIconButton {
    param(
        [string]$Text,
        [string]$AccessibleName,
        [System.Drawing.Color]$SurfaceColor
    )

    $palette = Get-CardPalette
    $button = [DshCapture.ResultPillButton]::new()
    $button.Text = $Text
    $button.AccessibleName = $AccessibleName
    $button.BackColor = $SurfaceColor
    $button.ForeColor = $palette.TextMuted
    $button.FillColor = $SurfaceColor
    $button.HoverFillColor = $palette.Hover
    $button.PressedFillColor = $palette.Pressed
    $button.CaptionColor = $palette.TextMuted
    $button.CornerRadius = 9
    $button.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 10, [System.Drawing.FontStyle]::Regular)
    $button.TabStop = $true
    return $button
}

function Set-ResultOriginalExpanded {
    param(
        [hashtable]$State,
        [bool]$Expanded
    )

    if ($null -eq $State) { return }
    $State.OriginalExpanded = $Expanded
    $State.OriginalBody.Visible = $Expanded
    if ($null -ne $State.OriginalSplitter) {
        $State.OriginalSplitter.Visible = $Expanded
    }
    if ($null -ne $State.OriginalRowStyle) {
        $State.OriginalRowStyle.SizeType = [System.Windows.Forms.SizeType]::Absolute
        $State.OriginalRowStyle.Height = if ($Expanded) {
            [Math]::Max(56, [int]$State.OriginalHeight)
        } else {
            0
        }
    }
    if ($null -ne $State.OriginalSplitterRowStyle) {
        $State.OriginalSplitterRowStyle.SizeType = [System.Windows.Forms.SizeType]::Absolute
        $State.OriginalSplitterRowStyle.Height = if ($Expanded) { 9 } else { 0 }
    }
}

function Apply-ResultInteractionSettings {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState) { return }
    $ResultState.SyncingInteractionSettings = $true
    try {
        if ($null -ne $ResultState.HoverToggle) {
            $ResultState.HoverToggle.Checked = [bool]$ResultState.HoverLookupEnabled
        }
        if ($null -ne $ResultState.SelectionToggle) {
            $ResultState.SelectionToggle.Checked = [bool]$ResultState.SelectionLookupEnabled
        }
        if ($null -ne $ResultState.ClipboardToggle) {
            $ResultState.ClipboardToggle.Checked = [bool]$ResultState.ClipboardLookupEnabled
        }
        if ($null -ne $ResultState.FontScaleLabel) {
            $ResultState.FontScaleLabel.Text = '{0}%' -f [int]$ResultState.FontScale
        }
        Apply-ResultFontScale -ResultState $ResultState
    } finally {
        $ResultState.SyncingInteractionSettings = $false
    }
}

function Update-ResultRichTextScale {
    param([hashtable]$ResultState, [double]$Factor)

    if ($null -eq $ResultState) { return }
    foreach ($definition in @(
        [pscustomobject]@{
            Body = $ResultState.WordBody
            Text = [string]$ResultState.WordRichText
            Kind = 'words'
            Entries = @($ResultState.WordRenderEntries)
        },
        [pscustomobject]@{
            Body = $ResultState.MeaningBody
            Text = [string]$ResultState.MeaningRichText
            Kind = 'grammar'
        }
    )) {
        $body = $definition.Body
        if ($null -eq $body -or $body.IsDisposed -or [string]::IsNullOrWhiteSpace($definition.Text)) {
            continue
        }
        $visibleCharacter = [Math]::Max(0, [int]$body.GetCharIndexFromPosition(
            [System.Drawing.Point]::new(0, 0)
        ))
        if ($definition.Kind -eq 'words' -and @($definition.Entries).Count -gt 0) {
            $body.Rtf = ConvertTo-WordCardRtf `
                -Entries @($definition.Entries) `
                -Scale $Factor `
                -SourceLanguage ([string]$ResultState.SourceLanguage)
        } else {
            $body.Rtf = ConvertTo-SideCardRtf `
                -Kind $definition.Kind `
                -BodyText $definition.Text `
                -Scale $Factor
        }
        $body.SelectionStart = [Math]::Min($visibleCharacter, $body.TextLength)
        $body.SelectionLength = 0
        $body.ScrollToCaret()
    }
}

function Resize-ResultChromeForScale {
    param(
        [hashtable]$ResultState,
        [double]$Factor,
        [switch]$PreserveLocation
    )

    if ($null -eq $ResultState) { return }
    if ($ResultState.ContainsKey('IsMinimized') -and $ResultState.IsMinimized) {
        return
    }
    $contentWidth = if ($null -ne $ResultState.Form -and -not $ResultState.Form.IsDisposed) {
        [Math]::Max(1, $ResultState.Form.ClientSize.Width - 14)
    } else {
        966
    }

    $tabHeight = 30
    $tabRequiredWidth = 24
    if ($null -ne $ResultState.PaneButtons) {
        foreach ($button in @($ResultState.PaneButtons.Values)) {
            if ($null -eq $button -or $button.IsDisposed) { continue }
            $textSize = [System.Windows.Forms.TextRenderer]::MeasureText(
                [string]$button.Text,
                $button.Font,
                [System.Drawing.Size]::new(4096, 4096),
                [System.Windows.Forms.TextFormatFlags]::NoPadding -bor
                    [System.Windows.Forms.TextFormatFlags]::SingleLine
            )
            $button.Width = [Math]::Max(82, [int]$textSize.Width + 26)
            $button.Height = [Math]::Max(30, [int]$textSize.Height + 10)
            $tabHeight = [Math]::Max($tabHeight, [int]$button.Height)
            $tabRequiredWidth += [int]$button.Width + [int]$button.Margin.Right
        }
    }
    if ($null -ne $ResultState.TabRowStyle) {
        $ResultState.TabRowStyle.Height = $tabHeight + 10
    }

    if ($null -ne $ResultState.Footer -and $null -ne $ResultState.Status -and
        $null -ne $ResultState.OcrModel -and $null -ne $ResultState.AnalysisModel -and
        $null -ne $ResultState.Copy) {
        $statusTop = 7
        $modelHeight = [Math]::Max(
            28,
            [Math]::Max(
                [int]$ResultState.OcrModel.Font.Height + 8,
                [int]$ResultState.AnalysisModel.Font.Height + 8
            )
        )
        $copyTextSize = [System.Windows.Forms.TextRenderer]::MeasureText(
            [string]$ResultState.Copy.Text,
            $ResultState.Copy.Font,
            [System.Drawing.Size]::new(4096, 4096),
            [System.Windows.Forms.TextFormatFlags]::NoPadding -bor
                [System.Windows.Forms.TextFormatFlags]::SingleLine
        )
        $copyHeight = [Math]::Max(34, [int]$copyTextSize.Height + 12)
        $copyWidth = [Math]::Max(103, [int]$copyTextSize.Width + 26)
        $copyLeft = [Math]::Max(130, $contentWidth - 13 - $copyWidth)
        $footerTextLeft = 13
        $statusWidth = [Math]::Max(80, $copyLeft - $footerTextLeft - 11)
        $statusTextSize = [System.Windows.Forms.TextRenderer]::MeasureText(
            [string]$ResultState.Status.Text,
            $ResultState.Status.Font,
            [System.Drawing.Size]::new($statusWidth, 240),
            [System.Windows.Forms.TextFormatFlags]::WordBreak
        )
        $statusHeight = [Math]::Max(
            20,
            [Math]::Max([int]$ResultState.Status.Font.Height + 4, [int]$statusTextSize.Height + 2)
        )
        $footerHeight = [Math]::Max(
            58,
            [Math]::Max($statusTop + $statusHeight + 1 + $modelHeight + 7, $copyHeight + 12)
        )
        $ResultState.Footer.Height = $footerHeight
        $ResultState.Status.AutoEllipsis = $false
        $selectorHeight = [Math]::Max(28, [Math]::Max(
            [int]$ResultState.OcrModel.Font.Height + 8,
            [int]$ResultState.AnalysisModel.Font.Height + 8
        ))
        $modelHeight = [Math]::Max($modelHeight, $selectorHeight)
        $footerHeight = [Math]::Max(
            $footerHeight,
            [Math]::Max($statusTop + $statusHeight + 1 + $modelHeight + 7, $copyHeight + 12)
        )
        $ResultState.Footer.Height = $footerHeight
        $selectorGap = 6
        $ocrWidth = [Math]::Max(88, [int](($statusWidth - $selectorGap) / 2))
        $analysisWidth = [Math]::Max(88, $statusWidth - $selectorGap - $ocrWidth)
        $selectorTop = $statusTop + $statusHeight + 1
        $ResultState.OcrModel.Bounds = [System.Drawing.Rectangle]::new(
            $footerTextLeft, $selectorTop, $ocrWidth, $modelHeight
        )
        $ResultState.AnalysisModel.Bounds = [System.Drawing.Rectangle]::new(
            $footerTextLeft + $ocrWidth + $selectorGap,
            $selectorTop,
            $analysisWidth,
            $modelHeight
        )
        $ResultState.Copy.Bounds = [System.Drawing.Rectangle]::new(
            $copyLeft,
            [Math]::Max(6, [int](($footerHeight - $copyHeight) / 2)),
            $copyWidth,
            $copyHeight
        )
        if ($null -ne $ResultState.SettingsPanel -and
            -not $ResultState.SettingsPanel.IsDisposed) {
            $ResultState.SettingsPanel.Bounds = [System.Drawing.Rectangle]::new(
                [Math]::Max(8, $contentWidth - $ResultState.SettingsPanel.Width - 8),
                50,
                $ResultState.SettingsPanel.Width,
                $ResultState.SettingsPanel.Height
            )
        }
        if ($null -ne $ResultState.Form -and -not $ResultState.Form.IsDisposed) {
            $baseMinimumHeight = 420
            $scaledMinimumHeight = $baseMinimumHeight +
                [Math]::Max(0, $footerHeight - 58) +
                [Math]::Max(0, ($tabHeight - 30))
            $minimumWidth = [Math]::Max(560, $tabRequiredWidth)
            $ResultState.Form.MinimumSize = [System.Drawing.Size]::new(
                $minimumWidth,
                $scaledMinimumHeight
            )
            if ($ResultState.Form.Height -lt $scaledMinimumHeight) {
                $ResultState.Form.Height = $scaledMinimumHeight
            }
            if (-not $PreserveLocation) {
                Set-FormInsideBounds `
                    -Form $ResultState.Form `
                    -VirtualBounds $ResultState.VirtualBounds
            }
        }
    }
}

function Apply-ResultFontScale {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState) { return }
    $scale = if ($null -ne $ResultState.FontScale) {
        [Math]::Min(160, [Math]::Max(80, [int]$ResultState.FontScale))
    } else {
        [Math]::Min(160, [Math]::Max(80, [int]$script:ResultFontScale))
    }
    $ResultState.FontScale = $scale
    $factor = $scale / 100.0
    if ($null -ne $ResultState.Body) {
        $ResultState.Body.Font = [System.Drawing.Font]::new(
            'Segoe UI Semibold',
            [single](11 * $factor),
            [System.Drawing.FontStyle]::Regular
        )
    }
    if ($null -ne $ResultState.WordBody) {
        $ResultState.WordBody.Font = [System.Drawing.Font]::new(
            'Segoe UI',
            [single](9.5 * $factor),
            [System.Drawing.FontStyle]::Regular
        )
    }
    if ($null -ne $ResultState.MeaningBody) {
        $ResultState.MeaningBody.Font = [System.Drawing.Font]::new(
            'Segoe UI',
            [single](9.5 * $factor),
            [System.Drawing.FontStyle]::Regular
        )
    }
    if ($null -ne $ResultState.OriginalBody) {
        $ResultState.OriginalBody.Font = [System.Drawing.Font]::new(
            'Segoe UI',
            [single](10 * $factor),
            [System.Drawing.FontStyle]::Regular
        )
    }
    if ($null -ne $ResultState.PaneButtons) {
        foreach ($button in @($ResultState.PaneButtons.Values)) {
            if ($null -ne $button -and -not $button.IsDisposed) {
                $button.Font = [System.Drawing.Font]::new(
                    'Segoe UI Semibold',
                    [single](9 * $factor),
                    [System.Drawing.FontStyle]::Regular
                )
            }
        }
    }
    if ($null -ne $ResultState.SpeakButton -and -not $ResultState.SpeakButton.IsDisposed) {
        $ResultState.SpeakButton.Font = [System.Drawing.Font]::new(
            'Segoe UI Semibold',
            [single](9 * $factor),
            [System.Drawing.FontStyle]::Regular
        )
    }
    if ($null -ne $ResultState.Status) {
        $ResultState.Status.Font = [System.Drawing.Font]::new(
            'Segoe UI',
            [single](9 * $factor),
            [System.Drawing.FontStyle]::Regular
        )
    }
    foreach ($modelButton in @($ResultState.OcrModel, $ResultState.AnalysisModel)) {
        if ($null -ne $modelButton -and -not $modelButton.IsDisposed) {
            $modelButton.Font = [System.Drawing.Font]::new(
                'Segoe UI',
                [single](8 * $factor),
                [System.Drawing.FontStyle]::Regular
            )
        }
    }
    Update-ResultRichTextScale -ResultState $ResultState -Factor $factor
    if ($null -ne $ResultState.WordPanel) {
        Set-ResultWordTags `
            -ResultState $ResultState `
            -Entries @($ResultState.WordRenderEntries)
        Refresh-ResultWordTagPositions -ResultState $ResultState
        Queue-ResultWordTagPositionRefresh -ResultState $ResultState
    }
    Resize-ResultChromeForScale -ResultState $ResultState -Factor $factor
}

function ConvertTo-RtfEscapedText {
    param([string]$Text)

    $builder = New-Object System.Text.StringBuilder
    foreach ($character in $Text.ToCharArray()) {
        $code = [int]$character
        switch ($code) {
            9 { [void]$builder.Append('\tab ') }
            10 { [void]$builder.Append('\line ') }
            13 { }
            92 { [void]$builder.Append('\\') }
            123 { [void]$builder.Append('\{') }
            125 { [void]$builder.Append('\}') }
            default {
                if ($code -gt 127) {
                    $signedCode = if ($code -gt 32767) { $code - 65536 } else { $code }
                    [void]$builder.Append(('\u{0}?' -f $signedCode))
                } else {
                    [void]$builder.Append($character)
                }
            }
        }
    }
    return $builder.ToString()
}

function ConvertTo-SideCardRtf {
    param(
        [ValidateSet('words', 'grammar')]
        [string]$Kind,
        [string]$BodyText,
        [hashtable]$Palette = (Get-CardPalette),
        [double]$Scale = 1.0
    )

    function Get-RtfColor {
        param([System.Drawing.Color]$Color)
        return ('\red{0}\green{1}\blue{2}' -f $Color.R, $Color.G, $Color.B)
    }

    function Get-RtfFontSize {
        param([int]$HalfPoints)
        $safeScale = [Math]::Min(1.6, [Math]::Max(0.8, $Scale))
        return [Math]::Max(8, [int][Math]::Round($HalfPoints * $safeScale))
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('{\rtf1\ansi\ansicpg65001\deff0')
    [void]$builder.Append('{\fonttbl{\f0 Segoe UI;}{\f1 Segoe UI Semibold;}}')
    $colorEntries = @(
        (Get-RtfColor $Palette.Text),
        (Get-RtfColor $Palette.TextMuted),
        (Get-RtfColor $Palette.Primary),
        (Get-RtfColor $Palette.TextFaint),
        (Get-RtfColor $Palette.Border),
        (Get-RtfColor ([System.Drawing.Color]::White))
    )
    [void]$builder.Append('{\colortbl ;' + ($colorEntries -join ';') + ';}')
    [void]$builder.Append(('\viewkind4\uc1\pard\f0\fs{0}\cf1 ' -f (Get-RtfFontSize 19)))

    foreach ($line in @((ConvertTo-SafeDisplayText $BodyText) -split '\r?\n')) {
        $trimmed = $line.Trim()
        $escaped = ConvertTo-RtfEscapedText -Text $line
        if ([string]::IsNullOrWhiteSpace($trimmed)) {
            [void]$builder.Append('\par')
            continue
        }
        if ($Kind -eq 'words' -and $trimmed.StartsWith('来源：')) {
            $sourceName = $trimmed.Substring(3).Trim()
            $sourceLabel = ConvertTo-RtfEscapedText -Text '词典来源：'
            $escapedSourceName = ConvertTo-RtfEscapedText -Text $sourceName
            [void]$builder.Append(
                ('\pard\sb40\sa40\f0\fs{0}\cf2 ' -f (Get-RtfFontSize 17)) +
                $sourceLabel + ' '
            )
            [void]$builder.Append(('\f1\fs{0}\cf6\highlight3  ' -f (Get-RtfFontSize 17)))
            [void]$builder.Append($escapedSourceName)
            [void]$builder.Append('  \highlight0\par')
            continue
        }
        $style = ('\f0\fs{0}\cf1\highlight0' -f (Get-RtfFontSize 19))
        if ($trimmed.StartsWith('─')) {
            $style = ('\f0\fs{0}\cf5\highlight0' -f (Get-RtfFontSize 10))
        } elseif ($trimmed.StartsWith('◆')) {
            $style = ('\f1\fs{0}\cf3\highlight0' -f (Get-RtfFontSize 21))
        } elseif ($Kind -eq 'words' -and $trimmed.StartsWith('英文释义：')) {
            $style = ('\f0\fs{0}\cf2\i\highlight0' -f (Get-RtfFontSize 17))
        } elseif ($Kind -eq 'words' -and $trimmed -eq '模型语境补充：') {
            $style = ('\f1\fs{0}\cf3\highlight0' -f (Get-RtfFontSize 18))
        } elseif ($Kind -eq 'grammar' -and $line -match '^\d+\.\s') {
            $style = ('\f1\fs{0}\cf1\highlight0' -f (Get-RtfFontSize 21))
        } elseif ($trimmed -eq '语义块与用法' -or $trimmed -eq '理解提醒') {
            $style = ('\f1\fs{0}\cf3\highlight0' -f (Get-RtfFontSize 20))
        } elseif ($Kind -eq 'grammar' -and $line -match '^\s+') {
            $style = ('\f0\fs{0}\cf2\highlight0' -f (Get-RtfFontSize 18))
        }
        [void]$builder.Append($style)
        [void]$builder.Append($(if ($trimmed.StartsWith('─')) { '\pard\sb80\sa80 ' } else { '\pard\sb40\sa40 ' }))
        [void]$builder.Append($escaped)
        [void]$builder.Append('\par')
    }
    [void]$builder.Append('}')
    return $builder.ToString()
}

function ConvertTo-RtfColorDirective {
    param([System.Drawing.Color]$Color)

    return ('\red{0}\green{1}\blue{2}' -f $Color.R, $Color.G, $Color.B)
}

function Get-ScaledRtfHalfPoints {
    param(
        [int]$HalfPoints,
        [double]$Scale,
        [int]$Minimum = 14
    )

    $safeScale = [Math]::Min(1.6, [Math]::Max(0.8, $Scale))
    return [Math]::Max($Minimum, [int][Math]::Round($HalfPoints * $safeScale))
}

function Get-DictionaryPartOfSpeechTags {
    param([string]$Text)

    $tags = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($part in @($Text -split '\s*·\s*')) {
        $tag = $part.Trim()
        if ([string]::IsNullOrWhiteSpace($tag)) { continue }
        $key = [regex]::Replace($tag, '\s*\([^)]*\)\s*', '').Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($key)) { $key = $tag.ToLowerInvariant() }
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$tags.Add($tag)
        if ($tags.Count -ge 4) { break }
    }
    return $tags.ToArray()
}

function Test-DictionaryCjkText {
    param([string]$Text)

    return $Text -match '[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]'
}

function Test-DictionarySectionLine {
    param([string]$Text)

    return $Text -match '^(?:Synonyms?|Word Origin|Verb Forms?|Phrasal Verbs?|Idioms?|Collocations?|Grammar|Usage|More Like This|Word Family|Language Bank|Extra Examples|Which Word|Thesaurus|Patterns|Homophones?)\b'
}

# Mirrors Yomitan's reading hierarchy and compact gloss layout within RTF:
# prominent headword, quiet phonetic/reading and tags, numbered senses,
# nested examples, and subdued model context. The source can omit senses,
# mix scripts or contain plain text; keep those shapes readable too.
function ConvertTo-WordCardRtf {
    param(
        [object[]]$Entries,
        [hashtable]$Palette = (Get-CardPalette),
        [double]$Scale = 1.0,
        [string]$SourceLanguage = ''
    )

    $safeEntries = @($Entries)
    if ($safeEntries.Count -eq 0) {
        return ConvertTo-SideCardRtf -Kind words -BodyText '没有可显示的单词释义。' `
            -Palette $Palette -Scale $Scale
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('{\rtf1\ansi\ansicpg65001\deff0')
    [void]$builder.Append('{\fonttbl{\f0 Microsoft YaHei UI;}{\f1 Segoe UI Semibold;}{\f2 Yu Gothic UI;}{\f3 Arial;}{\f4 Cambria;}}')
    $colorEntries = @(
        $Palette.Text,
        $Palette.TextMuted,
        $Palette.Primary,
        $Palette.TextFaint,
        $Palette.Border,
        [System.Drawing.Color]::White,
        $Palette.DictionaryHeadword,
        $Palette.DictionaryReading,
        $Palette.DictionaryPosFill,
        $Palette.DictionaryPosText,
        $Palette.DictionarySourceFill,
        $Palette.DictionarySourceText,
        $Palette.DictionaryExample,
        $Palette.DictionaryChinese,
        $Palette.Text,
        $Palette.PrimarySoft,
        $Palette.SurfaceMuted,
        $Palette.Success,
        $Palette.Warning,
        $Palette.DictionaryPattern,
        $Palette.DictionaryJapaneseExample,
        $Palette.DictionaryJapaneseTranslation,
        $Palette.Surface,
        $Palette.DictionaryReading,
        $Palette.Header,
        $Palette.PrimaryHover
    )
    $colorTokens = @($colorEntries | ForEach-Object { ConvertTo-RtfColorDirective -Color $_ })
    [void]$builder.Append('{\colortbl ;' + ($colorTokens -join ';') + ';}')
    [void]$builder.Append(
        ('\viewkind4\uc1\pard\f0\fs{0}\cf1 ' -f (Get-ScaledRtfHalfPoints 18 $Scale))
    )

    $speakerIcon = [char]::ConvertFromUtf32(0x1F508)
    $linkIcon = [char]::ConvertFromUtf32(0x1F517)
    $variationSelector = [string][char]0xFE0F
    $entryIndex = 0
    $tagRowIndex = 0
    foreach ($entry in $safeEntries) {
        if ($null -eq $entry) { continue }
        if ($entry -is [string] -or $entry -is [ValueType]) {
            $scalar = ConvertTo-SafeSingleLineText -Value $entry -MaximumLength 600
            if ([string]::IsNullOrWhiteSpace($scalar)) { continue }
            if ($entryIndex -gt 0) { [void]$builder.Append('\par\par') }
            $headwordFont = if ($SourceLanguage -eq 'ja') { '\f2' } else { '\f1' }
            [void]$builder.Append(
                ('\pard\ri1500\sb30\sa110{0}\fs{1}\cf1\b ' -f
                    $headwordFont,
                    (Get-ScaledRtfHalfPoints 34 $Scale)) +
                (ConvertTo-RtfEscapedText -Text $scalar) + '\b0\par'
            )
            $entryIndex++
            continue
        }

        $word = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'Word') -MaximumLength 300

        $isJapanese = $SourceLanguage -eq 'ja' -or (
            [string]::IsNullOrWhiteSpace($SourceLanguage) -and
            (Test-DictionaryCjkText -Text ($word + (Get-ObjectProperty $entry 'DictionaryReading') + (Get-ObjectProperty $entry 'Phonetic')))
        )
        if ([string]::IsNullOrWhiteSpace($word)) {
            $word = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'word') -MaximumLength 300
        }
        $phonetic = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'Phonetic') -MaximumLength 300
        if ([string]::IsNullOrWhiteSpace($phonetic)) {
            $phonetic = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'phonetic') -MaximumLength 300
        }
        $partOfSpeech = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'PartOfSpeech') -MaximumLength 200
        if ([string]::IsNullOrWhiteSpace($partOfSpeech)) {
            $partOfSpeech = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'partOfSpeech') -MaximumLength 200
        }
        $definitionEn = Limit-DisplayText -Value (Get-ObjectProperty $entry 'DefinitionEn') -MaximumLength 2000
        if ([string]::IsNullOrWhiteSpace($definitionEn)) {
            $definitionEn = Limit-DisplayText -Value (Get-ObjectProperty $entry 'definitionEn') -MaximumLength 2000
        }
        $dictionarySource = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'DictionarySource') -MaximumLength 2000
        if ([string]::IsNullOrWhiteSpace($dictionarySource)) {
            $dictionarySource = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'dictionarySource') -MaximumLength 2000
        }
        $dictionaryHeadword = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'DictionaryHeadword') -MaximumLength 300
        if ([string]::IsNullOrWhiteSpace($dictionaryHeadword)) {
            $dictionaryHeadword = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'dictionaryHeadword') -MaximumLength 300
        }
        $dictionaryReading = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'DictionaryReading') -MaximumLength 300
        if ([string]::IsNullOrWhiteSpace($dictionaryReading)) {
            $dictionaryReading = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty $entry 'dictionaryReading') -MaximumLength 300
        }
        if ([string]::IsNullOrWhiteSpace($phonetic) -and
            -not [string]::IsNullOrWhiteSpace($dictionaryReading)) {
            $phonetic = $dictionaryReading
        }
        $meanings = @(Get-ResultArrayProperty -InputObject $entry -Name 'MeaningsZh')
        if ($meanings.Count -eq 0) {
            $meanings = @(Get-ResultArrayProperty -InputObject $entry -Name 'meaningsZh')
        }
        $modelMeanings = @(Get-ResultArrayProperty -InputObject $entry -Name 'ModelMeaningsZh')
        if ($modelMeanings.Count -eq 0) {
            $modelMeanings = @(Get-ResultArrayProperty -InputObject $entry -Name 'modelMeaningsZh')
        }
        if ([string]::IsNullOrWhiteSpace($word) -and
            [string]::IsNullOrWhiteSpace($dictionaryHeadword) -and
            $meanings.Count -eq 0 -and $modelMeanings.Count -eq 0 -and
            [string]::IsNullOrWhiteSpace($definitionEn)) {
            continue
        }

        if ($entryIndex -gt 0) {
            [void]$builder.Append('\pard\sb180\sa120\brdrb\brdrs\brdrw4\brdrcf5\par')
        }

        $headword = $dictionaryHeadword
        if ([string]::IsNullOrWhiteSpace($headword)) { $headword = $word }
        $headwordFont = if ($isJapanese) { '\f2' } else { '\f1' }
        [void]$builder.Append(
            ('\pard\ri1500\sb0\sa25{0}\fs{1}\cf1\b ' -f
                $headwordFont,
                (Get-ScaledRtfHalfPoints 34 $Scale)) +
            (ConvertTo-RtfEscapedText -Text $headword) + '\b0'
        )
        if (-not [string]::IsNullOrWhiteSpace($phonetic)) {
            $pronunciationText = if ($isJapanese -and $phonetic -match '[\u3040-\u30ff\u3400-\u9fff]') {
                $phonetic.Trim('/')
            } else {
                '/' + $phonetic.Trim('/') + '/'
            }
            [void]$builder.Append(
                ('\cf8\f0\fs{0}  {1}' -f
                    (Get-ScaledRtfHalfPoints 22 $Scale),
                    (ConvertTo-RtfEscapedText -Text $pronunciationText))
            )
        }
        if (-not [string]::IsNullOrWhiteSpace($word) -and $word -ne $headword) {
            [void]$builder.Append(
                ('\cf7\f3\fs{0}  {1}' -f
                    (Get-ScaledRtfHalfPoints 19 $Scale),
                    (ConvertTo-RtfEscapedText -Text $word))
            )
        }
        [void]$builder.Append('\par')

        $tags = @(Get-DictionaryPartOfSpeechTags -Text $partOfSpeech)
        if ($tags.Count -gt 0 -or
            -not [string]::IsNullOrWhiteSpace($dictionarySource)) {
            $tagAnchor = [string][char](0xE000 + [Math]::Min($tagRowIndex, 0x00FF))
            $tagAnchorRtf = ConvertTo-RtfEscapedText -Text $tagAnchor
            $tagLineTwips = -[int][Math]::Ceiling([Math]::Max(16, 19 * $Scale) * 20)
            [void]$builder.Append(
                ('\pard\sb0\sa20\sl{0}\slmult0\f0\fs{1}\cf17\highlight0 {{\fs2\cf17 {2}}}\par' -f
                    $tagLineTwips,
                    (Get-ScaledRtfHalfPoints 40 $Scale),
                    $tagAnchorRtf)
            )
            $tagRowIndex++
        }

        $usesJapaneseExamplePairs = (
            $SourceLanguage -eq 'ja' -and
            $dictionarySource -match '小学館'
        )
        $japaneseExampleAwaitingTranslation = $false
        if ($modelMeanings.Count -gt 0) {
            $contextMeanings = New-Object System.Collections.Generic.List[string]
            foreach ($modelMeaning in @($modelMeanings | Select-Object -First 4)) {
                $modelText = Limit-DisplayText -Value $modelMeaning -MaximumLength 1000
                if (-not [string]::IsNullOrWhiteSpace($modelText)) {
                    [void]$contextMeanings.Add($modelText.Trim())
                }
            }
            if ($contextMeanings.Count -gt 0) {
                [void]$builder.Append(
                    ('\pard\li120\ri60\sb90\sa115\f0\fs{0}\cf8 {1}\b  {2}\b0\par' -f
                (Get-ScaledRtfHalfPoints 17 $Scale),
                (ConvertTo-RtfEscapedText -Text '语境'),
                (ConvertTo-RtfEscapedText -Text ($contextMeanings -join '；')))
                )
            }
        }
        $meaningIndex = 0
        foreach ($meaning in $meanings) {
            $meaningText = Limit-DisplayText -Value $meaning -MaximumLength 4000
            if ([string]::IsNullOrWhiteSpace($meaningText)) { continue }
            if ($meaningIndex -gt 0) {
                [void]$builder.Append('\pard\fs2\sb35\sa35\brdrb\brdrs\brdrw4\brdrcf5\par')
            }
            $meaningLines = @($meaningText.Trim() -split '\r?\n')
            $lineIndex = 0
            $previousKind = 'definition'
            foreach ($rawLine in $meaningLines) {
                $line = ConvertTo-SafeDisplayText $rawLine
                $line = $line.Replace($speakerIcon, '').Replace($linkIcon, '')
                $line = $line.Replace($variationSelector, '').Trim()
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                if ($lineIndex -eq 0 -and $line -match '^(?:UK(?:/US)?|US):') {
                    if (-not [string]::IsNullOrWhiteSpace($phonetic)) {
                        $lineIndex++
                        continue
                    }
                }
                if ($lineIndex -eq 0 -and -not [string]::IsNullOrWhiteSpace($headword)) {
                    $compactLookupLine = [regex]::Replace($line, '\s+', '')
                    $dictionaryReadingForLine = if (
                        -not [string]::IsNullOrWhiteSpace($dictionaryReading)
                    ) {
                        $dictionaryReading
                    } else {
                        $phonetic
                    }
                    $compactHeadwordReading = [regex]::Replace(
                        ([string]$headword + [string]$dictionaryReadingForLine),
                        '\s+',
                        ''
                    )
                    if (-not [string]::IsNullOrWhiteSpace($compactHeadwordReading) -and
                        $compactLookupLine -eq $compactHeadwordReading) {
                        $lineIndex++
                        continue
                    }
                }

                if ($line -match '^(\d+(?:\.)?|[\u2460-\u2473])\s*(.*)$') {
                    $senseNumber = $Matches[1]
                    $senseLabel = $Matches[2]
                    if (-not [regex]::IsMatch($senseNumber, '[\u2460-\u2473]')) {
                        $senseNumber = $senseNumber.TrimEnd('.') + '.'
                    }
                    $senseColor = if ($isJapanese) { '\cf3' } else { '\cf19' }
                    $senseSize = if ($isJapanese) { 19 } else { 20 }
                    $senseAccent = if ($isJapanese) { '\f3\b' } else { '\f1\b' }
                    $senseAccentReset = if ($isJapanese) { '\b0\f2' } else { '\b0\f0' }
                    [void]$builder.Append(
                        ('\pard\li90\ri120\sb125\sa32{0}\fs{1}{2} {3}  ' -f
                            $senseAccent,
                            (Get-ScaledRtfHalfPoints $senseSize $Scale),
                            $senseColor,
                            (ConvertTo-RtfEscapedText -Text $senseNumber)) +
                        ('{0}\fs{1}\cf1 {2}{3}\par' -f
                            $senseAccentReset,
                            (Get-ScaledRtfHalfPoints 16 $Scale),
                            (ConvertTo-RtfEscapedText -Text $senseLabel),
                            $(if ($isJapanese) { '\b0\f2' } else { '' }))
                    )
                    $previousKind = 'sense'
                    $japaneseExampleAwaitingTranslation = $false
                } elseif ($line -match '^•\s*(.*)$') {
                    $exampleText = $Matches[1].Trim()
                    $phrase = ''
                    if ($exampleText -match '^(\[[^\]]+\])\s*(.*)$') {
                        $phrase = $Matches[1]
                        $exampleText = $Matches[2]
                    }
                    $exampleFont = if ($isJapanese -and $dictionarySource) { '\f2' } else { '\f0' }
                    $exampleColor = if ($isJapanese -and $dictionarySource) { '\cf21' } else { '\cf13' }
                    [void]$builder.Append(
                        ('\pard\li300\ri100\fi-150\sb48\sa14{0}\fs{1}\cf2 {2} ' -f
                            $exampleFont,
                            (Get-ScaledRtfHalfPoints 17 $Scale),
                            (ConvertTo-RtfEscapedText -Text '•'))
                    )
                    if (-not [string]::IsNullOrWhiteSpace($phrase)) {
                        [void]$builder.Append(
                            ('\f1\b\cf19 {0} \b0\cf1 ' -f
                                (ConvertTo-RtfEscapedText -Text $phrase))
                        )
                    }
                    [void]$builder.Append(
                        ('{0}{1} {2}\par' -f
                            $exampleFont,
                            $exampleColor,
                            (ConvertTo-RtfEscapedText -Text $exampleText))
                    )
                    $previousKind = 'example'
                } elseif (Test-DictionarySectionLine -Text $line) {
                    [void]$builder.Append(
                        ('\pard\li90\ri100\sb140\sa58\f1\fs{0}\cf3\b ' -f
                            (Get-ScaledRtfHalfPoints 17 $Scale)) +
                        (ConvertTo-RtfEscapedText -Text $line) + '\b0\par'
                    )
                    $previousKind = 'section'
                } elseif ($usesJapaneseExamplePairs -and
                    $previousKind -in @(
                        'sense',
                        'japanese-example',
                        'japanese-example-translation'
                    )) {
                    if (-not $japaneseExampleAwaitingTranslation) {
                        [void]$builder.Append(
                            ('\pard\li210\ri100\sb42\sa14\f2\fs{0}\cf13 {1}\par' -f
                                (Get-ScaledRtfHalfPoints 18 $Scale),
                                (ConvertTo-RtfEscapedText -Text $line))
                        )
                        $previousKind = 'japanese-example'
                        $japaneseExampleAwaitingTranslation = $true
                    } else {
                        [void]$builder.Append(
                            ('\pard\li360\ri100\sb0\sa56\f0\fs{0}\cf22 {1}\par' -f
                                (Get-ScaledRtfHalfPoints 17 $Scale),
                                (ConvertTo-RtfEscapedText -Text $line))
                        )
                        $previousKind = 'japanese-example-translation'
                        $japaneseExampleAwaitingTranslation = $false
                    }
                } elseif (Test-DictionaryCjkText -Text $line) {
                    $isDefinitionTranslation = $previousKind -eq 'definition'
                    $isExampleTranslation = $previousKind -eq 'example'
                    $indent = if ($isExampleTranslation) { 360 } else { 215 }
                    $color = if ($isExampleTranslation) { 13 } elseif ($isDefinitionTranslation) { 1 } else { 2 }
                    $weight = if ($isDefinitionTranslation -and -not $isJapanese) { '\b' } else { '' }
                    $weightReset = if ($isDefinitionTranslation -and -not $isJapanese) { '\b0' } else { '' }
                    $lineFont = if ($isJapanese) { '\f2' } else { '\f0' }
                    [void]$builder.Append(
                        ('\pard\li{0}\ri110\sb0\sa{1}{2}\fs{3}\cf{4}{5} ' -f
                            $indent,
                            $(if ($isExampleTranslation) { 39 } else { 28 }),
                            $lineFont,
                            (Get-ScaledRtfHalfPoints $(if ($isExampleTranslation -or $isDefinitionTranslation) { 17 } else { 18 }) $Scale),
                            $color,
                            $weight) +
                        (ConvertTo-RtfEscapedText -Text $line) + $weightReset + '\par'
                    )
                    if ($isDefinitionTranslation -or $isExampleTranslation) {
                        $previousKind = 'translation'
                    }
                } else {
                    $isMetadata = (
                        $line.Length -le 140 -and
                        $line -match '(?:formal|informal|often passive|British English|American English|specialist|approving|disapproving|humorous| figurative| literary)'
                    )
                    $isSenseDefinition = $previousKind -eq 'sense'
                    $color = if ($isMetadata) { 2 } else { 1 }
                    $size = if ($isMetadata -or $isSenseDefinition) { 17 } else { 18 }
                    $lineIndent = if ($isSenseDefinition -or $previousKind -eq 'metadata') { 215 } else { 110 }
                    $definitionFont = if ($isJapanese) { '\f2' } else { '\f0' }
                    [void]$builder.Append(
                        ('\pard\li{0}\ri110\sb{1}\sa{2}{3}\fs{4}\cf{5} ' -f
                            $lineIndent,
                            $(if ($isSenseDefinition) { 23 } else { 50 }),
                            $(if ($isSenseDefinition) { 28 } else { 42 }),
                            $definitionFont,
                            (Get-ScaledRtfHalfPoints $size $Scale),
                            $color) +
                        (ConvertTo-RtfEscapedText -Text $line) + '\par'
                    )
                    $previousKind = if ($isMetadata) { 'metadata' } else { 'definition' }
                }
                $lineIndex++
            }
            $meaningIndex++
        }

        if ([string]::IsNullOrWhiteSpace($dictionarySource) -and
            -not [string]::IsNullOrWhiteSpace($definitionEn)) {
            $fallbackDefinitionFont = if ($isJapanese) { '\f2' } else { '\f4' }
            [void]$builder.Append(
                ('\pard\li90\ri110\sb165\sa55\f1\fs{0}\cf8\b {1}\b0\par' -f
                    (Get-ScaledRtfHalfPoints 15 $Scale),
                    (ConvertTo-RtfEscapedText -Text '释义')) +
                ('\pard\li215\ri110\sb0\sa45{0}\fs{1}\cf1 {2}\par' -f
                    $fallbackDefinitionFont,
                    (Get-ScaledRtfHalfPoints 18 $Scale),
                    (ConvertTo-RtfEscapedText -Text $definitionEn.Trim()))
            )
        }
        $entryIndex++
    }

    if ($entryIndex -eq 0) {
        [void]$builder.Append(
            ('\pard\sb80\sa60\f0\fs{0}\cf2 {1}\par' -f
                (Get-ScaledRtfHalfPoints 19 $Scale),
                (ConvertTo-RtfEscapedText -Text '没有可显示的单词释义。'))
        )
    }
    [void]$builder.Append('}')
    return $builder.ToString()
}

function ConvertTo-WordCardText {
    param(
        [object[]]$Entries,
        [switch]$OmitSourceLabels
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $accepted = 0
    foreach ($entry in @($Entries)) {
        if ($accepted -ge 80 -or $null -eq $entry) {
            break
        }

        if ($entry -is [string] -or $entry -is [ValueType]) {
            $scalarText = ConvertTo-SafeSingleLineText -Value $entry -MaximumLength 600
            if ([string]::IsNullOrWhiteSpace($scalarText)) {
                continue
            }
            if ($lines.Count -gt 0) {
                [void]$lines.Add(('─' * 24))
                [void]$lines.Add('')
            }
            [void]$lines.Add(('◆ {0}' -f $scalarText))
            $accepted++
            continue
        }

        $word = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'word') -MaximumLength 300
        $phonetic = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'phonetic') -MaximumLength 300
        $partOfSpeech = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'partOfSpeech') -MaximumLength 200
        $definitionEn = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $entry -Name 'definitionEn') -MaximumLength 2000
        $dictionarySource = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'dictionarySource') -MaximumLength 2000
        $dictionaryAttribution = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'dictionaryAttribution') -MaximumLength 2000
        $dictionaryHeadword = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'dictionaryHeadword') -MaximumLength 300
        $meanings = Get-ResultArrayProperty -InputObject $entry -Name 'meaningsZh'
        $modelMeanings = Get-ResultArrayProperty -InputObject $entry -Name 'modelMeaningsZh'

        $headerParts = New-Object System.Collections.Generic.List[string]
        if (-not [string]::IsNullOrWhiteSpace($word)) { [void]$headerParts.Add($word) }
        if (-not [string]::IsNullOrWhiteSpace($dictionaryHeadword) -and
            $dictionaryHeadword -ne $word) {
            [void]$headerParts.Add(('→ {0}' -f $dictionaryHeadword))
        }
        if (-not [string]::IsNullOrWhiteSpace($phonetic)) { [void]$headerParts.Add(('/{0}/' -f $phonetic.Trim('/'))) }
        if (-not [string]::IsNullOrWhiteSpace($partOfSpeech)) { [void]$headerParts.Add(('[{0}]' -f $partOfSpeech)) }
        if ($headerParts.Count -eq 0 -and
            [string]::IsNullOrWhiteSpace($definitionEn) -and
            $meanings.Count -eq 0 -and $modelMeanings.Count -eq 0) {
            continue
        }

        if ($lines.Count -gt 0) {
            [void]$lines.Add(('─' * 24))
            [void]$lines.Add('')
        }
        [void]$lines.Add(('◆ {0}' -f ($headerParts -join '  ')))
        if (-not $OmitSourceLabels -and -not [string]::IsNullOrWhiteSpace($dictionarySource)) {
            [void]$lines.Add(('  来源：{0}' -f $dictionarySource.Trim()))
        }
        $meaningCount = 0
        foreach ($meaning in $meanings) {
            if ($meaningCount -ge 20) { break }
            $meaningText = Limit-DisplayText -Value $meaning -MaximumLength 4000
            if ([string]::IsNullOrWhiteSpace($meaningText)) {
                continue
            }
            $meaningLineIndex = 0
            foreach ($meaningLine in @($meaningText.Trim() -split '\r?\n')) {
                if ($meaningLineIndex -eq 0) {
                    [void]$lines.Add(('  {0}. {1}' -f ($meaningCount + 1), $meaningLine.TrimEnd()))
                } else {
                    [void]$lines.Add(('     {0}' -f $meaningLine.TrimEnd()))
                }
                $meaningLineIndex++
            }
            $meaningCount++
        }
        if (-not [string]::IsNullOrWhiteSpace($definitionEn)) {
            [void]$lines.Add(('  英文释义：{0}' -f $definitionEn.Trim()))
        }
        if (@($modelMeanings).Count -gt 0) {
            $modelMeaningCount = 0
            foreach ($modelMeaning in $modelMeanings) {
                if ($modelMeaningCount -ge 4) { break }
                $modelMeaningText = Limit-DisplayText -Value $modelMeaning -MaximumLength 1000
                if ([string]::IsNullOrWhiteSpace($modelMeaningText)) { continue }
                $label = if ($modelMeaningCount -eq 0) { '语境译义：' } else { '' }
                [void]$lines.Add(('  {0}{1}' -f $label, $modelMeaningText.Trim()))
                $modelMeaningCount++
            }
        }
        $accepted++
    }

    return (($lines -join [Environment]::NewLine).Trim())
}

function ConvertTo-GrammarCardText {
    param(
        [object[]]$Grammar,
        [object[]]$Collocations,
        [object[]]$Pitfalls,
        [string]$TranslationEn,
        [string]$Explanation,
        [string]$SourceLanguage
    )

    $lines = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Explanation)) {
        if ($SourceLanguage -eq 'en' -and -not [string]::IsNullOrWhiteSpace($TranslationEn)) {
            [void]$lines.Add('可理解英文')
            foreach ($englishLine in @($TranslationEn.Trim() -split '\r?\n')) {
                if (-not [string]::IsNullOrWhiteSpace($englishLine)) {
                    [void]$lines.Add(('  {0}' -f $englishLine.Trim()))
                }
            }
            [void]$lines.Add('')
            [void]$lines.Add(('─' * 24))
            [void]$lines.Add('')
        }
        $naturalParagraph = (($Explanation.Trim() -replace '\s*\r?\n\s*', ' ') -replace '[ \t]+', ' ').Trim()
        [void]$lines.Add($naturalParagraph)
        return ($lines -join [Environment]::NewLine).Trim()
    }
    if ($SourceLanguage -ne 'en') {
        $TranslationEn = ''
    }
    if (-not [string]::IsNullOrWhiteSpace($TranslationEn)) {
        [void]$lines.Add('可理解英文')
        foreach ($englishLine in @($TranslationEn.Trim() -split '\r?\n')) {
            [void]$lines.Add(('  {0}' -f $englishLine.TrimEnd()))
        }
        [void]$lines.Add('')
        [void]$lines.Add(('─' * 24))
        [void]$lines.Add('')
    }
    $grammarIndex = 0
    foreach ($entry in @($Grammar)) {
        if ($grammarIndex -ge 60 -or $null -eq $entry) {
            break
        }

        if ($entry -is [string] -or $entry -is [ValueType]) {
            $scalarAnalysis = Limit-DisplayText -Value $entry -MaximumLength 4000
            if ([string]::IsNullOrWhiteSpace($scalarAnalysis)) {
                continue
            }
            [void]$lines.Add(('{0}. {1}' -f ($grammarIndex + 1), $scalarAnalysis.Trim()))
            $grammarIndex++
            continue
        }

        $layer = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'layer') -MaximumLength 300
        $analysis = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $entry -Name 'analysis') -MaximumLength 4000
        if ([string]::IsNullOrWhiteSpace($layer) -and [string]::IsNullOrWhiteSpace($analysis)) {
            continue
        }

        $heading = if ([string]::IsNullOrWhiteSpace($layer)) { '结构层级' } else { $layer.Trim() }
        [void]$lines.Add(('{0}. {1}' -f ($grammarIndex + 1), $heading))
        if (-not [string]::IsNullOrWhiteSpace($analysis)) {
            foreach ($analysisLine in @($analysis.Trim() -split '\r?\n')) {
                [void]$lines.Add(('   {0}' -f $analysisLine.TrimEnd()))
            }
        }
        [void]$lines.Add('')
        $grammarIndex++
    }

    while ($lines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) {
        $lines.RemoveAt($lines.Count - 1)
    }

    $collocationCount = 0
    $collocationLines = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Collocations)) {
        if ($collocationCount -ge 60 -or $null -eq $entry) {
            break
        }

        if ($entry -is [string] -or $entry -is [ValueType]) {
            $text = ConvertTo-SafeSingleLineText -Value $entry -MaximumLength 500
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            [void]$collocationLines.Add(('• {0}' -f $text))
            $collocationCount++
            continue
        }

        $textValue = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $entry -Name 'text') -MaximumLength 500
        $meaning = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $entry -Name 'meaningZh') -MaximumLength 2000
        if ([string]::IsNullOrWhiteSpace($textValue) -and [string]::IsNullOrWhiteSpace($meaning)) {
            continue
        }
        if ([string]::IsNullOrWhiteSpace($textValue)) {
            [void]$collocationLines.Add(('• {0}' -f $meaning.Trim()))
        } elseif ([string]::IsNullOrWhiteSpace($meaning)) {
            [void]$collocationLines.Add(('• {0}' -f $textValue))
        } else {
            [void]$collocationLines.Add(('• {0} — {1}' -f $textValue, $meaning.Trim()))
        }
        $collocationCount++
    }
    if ($collocationLines.Count -gt 0) {
        if ($lines.Count -gt 0) {
            [void]$lines.Add(('─' * 24))
            [void]$lines.Add('')
        }
        [void]$lines.Add('语义块与用法')
        foreach ($line in $collocationLines) { [void]$lines.Add($line) }
    }

    $pitfallLines = New-Object System.Collections.Generic.List[string]
    $pitfallCount = 0
    foreach ($pitfall in @($Pitfalls)) {
        if ($pitfallCount -ge 40) { break }
        $pitfallText = Limit-DisplayText -Value $pitfall -MaximumLength 2000
        if ([string]::IsNullOrWhiteSpace($pitfallText)) { continue }
        [void]$pitfallLines.Add(('• {0}' -f $pitfallText.Trim()))
        $pitfallCount++
    }
    if ($pitfallLines.Count -gt 0) {
        if ($lines.Count -gt 0) {
            [void]$lines.Add(('─' * 24))
            [void]$lines.Add('')
        }
        [void]$lines.Add('理解提醒')
        foreach ($line in $pitfallLines) { [void]$lines.Add($line) }
    }

    return (($lines -join [Environment]::NewLine).Trim())
}

function ConvertTo-ResultExplanationText {
    param($Value)

    $text = Limit-DisplayText -Value $Value
    $trimmed = $text.Trim()
    if ($trimmed.StartsWith('```')) {
        $trimmed = $trimmed -replace '^```(?:json)?\s*', ''
        $trimmed = $trimmed -replace '\s*```\s*$', ''
    }
    $looksLikeModelEnvelope = (
        $trimmed.StartsWith('{') -and
        $trimmed -match '"(?:sourceLanguage|sourceType|recognizedText|translationZh|translationEn|explanation|words|grammar|collocations|pitfalls|markdown)"\s*:'
    )
    if (-not $looksLikeModelEnvelope) {
        return $trimmed
    }

    try {
        $parsed = $trimmed | ConvertFrom-Json
        $parsedExplanation = Get-ObjectProperty `
            -InputObject $parsed `
            -Name 'explanation'
        $cleanParsedExplanation = Limit-DisplayText -Value $parsedExplanation
        if (-not [string]::IsNullOrWhiteSpace($cleanParsedExplanation)) {
            return $cleanParsedExplanation
        }
    } catch {
        # Continue with the tolerant string-field extraction below.
    }

    $marker = [regex]::Match($trimmed, '"explanation"\s*:\s*"')
    if (-not $marker.Success) {
        return ''
    }
    $rawValue = $trimmed.Substring($marker.Index + $marker.Length)
    $closingMatch = [regex]::Match($rawValue, '"\s*(?:}\s*)?(?:```\s*)?$')
    if ($closingMatch.Success) {
        $rawValue = $rawValue.Substring(0, $closingMatch.Index)
    } else {
        $rawValue = $rawValue -replace '}\s*$', ''
    }
    try {
        $rawValue = [regex]::Unescape($rawValue)
    } catch {
        $rawValue = $rawValue.Replace('\"', '"').Replace('\n', [Environment]::NewLine)
    }
    return Limit-DisplayText -Value $rawValue
}

function ConvertTo-ResultReportText {
    param(
        [string]$RecognizedText,
        [string]$TranslationZh,
        [string]$TranslationEn,
        [string]$WordsText,
        [string]$GrammarText,
        [string]$Explanation,
        [string]$SourceLanguage
    )

    $sections = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($RecognizedText)) {
        [void]$sections.Add('原文' + [Environment]::NewLine + $RecognizedText.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($TranslationZh)) {
        [void]$sections.Add('中文翻译' + [Environment]::NewLine + $TranslationZh.Trim())
    }
    if ($SourceLanguage -eq 'en' -and -not [string]::IsNullOrWhiteSpace($TranslationEn)) {
        [void]$sections.Add('可理解英文' + [Environment]::NewLine + $TranslationEn.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($Explanation)) {
        [void]$sections.Add('意思拆解' + [Environment]::NewLine + $Explanation.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($WordsText)) {
        [void]$sections.Add('单词释义' + [Environment]::NewLine + $WordsText.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($GrammarText)) {
        [void]$sections.Add('意思拆解' + [Environment]::NewLine + $GrammarText.Trim())
    }
    return ($sections -join ([Environment]::NewLine + [Environment]::NewLine)).Trim()
}

function Get-ResultViewContent {
    param($Result)

    $structured = Get-ObjectProperty -InputObject $Result -Name 'structured'
    $sourceTypeRaw = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $structured -Name 'sourceType') -MaximumLength 40
    $sourceType = 'mixed'
    if ($sourceTypeRaw -in @('word', 'sentence', 'paragraph', 'mixed')) {
        $sourceType = $sourceTypeRaw
    }

    $sourceLanguage = ConvertTo-SafeSingleLineText -Value (Get-ObjectProperty -InputObject $structured -Name 'sourceLanguage') -MaximumLength 40
    if ([string]::IsNullOrWhiteSpace($sourceLanguage)) { $sourceLanguage = 'unknown' }
    $recognizedText = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $structured -Name 'recognizedText')
    $translationZh = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $structured -Name 'translationZh')
    $translationEn = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $structured -Name 'translationEn')
    if ($sourceLanguage -ne 'en') { $translationEn = '' }
    $explanation = ConvertTo-ResultExplanationText `
        -Value (Get-ObjectProperty -InputObject $structured -Name 'explanation')
    $words = @(Get-ResultArrayProperty -InputObject $structured -Name 'words')
    $lookupWords = @(Get-ResultArrayProperty -InputObject $structured -Name 'lookupWords')
    $lookupSegments = @(
        ConvertTo-ResultLookupSegments `
            -Entries @(Get-ResultArrayProperty -InputObject $structured -Name 'lookupSegments') `
            -Text $recognizedText
    )
    $grammar = @(Get-ResultArrayProperty -InputObject $structured -Name 'grammar')
    $collocations = @(Get-ResultArrayProperty -InputObject $structured -Name 'collocations')
    $pitfalls = @(Get-ResultArrayProperty -InputObject $structured -Name 'pitfalls')
    $structuredMarkdown = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $structured -Name 'markdown')
    $rootMarkdown = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $Result -Name 'markdown')
    $rootText = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $Result -Name 'text')
    $resultProvider = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty -InputObject $Result -Name 'provider'
    ) -MaximumLength 200
    $resultModel = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty -InputObject $Result -Name 'model'
    ) -MaximumLength 300
    $resultPhase = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectPropertyAny $Result @('phase', 'status')
    ) -MaximumLength 80
    if ([string]::IsNullOrWhiteSpace($resultPhase)) {
        $resultPhase = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectPropertyAny $structured @('phase', 'status')
        ) -MaximumLength 80
    }
    $resultPhase = ($resultPhase.ToLowerInvariant() -replace '[^a-z]+', '-').Trim('-')
    $availableModelEntries = @(
        Get-ResultArrayProperty -InputObject $Result -Name 'availableModels'
    )
    $ocrModelEntries = @(
        Get-ResultArrayProperty -InputObject $Result -Name 'ocrModels'
    )
    if ($ocrModelEntries.Count -eq 0) {
        $ocrModelEntries = @(
            Get-ResultArrayProperty -InputObject $Result -Name 'availableOcrModels'
        )
    }
    if ($ocrModelEntries.Count -eq 0) {
        $nestedOcrModels = Get-ResultPropertyPath -InputObject $Result -Path 'models.ocr.models'
        if ($null -ne $nestedOcrModels) { $ocrModelEntries = @($nestedOcrModels) }
    }
    if ($ocrModelEntries.Count -eq 0) {
        $ocrModelEntries = $availableModelEntries
    }
    $analysisModelEntries = @(
        Get-ResultArrayProperty -InputObject $Result -Name 'analysisModels'
    )
    if ($analysisModelEntries.Count -eq 0) {
        $analysisModelEntries = @(
            Get-ResultArrayProperty -InputObject $Result -Name 'availableAnalysisModels'
        )
    }
    if ($analysisModelEntries.Count -eq 0) {
        $nestedAnalysisModels = Get-ResultPropertyPath -InputObject $Result -Path 'models.analysis.models'
        if ($null -ne $nestedAnalysisModels) {
            $analysisModelEntries = @($nestedAnalysisModels)
        }
    }
    if ($analysisModelEntries.Count -eq 0) {
        $analysisModelEntries = $availableModelEntries
    }
    $ocrModels = @(ConvertTo-ResultModelOptions -Entries $ocrModelEntries)
    $analysisModels = @(ConvertTo-ResultModelOptions -Entries $analysisModelEntries)
    $ocrProvider = Get-ResultModelSelectionValue -InputObject $Result -Names @(
        'ocrProvider', 'modelSettings.ocrProvider', 'models.ocr.provider', 'ocr.provider'
    )
    $ocrModel = Get-ResultModelSelectionValue -InputObject $Result -Names @(
        'ocrModel', 'modelSettings.ocrModel', 'models.ocr.model', 'ocr.model'
    )
    $analysisProvider = Get-ResultModelSelectionValue -InputObject $Result -Names @(
        'analysisProvider', 'modelSettings.analysisProvider',
        'models.analysis.provider', 'analysis.provider'
    )
    $analysisModel = Get-ResultModelSelectionValue -InputObject $Result -Names @(
        'analysisModel', 'modelSettings.analysisModel',
        'models.analysis.model', 'analysis.model'
    )
    if ([string]::IsNullOrWhiteSpace($ocrProvider)) { $ocrProvider = $resultProvider }
    if ([string]::IsNullOrWhiteSpace($ocrModel)) { $ocrModel = $resultModel }
    if ([string]::IsNullOrWhiteSpace($analysisProvider)) { $analysisProvider = $resultProvider }
    if ([string]::IsNullOrWhiteSpace($analysisModel)) { $analysisModel = $resultModel }
    $lookupUrl = Get-ResultModelSelectionValue -InputObject $Result -Names @(
        'lookupUrl', 'wordLookupUrl', 'lookup.url', 'wordLookup.url',
        'structured.lookupUrl', 'structured.wordLookup.url'
    )
    $fallbackText = Get-FirstDisplayText -Values @($structuredMarkdown, $rootMarkdown, $rootText)
    $wordLookupData = Get-WordLookupData -Entries $words
    $lookupWordData = Get-WordLookupData -Entries $lookupWords -MaximumEntries 200
    $combinedLookup = $wordLookupData.Lookup.Clone()
    foreach ($key in $lookupWordData.Lookup.Keys) {
        if (-not $combinedLookup.ContainsKey($key)) {
            $combinedLookup[$key] = $lookupWordData.Lookup[$key]
        }
    }

    $wordsText = ConvertTo-WordCardText -Entries @($wordLookupData.Entries)
    $grammarText = ConvertTo-GrammarCardText -Grammar $grammar -Collocations $collocations `
        -Pitfalls $pitfalls -TranslationEn $translationEn -Explanation $explanation `
        -SourceLanguage $sourceLanguage
    $hasStructuredContent = (
        -not [string]::IsNullOrWhiteSpace($recognizedText) -or
        -not [string]::IsNullOrWhiteSpace($translationZh) -or
        -not [string]::IsNullOrWhiteSpace($translationEn) -or
        -not [string]::IsNullOrWhiteSpace($explanation) -or
        -not [string]::IsNullOrWhiteSpace($wordsText) -or
        -not [string]::IsNullOrWhiteSpace($grammarText)
    )

    $mainText = ''
    $originalText = ''
    $mainCaption = '中文翻译'
    $mode = 'fallback'
    if ($hasStructuredContent) {
        $mode = 'structured'
        if ($sourceType -eq 'word') {
            $mainCaption = '语境释义'
        }
        $mainText = Get-FirstDisplayText -Values @($translationZh, $translationEn, $structuredMarkdown, $rootMarkdown, $rootText)
        if ([string]::IsNullOrWhiteSpace($mainText) -and $resultPhase -eq 'ocr') {
            $mainText = '正在识别屏幕文字，完成后会显示译文。'
        } elseif ([string]::IsNullOrWhiteSpace($mainText)) {
            $mainText = '模型返回了结构化解析，但没有单独的译文。'
        }
        $originalText = $recognizedText
    } elseif (-not [string]::IsNullOrWhiteSpace($fallbackText)) {
        $mainCaption = '翻译与分析'
        $mainText = $fallbackText
    } else {
        $mode = 'empty'
        $mainCaption = '未识别到文字'
        $mainText = '没有从选区中识别到可翻译的文字。请重新框选更清晰、完整的单词或句子。'
        $sourceTypeLabel = '无结果'
    }

    $reportText = Get-FirstDisplayText -Values @($structuredMarkdown, $rootMarkdown, $rootText)
    if ([string]::IsNullOrWhiteSpace($reportText) -and $mode -ne 'empty') {
        $reportText = ConvertTo-ResultReportText -RecognizedText $recognizedText `
            -TranslationZh $translationZh -TranslationEn $translationEn `
            -WordsText $wordsText -GrammarText $grammarText -Explanation $explanation `
            -SourceLanguage $sourceLanguage
    }
    if ([string]::IsNullOrWhiteSpace($reportText) -and $mode -ne 'empty') {
        $reportText = $mainText
    }

    $sourceTypeLabel = if ($mode -eq 'empty') {
        '无结果'
    } else {
        switch ($sourceType) {
            'word' { '单词' }
            'sentence' { '句子' }
            'paragraph' { '段落' }
            default { '混合内容' }
        }
    }

    return [pscustomobject]@{
        SourceType        = $sourceType
        SourceLanguage    = $sourceLanguage
        SourceTypeLabel   = $sourceTypeLabel
        Phase             = $resultPhase
        TranslationZh     = $translationZh
        HasTranslation    = -not [string]::IsNullOrWhiteSpace($translationZh)
        MainCaption       = $mainCaption
        MainText          = $mainText.Trim()
        OriginalText      = $originalText.Trim()
        WordsText         = $wordsText
        WordEntries       = @($wordLookupData.Entries)
        LookupSegments    = @($lookupSegments)
        WordLookup        = $combinedLookup
        GrammarText       = $grammarText
        WordEntryCount    = $wordLookupData.Count
        LookupEntryCount  = $lookupWordData.Count
        LookupSegmentCount = $lookupSegments.Count
        GrammarEntryCount = if (-not [string]::IsNullOrWhiteSpace($explanation)) {
            1
        } else {
            [Math]::Min(60, $grammar.Count)
        }
        Mode              = $mode
        ReportText        = $reportText.Trim()
        Provider          = $analysisProvider
        Model             = $analysisModel
        AvailableModels   = @($analysisModels)
        OcrProvider       = $ocrProvider
        OcrModel          = $ocrModel
        OcrModels         = @($ocrModels)
        AnalysisProvider  = $analysisProvider
        AnalysisModel     = $analysisModel
        AnalysisModels    = @($analysisModels)
        LookupUrl         = $lookupUrl
    }
}

function Get-RectangleIntersectionArea {
    param(
        [System.Drawing.Rectangle]$LeftRectangle,
        [System.Drawing.Rectangle]$RightRectangle
    )

    $left = [Math]::Max($LeftRectangle.Left, $RightRectangle.Left)
    $top = [Math]::Max($LeftRectangle.Top, $RightRectangle.Top)
    $right = [Math]::Min($LeftRectangle.Right, $RightRectangle.Right)
    $bottom = [Math]::Min($LeftRectangle.Bottom, $RightRectangle.Bottom)
    if ($right -le $left -or $bottom -le $top) {
        return [Int64]0
    }
    return [Int64](($right - $left) * ($bottom - $top))
}

function Get-ResultWindowPreferredSize {
    param(
        [System.Drawing.Rectangle]$VirtualBounds,
        [System.Drawing.Point]$TargetPoint
    )

    $padding = 12
    $availableWidth = [Math]::Max(320, $VirtualBounds.Width - (2 * $padding))
    $availableHeight = [Math]::Max(360, $VirtualBounds.Height - (2 * $padding))
    $defaultWidth = [Math]::Min(980, $availableWidth)
    $defaultHeight = [Math]::Min(760, $availableHeight)
    if (-not [System.IO.File]::Exists($script:ResultWindowStatePath)) {
        return [pscustomobject]@{
            Width = $defaultWidth
            Height = $defaultHeight
        }
    }

    $savedState = $null
    try {
        $savedState = Read-Utf8JsonFile -Path $script:ResultWindowStatePath
    } catch {
        Write-Log -Level WARN -Message (
            'Could not read saved screenshot result window size; using the default size.'
        ) -Exception $_.Exception
    }
    $widthDip = Get-ObjectPropertyAny `
        -InputObject $savedState `
        -Names @('widthDip', 'WidthDip')
    $heightDip = Get-ObjectPropertyAny `
        -InputObject $savedState `
        -Names @('heightDip', 'HeightDip')
    if ($null -eq $widthDip -or $null -eq $heightDip -or
        [double]$widthDip -le 0 -or [double]$heightDip -le 0) {
        return [pscustomobject]@{
            Width = $defaultWidth
            Height = $defaultHeight
        }
    }

    $targetDpi = 0
    try {
        $targetDpi = [uint32][DshCapture.NativeMethods]::GetDpiForPoint(
            $TargetPoint.X,
            $TargetPoint.Y
        )
    } catch {
        Write-Log -Level DEBUG -Message (
            'Could not resolve the target DPI for the saved result window size.'
        ) -Exception $_.Exception
    }
    $dpiScale = if ($targetDpi -gt 0) {
        [double]$targetDpi / 96.0
    } else {
        1.0
    }
    $minimumWidth = [Math]::Min(560, $availableWidth)
    $minimumHeight = [Math]::Min(420, $availableHeight)
    $width = [Math]::Min(
        $availableWidth,
        [Math]::Max($minimumWidth, [int][Math]::Round($widthDip * $dpiScale))
    )
    $height = [Math]::Min(
        $availableHeight,
        [Math]::Max($minimumHeight, [int][Math]::Round($heightDip * $dpiScale))
    )
    return [pscustomobject]@{
        Width = $width
        Height = $height
    }
}

function Save-ResultWindowPreferredSize {
    param([System.Windows.Forms.Form]$Form)

    if ($null -eq $Form -or $Form.IsDisposed -or
        $Form.WindowState -ne [System.Windows.Forms.FormWindowState]::Normal -or
        $Form.Width -lt 200 -or $Form.Height -lt 200) {
        return
    }
    $dpi = if ($Form.IsHandleCreated) {
        [uint32][DshCapture.NativeMethods]::GetDpiForWindow($Form.Handle)
    } else {
        [uint32]$Form.DeviceDpi
    }
    if ($dpi -eq 0) { $dpi = 96 }
    $widthDip = [int][Math]::Round($Form.Width * 96.0 / $dpi)
    $heightDip = [int][Math]::Round($Form.Height * 96.0 / $dpi)
    $payload = [ordered]@{
        version = 1
        widthDip = $widthDip
        heightDip = $heightDip
        updatedAt = (Get-Date).ToString('o')
    }
    try {
        Write-Utf8JsonFileAtomic -Path $script:ResultWindowStatePath -Value $payload
        Write-Log -Message (
            'Saved result window size: {0}x{1} DIP ({2}x{3} px at {4} DPI).' -f
            $widthDip, $heightDip, $Form.Width, $Form.Height, $dpi
        )
    } catch {
        Write-Log -Level WARN -Message (
            'Could not save the screenshot result window size.'
        ) -Exception $_.Exception
    }
}

function Get-ResultCardLayout {
    param(
        [System.Drawing.Rectangle]$VirtualBounds,
        [System.Drawing.Rectangle]$SelectionBounds,
        [int]$PreferredWidth = 0,
        [int]$PreferredHeight = 0
    )

    $padding = 12
    $availableWidth = [Math]::Max(320, $VirtualBounds.Width - (2 * $padding))
    $availableHeight = [Math]::Max(360, $VirtualBounds.Height - (2 * $padding))
    if (-not $SelectionBounds.IsEmpty) {
        $selection = $SelectionBounds
    } else {
        $selectionPoint = [System.Windows.Forms.Cursor]::Position
        $selection = [System.Drawing.Rectangle]::new($selectionPoint.X, $selectionPoint.Y, 1, 1)
    }

    # Reuse the size of the user's last manual resize while keeping the current
    # search-area-aware placement and screen containment.
    $groupWidth = if ($PreferredWidth -gt 0) {
        [Math]::Min($PreferredWidth, $availableWidth)
    } else {
        [Math]::Min(980, $availableWidth)
    }
    $groupHeight = if ($PreferredHeight -gt 0) {
        [Math]::Min($PreferredHeight, $availableHeight)
    } else {
        [Math]::Min(760, $availableHeight)
    }

    $candidates = @(
        [pscustomobject]@{ X = $selection.Right + $padding; Y = $selection.Top; Priority = 0 },
        [pscustomobject]@{ X = $selection.Left - $padding - $groupWidth; Y = $selection.Top; Priority = 1 },
        [pscustomobject]@{ X = $selection.Left; Y = $selection.Bottom + $padding; Priority = 2 },
        [pscustomobject]@{ X = $selection.Left; Y = $selection.Top - $padding - $groupHeight; Priority = 3 }
    )

    $best = $null
    $bestScore = [double]::PositiveInfinity
    foreach ($candidate in $candidates) {
        $maximumX = $VirtualBounds.Right - $padding - $groupWidth
        $maximumY = $VirtualBounds.Bottom - $padding - $groupHeight
        $clampedX = [Math]::Min([Math]::Max($candidate.X, $VirtualBounds.Left + $padding), $maximumX)
        $clampedY = [Math]::Min([Math]::Max($candidate.Y, $VirtualBounds.Top + $padding), $maximumY)
        $group = [System.Drawing.Rectangle]::new($clampedX, $clampedY, $groupWidth, $groupHeight)
        $overlap = Get-RectangleIntersectionArea -LeftRectangle $group -RightRectangle $selection
        $displacement = [Math]::Abs($candidate.X - $clampedX) + [Math]::Abs($candidate.Y - $clampedY)
        $score = ([double]$overlap * 1000000.0) + ($displacement * 1000.0) + [double]$candidate.Priority
        if ($score -lt $bestScore) {
            $bestScore = $score
            $best = $group
        }
    }

    return [pscustomobject]@{
        Mode    = 'single'
        Group   = $best
        Main    = $best
        Words   = [System.Drawing.Rectangle]::Empty
        Grammar = [System.Drawing.Rectangle]::Empty
    }
}

function Set-FormInsideBounds {
    param(
        [System.Windows.Forms.Form]$Form,
        [System.Drawing.Rectangle]$VirtualBounds
    )

    $margin = 4
    $maximumX = $VirtualBounds.Right - $Form.Width - $margin
    $maximumY = $VirtualBounds.Bottom - $Form.Height - $margin
    $newX = [Math]::Min([Math]::Max($Form.Left, $VirtualBounds.Left + $margin), $maximumX)
    $newY = [Math]::Min([Math]::Max($Form.Top, $VirtualBounds.Top + $margin), $maximumY)
    $Form.Location = [System.Drawing.Point]::new($newX, $newY)
}

function New-ResultPaneText {
    param(
        [string]$Name,
        [string]$AccessibleName,
        [double]$FontSize = 10.5
    )

    $palette = Get-CardPalette
    $box = [System.Windows.Forms.RichTextBox]::new()
    $box.Name = $Name
    $box.AccessibleName = $AccessibleName
    $box.Dock = [System.Windows.Forms.DockStyle]::Fill
    $box.ReadOnly = $true
    $box.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $box.BackColor = $palette.Surface
    $box.ForeColor = $palette.Text
    $box.Font = [System.Drawing.Font]::new('Segoe UI', $FontSize)
    $box.WordWrap = $true
    $box.DetectUrls = $false
    $box.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::None
    $box.HideSelection = $false
    $box.Margin = [System.Windows.Forms.Padding]::new(0)
    $box.Add_MouseWheel({
        param($sender, $eventArgs)
        if ($sender.TextLength -eq 0 -or $eventArgs.Delta -eq 0) { return }
        $lineCount = [Math]::Max(1, [int][Math]::Ceiling([Math]::Abs($eventArgs.Delta) / 40.0))
        $scrollCommand = if ($eventArgs.Delta -gt 0) { 0 } else { 1 }
        for ($line = 0; $line -lt $lineCount; $line++) {
            [void][DshCapture.NativeMethods]::SendMessage(
                $sender.Handle,
                0x0115,
                [IntPtr]$scrollCommand,
                [IntPtr]::Zero
            )
        }
        if ($eventArgs -is [System.Windows.Forms.HandledMouseEventArgs]) {
            $eventArgs.Handled = $true
        }
    })
    return $box
}

function Set-ResultPane {
    param(
        [hashtable]$ResultState,
        [ValidateSet('translation', 'words', 'meaning')]
        [string]$Kind
    )

    if ($null -eq $ResultState -or $null -eq $ResultState.PanePanels) { return }
    $palette = Get-CardPalette
    foreach ($name in @('translation', 'words', 'meaning')) {
        $panel = $ResultState.PanePanels[$name]
        $button = $ResultState.PaneButtons[$name]
        if ($null -ne $panel) {
            $panel.Visible = ($name -eq $Kind)
        }
        if ($null -ne $button) {
            $button.BackColor = $palette.Surface
            $button.FillColor = if ($name -eq $Kind) { $palette.PrimarySoft } else { $palette.SurfaceMuted }
            $button.HoverFillColor = if ($name -eq $Kind) { $palette.PrimarySoft } else { $palette.Hover }
            $button.PressedFillColor = $palette.Pressed
            $button.CaptionColor = if ($name -eq $Kind) { $palette.Primary } else { $palette.TextMuted }
            $button.ForeColor = $button.CaptionColor
            $button.Invalidate()
        }
    }
    $ResultState.ActivePane = $Kind
    if ($Kind -eq 'words' -and $null -ne $ResultState.WordPanel -and
        -not $ResultState.WordPanel.IsDisposed) {
        if ($null -ne $ResultState.Form -and -not $ResultState.Form.IsDisposed) {
            $ResultState.Form.PerformLayout()
        }
        $ResultState.WordPanel.CreateControl()
        foreach ($row in $ResultState.WordTagRows.ToArray()) {
            if ($null -eq $row -or $null -eq $row.Layout -or $row.Layout.IsDisposed) {
                continue
            }
            $row.Layout.CreateControl()
            foreach ($tag in $row.Layout.Controls) {
                if ($null -ne $tag -and -not $tag.IsDisposed) {
                    $tag.CreateControl()
                }
            }
            $row.Layout.Visible = $true
        }
        $ResultState.WordPanel.PerformLayout()
        Refresh-ResultWordTagPositions -ResultState $ResultState
        Queue-ResultWordTagPositionRefresh -ResultState $ResultState
    }
}

function New-CollapsibleResultSection {
    param(
        [string]$Kind,
        [string]$Title,
        [System.Windows.Forms.RichTextBox]$Body,
        [double]$WidthWeight = 1.0
    )

    $palette = Get-CardPalette
    $headerHeight = 34
    $panel = [System.Windows.Forms.Panel]::new()
    $panel.Name = 'ResultSection{0}' -f $Kind
    $panel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $panel.Margin = [System.Windows.Forms.Padding]::new(0)
    $panel.BackColor = $palette.Surface

    $header = [System.Windows.Forms.Button]::new()
    $header.Name = 'ResultSectionHeader{0}' -f $Kind
    $header.Tag = $Kind
    $header.Text = '{0}  −' -f $Title
    $header.AccessibleName = '折叠{0}' -f $Title
    $header.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $header.Padding = [System.Windows.Forms.Padding]::new(9, 0, 9, 0)
    $header.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $header.FlatAppearance.BorderSize = 0
    $header.FlatAppearance.MouseOverBackColor = $palette.Hover
    $header.BackColor = $palette.SurfaceMuted
    $header.ForeColor = $palette.Text
    $header.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9.5, [System.Drawing.FontStyle]::Regular)
    $header.Cursor = [System.Windows.Forms.Cursors]::Hand
    $header.Dock = [System.Windows.Forms.DockStyle]::Fill
    $header.Margin = [System.Windows.Forms.Padding]::new(0)

    $sectionLayout = [System.Windows.Forms.TableLayoutPanel]::new()
    $sectionLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $sectionLayout.ColumnCount = 1
    $sectionLayout.RowCount = 2
    $sectionLayout.Margin = [System.Windows.Forms.Padding]::new(0)
    $sectionLayout.Padding = [System.Windows.Forms.Padding]::new(0)
    [void]$sectionLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$sectionLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, $headerHeight))
    [void]$sectionLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    $sectionLayout.Controls.Add($header, 0, 0)
    $body.Dock = [System.Windows.Forms.DockStyle]::Fill
    $body.Margin = [System.Windows.Forms.Padding]::new(10, 8, 10, 8)
    $sectionLayout.Controls.Add($body, 0, 1)
    $panel.Controls.Add($sectionLayout)

    return @{
        Kind          = $Kind
        Title         = $Title
        Panel         = $panel
        Header        = $header
        Body          = $body
        Layout        = $sectionLayout
        HeaderHeight  = $headerHeight
        WidthWeight   = [Math]::Max(0.01, $WidthWeight)
        ColumnStyle   = $null
        CollapsedWidth = 42
        Expanded      = $true
    }
}

function Update-ResultColumnWidths {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.Sections -or
        $null -eq $ResultState.SectionsLayout) { return }

    $layout = $ResultState.SectionsLayout
    $totalWidth = [int]$layout.ClientSize.Width
    if ($totalWidth -le 0) { return }

    $splitterWidth = [int]$ResultState.ColumnSplitterWidth
    $availableWidth = [Math]::Max(0, $totalWidth - $splitterWidth)
    $expandedSections = New-Object System.Collections.Generic.List[hashtable]
    $assignedWidths = @{}
    $fixedWidth = 0

    foreach ($kind in @('translation', 'words', 'meaning')) {
        $section = $ResultState.Sections[$kind]
        if ($null -eq $section) { continue }
        if ($section.Expanded) {
            [void]$expandedSections.Add($section)
        } else {
            $collapsedWidth = [int]$section.CollapsedWidth
            $assignedWidths[$kind] = $collapsedWidth
            $fixedWidth += $collapsedWidth
        }
    }

    $allocatableWidth = [Math]::Max(0, $availableWidth - $fixedWidth)
    $minimumWidth = [int]$ResultState.MinimumColumnWidth
    if ($expandedSections.Count -gt 0) {
        if ($allocatableWidth -lt ($expandedSections.Count * $minimumWidth)) {
            $baseWidth = [int][Math]::Floor($allocatableWidth / [double]$expandedSections.Count)
            $remainder = $allocatableWidth - ($baseWidth * $expandedSections.Count)
            for ($index = 0; $index -lt $expandedSections.Count; $index++) {
                $extra = if ($index -lt $remainder) { 1 } else { 0 }
                $assignedWidths[$expandedSections[$index].Kind] = $baseWidth + $extra
            }
        } else {
            $pendingSections = @($expandedSections.ToArray())
            $remainingWidth = [double]$allocatableWidth
            while ($pendingSections.Count -gt 0) {
                $weightTotal = 0.0
                foreach ($section in $pendingSections) {
                    $weightTotal += [Math]::Max(0.01, [double]$section.WidthWeight)
                }
                $belowMinimum = @()
                $atOrAboveMinimum = @()
                foreach ($section in $pendingSections) {
                    $weight = [Math]::Max(0.01, [double]$section.WidthWeight)
                    $idealWidth = ($remainingWidth * $weight) / $weightTotal
                    if ($idealWidth -lt $minimumWidth) {
                        $belowMinimum += $section
                    } else {
                        $atOrAboveMinimum += $section
                    }
                }
                if ($belowMinimum.Count -eq 0) {
                    $usedWidth = 0.0
                    for ($index = 0; $index -lt $pendingSections.Count; $index++) {
                        $section = $pendingSections[$index]
                        $weight = [Math]::Max(0.01, [double]$section.WidthWeight)
                        if ($index -eq ($pendingSections.Count - 1)) {
                            $sectionWidth = [int][Math]::Round($remainingWidth - $usedWidth)
                        } else {
                            $sectionWidth = [int][Math]::Floor(($remainingWidth * $weight) / $weightTotal)
                            $usedWidth += $sectionWidth
                        }
                        $assignedWidths[$section.Kind] = $sectionWidth
                    }
                    break
                }
                foreach ($section in $belowMinimum) {
                    $assignedWidths[$section.Kind] = $minimumWidth
                }
                $remainingWidth -= ($belowMinimum.Count * $minimumWidth)
                $pendingSections = @($atOrAboveMinimum)
            }
        }
    }

    foreach ($kind in @('translation', 'words', 'meaning')) {
        $section = $ResultState.Sections[$kind]
        if ($null -eq $section -or $null -eq $section.ColumnStyle) { continue }
        $sectionWidth = if ($assignedWidths.ContainsKey($kind)) {
            [int]$assignedWidths[$kind]
        } else {
            0
        }
        $section.ColumnStyle.SizeType = [System.Windows.Forms.SizeType]::Absolute
        $section.ColumnStyle.Width = [float]$sectionWidth
    }
    $layout.PerformLayout()
}

function Set-ResultSectionExpanded {
    param(
        [hashtable]$ResultState,
        [ValidateSet('translation', 'words', 'meaning')]
        [string]$Kind,
        [bool]$Expanded
    )

    if ($null -eq $ResultState -or $null -eq $ResultState.Sections) { return }
    $section = $ResultState.Sections[$Kind]
    if ($null -eq $section) { return }
    $section.Expanded = $Expanded
    $section.Body.Visible = $Expanded
    $section.Header.TextAlign = if ($Expanded) {
        [System.Drawing.ContentAlignment]::MiddleLeft
    } else {
        [System.Drawing.ContentAlignment]::MiddleCenter
    }
    $section.Header.Padding = if ($Expanded) {
        [System.Windows.Forms.Padding]::new(9, 0, 9, 0)
    } else {
        [System.Windows.Forms.Padding]::new(0)
    }
    $section.Header.Text = if ($Expanded) {
        '{0}  −' -f $section.Title
    } else {
        '▶'
    }
    $section.Header.AccessibleName = if ($Expanded) {
        '折叠{0}' -f $section.Title
    } else {
        '展开{0}' -f $section.Title
    }
    Update-ResultColumnWidths -ResultState $ResultState
}

function Add-CardDragBehavior {
    param(
        [System.Windows.Forms.Form]$Form,
        [System.Windows.Forms.Control[]]$DragControls,
        [System.Drawing.Rectangle]$VirtualBounds,
        [hashtable]$ResultState
    )

    $drag = @{
        Active               = $false
        RestoreFromMaximized = $false
        StartCursor          = [System.Drawing.Point]::Empty
        StartLocation        = [System.Drawing.Point]::Empty
    }

    foreach ($control in @($DragControls)) {
        if ($null -eq $control) { continue }
        $control.add_MouseDown({
            param($sender, $eventArgs)
            if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Left) {
                return
            }
            $drag.Active = $true
            $drag.RestoreFromMaximized =
                $Form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized
            $drag.StartCursor = [System.Windows.Forms.Cursor]::Position
            $drag.StartLocation = $Form.Location
            $sender.Capture = $true
        }.GetNewClosure())

        $control.add_MouseMove({
            param($sender, $eventArgs)
            if (-not $drag.Active) {
                return
            }
            $cursor = [System.Windows.Forms.Cursor]::Position
            if ($drag.RestoreFromMaximized) {
                # Match the desktop convention: a click does nothing, while a
                # real drag first restores the window beneath the pointer.
                $dragSize = [System.Windows.Forms.SystemInformation]::DragSize
                $distanceX = [Math]::Abs($cursor.X - $drag.StartCursor.X)
                $distanceY = [Math]::Abs($cursor.Y - $drag.StartCursor.Y)
                if ($distanceX -lt $dragSize.Width -and $distanceY -lt $dragSize.Height) {
                    return
                }

                $restoreBounds = $Form.RestoreBounds
                $workingArea = [System.Windows.Forms.Screen]::FromControl($Form).WorkingArea
                $relativeX = if ($workingArea.Width -gt 0) {
                    [Math]::Min(1.0, [Math]::Max(
                        0.0,
                        ([double]$cursor.X - $workingArea.Left) / $workingArea.Width
                    ))
                } else {
                    0.5
                }
                $restoredX = [int][Math]::Round($cursor.X - ($restoreBounds.Width * $relativeX))
                $restoredY = $cursor.Y - 18
                $Form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
                $Form.Bounds = [System.Drawing.Rectangle]::new(
                    $restoredX,
                    $restoredY,
                    $restoreBounds.Width,
                    $restoreBounds.Height
                )
                Set-FormInsideBounds -Form $Form -VirtualBounds $VirtualBounds
                $drag.StartCursor = $cursor
                $drag.StartLocation = $Form.Location
                $drag.RestoreFromMaximized = $false
                if ($null -ne $ResultState) {
                    $ResultState.UserMoved = $true
                }
                return
            }

            $newX = $drag.StartLocation.X + ($cursor.X - $drag.StartCursor.X)
            $newY = $drag.StartLocation.Y + ($cursor.Y - $drag.StartCursor.Y)
            $maximumX = $VirtualBounds.Right - $Form.Width - 4
            $maximumY = $VirtualBounds.Bottom - $Form.Height - 4
            $newX = [Math]::Min([Math]::Max($newX, $VirtualBounds.Left + 4), $maximumX)
            $newY = [Math]::Min([Math]::Max($newY, $VirtualBounds.Top + 4), $maximumY)
            $Form.Location = [System.Drawing.Point]::new($newX, $newY)
            if ($null -ne $ResultState) {
                $ResultState.UserMoved = $true
            }
        }.GetNewClosure())

        $control.add_MouseUp({
            param($sender, $eventArgs)
            if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                $drag.Active = $false
                $drag.RestoreFromMaximized = $false
                $sender.Capture = $false
            }
        }.GetNewClosure())
    }
}

function ConvertTo-WordLookupKey {
    param([string]$Text)

    $key = ConvertTo-SafeSingleLineText -Value $Text -MaximumLength 400
    if ([string]::IsNullOrWhiteSpace($key)) { return '' }
    $key = $key.ToLowerInvariant().Replace([char]0x2019, [char]0x27)
    $key = [regex]::Replace($key, "[^\p{L}\p{N}'\-]+", ' ')
    return ($key.Trim() -replace '\s+', ' ')
}

function Get-WordLookupData {
    param(
        [object[]]$Entries,
        [ValidateRange(1, 500)]
        [int]$MaximumEntries = 60
    )

    $items = New-Object System.Collections.Generic.List[object]
    $lookup = @{}
    $seen = @{}
    foreach ($entry in @($Entries)) {
        if ($items.Count -ge $MaximumEntries -or $null -eq $entry) { break }
        if ($entry -is [string] -or $entry -is [ValueType]) {
            $word = ConvertTo-SafeSingleLineText -Value $entry -MaximumLength 300
            $phonetic = ''
            $partOfSpeech = ''
            $meanings = @()
            $modelMeanings = @()
            $definitionEn = ''
            $dictionarySource = ''
            $dictionaryAttribution = ''
            $dictionaryHeadword = ''
            $dictionaryReading = ''
        } else {
            $word = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('word', 'Word')
            ) -MaximumLength 300
            $phonetic = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('phonetic', 'Phonetic')
            ) -MaximumLength 300
            $partOfSpeech = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('partOfSpeech', 'PartOfSpeech')
            ) -MaximumLength 200
            $definitionEn = Limit-DisplayText -Value (
                Get-ObjectPropertyAny $entry @('definitionEn', 'DefinitionEn')
            ) -MaximumLength 2000
            $dictionarySource = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('dictionarySource', 'DictionarySource')
            ) -MaximumLength 2000
            $dictionaryAttribution = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('dictionaryAttribution', 'DictionaryAttribution')
            ) -MaximumLength 2000
            $dictionaryHeadword = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('dictionaryHeadword', 'DictionaryHeadword')
            ) -MaximumLength 300
            $dictionaryReading = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $entry @('dictionaryReading', 'DictionaryReading')
            ) -MaximumLength 300
            $meanings = @()
            foreach ($meaning in @(
                Get-ObjectPropertyAny $entry @('meaningsZh', 'MeaningsZh')
            )) {
                $meaningText = Limit-DisplayText -Value $meaning -MaximumLength 4000
                if (-not [string]::IsNullOrWhiteSpace($meaningText)) { $meanings += $meaningText.Trim() }
                if ($meanings.Count -ge 20) { break }
            }
            $modelMeanings = @()
            foreach ($meaning in @(
                Get-ObjectPropertyAny $entry @(
                    'modelMeaningsZh', 'ModelMeaningsZh',
                    'contextMeaningZh', 'ContextMeaningZh',
                    'contextMeaningsZh', 'ContextMeaningsZh'
                )
            )) {
                $meaningText = Limit-DisplayText -Value $meaning -MaximumLength 1000
                if (-not [string]::IsNullOrWhiteSpace($meaningText)) { $modelMeanings += $meaningText.Trim() }
                if ($modelMeanings.Count -ge 4) { break }
            }
            if ([string]::IsNullOrWhiteSpace($dictionarySource) -and
                [string]::IsNullOrWhiteSpace($dictionaryHeadword)) {
                if ($modelMeanings.Count -eq 0 -and $meanings.Count -gt 0) {
                    # A model-only lookup response may use meaningsZh as the
                    # contextual meaning when no dictionary record exists.
                    $modelMeanings = @($meanings)
                    $meanings = @()
                } elseif ($modelMeanings.Count -gt 0 -and $meanings.Count -gt 0) {
                    $contextKeys = @{}
                    foreach ($modelMeaning in $modelMeanings) {
                        $contextKey = ConvertTo-SafeSingleLineText -Value $modelMeaning -MaximumLength 1000
                        if (-not [string]::IsNullOrWhiteSpace($contextKey)) {
                            $contextKeys[$contextKey.ToLowerInvariant()] = $true
                        }
                    }
                    $meanings = @(
                        $meanings |
                            Where-Object {
                                $meaningKey = ConvertTo-SafeSingleLineText -Value $_ -MaximumLength 4000
                                [string]::IsNullOrWhiteSpace($meaningKey) -or
                                    -not $contextKeys.ContainsKey($meaningKey.ToLowerInvariant())
                            }
                    )
                }
            }
        }
        $key = ConvertTo-WordLookupKey -Text $word
        if ([string]::IsNullOrWhiteSpace($key) -or $seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $item = [pscustomobject]@{
            Word = $word; Phonetic = $phonetic; PartOfSpeech = $partOfSpeech
            MeaningsZh = @($meanings); ModelMeaningsZh = @($modelMeanings)
            DefinitionEn = $definitionEn; DictionarySource = $dictionarySource
            DictionaryAttribution = $dictionaryAttribution
            DictionaryHeadword = $dictionaryHeadword
            DictionaryReading = $dictionaryReading
            LookupKey = $key
        }
        [void]$items.Add($item)
        $lookup[$key] = $item
    }
    return [pscustomobject]@{ Entries = $items.ToArray(); Lookup = $lookup; Count = $items.Count }
}

function Get-WordSourceNames {
    param([object[]]$Entries)

    $names = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        $source = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'DictionarySource'
        ) -MaximumLength 200
        if ([string]::IsNullOrWhiteSpace($source)) { continue }
        $key = $source.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$names.Add($source)
        if ($names.Count -ge 8) { break }
    }
    return $names.ToArray()
}

function Update-ResultWordTagPositions {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.WordBody -or
        $ResultState.WordBody.IsDisposed) {
        return
    }
    $body = $ResultState.WordBody
    if (-not $body.Visible -or $body.ClientSize.Height -le 8) {
        return
    }
    $text = [string]$body.Text
    foreach ($row in $ResultState.WordTagRows.ToArray()) {
        if ($null -eq $row -or $null -eq $row.Layout -or $row.Layout.IsDisposed) {
            continue
        }
        $index = $text.IndexOf([string]$row.Anchor, [System.StringComparison]::Ordinal)
        if ($index -lt 0) {
            $row.Layout.Visible = $false
            continue
        }
        $point = $body.GetPositionFromCharIndex($index)
        if ($point.Y -lt 0 -or
            $point.Y -gt ($body.ClientSize.Height - 8)) {
            $row.Layout.Visible = $false
            continue
        }
        $row.Layout.Visible = $true
        $row.Layout.Location = [System.Drawing.Point]::new(
            [Math]::Max(0, $point.X),
            $point.Y + 1
        )
        $row.Layout.BringToFront()
    }
}

function Set-ResultWordTags {
    param([hashtable]$ResultState, [object[]]$Entries = @())

    if ($null -eq $ResultState -or $null -eq $ResultState.WordPanel) {
        return
    }
    foreach ($row in $ResultState.WordTagRows.ToArray()) {
        if ($null -ne $row.Layout -and -not $row.Layout.IsDisposed) {
            $row.Layout.Dispose()
        }
    }
    $ResultState.WordTagRows.Clear()

    $palette = Get-CardPalette
    $scale = [Math]::Min(1.6, [Math]::Max(0.8, [int]$ResultState.FontScale / 100.0))
    $sourceNames = New-Object System.Collections.Generic.List[string]
    $tagRowIndex = 0
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry -or $entry -is [string] -or $entry -is [ValueType]) {
            continue
        }
        $partOfSpeech = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'PartOfSpeech'
        ) -MaximumLength 200
        if ([string]::IsNullOrWhiteSpace($partOfSpeech)) {
            $partOfSpeech = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectProperty -InputObject $entry -Name 'partOfSpeech'
            ) -MaximumLength 200
        }
        $source = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'DictionarySource'
        ) -MaximumLength 200
        if ([string]::IsNullOrWhiteSpace($source)) {
            $source = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectProperty -InputObject $entry -Name 'dictionarySource'
            ) -MaximumLength 200
        }
        if (-not [string]::IsNullOrWhiteSpace($source) -and
            -not $sourceNames.Contains($source)) {
            [void]$sourceNames.Add($source)
        }

        $posTags = @(Get-DictionaryPartOfSpeechTags -Text $partOfSpeech)
        if ($posTags.Count -eq 0 -and [string]::IsNullOrWhiteSpace($source)) {
            continue
        }

        $row = [System.Windows.Forms.FlowLayoutPanel]::new()
        $row.AutoSize = $true
        $row.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $row.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $row.WrapContents = $false
        $row.AutoScroll = $false
        $row.Margin = [System.Windows.Forms.Padding]::new(0)
        $row.Padding = [System.Windows.Forms.Padding]::new(0)
        $row.BackColor = $palette.Surface
        foreach ($tagDefinition in @(
            [pscustomobject]@{
                Kind = 'partOfSpeech'
                Text = $posTags
                Fill = $palette.DictionaryPosFill
                Fore = $palette.DictionaryPosText
            },
            [pscustomobject]@{
                Kind = 'dictionary'
                Text = @($source)
                Fill = $palette.DictionarySourceFill
                Fore = $palette.DictionarySourceText
            }
        )) {
            foreach ($text in @($tagDefinition.Text)) {
                if ([string]::IsNullOrWhiteSpace($text)) { continue }
                $tag = [DshCapture.ResultPillTag]::new()
                $tag.Text = $text
                $tag.AccessibleName = if ($tagDefinition.Kind -eq 'dictionary') {
                    '词典来源 {0}' -f $text
                } else {
                    '词性 {0}' -f $text
                }
                $tag.BackColor = $palette.Surface
                $tag.FillColor = $tagDefinition.Fill
                $tag.ForeColor = $tagDefinition.Fore
                $tag.Font = [System.Drawing.Font]::new(
                    'Segoe UI Semibold',
                    [single](8.5 * $scale),
                    [System.Drawing.FontStyle]::Regular
                )
                $tag.Margin = [System.Windows.Forms.Padding]::new(0, 0, 6, 0)
                $tag.FitToText()
                $row.Controls.Add($tag)
            }
        }
        $ResultState.WordPanel.Controls.Add($row)
        $row.PerformLayout()
        $row.BringToFront()
        [void]$ResultState.WordTagRows.Add([pscustomobject]@{
            Anchor = [string][char](0xE000 + [Math]::Min($tagRowIndex, 0x00FF))
            Layout = $row
        })
        $tagRowIndex++
    }
    $ResultState.WordSources = $sourceNames.ToArray()
    Update-ResultWordTagPositions -ResultState $ResultState
}

function ConvertTo-ResultLookupSegments {
    param([object[]]$Entries = @(), [string]$Text = '')

    $segments = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrEmpty($Text)) { return $segments.ToArray() }
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        $segmentText = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'text'
        ) -MaximumLength 64
        $kind = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectProperty -InputObject $entry -Name 'kind'
        ) -MaximumLength 20
        if ($kind -ne 'dictionary') { $kind = 'fallback' }
        $start = -1
        $end = -1
        try {
            $start = [int](Get-ObjectProperty -InputObject $entry -Name 'start')
            $end = [int](Get-ObjectProperty -InputObject $entry -Name 'end')
        } catch {
            continue
        }
        if ([string]::IsNullOrWhiteSpace($segmentText) -or $start -lt 0 -or
            $end -le $start -or $end -gt $Text.Length) {
            continue
        }
        $slice = $Text.Substring($start, $end - $start)
        if (-not [string]::Equals($slice, $segmentText, [StringComparison]::Ordinal)) {
            continue
        }
        [void]$segments.Add([pscustomobject]@{
            Text = $segmentText
            Start = $start
            End = $end
            Kind = $kind
        })
    }
    return $segments.ToArray()
}

function Get-TextElementAtCharacterIndex {
    param([string]$Text, [int]$CharacterIndex)

    if ([string]::IsNullOrEmpty($Text) -or $CharacterIndex -lt 0 -or
        $CharacterIndex -ge $Text.Length) {
        return ''
    }
    $starts = [System.Globalization.StringInfo]::ParseCombiningCharacters($Text)
    for ($position = 0; $position -lt $starts.Length; $position++) {
        $start = [int]$starts[$position]
        $end = if ($position + 1 -lt $starts.Length) {
            [int]$starts[$position + 1]
        } else {
            $Text.Length
        }
        if ($CharacterIndex -ge $start -and $CharacterIndex -lt $end) {
            return $Text.Substring($start, $end - $start)
        }
    }
    return ''
}

function Get-JapaneseLookupSegmentAtCharacterIndex {
    param([object[]]$Segments = @(), [int]$CharacterIndex)

    $matches = @(
        @($Segments) |
            Where-Object {
                $null -ne $_ -and
                $CharacterIndex -ge [int]$_.Start -and
                $CharacterIndex -lt [int]$_.End
            }
    )
    if ($matches.Count -eq 0) { return $null }

    $dictionaryMatches = @(
        $matches |
            Where-Object { [string]$_.Kind -eq 'dictionary' }
    )
    $preferredMatches = if ($dictionaryMatches.Count -gt 0) {
        $dictionaryMatches
    } else {
        $matches
    }
    $ordered = @(
        $preferredMatches |
            Sort-Object `
                @{
                    Expression = {
                        (([int]$_.End - [int]$_.Start) * 3) -
                            ($CharacterIndex - [int]$_.Start)
                    }
                    Descending = $true
                },
                @{ Expression = { ([int]$_.End - [int]$_.Start) }; Descending = $true }
    )
    return $ordered[0]
}

function Get-WordAtCharacterIndex {
    param(
        [System.Windows.Forms.RichTextBox]$TextBox,
        [int]$CharacterIndex,
        [object[]]$KnownWords = @(),
        [object[]]$Segments = @(),
        [string]$Language = 'unknown'
    )
    if ($null -eq $TextBox -or $TextBox.TextLength -eq 0 -or $CharacterIndex -lt 0) { return '' }
    $text = $TextBox.Text
    $index = [Math]::Min($CharacterIndex, $text.Length - 1)
    if ($Language -eq 'ja') {
        $segment = Get-JapaneseLookupSegmentAtCharacterIndex `
            -Segments $Segments -CharacterIndex $index
        if ($null -ne $segment) { return [string]$segment.Text }
        $textElement = Get-TextElementAtCharacterIndex -Text $text -CharacterIndex $index
        if (-not [string]::IsNullOrWhiteSpace($textElement) -and
            $textElement -match '[\p{L}\p{N}]') {
            return $textElement
        }
        return ''
    }
    $candidateWords = @(
        @($KnownWords) |
            Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Word) } |
            Sort-Object @{ Expression = { ([string]$_.Word).Length }; Descending = $true }
    )
    foreach ($candidate in $candidateWords) {
        $knownWord = [string]$candidate.Word
        $searchStart = 0
        while ($searchStart -lt $text.Length) {
            $matchIndex = $text.IndexOf($knownWord, $searchStart, [StringComparison]::OrdinalIgnoreCase)
            if ($matchIndex -lt 0) { break }
            if ($index -ge $matchIndex -and $index -lt ($matchIndex + $knownWord.Length)) {
                return $knownWord
            }
            $searchStart = $matchIndex + 1
        }
    }
    $wordPattern = "[^\p{L}\p{N}'\-]"
    if ($text[$index] -match $wordPattern) {
        if ($index -gt 0 -and $text[$index - 1] -notmatch $wordPattern) { $index-- } else { return '' }
    }
    $start = $index
    while ($start -gt 0 -and $text[$start - 1] -notmatch $wordPattern) { $start-- }
    $end = $index + 1
    while ($end -lt $text.Length -and $text[$end] -notmatch $wordPattern) { $end++ }
    return $text.Substring($start, $end - $start).Trim()
}

function Resolve-WordLookupEntry {
    param([hashtable]$Lookup, [string]$Query)
    $key = ConvertTo-WordLookupKey -Text $Query
    if ([string]::IsNullOrWhiteSpace($key) -or $null -eq $Lookup) { return $null }
    if ($Lookup.ContainsKey($key)) { return $Lookup[$key] }
    if ($key.Split(' ').Count -gt 1) { return $null }
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($key.EndsWith('ies') -and $key.Length -gt 4) { [void]$candidates.Add($key.Substring(0, $key.Length - 3) + 'y') }
    if ($key.EndsWith('ing') -and $key.Length -gt 5) {
        [void]$candidates.Add($key.Substring(0, $key.Length - 3))
        [void]$candidates.Add($key.Substring(0, $key.Length - 3) + 'e')
    }
    if ($key.EndsWith('ed') -and $key.Length -gt 4) { [void]$candidates.Add($key.Substring(0, $key.Length - 2)) }
    if ($key.EndsWith('es') -and $key.Length -gt 4) { [void]$candidates.Add($key.Substring(0, $key.Length - 2)) }
    if ($key.EndsWith('s') -and $key.Length -gt 3) { [void]$candidates.Add($key.Substring(0, $key.Length - 1)) }
    foreach ($candidate in $candidates) { if ($Lookup.ContainsKey($candidate)) { return $Lookup[$candidate] } }
    return $null
}

function Update-ResultSideCardContent {
    param(
        [System.Windows.Forms.Form]$Form,
        [ValidateSet('words','grammar')][string]$Kind,
        [string]$BodyText,
        [string]$SummaryText,
        [hashtable]$ResultState
    )
    if ($null -eq $Form -or $Form.IsDisposed) { return $false }
    $cardState = $Form.Tag
    $cardState.SummaryText = $SummaryText
    $cardState.Title.Text = $SummaryText
    $cardState.Body.Rtf = ConvertTo-SideCardRtf -Kind $Kind -BodyText $BodyText
    $cardState.Body.SelectionStart = 0
    $cardState.Body.SelectionLength = 0
    $cardState.Body.ScrollToCaret()
    if (-not $cardState.Expanded) {
        $cardState.Expanded = $true
        $cardState.BodyHost.Visible = $true
        $cardState.Toggle.Text = '−'
        $Form.Height = $cardState.ExpandedHeight
        Set-FormInsideBounds -Form $Form -VirtualBounds $ResultState.VirtualBounds
    }
    return $true
}

function Get-SpeechCulturePrefix {
    param([string]$Language)

    switch ($Language) {
        'ja' { return 'ja' }
        'zh' { return 'zh' }
        'en' { return 'en' }
        'ko' { return 'ko' }
        'ru' { return 'ru' }
        default { return '' }
    }
}

function Speak-ResultPronunciation {
    param([hashtable]$ResultState)

    $speechText = ConvertTo-SafeSingleLineText -Value (
        $ResultState.CurrentSpeechText
    ) -MaximumLength 500
    if ([string]::IsNullOrWhiteSpace($speechText)) { return $false }
    $language = [string]$ResultState.SourceLanguage
    $culturePrefix = Get-SpeechCulturePrefix -Language $language
    if ([string]::IsNullOrWhiteSpace($culturePrefix)) { return $false }

    try {
        if ($null -eq $ResultState.SpeechSynthesizer) {
            $ResultState.SpeechSynthesizer =
                [System.Speech.Synthesis.SpeechSynthesizer]::new()
            $ResultState.SpeechSynthesizer.SetOutputToDefaultAudioDevice()
            $ResultState.SpeechSynthesizer.Rate = 0
            $ResultState.SpeechSynthesizer.Volume = 100
        }
        $voice = @(
            $ResultState.SpeechSynthesizer.GetInstalledVoices() |
                Where-Object {
                    $_.Enabled -and
                    $_.VoiceInfo.Culture.TwoLetterISOLanguageName -eq $culturePrefix
                } |
                Select-Object -First 1
        )
        if ($voice.Count -eq 0 -or $null -eq $voice[0]) {
            $ResultState.Status.ForeColor = (Get-CardPalette).Warning
            $ResultState.Status.Text = '本机没有安装对应语言的朗读语音'
            return $false
        }
        $voiceName = [string]$voice[0].VoiceInfo.Name
        if ([string]$ResultState.SpeechVoiceName -ne $voiceName) {
            $ResultState.SpeechSynthesizer.SelectVoice($voiceName)
            $ResultState.SpeechVoiceName = $voiceName
        }
        $ResultState.SpeechSynthesizer.SpeakAsyncCancelAll()
        $ResultState.SpeechSynthesizer.SpeakAsync($speechText)
        return $true
    } catch {
        Write-Log -Level WARN -Message 'Speech synthesis failed.' -Exception $_.Exception
        $ResultState.Status.ForeColor = (Get-CardPalette).Warning
        $ResultState.Status.Text = '朗读失败：' + $_.Exception.Message
        return $false
    }
}

function Test-WordLookupEntryContent {
    param($Entry)

    if ($null -eq $Entry) { return $false }
    foreach ($name in @(
        'Word', 'Phonetic', 'PartOfSpeech', 'DefinitionEn',
        'DictionaryHeadword', 'DictionaryReading', 'DictionarySource'
    )) {
        if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty $Entry $name))) {
            return $true
        }
    }
    if (@(Get-ResultArrayProperty $Entry 'MeaningsZh').Count -gt 0 -or
        @(Get-ResultArrayProperty $Entry 'ModelMeaningsZh').Count -gt 0) {
        return $true
    }
    return $false
}

function Refresh-ResultWordTagPositions {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.WordBody -or
        $ResultState.WordBody.IsDisposed) {
        return
    }
    $ResultState.WordBody.PerformLayout()
    if ($null -ne $ResultState.WordPanel -and
        -not $ResultState.WordPanel.IsDisposed) {
        $ResultState.WordPanel.PerformLayout()
    }
    $ResultState.WordBody.Update()
    Update-ResultWordTagPositions -ResultState $ResultState
}

function Write-ResultWordGeometryLog {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.WordBody -or
        $ResultState.WordBody.IsDisposed -or $null -eq $ResultState.WordTagRows) {
        return
    }
    $rows = @($ResultState.WordTagRows.ToArray())
    if ($rows.Count -eq 0) { return }
    $bodyText = [string]$ResultState.WordBody.Text
    $contextIndex = $bodyText.IndexOf('语境译义', [StringComparison]::Ordinal)
    $definitionIndex = if ($contextIndex -ge 0) {
        $nextLine = $bodyText.IndexOf("`n", $contextIndex, [StringComparison]::Ordinal)
        if ($nextLine -ge 0) { $nextLine + 1 } else { -1 }
    } else {
        -1
    }
    if ($contextIndex -lt 0 -or $definitionIndex -lt 0) { return }
    $tagTop = [int]::MaxValue
    $tagBottom = 0
    foreach ($row in $rows) {
        if ($null -eq $row -or $null -eq $row.Layout -or $row.Layout.IsDisposed -or
            -not $row.Layout.Visible) {
            continue
        }
        $tagTop = [Math]::Min($tagTop, [int]$row.Layout.Top)
        $tagBottom = [Math]::Max(
            $tagBottom,
            [int]$row.Layout.Top + [int]$row.Layout.Height
        )
    }
    if ($tagTop -eq [int]::MaxValue) { return }
    $contextTop = [int]$ResultState.WordBody.GetPositionFromCharIndex($contextIndex).Y
    $definitionTop = [int]$ResultState.WordBody.GetPositionFromCharIndex($definitionIndex).Y
    Write-Log -Message (
        'Result word geometry: tagTop={0}; tagBottom={1}; contextTop={2}; definitionTop={3}.' -f
        $tagTop, $tagBottom, $contextTop, $definitionTop
    )
}

function Queue-ResultWordTagPositionRefresh {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.WordPanel -or
        $ResultState.WordPanel.IsDisposed) {
        return
    }
    $refresh = {
        Refresh-ResultWordTagPositions -ResultState $ResultState
        Write-ResultWordGeometryLog -ResultState $ResultState
    }.GetNewClosure()
    try {
        [void]$ResultState.WordPanel.BeginInvoke(
            [System.Windows.Forms.MethodInvoker]$refresh
        )
    } catch {
        & $refresh
    }
}

function Show-ResultWordLookupNotice {
    param(
        [hashtable]$ResultState,
        [string]$Query,
        [string]$BodyText,
        [string]$SummaryText,
        [bool]$EnableSpeech = $false,
        [switch]$PreserveView
    )

    $wordBody = $ResultState.WordBody
    if ($null -eq $wordBody -or $wordBody.IsDisposed) { return $null }
    $ResultState.WordRichText = $BodyText
    $ResultState.WordRenderEntries = @()
    $ResultState.CurrentSpeechText = if ($EnableSpeech) { $Query } else { '' }
    if ($null -ne $ResultState.SpeakButton) {
        $ResultState.SpeakButton.Enabled = $EnableSpeech -and
            -not [string]::IsNullOrWhiteSpace($Query)
    }
    $wordBody.Text = $BodyText
    $wordBody.SelectionStart = 0
    $wordBody.SelectionLength = 0
    $wordBody.ScrollToCaret()
    if (-not $PreserveView) {
        Set-ResultPane -ResultState $ResultState -Kind 'words'
    }
    Set-ResultWordTags -ResultState $ResultState -Entries @()
    Refresh-ResultWordTagPositions -ResultState $ResultState
    Queue-ResultWordTagPositionRefresh -ResultState $ResultState
    Write-Log -Message (
        'Result word lookup for {0}: matched=False; summary={1}; renderedChars={2}; section=words.' -f
        $ResultState.Id, $SummaryText, $wordBody.TextLength
    )
    return $wordBody
}

function Show-ResultWordLookupEntry {
    param(
        [hashtable]$ResultState,
        $Entry,
        [string]$Query,
        [string]$Mode = 'lookup',
        [string]$ContextOverride = '',
        [switch]$SkipLog,
        [switch]$PreserveView
    )

    $entryData = Get-WordLookupData -Entries @($Entry) -MaximumEntries 1
    if ($entryData.Count -eq 0) {
        return Show-ResultWordLookupNotice `
            -ResultState $ResultState `
            -Query $Query `
            -BodyText ('未找到“{0}”的语境释义。可换个词语或缩短选区。' -f $Query) `
            -SummaryText '单词释义 · 未找到' `
            -EnableSpeech $true
    }

    $resolvedEntry = $entryData.Entries[0]
    $renderEntry = $resolvedEntry
    if (-not [string]::IsNullOrWhiteSpace($ContextOverride)) {
        $renderEntry = $resolvedEntry.PSObject.Copy()
        $renderEntry.ModelMeaningsZh = @($ContextOverride)
    }
    $wordBody = $ResultState.WordBody
    if ($null -eq $wordBody -or $wordBody.IsDisposed) { return $null }
    $preservedSelectionStart = [int]$wordBody.SelectionStart
    $preservedSelectionLength = [int]$wordBody.SelectionLength
    $preservedSelectedText = [string]$wordBody.SelectedText
    $preservedScroll = $null
    if ($PreserveView -and $wordBody.IsHandleCreated) {
        $preservedScroll = [DshCapture.NativeMethods]::GetRichTextScrollPosition(
            $wordBody.Handle
        )
    }
    $bodyText = ConvertTo-WordCardText -Entries @($renderEntry) -OmitSourceLabels
    $summaryText = '单词释义 · {0}' -f $resolvedEntry.Word
    $ResultState.WordRichText = $bodyText
    $ResultState.WordRenderEntries = @($renderEntry)
    $ResultState.CurrentSpeechText = if (
        [string]$ResultState.SourceLanguage -eq 'ja' -and
        -not [string]::IsNullOrWhiteSpace([string]$resolvedEntry.Phonetic)
    ) {
        [string]$resolvedEntry.Phonetic
    } else {
        [string]$resolvedEntry.Word
    }
    if ($null -ne $ResultState.SpeakButton) {
        $ResultState.SpeakButton.Enabled =
            -not [string]::IsNullOrWhiteSpace([string]$ResultState.CurrentSpeechText)
    }
    $scale = [Math]::Min(1.6, [Math]::Max(0.8, [int]$ResultState.FontScale / 100.0))
    $wordBody.Rtf = ConvertTo-WordCardRtf `
        -Entries @($renderEntry) `
        -Scale $scale `
        -SourceLanguage ([string]$ResultState.SourceLanguage)
    if ($PreserveView) {
        $restoredSelectionStart = if (
            -not [string]::IsNullOrEmpty($preservedSelectedText)
        ) {
            ([string]$wordBody.Text).IndexOf(
                $preservedSelectedText,
                [System.StringComparison]::Ordinal
            )
        } else {
            -1
        }
        if ($restoredSelectionStart -lt 0) {
            $restoredSelectionStart = [Math]::Min(
                $preservedSelectionStart,
                $wordBody.TextLength
            )
        }
        $wordBody.SelectionStart = $restoredSelectionStart
        $wordBody.SelectionLength = [Math]::Min(
            $preservedSelectionLength,
            $wordBody.TextLength - $wordBody.SelectionStart
        )
    } else {
        $wordBody.SelectionStart = 0
        $wordBody.SelectionLength = 0
        $wordBody.ScrollToCaret()
        Set-ResultPane -ResultState $ResultState -Kind 'words'
    }
    $wordBody.PerformLayout()
    $ResultState.WordPanel.PerformLayout()
    $wordBody.Update()
    Set-ResultWordTags -ResultState $ResultState -Entries @($resolvedEntry)
    Refresh-ResultWordTagPositions -ResultState $ResultState
    if ($PreserveView -and $null -ne $preservedScroll -and
        $wordBody.IsHandleCreated) {
        [DshCapture.NativeMethods]::SetRichTextScrollPosition(
            $wordBody.Handle,
            $preservedScroll.X,
            $preservedScroll.Y
        )
    }
    Queue-ResultWordTagPositionRefresh -ResultState $ResultState
    if (-not $SkipLog) {
        $logMode = [regex]::Replace([string]$Mode, '-(?:cache|async|fallback)$', '')
        Write-Log -Message (
            'Result word lookup for {0}: mode={1}; matched=True; summary={2}; renderedChars={3}; section=words.' -f
            $ResultState.Id, $logMode, $summaryText, $wordBody.TextLength
        )
    }
    return $wordBody
}

function Get-ResultCachedWordLookup {
    param([hashtable]$ResultState, [string]$LookupKey)

    if ($null -eq $ResultState -or $null -eq $ResultState.LookupCache -or
        [string]::IsNullOrWhiteSpace($LookupKey) -or
        -not $ResultState.LookupCache.ContainsKey($LookupKey)) {
        return $null
    }
    return $ResultState.LookupCache[$LookupKey]
}

function Get-ResultLookupFailureDetails {
    param([System.Exception]$Exception)

    $statusCode = 0
    $responseBody = ''
    $webException = $null
    $current = $Exception
    for ($depth = 0; $depth -lt 8 -and $null -ne $current; $depth++) {
        if ($current -is [System.Net.WebException]) {
            $webException = $current
            break
        }
        $current = $current.InnerException
    }
    if ($null -ne $webException -and $null -ne $webException.Response) {
        try {
            $statusCode = [int]$webException.Response.StatusCode
            $responseStream = $webException.Response.GetResponseStream()
            if ($null -ne $responseStream) {
                $reader = [System.IO.StreamReader]::new(
                    $responseStream,
                    $script:Utf8NoBom,
                    $true
                )
                try {
                    $responseBody = $reader.ReadToEnd()
                } finally {
                    $reader.Dispose()
                }
            }
        } catch {
            $responseBody = ''
        }
    }

    $message = ''
    if (-not [string]::IsNullOrWhiteSpace($responseBody)) {
        try {
            $payload = ConvertFrom-Json -InputObject $responseBody
            $message = ConvertTo-SafeSingleLineText -Value (
                Get-ObjectPropertyAny $payload @(
                    'error', 'message', 'detail', 'error.message'
                )
            ) -MaximumLength 1000
        } catch {}
    }
    if ([string]::IsNullOrWhiteSpace($message) -and $null -ne $webException) {
        $message = ConvertTo-SafeSingleLineText -Value $webException.Message -MaximumLength 1000
    }
    if ([string]::IsNullOrWhiteSpace($message) -and $null -ne $Exception) {
        $message = ConvertTo-SafeSingleLineText -Value $Exception.Message -MaximumLength 1000
    }
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = '单词查询请求失败。'
    }
    return [pscustomobject]@{
        Message    = $message
        StatusCode = $statusCode
        Body       = $responseBody
    }
}

function Cancel-ResultWordLookups {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState) { return }
    $generation = if ($ResultState.ContainsKey('LookupGeneration')) {
        [int]$ResultState.LookupGeneration
    } else {
        0
    }
    $ResultState.LookupGeneration = $generation + 1
    $ResultState.ActiveLookupKey = ''
    if ($ResultState.ContainsKey('LookupPending') -and
        $null -ne $ResultState.LookupPending) {
        foreach ($pendingLookup in @($ResultState.LookupPending.Values)) {
            if ($null -eq $pendingLookup) { continue }
            if ($null -ne $pendingLookup.Client) {
                try { $pendingLookup.Client.CancelAsync() } catch {}
                try { $pendingLookup.Client.Dispose() } catch {}
            }
        }
        $ResultState.LookupPending.Clear()
    }
    if ($ResultState.ContainsKey('ProgressiveLookups') -and
        $null -ne $ResultState.ProgressiveLookups) {
        $ResultState.ProgressiveLookups.Clear()
    }
    if ($ResultState.ContainsKey('LookupRequestTimer') -and
        $null -ne $ResultState.LookupRequestTimer) {
        $ResultState.LookupRequestTimer.Stop()
    }
}

function Get-ResultLookupEllipsisText {
    param(
        [hashtable]$ResultState,
        [string]$Prefix = '正在查询语境释义'
    )

    $frame = [Math]::Max(1, [int]$ResultState.LookupEllipsisFrame)
    return $Prefix + ('.' * $frame)
}

function Show-ResultWordLookupLoading {
    param(
        [hashtable]$ResultState,
        [string]$Query,
        [string]$Prefix = '正在查询语境释义',
        [switch]$SkipLog,
        [switch]$PreserveView
    )

    $loadingText = Get-ResultLookupEllipsisText -ResultState $ResultState -Prefix $Prefix
    $text = '{0}{1}{2}' -f $Query, [Environment]::NewLine, $loadingText
    $wordBody = $ResultState.WordBody
    if ($null -eq $wordBody -or $wordBody.IsDisposed) { return }
    $ResultState.WordRichText = $text
    $ResultState.WordRenderEntries = @()
    $ResultState.CurrentSpeechText = ''
    if ($null -ne $ResultState.SpeakButton) {
        $ResultState.SpeakButton.Enabled = $false
    }
    $wordBody.Text = $text
    Set-ResultWordTags -ResultState $ResultState -Entries @()
    if (-not $PreserveView) {
        Set-ResultPane -ResultState $ResultState -Kind 'words'
    }
    if (-not $SkipLog) {
        Write-Log -Message (
            'Result word lookup pending for {0}: rendering={1}.' -f
            $Query, $loadingText
        )
    }
}

function Get-ResultLookupPendingKey {
    param([string]$LookupKey, [ValidateSet('dictionary', 'model')][string]$Kind)

    return ('{0}|{1}' -f $LookupKey, $Kind)
}

function Remove-ResultLookupPendingRequest {
    param(
        [hashtable]$ResultState,
        [string]$LookupKey,
        [ValidateSet('dictionary', 'model')][string]$Kind
    )

    if ($null -eq $ResultState -or $null -eq $ResultState.LookupPending) {
        return $false
    }
    $pendingKey = Get-ResultLookupPendingKey -LookupKey $LookupKey -Kind $Kind
    if (-not $ResultState.LookupPending.ContainsKey($pendingKey)) {
        return $false
    }
    $pending = $ResultState.LookupPending[$pendingKey]
    $ResultState.LookupPending.Remove($pendingKey)
    if ($null -ne $pending -and $null -ne $pending.Client) {
        try { $pending.Client.CancelAsync() } catch {}
        try { $pending.Client.Dispose() } catch {}
    }
    return $true
}

function Start-ResultDictionaryRefresh {
    param(
        [hashtable]$ResultState,
        [string]$LookupKey,
        [string]$Query
    )

    if ($null -eq $ResultState -or [string]::IsNullOrWhiteSpace($LookupKey) -or
        [string]::IsNullOrWhiteSpace([string]$ResultState.LookupUrl) -or
        $ResultState.DictionaryLookupCache.ContainsKey($LookupKey)) {
        return $false
    }
    $pendingKey = Get-ResultLookupPendingKey -LookupKey $LookupKey -Kind 'dictionary'
    if ($ResultState.LookupPending.ContainsKey($pendingKey)) {
        return $false
    }
    $lookupUri = $script:LookupUri
    if ($null -eq $lookupUri) { return $false }
    $payload = [ordered]@{
        text           = $Query
        sourceLanguage = [string]$ResultState.SourceLanguage
        dictionaryOnly = $true
    } | ConvertTo-Json -Compress -Depth 4
    $client = New-ResultLookupClient
    try {
        $task = $client.UploadStringTaskAsync($lookupUri, 'POST', $payload)
    } catch {
        $client.Dispose()
        Write-Log -Level WARN -Message (
            'Unable to start dictionary refresh for {0}.' -f $Query
        ) -Exception $_.Exception
        return $false
    }
    $progressive = Get-ResultProgressiveLookupState `
        -ResultState $ResultState -LookupKey $LookupKey -Query $Query
    $progressive.DictionaryResolved = $false
    $progressive.DictionaryFailure = ''
    $progressive.WordViewShown = $true
    $ResultState.LookupPending[$pendingKey] = [pscustomobject]@{
        Key        = $pendingKey
        LookupKey  = $LookupKey
        Query      = $Query
        Mode       = 'dictionary-refresh'
        Kind       = 'dictionary'
        Client     = $client
        Task       = $task
        StartedAt  = [DateTime]::UtcNow
        Generation = [int]$ResultState.LookupGeneration
    }
    $ResultState.LookupRequestTimer.Start()
    Write-Log -Message (
        'Started dictionary refresh for cached model-only lookup {0}.' -f $Query
    )
    return $true
}

function Test-ResultDictionaryData {
    param($Entry)

    if ($null -eq $Entry) { return $false }
    foreach ($propertyName in @(
        'DictionarySource', 'DictionaryHeadword', 'DictionaryAttribution'
    )) {
        if (-not [string]::IsNullOrWhiteSpace(
            [string](Get-ObjectProperty $Entry $propertyName)
        )) {
            return $true
        }
    }
    return $false
}

function Merge-ResultWordEntries {
    param($ModelEntry, $DictionaryEntry)

    if ($null -eq $ModelEntry) { return $DictionaryEntry }
    if ($null -eq $DictionaryEntry) { return $ModelEntry }

    $dictionaryMeanings = @(
        Get-ResultArrayProperty $DictionaryEntry 'MeaningsZh'
    )
    $modelMeanings = @(
        Get-ResultArrayProperty $ModelEntry 'ModelMeaningsZh'
    )
    $dictionaryPhonetic = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $DictionaryEntry 'Phonetic'
    ) -MaximumLength 300
    $modelPhonetic = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $ModelEntry 'Phonetic'
    ) -MaximumLength 300
    $dictionaryPartOfSpeech = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $DictionaryEntry 'PartOfSpeech'
    ) -MaximumLength 200
    $modelPartOfSpeech = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $ModelEntry 'PartOfSpeech'
    ) -MaximumLength 200
    $dictionaryDefinition = Limit-DisplayText -Value (
        Get-ObjectProperty $DictionaryEntry 'DefinitionEn'
    ) -MaximumLength 2000
    $modelDefinition = Limit-DisplayText -Value (
        Get-ObjectProperty $ModelEntry 'DefinitionEn'
    ) -MaximumLength 2000
    $dictionarySource = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $DictionaryEntry 'DictionarySource'
    ) -MaximumLength 2000
    $dictionaryAttribution = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $DictionaryEntry 'DictionaryAttribution'
    ) -MaximumLength 2000
    $dictionaryHeadword = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $DictionaryEntry 'DictionaryHeadword'
    ) -MaximumLength 300
    $dictionaryReading = ConvertTo-SafeSingleLineText -Value (
        Get-ObjectProperty $DictionaryEntry 'DictionaryReading'
    ) -MaximumLength 300

    return [pscustomobject]@{
        Word                 = [string]$ModelEntry.Word
        Phonetic             = if ([string]::IsNullOrWhiteSpace($dictionaryPhonetic)) {
            $modelPhonetic
        } else {
            $dictionaryPhonetic
        }
        PartOfSpeech         = if ([string]::IsNullOrWhiteSpace($dictionaryPartOfSpeech)) {
            $modelPartOfSpeech
        } else {
            $dictionaryPartOfSpeech
        }
        MeaningsZh           = @($dictionaryMeanings)
        ModelMeaningsZh      = @($modelMeanings)
        DefinitionEn         = if ([string]::IsNullOrWhiteSpace($dictionaryDefinition)) {
            $modelDefinition
        } else {
            $dictionaryDefinition
        }
        DictionarySource     = $dictionarySource
        DictionaryAttribution = $dictionaryAttribution
        DictionaryHeadword   = $dictionaryHeadword
        DictionaryReading    = $dictionaryReading
        LookupKey            = [string]$ModelEntry.LookupKey
    }
}

function Get-ResultProgressiveLookupState {
    param(
        [hashtable]$ResultState,
        [string]$LookupKey,
        [string]$Query
    )

    if (-not $ResultState.ProgressiveLookups.ContainsKey($LookupKey)) {
        $dictionaryResolved = $ResultState.DictionaryLookupCache.ContainsKey($LookupKey)
        $dictionaryEntry = if ($dictionaryResolved) {
            $ResultState.DictionaryLookupCache[$LookupKey]
        } else {
            $null
        }
        $ResultState.ProgressiveLookups[$LookupKey] = [pscustomobject]@{
            LookupKey           = $LookupKey
            Query               = $Query
            DictionaryResolved  = $dictionaryResolved
            DictionaryEntry     = $dictionaryEntry
            DictionaryFailure   = ''
            ModelFailure        = ''
            WordViewShown       = $false
            DictionaryRendered  = $false
        }
    }
    return $ResultState.ProgressiveLookups[$LookupKey]
}

function Update-ResultProgressiveLoadingText {
    param(
        [hashtable]$ResultState,
        [string]$Prefix = '正在查询语境释义'
    )

    $wordBody = $ResultState.WordBody
    if ($null -eq $wordBody -or $wordBody.IsDisposed) { return $false }
    $loadingText = Get-ResultLookupEllipsisText -ResultState $ResultState -Prefix $Prefix
    $match = [regex]::Match(
        [string]$wordBody.Text,
        ([regex]::Escape($Prefix) + '\.*')
    )
    if (-not $match.Success) { return $false }
    $selectionStart = [int]$wordBody.SelectionStart
    $selectionLength = [int]$wordBody.SelectionLength
    $selectedText = [string]$wordBody.SelectedText
    $scroll = if ($wordBody.IsHandleCreated) {
        [DshCapture.NativeMethods]::GetRichTextScrollPosition($wordBody.Handle)
    } else {
        $null
    }
    $wordBody.Select($match.Index, $match.Length)
    $wordBody.SelectedText = $loadingText
    $restoredStart = if (-not [string]::IsNullOrEmpty($selectedText)) {
        ([string]$wordBody.Text).IndexOf(
            $selectedText,
            [System.StringComparison]::Ordinal
        )
    } else {
        -1
    }
    if ($restoredStart -lt 0) {
        $restoredStart = [Math]::Min($selectionStart, $wordBody.TextLength)
    }
    $wordBody.SelectionStart = $restoredStart
    $wordBody.SelectionLength = [Math]::Min(
        $selectionLength,
        $wordBody.TextLength - $wordBody.SelectionStart
    )
    if ($null -ne $scroll -and $wordBody.IsHandleCreated) {
        [DshCapture.NativeMethods]::SetRichTextScrollPosition(
            $wordBody.Handle,
            $scroll.X,
            $scroll.Y
        )
    }
    return $true
}

function Update-ResultProgressiveWordLookup {
    param(
        [hashtable]$ResultState,
        [string]$LookupKey,
        [switch]$AnimateOnly
    )

    if ($null -eq $ResultState -or [string]$ResultState.ActiveLookupKey -ne $LookupKey -or
        -not $ResultState.ProgressiveLookups.ContainsKey($LookupKey)) {
        return
    }
    if ($ResultState.LookupCache.ContainsKey($LookupKey)) { return }
    $progressive = $ResultState.ProgressiveLookups[$LookupKey]
    $modelPendingKey = Get-ResultLookupPendingKey -LookupKey $LookupKey -Kind 'model'
    $dictionaryPendingKey = Get-ResultLookupPendingKey -LookupKey $LookupKey -Kind 'dictionary'
    $modelPending = $ResultState.LookupPending.ContainsKey($modelPendingKey)
    $dictionaryPending = $ResultState.LookupPending.ContainsKey($dictionaryPendingKey)

    if ($null -ne $progressive.DictionaryEntry) {
        if ($AnimateOnly -and $progressive.WordViewShown -and
            $progressive.DictionaryRendered -and $modelPending -and
            (Update-ResultProgressiveLoadingText -ResultState $ResultState)) {
            return
        }
        $contextText = if ($modelPending) {
            Get-ResultLookupEllipsisText -ResultState $ResultState
        } elseif (-not [string]::IsNullOrWhiteSpace([string]$progressive.ModelFailure)) {
            '语境释义加载失败：' + [string]$progressive.ModelFailure
        } else {
            '语境释义暂不可用。'
        }
        [void](Show-ResultWordLookupEntry `
            -ResultState $ResultState `
            -Entry $progressive.DictionaryEntry `
            -Query $progressive.Query `
            -Mode 'dictionary-progressive' `
            -ContextOverride $contextText `
            -SkipLog `
            -PreserveView:([bool]$progressive.WordViewShown -or
                [string]$ResultState.ActivePane -ne 'words'))
        $progressive.WordViewShown = $true
        $progressive.DictionaryRendered = $true
        return
    }

    if ($modelPending -or $dictionaryPending) {
        $prefix = if ($modelPending) {
            '正在查询语境释义'
        } else {
            '正在读取词典'
        }
        Show-ResultWordLookupLoading `
            -ResultState $ResultState `
            -Query $progressive.Query `
            -Prefix $prefix `
            -SkipLog `
            -PreserveView:$([bool]$progressive.WordViewShown)
        $progressive.WordViewShown = $true
        return
    }

    $failureText = if (-not [string]::IsNullOrWhiteSpace([string]$progressive.ModelFailure)) {
        '语境释义加载失败：' + [string]$progressive.ModelFailure
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$progressive.DictionaryFailure)) {
        '词典查询失败：' + [string]$progressive.DictionaryFailure
    } else {
        ('未找到“{0}”的词典释义或语境释义。' -f $progressive.Query)
    }
    [void](Show-ResultWordLookupNotice `
        -ResultState $ResultState `
        -Query $progressive.Query `
        -BodyText $failureText `
        -SummaryText '单词释义 · 查询失败' `
        -EnableSpeech $true `
        -PreserveView:([bool]$progressive.WordViewShown -or
            [string]$ResultState.ActivePane -ne 'words'))
    $progressive.WordViewShown = $true
}

function Update-ResultLookupAnimation {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or [string]::IsNullOrWhiteSpace(
        [string]$ResultState.ActiveLookupKey
    ) -or [string]$ResultState.ActivePane -ne 'words') {
        return
    }
    $lookupKey = [string]$ResultState.ActiveLookupKey
    $modelPendingKey = Get-ResultLookupPendingKey -LookupKey $lookupKey -Kind 'model'
    if (-not $ResultState.LookupPending.ContainsKey($modelPendingKey) -or
        $ResultState.LookupCache.ContainsKey($lookupKey)) {
        return
    }
    if (([DateTime]::UtcNow - [DateTime]$ResultState.LookupAnimationAt).TotalMilliseconds -lt 260) {
        return
    }
    $ResultState.LookupEllipsisFrame = ([int]$ResultState.LookupEllipsisFrame % 3) + 1
    $ResultState.LookupAnimationAt = [DateTime]::UtcNow
    Update-ResultProgressiveWordLookup `
        -ResultState $ResultState -LookupKey $lookupKey -AnimateOnly
}

function Complete-ResultLocalWordLookup {
    param(
        [hashtable]$ResultState,
        [string]$Query,
        [string]$Mode
    )

    $entry = Resolve-WordLookupEntry -Lookup $ResultState.WordLookup -Query $Query
    if ($null -ne $entry -and (Test-WordLookupEntryContent -Entry $entry)) {
        return Show-ResultWordLookupEntry `
            -ResultState $ResultState -Entry $entry -Query $Query -Mode $Mode
    }
    return Show-ResultWordLookupNotice `
        -ResultState $ResultState `
        -Query $Query `
        -BodyText ('未找到“{0}”的语境释义。可换个词语或缩短选区。' -f $Query) `
        -SummaryText '单词释义 · 未找到' `
        -EnableSpeech $true
}

function New-ResultLookupClient {
    $client = [DshCapture.LookupClient]::new()
    $client.Encoding = $script:Utf8NoBom
    $client.Proxy = $null
    $client.Headers['Content-Type'] = 'application/json; charset=utf-8'
    $client.Headers['Authorization'] = 'Bearer ' + $script:LookupSecret
    return $client
}

function Start-ResultWordLookup {
    param(
        [hashtable]$ResultState,
        [string]$Query,
        [ValidateSet('hover', 'selection')]
        [string]$Mode
    )

    $queryText = ConvertTo-SafeSingleLineText -Value $Query -MaximumLength 300
    if ([string]::IsNullOrWhiteSpace($queryText)) { return $null }
    Stop-ResultClipboardLookup -Owner $ResultState.Id
    $lookupKey = ConvertTo-WordLookupKey -Text $queryText
    if ([string]::IsNullOrWhiteSpace($lookupKey)) {
        $ResultState.ActiveLookupKey = ''
        return Complete-ResultLocalWordLookup `
            -ResultState $ResultState -Query $queryText -Mode $Mode
    }

    # A cached or local result is still the newest visible selection. Mark it
    # before returning so an older in-flight lookup cannot replace it later.
    $ResultState.ActiveLookupKey = $lookupKey
    if ($ResultState.LookupCache.ContainsKey($lookupKey)) {
        $cachedEntry = Get-ResultCachedWordLookup `
            -ResultState $ResultState -LookupKey $lookupKey
        if ($null -eq $cachedEntry) {
            return Show-ResultWordLookupNotice `
                -ResultState $ResultState `
                -Query $queryText `
                -BodyText ('未找到“{0}”的语境释义。可换个词语或缩短选区。' -f $queryText) `
                -SummaryText '单词释义 · 未找到' `
                -EnableSpeech $true
        }
        $shown = Show-ResultWordLookupEntry `
            -ResultState $ResultState -Entry $cachedEntry -Query $queryText -Mode ($Mode + '-cache')
        if (-not (Test-ResultDictionaryData -Entry $cachedEntry)) {
            [void](Start-ResultDictionaryRefresh `
                -ResultState $ResultState -LookupKey $lookupKey -Query $queryText)
        }
        return $shown
    }

    if ([string]::IsNullOrWhiteSpace([string]$ResultState.LookupUrl)) {
        return Complete-ResultLocalWordLookup `
            -ResultState $ResultState -Query $queryText -Mode $Mode
    }

    $dictionaryPendingKey = Get-ResultLookupPendingKey -LookupKey $lookupKey -Kind 'dictionary'
    $modelPendingKey = Get-ResultLookupPendingKey -LookupKey $lookupKey -Kind 'model'
    $progressive = Get-ResultProgressiveLookupState `
        -ResultState $ResultState -LookupKey $lookupKey -Query $queryText
    if ($ResultState.LookupPending.ContainsKey($dictionaryPendingKey) -or
        $ResultState.LookupPending.ContainsKey($modelPendingKey)) {
        Update-ResultProgressiveWordLookup `
            -ResultState $ResultState -LookupKey $lookupKey
        $ResultState.LookupRequestTimer.Start()
        return $null
    }

    $lookupUri = $script:LookupUri
    if ($null -eq $lookupUri) {
        return Complete-ResultLocalWordLookup `
            -ResultState $ResultState -Query $queryText -Mode $Mode
    }

    $basePayload = [ordered]@{
        text           = $queryText
        context        = Limit-DisplayText -Value $ResultState.OriginalBody.Text -MaximumLength 20000
        sourceLanguage = [string]$ResultState.SourceLanguage
        provider       = [string]$ResultState.SelectedAnalysisProvider
        model          = [string]$ResultState.SelectedAnalysisModel
    }
    $requestDefinitions = New-Object System.Collections.Generic.List[object]
    if (-not $ResultState.DictionaryLookupCache.ContainsKey($lookupKey)) {
        [void]$requestDefinitions.Add([pscustomobject]@{
            Kind = 'dictionary'
            PendingKey = $dictionaryPendingKey
        })
    }
    [void]$requestDefinitions.Add([pscustomobject]@{
        Kind = 'model'
        PendingKey = $modelPendingKey
    })
    $progressive.ModelFailure = ''
    $startedCount = 0
    foreach ($requestDefinition in $requestDefinitions) {
        if ($requestDefinition.Kind -eq 'dictionary') {
            $payloadObject = [ordered]@{
                text           = $queryText
                sourceLanguage = [string]$ResultState.SourceLanguage
                dictionaryOnly = $true
            }
        } else {
            $payloadObject = [ordered]@{}
            foreach ($entry in $basePayload.GetEnumerator()) {
                $payloadObject[$entry.Key] = $entry.Value
            }
        }
        $payload = $payloadObject | ConvertTo-Json -Compress -Depth 4
        $client = New-ResultLookupClient
        try {
            $task = $client.UploadStringTaskAsync($lookupUri, 'POST', $payload)
        } catch {
            $client.Dispose()
            $startupFailure = ConvertTo-SafeSingleLineText `
                -Value $_.Exception.Message -MaximumLength 1000
            if ($requestDefinition.Kind -eq 'dictionary') {
                $progressive.DictionaryResolved = $true
                $progressive.DictionaryFailure = $startupFailure
            } else {
                $progressive.ModelFailure = $startupFailure
            }
            Write-Log -Level WARN -Message (
                'Unable to start {0} word lookup for {1}.' -f
                $requestDefinition.Kind, $queryText
            ) -Exception $_.Exception
            continue
        }
        $ResultState.LookupPending[$requestDefinition.PendingKey] = [pscustomobject]@{
            Key        = $requestDefinition.PendingKey
            LookupKey  = $lookupKey
            Query      = $queryText
            Mode       = $Mode
            Kind       = [string]$requestDefinition.Kind
            Client     = $client
            Task       = $task
            StartedAt  = [DateTime]::UtcNow
            Generation = [int]$ResultState.LookupGeneration
        }
        $startedCount++
    }

    $ResultState.LookupEllipsisFrame = 1
    $ResultState.LookupAnimationAt = [DateTime]::UtcNow
    Update-ResultProgressiveWordLookup -ResultState $ResultState -LookupKey $lookupKey
    if ($ResultState.LookupPending.Count -gt 0) {
        $ResultState.LookupRequestTimer.Start()
    }
    Write-Log -Message (
        'Started progressive on-demand word lookup for {0}: mode={1}; requests={2}; provider={3}; model={4}.' -f
        $queryText, $Mode, $startedCount,
        $ResultState.SelectedAnalysisProvider, $ResultState.SelectedAnalysisModel
    )
    return $null
}

function Complete-ResultWordLookupRequests {
    param(
        [hashtable]$ResultState,
        [int]$TimeoutSeconds = 20
    )

    if ($null -eq $ResultState -or $null -eq $ResultState.LookupPending) { return }
    foreach ($pendingKey in @($ResultState.LookupPending.Keys)) {
        if (-not $ResultState.LookupPending.ContainsKey($pendingKey)) { continue }
        $pending = $ResultState.LookupPending[$pendingKey]
        if ($null -eq $pending) { continue }
        if ([int]$pending.Generation -ne [int]$ResultState.LookupGeneration) {
            $ResultState.LookupPending.Remove($pendingKey)
            if ($null -ne $pending.Client) {
                try { $pending.Client.Dispose() } catch {}
            }
            continue
        }

        $completed = $false
        $timedOut = ([DateTime]::UtcNow - [DateTime]$pending.StartedAt).TotalSeconds -ge $TimeoutSeconds
        try {
            $completed = [bool]$pending.Task.IsCompleted
        } catch {
            $completed = $timedOut
        }
        if (-not $completed -and -not $timedOut) { continue }

        $responseText = ''
        $failure = $null
        if ($completed -and -not $timedOut) {
            try {
                if ($pending.Task.IsFaulted -or $pending.Task.IsCanceled) {
                    $failure = $pending.Task.Exception.GetBaseException()
                } else {
                    $responseText = [string]$pending.Task.Result
                }
            } catch {
                $failure = $_.Exception
            }
        } elseif ($timedOut) {
            $failure = [TimeoutException]::new(
                ('Word lookup timed out after {0} seconds.' -f $TimeoutSeconds)
            )
        }

        $failureDetails = if ($null -ne $failure) {
            Get-ResultLookupFailureDetails -Exception $failure
        } else {
            $null
        }
        if ($null -ne $failureDetails -and
            -not [string]::IsNullOrWhiteSpace([string]$failureDetails.Body)) {
            $responseText = [string]$failureDetails.Body
        }

        $ResultState.LookupPending.Remove($pendingKey)
        try { $pending.Client.Dispose() } catch {}
        $lookupKey = [string]$pending.LookupKey
        $progressive = Get-ResultProgressiveLookupState `
            -ResultState $ResultState -LookupKey $lookupKey -Query $pending.Query

        $entry = $null
        $responseHadWords = $false
        $successfulResponse = $false
        $responseState = ''
        $failureMessage = if ($null -ne $failureDetails) {
            [string]$failureDetails.Message
        } else {
            ''
        }
        if (-not [string]::IsNullOrWhiteSpace($responseText)) {
            try {
                $response = ConvertFrom-Json -InputObject $responseText
                $responseState = ConvertTo-SafeSingleLineText -Value (
                    Get-ObjectProperty $response 'state'
                ) -MaximumLength 80
                if ((Get-ObjectProperty $response 'ok') -eq $false) {
                    $serverMessage = ConvertTo-SafeSingleLineText -Value (
                        Get-ObjectPropertyAny $response @('error', 'message', 'detail')
                    ) -MaximumLength 1000
                    if (-not [string]::IsNullOrWhiteSpace($serverMessage)) {
                        $failureMessage = $serverMessage
                    }
                } else {
                    $successfulResponse = $true
                    $words = @(Get-ResultArrayProperty $response 'words')
                    if ($words.Count -eq 0) {
                        $singleWord = Get-ObjectProperty $response 'word'
                        if ($null -ne $singleWord -and $singleWord -isnot [string] -and
                            $singleWord -isnot [ValueType]) {
                            $words = @($singleWord)
                        }
                    }
                    $responseHadWords = $words.Count -gt 0
                    if ($responseHadWords) {
                        $data = Get-WordLookupData -Entries $words -MaximumEntries 1
                        if ($data.Count -gt 0 -and
                            (Test-WordLookupEntryContent -Entry $data.Entries[0])) {
                            $entry = $data.Entries[0]
                        }
                    }
                }
            } catch {
                $failure = $_.Exception
                if ([string]::IsNullOrWhiteSpace($failureMessage)) {
                    $failureMessage = ConvertTo-SafeSingleLineText `
                        -Value $failure.Message -MaximumLength 1000
                }
            }
        } elseif ($null -eq $failure) {
            $failure = [System.IO.InvalidDataException]::new(
                'Word lookup returned an empty response.'
            )
            if ([string]::IsNullOrWhiteSpace($failureMessage)) {
                $failureMessage = '单词查询请求失败。'
            }
        }
        if (-not $successfulResponse -and $null -eq $failure) {
            $failure = [System.IO.InvalidDataException]::new($failureMessage)
        }

        if ([string]$pending.Kind -eq 'dictionary') {
            if ($successfulResponse) {
                $ResultState.DictionaryLookupCache[$lookupKey] = $entry
                $progressive.DictionaryResolved = $true
                $progressive.DictionaryEntry = $entry
                $progressive.DictionaryFailure = ''
                if ($null -ne $entry) {
                    $ResultState.WordLookup[$entry.LookupKey] = $entry
                }
            } else {
                $progressive.DictionaryResolved = $true
                $progressive.DictionaryFailure = $failureMessage
            }
            if ($null -ne $entry -and $ResultState.LookupCache.ContainsKey($lookupKey)) {
                $finalEntry = $ResultState.LookupCache[$lookupKey]
                $mergedEntry = $entry
                $contextOverride = ''
                if ($null -eq $finalEntry) {
                    $contextOverride = '模型未返回语境释义。'
                } elseif (-not (Test-ResultDictionaryData -Entry $finalEntry)) {
                    $mergedEntry = Merge-ResultWordEntries `
                        -ModelEntry $finalEntry -DictionaryEntry $entry
                } elseif (Test-ResultDictionaryData -Entry $finalEntry) {
                    $mergedEntry = $finalEntry
                }
                $ResultState.LookupCache[$lookupKey] = $mergedEntry
                $ResultState.WordLookup[$mergedEntry.LookupKey] = $mergedEntry
                if ([string]$ResultState.ActiveLookupKey -eq $lookupKey) {
                    [void](Show-ResultWordLookupEntry `
                        -ResultState $ResultState `
                        -Entry $mergedEntry `
                        -Query $pending.Query `
                        -Mode 'dictionary-merged' `
                        -ContextOverride $contextOverride `
                        -PreserveView:([bool]$progressive.WordViewShown -or
                            [string]$ResultState.ActivePane -ne 'words'))
                    $progressive.WordViewShown = $true
                }
                Write-Log -Message (
                    'Merged late dictionary data into completed model lookup for {0}.' -f
                    $pending.Query
                )
            } elseif ([string]$ResultState.ActiveLookupKey -eq $lookupKey) {
                Update-ResultProgressiveWordLookup `
                    -ResultState $ResultState -LookupKey $lookupKey
            }
            Write-Log -Message (
                'Dictionary-only lookup completed for {0}: success={1}; hit={2}; state={3}; error={4}.' -f
                $pending.Query, $successfulResponse, ($null -ne $entry),
                $responseState, $failureMessage
            )
            continue
        }

        if ($null -ne $entry) {
            $ResultState.LookupCache[$lookupKey] = $entry
            $ResultState.WordLookup[$entry.LookupKey] = $entry
            if (Test-ResultDictionaryData -Entry $entry) {
                $ResultState.DictionaryLookupCache[$lookupKey] = $entry
                $progressive.DictionaryEntry = $entry
                $progressive.DictionaryResolved = $true
                if (Remove-ResultLookupPendingRequest `
                    -ResultState $ResultState `
                    -LookupKey $lookupKey `
                    -Kind dictionary) {
                    Write-Log -Message (
                        'Canceled redundant dictionary-only lookup for {0}; model result already contains dictionary data.' -f
                        $pending.Query
                    )
                }
            }
            if ([string]$ResultState.ActiveLookupKey -eq $lookupKey) {
                [void](Show-ResultWordLookupEntry `
                    -ResultState $ResultState `
                    -Entry $entry `
                    -Query $pending.Query `
                    -Mode ($pending.Mode + '-async') `
                    -PreserveView:([bool]$progressive.WordViewShown -or
                        [string]$ResultState.ActivePane -ne 'words'))
                $progressive.WordViewShown = $true
            }
            Write-Log -Message (
                'On-demand word lookup succeeded for {0}: state={1}; words={2}; modelMeaning={3}.' -f
                $pending.Query, $responseState, $words.Count,
                (@(Get-ResultArrayProperty $entry 'ModelMeaningsZh').Count -gt 0)
            )
            continue
        }

        if ($successfulResponse) {
            # A valid resolved/miss response is safe to cache. Transport and
            # server errors intentionally remain retryable.
            if ($null -ne $progressive.DictionaryEntry) {
                $dictionaryEntry = $progressive.DictionaryEntry
                $ResultState.LookupCache[$lookupKey] = $dictionaryEntry
                if ([string]$ResultState.ActiveLookupKey -eq $lookupKey) {
                    [void](Show-ResultWordLookupEntry `
                        -ResultState $ResultState `
                        -Entry $dictionaryEntry `
                        -Query $pending.Query `
                        -Mode 'dictionary-final' `
                        -ContextOverride '模型未返回语境释义。' `
                        -PreserveView:([bool]$progressive.WordViewShown -or
                            [string]$ResultState.ActivePane -ne 'words'))
                    $progressive.WordViewShown = $true
                }
            } else {
                $ResultState.LookupCache[$lookupKey] = $null
                if ([string]$ResultState.ActiveLookupKey -eq $lookupKey) {
                    $missText = if ($responseHadWords) {
                        '词典和模型都没有返回可显示的释义。'
                    } else {
                        ('未找到“{0}”的词典释义或语境释义。' -f $pending.Query)
                    }
                    [void](Show-ResultWordLookupNotice `
                        -ResultState $ResultState `
                        -Query $pending.Query `
                        -BodyText $missText `
                        -SummaryText '单词释义 · 未找到' `
                        -EnableSpeech $true)
                }
            }
            Write-Log -Message (
                'On-demand model lookup resolved without a combined word for {0}: state={1}; dictionary={2}.' -f
                $pending.Query, $responseState, ($null -ne $progressive.DictionaryEntry)
            )
            continue
        }

        if ($null -ne $failure) {
            Write-Log -Level WARN -Message (
                'On-demand {0} lookup failed for {1}; status={2}; serverMessage={3}.' -f
                $pending.Kind, $pending.Query,
                $(if ($null -ne $failureDetails) { $failureDetails.StatusCode } else { 0 }),
                $failureMessage
            ) -Exception $failure
        }
        $failureLabel = if ($failure -is [TimeoutException]) {
            '按需查询超时，请稍后重试。'
        } elseif (-not [string]::IsNullOrWhiteSpace($failureMessage)) {
            $failureMessage
        } else {
            ('未找到“{0}”的语境释义。可换个词语或缩短选区。' -f $pending.Query)
        }
        $progressive.ModelFailure = $failureLabel
        if ([string]$ResultState.ActiveLookupKey -eq $lookupKey) {
            Update-ResultProgressiveWordLookup `
                -ResultState $ResultState -LookupKey $lookupKey
        }
    }
    Update-ResultLookupAnimation -ResultState $ResultState
    if ($ResultState.LookupPending.Count -eq 0 -and
        $null -ne $ResultState.LookupRequestTimer) {
        $ResultState.LookupRequestTimer.Stop()
    }
}

function Close-ResultSideCards {
    param($ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.SideForms) {
        return
    }
    foreach ($sideForm in @($ResultState.SideForms)) {
        if ($null -eq $sideForm) { continue }
        try {
            if (-not $sideForm.IsDisposed) {
                $sideForm.Hide()
                $sideForm.Dispose()
            }
        } catch {
            Write-Log -Level WARN -Message "Failed to close side card for $($ResultState.Id)." -Exception $_.Exception
        }
    }
    $ResultState.SideForms.Clear()
}

# Reuse the result form for minimized mode so its native handle and cleanup
# lifecycle stay stable.
function Enter-ResultMinimizedState {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.Form -or
        $ResultState.Form.IsDisposed -or $ResultState.Closing -or
        $ResultState.IsMinimized) {
        return
    }

    $form = $ResultState.Form
    $currentState = $form.WindowState
    $ResultState.MinimizedState = if (
        $currentState -eq [System.Windows.Forms.FormWindowState]::Minimized
    ) {
        $ResultState.LastNonMinimizedState
    } else {
        $currentState
    }
    $ResultState.MinimizedBounds = if (
        $ResultState.MinimizedState -eq [System.Windows.Forms.FormWindowState]::Maximized -or
        $currentState -eq [System.Windows.Forms.FormWindowState]::Minimized
    ) {
        $form.RestoreBounds
    } else {
        $form.Bounds
    }
    $ResultState.MinimizedMinimumSize = $form.MinimumSize
    $ResultState.MinimizedMaximumSize = $form.MaximumSize
    $ResultState.IsMinimized = $true

    if ($ResultState.SettingsPanel.Visible) {
        $ResultState.SettingsPanel.Visible = $false
    }
    Close-ResultSideCards -ResultState $ResultState

    $edgeMargin = 0
    $minimizeButtonBounds = [System.Drawing.Rectangle]::Empty
    if ($null -ne $ResultState.MinimizeButton -and
        -not $ResultState.MinimizeButton.IsDisposed -and
        $ResultState.MinimizeButton.Visible) {
        $minimizeButtonBounds = $ResultState.MinimizeButton.RectangleToScreen(
            $ResultState.MinimizeButton.ClientRectangle
        )
    }
    $buttonCenter = if ($minimizeButtonBounds.Width -gt 0 -and
        $minimizeButtonBounds.Height -gt 0) {
        [System.Drawing.Point]::new(
            [int][Math]::Round(
                ($minimizeButtonBounds.Left + $minimizeButtonBounds.Right) / 2.0
            ),
            [int][Math]::Round(
                ($minimizeButtonBounds.Top + $minimizeButtonBounds.Bottom) / 2.0
            )
        )
    } else {
        $null
    }
    $ResultState.MinimizeButtonOffset = if ($null -ne $buttonCenter -and
        $ResultState.MinimizedState -eq [System.Windows.Forms.FormWindowState]::Normal -and
        $ResultState.MinimizedBounds.Width -gt 0 -and
        $ResultState.MinimizedBounds.Height -gt 0) {
        [System.Drawing.Point]::new(
            $buttonCenter.X - $ResultState.MinimizedBounds.Left,
            $buttonCenter.Y - $ResultState.MinimizedBounds.Top
        )
    } else {
        [System.Drawing.Point]::Empty
    }

    $screen = $null
    if ($null -ne $buttonCenter) {
        try {
            $screen = [System.Windows.Forms.Screen]::FromPoint($buttonCenter)
        } catch {
            Write-Log -Level DEBUG -Message (
                'Screen.FromPoint failed for the minimize-button center; using the result window fallback.'
            ) -Exception $_.Exception
        }
    }
    if ($null -eq $screen) {
        $screen = if ($ResultState.MinimizedBounds.Width -gt 0 -and
            $ResultState.MinimizedBounds.Height -gt 0) {
            [System.Windows.Forms.Screen]::FromRectangle($ResultState.MinimizedBounds)
        } elseif ($form.IsHandleCreated) {
            [System.Windows.Forms.Screen]::FromControl($form)
        } else {
            [System.Windows.Forms.Screen]::PrimaryScreen
        }
    }
    $workingArea = $screen.WorkingArea

    $windowDpi = 0
    if ($null -ne $buttonCenter) {
        try {
            $windowDpi = [uint32][DshCapture.NativeMethods]::GetDpiForPoint(
                $buttonCenter.X,
                $buttonCenter.Y
            )
        } catch {
            Write-Log -Level DEBUG -Message (
                'Per-monitor DPI lookup failed for the minimize-button center; using the window DPI fallback.'
            ) -Exception $_.Exception
        }
    }
    if ($windowDpi -eq 0) {
        $windowDpi = if ($form.IsHandleCreated) {
            [DshCapture.NativeMethods]::GetDpiForWindow($form.Handle)
        } else {
            [uint32]$form.DeviceDpi
        }
    }
    $dpiScale = [Math]::Max(1.0, [double]$windowDpi / 96.0)
    $miniWidth = [Math]::Max(64, [int][Math]::Round(64 * $dpiScale))
    $miniHeight = $miniWidth
    $preferredX = if ($minimizeButtonBounds.Width -gt 0) {
        $minimizeButtonBounds.Left +
            [int][Math]::Round(($minimizeButtonBounds.Width - $miniWidth) / 2.0)
    } elseif ($ResultState.MinimizedBounds.Width -gt 0) {
        $ResultState.MinimizedBounds.Left
    } else {
        $workingArea.Left + $edgeMargin
    }
    $preferredY = if ($minimizeButtonBounds.Height -gt 0) {
        $minimizeButtonBounds.Top +
            [int][Math]::Round(($minimizeButtonBounds.Height - $miniHeight) / 2.0)
    } elseif ($ResultState.MinimizedBounds.Height -gt 0) {
        $ResultState.MinimizedBounds.Top
    } else {
        $workingArea.Top + $edgeMargin
    }
    if ($null -ne $buttonCenter) {
        # The minimize button is the source and destination of this transition.
        # Keep the icon centered on that exact screen point even when it slightly
        # overhangs a screen edge. Clamping it back inside the work area would
        # move the icon away from the button in the upper corners.
        $miniX = $buttonCenter.X - [int][Math]::Floor($miniWidth / 2.0)
        $miniY = $buttonCenter.Y - [int][Math]::Floor($miniHeight / 2.0)
    } else {
        $miniX = [Math]::Min(
            [Math]::Max($preferredX, $workingArea.Left + $edgeMargin),
            $workingArea.Right - $miniWidth - $edgeMargin
        )
        $miniY = [Math]::Min(
            [Math]::Max($preferredY, $workingArea.Top + $edgeMargin),
            $workingArea.Bottom - $miniHeight - $edgeMargin
        )
    }
    $miniSize = [System.Drawing.Size]::new($miniWidth, $miniHeight)

    $form.SuspendLayout()
    try {
        if ($currentState -ne [System.Windows.Forms.FormWindowState]::Normal) {
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
        }
        $form.MinimumSize = [System.Drawing.Size]::Empty
        $form.MaximumSize = [System.Drawing.Size]::Empty
        $form.ResizeEnabled = $false
        $form.CornerRadius = $miniWidth / 2.0
        $form.Padding = [System.Windows.Forms.Padding]::new(0)
        $ResultState.Header.Visible = $false
        $ResultState.Footer.Visible = $false
        $ResultState.ContentHost.Visible = $false
        $form.Bounds = [System.Drawing.Rectangle]::new(
            $miniX,
            $miniY,
            $miniWidth,
            $miniHeight
        )
        $form.MinimumSize = $miniSize
        $form.MaximumSize = $miniSize
        $ResultState.MinimizedPanel.CornerRadius = $miniWidth / 2
        $ResultState.MinimizedIcon.CornerRadius = $miniWidth / 2
        $ResultState.MinimizedIcon.Invalidate()
        $ResultState.MinimizedPanel.Visible = $true
        $ResultState.MinimizedPanel.BringToFront()
        $form.AccessibleName = '截图翻译已最小化悬浮窗'
        $form.PerformLayout()
    } finally {
        $form.ResumeLayout($true)
    }
    # Hide first so focus returns to the previous app, then reveal the strip
    # without activating it or consuming subsequent keyboard input.
    $form.Hide()
    [void][DshCapture.NativeMethods]::ShowWindow($form.Handle, 4)
    Set-ResultWindowTopMost -Form $form
    Write-Log -Message (
        'Result minimized to floating window for {0}; bounds={1}; buttonCenter={2}; buttonOffset={3}.' -f
        $ResultState.Id, $form.Bounds, $buttonCenter, $ResultState.MinimizeButtonOffset
    )
}

function Restore-ResultMinimizedWindow {
    param([hashtable]$ResultState)

    if ($null -eq $ResultState -or $null -eq $ResultState.Form -or
        $ResultState.Form.IsDisposed -or -not $ResultState.IsMinimized) {
        return
    }

    $form = $ResultState.Form
    $buttonOffset = if ($ResultState.ContainsKey('MinimizeButtonOffset')) {
        $ResultState.MinimizeButtonOffset
    } else {
        [System.Drawing.Point]::Empty
    }
    $restoreToButtonAnchor = (
        $ResultState.MinimizedState -eq [System.Windows.Forms.FormWindowState]::Normal -and
        -not $buttonOffset.IsEmpty -and
        $ResultState.MinimizedBounds.Width -gt 0 -and
        $ResultState.MinimizedBounds.Height -gt 0
    )
    $restoredBounds = $ResultState.MinimizedBounds
    if ($restoreToButtonAnchor) {
        $iconCenterX = [int][Math]::Round(
            ($form.Left + $form.Right) / 2.0
        )
        $iconCenterY = [int][Math]::Round(
            ($form.Top + $form.Bottom) / 2.0
        )
        $restoredBounds = [System.Drawing.Rectangle]::new(
            $iconCenterX - $buttonOffset.X,
            $iconCenterY - $buttonOffset.Y,
            $ResultState.MinimizedBounds.Width,
            $ResultState.MinimizedBounds.Height
        )
    }
    $form.SuspendLayout()
    try {
        $ResultState.IsMinimized = $false
        $ResultState.MinimizedPanel.Visible = $false
        $ResultState.MinimizedIcon.CornerRadius = 32
        $form.MinimumSize = [System.Drawing.Size]::Empty
        $form.MaximumSize = [System.Drawing.Size]::Empty
        $form.ResizeEnabled = $true
        $form.CornerRadius = 10.0
        $form.Padding = [System.Windows.Forms.Padding]::new(7)
        $ResultState.Header.Visible = $true
        $ResultState.Footer.Visible = $true
        $ResultState.ContentHost.Visible = $true
        if ($restoredBounds.Width -gt 0 -and $restoredBounds.Height -gt 0) {
            $form.Bounds = $restoredBounds
        }
        $form.MinimumSize = $ResultState.MinimizedMinimumSize
        $form.MaximumSize = $ResultState.MinimizedMaximumSize
        if ($ResultState.MinimizedState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Maximized
        } else {
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
            if (-not $restoreToButtonAnchor) {
                Set-FormInsideBounds `
                    -Form $form `
                    -VirtualBounds $ResultState.VirtualBounds
            }
        }
        $chromeFactor = [Math]::Min(
            1.6,
            [Math]::Max(0.8, [int]$ResultState.FontScale / 100.0)
        )
        Resize-ResultChromeForScale `
            -ResultState $ResultState `
            -Factor $chromeFactor `
            -PreserveLocation:$restoreToButtonAnchor
        $form.AccessibleName = 'DSH 截图翻译主卡'
        $form.PerformLayout()
    } finally {
        $form.ResumeLayout($true)
    }
    if (-not $form.Visible) {
        $form.Show()
    }
    Set-ResultWindowTopMost -Form $form
    $form.Activate()
    [void][DshCapture.NativeMethods]::SetForegroundWindow($form.Handle)
    Write-Log -Message (
        'Result restored from floating window for {0}; state={1}; bounds={2}; buttonAnchored={3}.' -f
        $ResultState.Id, $form.WindowState, $form.Bounds, $restoreToButtonAnchor
    )
}

function Show-ResultSideCard {
    param(
        [string]$Id,
        [ValidateSet('words', 'grammar')]
        [string]$Kind,
        [string]$Title,
        [string]$BodyText,
        [int]$ItemCount,
        [System.Drawing.Rectangle]$Bounds,
        [System.Drawing.Rectangle]$VirtualBounds,
        [hashtable]$ResultState
    )

    $palette = Get-CardPalette
    $form = [DshCapture.ResultBubbleForm]::new()
    $form.Text = 'DSH {0} - {1}' -f $Title, $Id
    $form.AccessibleName = $Title
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.Bounds = $Bounds
    $form.TopMost = $true
    $form.CardBorderColor = $palette.Border
    $form.ShowInTaskbar = $false
    $form.KeyPreview = $true
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.BackColor = $palette.Surface
    $form.MinimumSize = [System.Drawing.Size]::new(170, 44)
    $form.MaximumSize = [System.Drawing.Size]::new([Math]::Max(170, $VirtualBounds.Width - 8), [Math]::Max(120, $VirtualBounds.Height - 8))

    $headerHeight = 44
    $header = [System.Windows.Forms.Panel]::new()
    $header.Dock = [System.Windows.Forms.DockStyle]::Top
    $header.Height = $headerHeight
    $header.BackColor = $palette.Header
    $form.Controls.Add($header)

    $accent = [System.Windows.Forms.Panel]::new()
    $accent.Bounds = [System.Drawing.Rectangle]::new(11, 10, 3, 24)
    $accent.BackColor = $palette.Primary
    $accent.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left
    $header.Controls.Add($accent)

    $summaryText = if ($Kind -eq 'words') { '{0} · {1} 个词' -f $Title, [Math]::Max(0, $ItemCount) } else { '{0} · {1} 组' -f $Title, [Math]::Max(0, $ItemCount) }
    $titleLabel = [System.Windows.Forms.Label]::new()
    $titleLabel.Text = $summaryText
    $titleLabel.AccessibleName = $Title
    $titleLabel.ForeColor = $palette.Text
    $titleLabel.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9.5, [System.Drawing.FontStyle]::Regular)
    $titleLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $titleLabel.AutoSize = $false
    $titleLabel.Bounds = [System.Drawing.Rectangle]::new(23, 0, [Math]::Max(44, $Bounds.Width - 104), $headerHeight)
    $titleLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($titleLabel)

    $toggleButton = New-CardIconButton -Text '−' -AccessibleName ('折叠或展开{0}' -f $Title) -SurfaceColor $palette.Header
    $toggleButton.Bounds = [System.Drawing.Rectangle]::new($Bounds.Width - 78, 6, 32, 32)
    $toggleButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($toggleButton)

    $closeButton = New-CardIconButton -Text '×' -AccessibleName ('关闭{0}' -f $Title) -SurfaceColor $palette.Header
    $closeButton.Bounds = [System.Drawing.Rectangle]::new($Bounds.Width - 42, 6, 32, 32)
    $closeButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($closeButton)

    $divider = [System.Windows.Forms.Panel]::new()
    $divider.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $divider.Height = 1
    $divider.BackColor = $palette.Border
    $header.Controls.Add($divider)
    $divider.BringToFront()

    $bodyHost = [System.Windows.Forms.Panel]::new()
    $bodyHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $bodyHost.Padding = [System.Windows.Forms.Padding]::new(12, 9, 12, 9)
    $bodyHost.BackColor = $palette.Surface
    $form.Controls.Add($bodyHost)

    $body = [System.Windows.Forms.RichTextBox]::new()
    $body.Name = if ($Kind -eq 'words') { 'WordCardBody' } else { 'GrammarCardBody' }
    $body.AccessibleName = if ($Kind -eq 'words') { '单词释义内容' } else { '意思拆解内容' }
    $body.Dock = [System.Windows.Forms.DockStyle]::Fill
    $body.ReadOnly = $true
    $body.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $body.BackColor = $palette.Surface
    $body.ForeColor = $palette.Text
    $body.Font = [System.Drawing.Font]::new('Segoe UI', 9.5)
    $body.WordWrap = $true
    $body.DetectUrls = $false
    $body.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Vertical
    $body.HideSelection = $false
    $body.Rtf = ConvertTo-SideCardRtf -Kind $Kind -BodyText $BodyText -Palette $palette
    $body.SelectionStart = 0
    $body.SelectionLength = 0
    $body.ScrollToCaret()
    $bodyHost.Controls.Add($body)

    $cardState = @{
        Expanded       = $true
        ExpandedHeight = $Bounds.Height
        HeaderHeight   = $headerHeight
        BodyHost       = $bodyHost
        Body           = $body
        Toggle         = $toggleButton
        Title          = $titleLabel
        SummaryText    = $summaryText
    }
    $form.Tag = $cardState

    $toggleButton.Add_Click({
        $cardState.Expanded = -not $cardState.Expanded
        $cardState.BodyHost.Visible = $cardState.Expanded
        $cardState.Toggle.Text = if ($cardState.Expanded) { '−' } else { '+' }
        $cardState.Title.Text = if ($cardState.Expanded) { $cardState.SummaryText } else { '{0} · 已折叠' -f $cardState.SummaryText }
        $form.Height = if ($cardState.Expanded) { $cardState.ExpandedHeight } else { $cardState.HeaderHeight }
        Set-FormInsideBounds -Form $form -VirtualBounds $VirtualBounds
    }.GetNewClosure())

    $closeButton.Add_Click({ $form.Close() }.GetNewClosure())
    $form.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            $eventArgs.SuppressKeyPress = $true
            $form.Close()
        }
    }.GetNewClosure())

    Add-CardDragBehavior -Form $form -DragControls @($header, $titleLabel, $accent) -VirtualBounds $VirtualBounds -ResultState $ResultState
    if ($null -ne $ResultState.SideForms) { [void]$ResultState.SideForms.Add($form) }
    $form.Show()
    Set-ResultWindowTopMost -Form $form
    Write-Log -Message ('Result {0} card opened for {1}; hwnd=0x{2:X}; visible={3}; layout={4}; items={5}.' -f
        $Kind, $Id, $form.Handle.ToInt64(), $form.Visible, $ResultState.Layout.Mode, $ItemCount)
    return $form
}

function ConvertTo-HotkeyBinding {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        throw 'Hotkey is empty.'
    }

    $parts = @($Text.Trim() -split '\+')
    if ($parts.Count -lt 2) {
        throw 'Hotkey must include at least one modifier and a key.'
    }

    $modifiers = 0
    for ($index = 0; $index -lt ($parts.Count - 1); $index++) {
        $part = $parts[$index].Trim()
        switch ($part.ToLowerInvariant()) {
            'ctrl' { $modifiers = $modifiers -bor 0x0002 }
            'control' { $modifiers = $modifiers -bor 0x0002 }
            'alt' { $modifiers = $modifiers -bor 0x0001 }
            'shift' { $modifiers = $modifiers -bor 0x0004 }
            'win' { $modifiers = $modifiers -bor 0x0008 }
            'windows' { $modifiers = $modifiers -bor 0x0008 }
            'meta' { $modifiers = $modifiers -bor 0x0008 }
            default { throw "Unknown hotkey modifier: $part" }
        }
    }

    if ($modifiers -eq 0) {
        throw 'A global hotkey requires Ctrl, Alt, Shift, or Win.'
    }

    $keyText = $parts[$parts.Count - 1].Trim()
    $virtualKey = 0
    $keyName = ''

    if ($keyText -match '^[A-Za-z]$') {
        $keyName = $keyText.ToUpperInvariant()
        $virtualKey = [int][char]$keyName
    } elseif ($keyText -match '^[0-9]$') {
        $keyName = $keyText
        $virtualKey = [int][char]$keyText
    } elseif ($keyText -match '^(?i)F([1-9]|1[0-9]|2[0-4])$') {
        $functionNumber = [int]$Matches[1]
        $keyName = 'F{0}' -f $functionNumber
        $virtualKey = 0x70 + ($functionNumber - 1)
    } else {
        $specialKeys = @{
            'ESC'         = @('Escape', 0x1B)
            'ESCAPE'      = @('Escape', 0x1B)
            'ENTER'       = @('Enter', 0x0D)
            'RETURN'      = @('Enter', 0x0D)
            'TAB'         = @('Tab', 0x09)
            'SPACE'       = @('Space', 0x20)
            'BACKSPACE'   = @('Backspace', 0x08)
            'DELETE'      = @('Delete', 0x2E)
            'DEL'         = @('Delete', 0x2E)
            'INSERT'      = @('Insert', 0x2D)
            'HOME'        = @('Home', 0x24)
            'END'         = @('End', 0x23)
            'PAGEUP'      = @('PageUp', 0x21)
            'PGUP'        = @('PageUp', 0x21)
            'PAGEDOWN'    = @('PageDown', 0x22)
            'PGDN'        = @('PageDown', 0x22)
            'UP'          = @('Up', 0x26)
            'DOWN'        = @('Down', 0x28)
            'LEFT'        = @('Left', 0x25)
            'RIGHT'       = @('Right', 0x27)
            'PRINTSCREEN' = @('PrintScreen', 0x2C)
            'PAUSE'       = @('Pause', 0x13)
            'CAPSLOCK'    = @('CapsLock', 0x14)
            'NUMLOCK'     = @('NumLock', 0x90)
            'SCROLLLOCK'  = @('ScrollLock', 0x91)
            'MINUS'       = @('Minus', 0xBD)
            'EQUAL'       = @('Equal', 0xBB)
            'BRACKETLEFT' = @('BracketLeft', 0xDB)
            'BRACKETRIGHT'= @('BracketRight', 0xDD)
            'BACKSLASH'   = @('Backslash', 0xDC)
            'SEMICOLON'   = @('Semicolon', 0xBA)
            'QUOTE'       = @('Quote', 0xDE)
            'COMMA'       = @('Comma', 0xBC)
            'PERIOD'      = @('Period', 0xBE)
            'SLASH'       = @('Slash', 0xBF)
            'BACKQUOTE'   = @('Backquote', 0xC0)
            'NUMPAD0'     = @('Numpad0', 0x60)
            'NUMPAD1'     = @('Numpad1', 0x61)
            'NUMPAD2'     = @('Numpad2', 0x62)
            'NUMPAD3'     = @('Numpad3', 0x63)
            'NUMPAD4'     = @('Numpad4', 0x64)
            'NUMPAD5'     = @('Numpad5', 0x65)
            'NUMPAD6'     = @('Numpad6', 0x66)
            'NUMPAD7'     = @('Numpad7', 0x67)
            'NUMPAD8'     = @('Numpad8', 0x68)
            'NUMPAD9'     = @('Numpad9', 0x69)
            'MULTIPLY'    = @('Multiply', 0x6A)
            'ADD'         = @('Add', 0x6B)
            'SEPARATOR'   = @('Separator', 0x6C)
            'SUBTRACT'    = @('Subtract', 0x6D)
            'DECIMAL'     = @('Decimal', 0x6E)
            'DIVIDE'      = @('Divide', 0x6F)
        }

        $lookupKey = $keyText.ToUpperInvariant()
        if (-not $specialKeys.ContainsKey($lookupKey)) {
            throw "Unsupported hotkey key: $keyText"
        }
        $keyName = $specialKeys[$lookupKey][0]
        $virtualKey = [int]$specialKeys[$lookupKey][1]
    }

    $canonicalModifiers = New-Object System.Collections.Generic.List[string]
    if (($modifiers -band 0x0002) -ne 0) { [void]$canonicalModifiers.Add('Ctrl') }
    if (($modifiers -band 0x0001) -ne 0) { [void]$canonicalModifiers.Add('Alt') }
    if (($modifiers -band 0x0004) -ne 0) { [void]$canonicalModifiers.Add('Shift') }
    if (($modifiers -band 0x0008) -ne 0) { [void]$canonicalModifiers.Add('Win') }

    return [pscustomobject]@{
        Text              = '{0}+{1}' -f ($canonicalModifiers -join '+'), $keyName
        Modifiers         = $modifiers
        RegisterModifiers = $modifiers -bor 0x4000
        VirtualKey        = $virtualKey
    }
}

function Set-HotkeyBinding {
    param(
        [Parameter(Mandatory = $true)]
        $Binding,
        [switch]$Initial
    )

    if ($null -eq $script:HotkeyWindow) {
        Write-Log -Level ERROR -Message 'Hotkey window is not available.'
        return $false
    }

    if ($script:HotkeyRegistered -and $null -ne $script:ActiveBinding -and $script:ActiveBinding.Text -eq $Binding.Text) {
        return $true
    }

    $oldBinding = $script:ActiveBinding
    $hadOldRegistration = $script:HotkeyRegistered
    if ($script:HotkeyRegistered) {
        $script:HotkeyWindow.UnregisterHotKey()
        $script:HotkeyRegistered = $false
    }

    $registered = $false
    try {
        $registered = $script:HotkeyWindow.TryRegisterHotKey([int]$Binding.RegisterModifiers, [int]$Binding.VirtualKey)
    } catch {
        Write-Log -Level ERROR -Message "Hotkey registration threw for $($Binding.Text)." -Exception $_.Exception
    }

    if ($registered) {
        $script:HotkeyRegistered = $true
        $script:ActiveBinding = $Binding
        $script:ActiveHotkey = $Binding.Text
        Write-Log -Message "Registered global hotkey $($Binding.Text)."
        return $true
    }

    $win32Error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    Write-Log -Level ERROR -Message ('Unable to register hotkey {0}. Win32 error: {1}.' -f $Binding.Text, $win32Error)

    if ($hadOldRegistration -and $null -ne $oldBinding) {
        try {
            if ($script:HotkeyWindow.TryRegisterHotKey([int]$oldBinding.RegisterModifiers, [int]$oldBinding.VirtualKey)) {
                $script:HotkeyRegistered = $true
                $script:ActiveBinding = $oldBinding
                $script:ActiveHotkey = $oldBinding.Text
                Write-Log -Level WARN -Message "Restored previous hotkey $($oldBinding.Text)."
            }
        } catch {
            Write-Log -Level ERROR -Message 'Failed to restore the previous hotkey.' -Exception $_.Exception
        }
    }

    return $false
}

function Apply-HotkeyText {
    param(
        [string]$Text,
        [switch]$Initial
    )

    try {
        $binding = ConvertTo-HotkeyBinding -Text $Text
    } catch {
        Write-Log -Level WARN -Message "Ignoring invalid hotkey '$Text': $($_.Exception.Message)"
        if (-not $Initial) {
            Write-ProtocolEvent -Payload ([ordered]@{
                type    = 'hotkey-error'
                hotkey  = [string]$Text
                active  = [string]$script:ActiveHotkey
                error   = [string]$_.Exception.Message
            })
        }
        return $false
    }

    $applied = Set-HotkeyBinding -Binding $binding -Initial:$Initial
    if (-not $Initial) {
        if ($applied) {
            Write-ProtocolEvent -Payload ([ordered]@{
                type   = 'hotkey'
                hotkey = $binding.Text
            })
        } else {
            Write-ProtocolEvent -Payload ([ordered]@{
                type   = 'hotkey-error'
                hotkey = $binding.Text
                active = [string]$script:ActiveHotkey
                error  = 'Windows 拒绝了该快捷键，可能已被其他程序占用。'
            })
        }
    }
    return $applied
}

function Get-CaptureId {
    return '{0}-{1}' -f (Get-Date).ToString('yyyyMMdd-HHmmss-fff'), [Guid]::NewGuid().ToString('N').Substring(0, 8)
}

function Test-CaptureId {
    param([string]$Id)

    if ([string]::IsNullOrWhiteSpace($Id)) {
        return $false
    }
    if ($Id.Length -gt 160 -or $Id -eq '.' -or $Id -eq '..') {
        return $false
    }
    if ($Id.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) {
        return $false
    }
    if ($Id -match '[/\\]') {
        return $false
    }
    return $true
}

function Get-UniqueCapturePath {
    param(
        [string]$Id,
        [string]$Extension = '.png'
    )

    $candidate = Join-Path $script:StateDir ('capture-{0}{1}' -f $Id, $Extension)
    if (-not [System.IO.File]::Exists($candidate)) {
        return $candidate
    }

    $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    return Join-Path $script:StateDir ('capture-{0}-{1}{2}' -f $Id, $suffix, $Extension)
}

function Close-SelectionOverlay {
    $form = $script:SelectionForm
    $script:SelectionForm = $null
    if ($null -eq $form) {
        return
    }

    try {
        if (-not $form.IsDisposed) {
            $form.Hide()
            $form.Close()
            $form.Dispose()
        }
    } catch {
        Write-Log -Level WARN -Message 'Error while closing the screenshot overlay.' -Exception $_.Exception
    }
}

function Close-AllResultBubbles {
    $ids = @($script:ResultWindows.Keys)
    foreach ($id in $ids) {
        $form = $script:ResultWindows[$id]
        if ($null -ne $form) {
            try {
                if ($null -ne $form.Tag -and $form.Tag -is [hashtable]) {
                    Close-ResultSideCards -ResultState $form.Tag
                }
                if (-not $form.IsDisposed) {
                    $form.Hide()
                    $form.Dispose()
                }
            } catch {
                Write-Log -Level WARN -Message "Failed to close result bubble $id." -Exception $_.Exception
            }
        }
    }

    $script:ResultWindows.Clear()
    $script:ResultPending.Clear()
}

function Complete-SelectionCapture {
    param(
        [Parameter(Mandatory = $true)]
        $State,
        [Parameter(Mandatory = $true)]
        [System.Drawing.Rectangle]$Rectangle
    )

    if ($State.Finished) {
        return
    }
    $State.Finished = $true

    $width = $Rectangle.Width
    $height = $Rectangle.Height
    if ($width -lt 3 -or $height -lt 3) {
        Write-Log -Message 'Selection was too small and was cancelled.'
        Close-SelectionOverlay
        return
    }

    $cropped = $null
    try {
        $cropped = $State.Bitmap.Clone($Rectangle, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $captureId = [string]$State.RequestedId
        if ([string]::IsNullOrWhiteSpace($captureId)) {
            $captureId = Get-CaptureId
        }

        $capturePath = [string](Get-UniqueCapturePath -Id $captureId -Extension '.png')
        ([System.Drawing.Bitmap]$cropped).Save(
            [string]$capturePath,
            [System.Drawing.Imaging.ImageFormat]::Png
        )
        $actualWidth = $cropped.Width
        $actualHeight = $cropped.Height

        $requestPath = Join-Path $script:StateDir ('{0}.request.json' -f $captureId)
        $requestPayload = @{
            id        = $captureId
            path      = $capturePath
            width     = $actualWidth
            height    = $actualHeight
            createdAt = (Get-Date).ToString('o')
        }
        Write-Utf8JsonFileAtomic -Path $requestPath -Value $requestPayload

        Close-SelectionOverlay

        if ($script:ShowBubble) {
            $selectionBounds = [System.Drawing.Rectangle]::new(
                $State.Bounds.Left + $Rectangle.Left,
                $State.Bounds.Top + $Rectangle.Top,
                $Rectangle.Width,
                $Rectangle.Height
            )
            Show-ResultBubble -Id $captureId -SelectionBounds $selectionBounds | Out-Null
            $script:ResultPending[$captureId] = [pscustomobject]@{
                ResultPath      = Join-Path $script:StateDir ('result-{0}.json' -f $captureId)
                ResultSignature = $null
            }
        }

        Write-Log -Message ('Captured {0}x{1} pixels to {2}.' -f $actualWidth, $actualHeight, $capturePath)
        Write-ProtocolEvent -Payload ([ordered]@{
            type   = 'capture'
            id     = $captureId
            path   = $capturePath
            width  = $actualWidth
            height = $actualHeight
        })
    } catch {
        Write-Log -Level ERROR -Message (
            'Failed to save the selected screenshot. Script stack: {0}' -f $_.ScriptStackTrace
        ) -Exception $_.Exception
        Close-SelectionOverlay
    } finally {
        if ($null -ne $cropped) {
            $cropped.Dispose()
        }
    }
}

function Show-SelectionOverlay {
    param([string]$RequestedId)

    if ($null -ne $script:SelectionForm -and -not $script:SelectionForm.IsDisposed) {
        return $false
    }

    # Do not include an earlier DSH result bubble in the new screenshot.
    Close-AllResultBubbles
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 45

    $bounds = [DshCapture.NativeMethods]::GetVirtualScreenBounds()
    if ($bounds.Width -lt 1 -or $bounds.Height -lt 1) {
        Write-Log -Level ERROR -Message "Invalid virtual screen bounds: $($bounds)."
        return $false
    }

    $desktopBitmap = $null
    $screenGraphics = $null
    try {
        $desktopBitmap = [System.Drawing.Bitmap]::new(
            $bounds.Width,
            $bounds.Height,
            [System.Drawing.Imaging.PixelFormat]::Format32bppArgb
        )
        $screenGraphics = [System.Drawing.Graphics]::FromImage($desktopBitmap)
        $screenGraphics.CopyFromScreen(
            $bounds.Left,
            $bounds.Top,
            0,
            0,
            $bounds.Size,
            [System.Drawing.CopyPixelOperation]::SourceCopy
        )
    } catch {
        Write-Log -Level ERROR -Message ('Unable to capture virtual desktop at {0}.' -f $bounds) -Exception $_.Exception
        if ($null -ne $screenGraphics) { $screenGraphics.Dispose() }
        if ($null -ne $desktopBitmap) { $desktopBitmap.Dispose() }
        return $false
    } finally {
        if ($null -ne $screenGraphics) {
            $screenGraphics.Dispose()
        }
    }

    $state = [pscustomobject]@{
        Bitmap      = $desktopBitmap
        Bounds      = $bounds
        RequestedId = $RequestedId
        Finished    = $false
    }

    try {
        $form = [DshCapture.CaptureOverlayForm]::new($desktopBitmap, $bounds)
    } catch {
        Write-Log -Level ERROR -Message 'Unable to create the selection overlay form.' -Exception $_.Exception
        $desktopBitmap.Dispose()
        return $false
    }

    $form.add_SelectionCompleted({
        param($sender, $eventArgs)
        if ($state.Finished) {
            return
        }
        Complete-SelectionCapture -State $state -Rectangle $eventArgs.Rectangle
    }.GetNewClosure())

    $form.add_SelectionCancelled({
        param($sender, $eventArgs)
        Write-Log -Message 'Screenshot selection cancelled.'
        if (-not $state.Finished) {
            $state.Finished = $true
            if (-not [string]::IsNullOrWhiteSpace([string]$state.RequestedId)) {
                Write-ProtocolEvent -Payload ([ordered]@{
                    type = 'capture-cancelled'
                    id   = [string]$state.RequestedId
                })
            }
        }
        Close-SelectionOverlay
    }.GetNewClosure())

    $form.add_FormClosed({
        param($sender, $eventArgs)
        if ([object]::ReferenceEquals($script:SelectionState, $state)) {
            $script:SelectionState = $null
        }
    }.GetNewClosure())

    $form.add_Shown({
        param($sender, $eventArgs)
        $sender.Activate()
        $sender.Focus()
        [DshCapture.NativeMethods]::SetForegroundWindow($sender.Handle) | Out-Null
    })

    $script:SelectionState = $state
    $script:SelectionForm = $form
    $form.Show()
    $form.Activate()
    $form.Focus()
    [DshCapture.NativeMethods]::SetForegroundWindow($form.Handle) | Out-Null
    Write-Log -Message ('Selection overlay opened over virtual screen {0}; hwnd=0x{1:X}.' -f $bounds, $form.Handle.ToInt64())
    return $true
}

function Get-ResultClipboardSequence {
    return [DshCapture.NativeMethods]::GetClipboardSequenceNumber()
}

function Read-ResultClipboardText {
    return [System.Windows.Forms.Clipboard]::GetText([System.Windows.Forms.TextDataFormat]::UnicodeText)
}

function Show-ResultBubble {
    param(
        [string]$Id,
        [System.Drawing.Rectangle]$SelectionBounds,
        [string]$ClipboardText
    )

    if ($script:ResultWindows.ContainsKey($Id)) {
        $existing = $script:ResultWindows[$Id]
        if ($null -ne $existing -and -not $existing.IsDisposed) {
            return $existing
        }
        $script:ResultWindows.Remove($Id)
    }

    $virtualBounds = [DshCapture.NativeMethods]::GetVirtualScreenBounds()
    if ($virtualBounds.Width -lt 1 -or $virtualBounds.Height -lt 1) {
        $virtualBounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    }
    $selectionCenter = if ($SelectionBounds.IsEmpty) {
        [System.Windows.Forms.Cursor]::Position
    } else {
        [System.Drawing.Point]::new(
            [int][Math]::Round(($SelectionBounds.Left + $SelectionBounds.Right) / 2.0),
            [int][Math]::Round(($SelectionBounds.Top + $SelectionBounds.Bottom) / 2.0)
        )
    }
    $preferredWindowSize = Get-ResultWindowPreferredSize `
        -VirtualBounds $virtualBounds `
        -TargetPoint $selectionCenter
    $layout = Get-ResultCardLayout `
        -VirtualBounds $virtualBounds `
        -SelectionBounds $SelectionBounds `
        -PreferredWidth $preferredWindowSize.Width `
        -PreferredHeight $preferredWindowSize.Height
    $mainBounds = $layout.Main
    $width = $mainBounds.Width
    $palette = Get-CardPalette

    $form = [DshCapture.ResultBubbleForm]::new()
    $form.Text = 'DSH Screenshot Translation - {0}' -f $Id
    $form.AccessibleName = 'DSH 截图翻译主卡'
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $form.Bounds = $mainBounds
    $form.TopMost = $true
    $form.CardBorderColor = $palette.Border
    $form.ShowInTaskbar = $true
    $form.KeyPreview = $true
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.BackColor = $palette.Surface
    $form.Padding = [System.Windows.Forms.Padding]::new(7)
    $form.MinimumSize = [System.Drawing.Size]::new(560, 420)
    $form.MaximumSize = [System.Drawing.Size]::new([Math]::Max(560, $virtualBounds.Width - 8), [Math]::Max(420, $virtualBounds.Height - 8))
    $contentWidth = [Math]::Max(1, $width - 14)
    $captionButtonWidth = 46
    $captionButtonHeight = 44
    $captionGroupWidth = $captionButtonWidth * 4

    $header = [System.Windows.Forms.Panel]::new()
    $header.Dock = [System.Windows.Forms.DockStyle]::Top
    $header.Height = 44
    $header.BackColor = $palette.Header
    $form.Controls.Add($header)

    $headerAccent = [System.Windows.Forms.Panel]::new()
    $headerAccent.Bounds = [System.Drawing.Rectangle]::new(11, 10, 3, 24)
    $headerAccent.BackColor = $palette.Primary
    $header.Controls.Add($headerAccent)

    $titleLabel = [System.Windows.Forms.Label]::new()
    $titleLabel.Text = '截图翻译'
    $titleLabel.AccessibleName = '截图翻译'
    $titleLabel.ForeColor = $palette.Text
    $titleLabel.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9.5, [System.Drawing.FontStyle]::Regular)
    $titleLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $titleLabel.AutoSize = $false
    $titleLabel.Bounds = [System.Drawing.Rectangle]::new(
        23,
        0,
        [Math]::Max(88, $contentWidth - $captionGroupWidth - 132),
        44
    )
    $titleLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($titleLabel)

    $sourceTypeBadge = [DshCapture.ResultPillTag]::new()
    $sourceTypeBadge.Name = 'ResultSourceType'
    $sourceTypeBadge.Text = '分析中'
    $sourceTypeBadge.ForeColor = $palette.Primary
    $sourceTypeBadge.BackColor = $palette.Header
    $sourceTypeBadge.FillColor = $palette.PrimarySoft
    $sourceTypeBadge.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 8, [System.Drawing.FontStyle]::Regular)
    $sourceTypeBadge.Bounds = [System.Drawing.Rectangle]::new($contentWidth - $captionGroupWidth - 96, 10, 72, 24)
    $sourceTypeBadge.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($sourceTypeBadge)

    $settingsButton = [DshCapture.ResultIconButton]::new()
    $settingsButton.Text = '设置'
    $settingsButton.AccessibleName = '翻译交互设置'
    $settingsButton.IconKind = 'gear'
    $settingsButton.BackColor = $palette.Header
    $settingsButton.FillColor = $palette.Header
    $settingsButton.HoverFillColor = $palette.Hover
    $settingsButton.PressedFillColor = $palette.Pressed
    $settingsButton.CaptionColor = $palette.Text
    $settingsButton.CornerRadius = 0
    $settingsButton.Bounds = [System.Drawing.Rectangle]::new(
        $contentWidth - $captionGroupWidth,
        0,
        $captionButtonWidth,
        $captionButtonHeight
    )
    $settingsButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($settingsButton)

    $minimizeButton = [DshCapture.ResultIconButton]::new()
    $minimizeButton.Text = '最小化'
    $minimizeButton.AccessibleName = '最小化截图翻译结果'
    $minimizeButton.IconKind = 'minimize'
    $minimizeButton.BackColor = $palette.Header
    $minimizeButton.FillColor = $palette.Header
    $minimizeButton.HoverFillColor = $palette.Hover
    $minimizeButton.PressedFillColor = $palette.Pressed
    $minimizeButton.CaptionColor = $palette.Text
    $minimizeButton.CornerRadius = 0
    $minimizeButton.Bounds = [System.Drawing.Rectangle]::new(
        $contentWidth - ($captionButtonWidth * 3),
        0,
        $captionButtonWidth,
        $captionButtonHeight
    )
    $minimizeButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($minimizeButton)

    $maximizeButton = [DshCapture.ResultIconButton]::new()
    $maximizeButton.Text = '最大化'
    $maximizeButton.AccessibleName = '最大化截图翻译结果'
    $maximizeButton.IconKind = 'maximize'
    $maximizeButton.BackColor = $palette.Header
    $maximizeButton.FillColor = $palette.Header
    $maximizeButton.HoverFillColor = $palette.Hover
    $maximizeButton.PressedFillColor = $palette.Pressed
    $maximizeButton.CaptionColor = $palette.Text
    $maximizeButton.CornerRadius = 0
    $maximizeButton.Bounds = [System.Drawing.Rectangle]::new(
        $contentWidth - ($captionButtonWidth * 2),
        0,
        $captionButtonWidth,
        $captionButtonHeight
    )
    $maximizeButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($maximizeButton)

    $closeButton = [DshCapture.ResultIconButton]::new()
    $closeButton.Text = '关闭'
    $closeButton.AccessibleName = '关闭截图翻译结果'
    $closeButton.IconKind = 'close'
    $closeButton.BackColor = $palette.Header
    $closeButton.FillColor = $palette.Header
    $closeButton.HoverFillColor = [System.Drawing.Color]::FromArgb(196, 43, 28)
    $closeButton.PressedFillColor = [System.Drawing.Color]::FromArgb(164, 32, 20)
    $closeButton.CaptionColor = $palette.Text
    $closeButton.HoverCaptionColor = [System.Drawing.Color]::White
    $closeButton.PressedCaptionColor = [System.Drawing.Color]::White
    $closeButton.CornerRadius = 0
    $closeButton.Bounds = [System.Drawing.Rectangle]::new(
        $contentWidth - $captionButtonWidth,
        0,
        $captionButtonWidth,
        $captionButtonHeight
    )
    $closeButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $header.Controls.Add($closeButton)

    $headerDivider = [System.Windows.Forms.Panel]::new()
    $headerDivider.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $headerDivider.Height = 1
    $headerDivider.BackColor = $palette.Border
    $header.Controls.Add($headerDivider)
    $headerDivider.BringToFront()

    $footer = [System.Windows.Forms.Panel]::new()
    $footer.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $footer.Height = 58
    $footer.BackColor = $palette.Header
    $form.Controls.Add($footer)

    $footerDivider = [System.Windows.Forms.Panel]::new()
    $footerDivider.Dock = [System.Windows.Forms.DockStyle]::Top
    $footerDivider.Height = 1
    $footerDivider.BackColor = $palette.Border
    $footer.Controls.Add($footerDivider)

    $statusLabel = [System.Windows.Forms.Label]::new()
    $statusLabel.Text = '正在分析选区 · · ·'
    $statusLabel.ForeColor = $palette.TextMuted
    $statusLabel.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $statusLabel.AutoEllipsis = $true
    $statusLabel.AutoSize = $false
    $statusLabel.Bounds = [System.Drawing.Rectangle]::new(13, 7, [Math]::Max(80, $contentWidth - 142), 20)
    $statusLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    $footer.Controls.Add($statusLabel)

    $ocrModelLabel = [DshCapture.ResultPillButton]::new()
    $ocrModelLabel.Name = 'ResultOcrModelSelector'
    $ocrModelLabel.Text = ''
    $ocrModelLabel.AccessibleName = '切换截图文字识别模型'
    $ocrModelLabel.Enabled = $false
    $ocrModelLabel.BackColor = $palette.Header
    $ocrModelLabel.FillColor = $palette.Header
    $ocrModelLabel.HoverFillColor = $palette.Hover
    $ocrModelLabel.PressedFillColor = $palette.Pressed
    $ocrModelLabel.CaptionColor = $palette.TextFaint
    $ocrModelLabel.CornerRadius = 8
    $ocrModelLabel.LeftAlignText = $true
    $ocrModelLabel.Font = [System.Drawing.Font]::new('Segoe UI', 8)
    $ocrModelLabel.Cursor = [System.Windows.Forms.Cursors]::Hand
    $ocrModelLabel.Bounds = [System.Drawing.Rectangle]::new(
        13, 28, [Math]::Max(88, [int](($contentWidth - 152) / 2)), 28
    )
    $ocrModelLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Left -bor
        [System.Windows.Forms.AnchorStyles]::Right
    $footer.Controls.Add($ocrModelLabel)

    $analysisModelLabel = [DshCapture.ResultPillButton]::new()
    $analysisModelLabel.Name = 'ResultAnalysisModelSelector'
    $analysisModelLabel.Text = ''
    $analysisModelLabel.AccessibleName = '切换截图分析模型'
    $analysisModelLabel.Enabled = $false
    $analysisModelLabel.BackColor = $palette.Header
    $analysisModelLabel.FillColor = $palette.Header
    $analysisModelLabel.HoverFillColor = $palette.Hover
    $analysisModelLabel.PressedFillColor = $palette.Pressed
    $analysisModelLabel.CaptionColor = $palette.TextFaint
    $analysisModelLabel.CornerRadius = 8
    $analysisModelLabel.LeftAlignText = $true
    $analysisModelLabel.Font = [System.Drawing.Font]::new('Segoe UI', 8)
    $analysisModelLabel.Cursor = [System.Windows.Forms.Cursors]::Hand
    $analysisModelLabel.Bounds = [System.Drawing.Rectangle]::new(
        190, 28, [Math]::Max(88, [int](($contentWidth - 152) / 2)), 28
    )
    $analysisModelLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Left -bor
        [System.Windows.Forms.AnchorStyles]::Right
    $footer.Controls.Add($analysisModelLabel)

    $copyButton = [DshCapture.ResultPillButton]::new()
    $copyButton.Text = '复制全部'
    $copyButton.AccessibleName = '复制完整翻译结果'
    $copyButton.Enabled = $false
    $copyButton.BackColor = $palette.Header
    $copyButton.FillColor = $palette.Primary
    $copyButton.HoverFillColor = $palette.PrimaryHover
    $copyButton.PressedFillColor = [System.Drawing.Color]::FromArgb(
        [Math]::Max(0, $palette.Primary.R - 18),
        [Math]::Max(0, $palette.Primary.G - 18),
        [Math]::Max(0, $palette.Primary.B - 18)
    )
    $copyButton.CaptionColor = [System.Drawing.Color]::White
    $copyButton.ForeColor = [System.Drawing.Color]::White
    $copyButton.CornerRadius = 11
    $copyButton.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9, [System.Drawing.FontStyle]::Regular)
    $copyButton.Bounds = [System.Drawing.Rectangle]::new($contentWidth - 116, 12, 103, 34)
    $copyButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $footer.Controls.Add($copyButton)

    $contentHost = [System.Windows.Forms.Panel]::new()
    $contentHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $contentHost.Padding = [System.Windows.Forms.Padding]::new(16, 10, 16, 10)
    $contentHost.BackColor = $palette.Surface
    $form.Controls.Add($contentHost)
    $contentHost.BringToFront()

    $minimizedPanel = [DshCapture.ResultRoundedPanel]::new()
    $minimizedPanel.Name = 'ResultMinimizedPanel'
    $minimizedPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $minimizedPanel.BackColor = $palette.Surface
    $minimizedPanel.FillColor = $palette.Surface
    $minimizedPanel.BorderColor = $palette.Border
    $minimizedPanel.CornerRadius = 32
    $minimizedPanel.Visible = $false
    $form.Controls.Add($minimizedPanel)

    $minimizedIconImage = $null
    $minimizedIconPath = Join-Path $PSScriptRoot 'assets\google-translate.png'
    if ([System.IO.File]::Exists($minimizedIconPath)) {
        $iconStream = $null
        $sourceIcon = $null
        $iconGraphics = $null
        try {
            $iconStream = [System.IO.MemoryStream]::new(
                [System.IO.File]::ReadAllBytes($minimizedIconPath),
                $false
            )
            $sourceIcon = [System.Drawing.Image]::FromStream($iconStream)
            $minimizedIconImage = [System.Drawing.Bitmap]::new(
                $sourceIcon.Width,
                $sourceIcon.Height,
                [System.Drawing.Imaging.PixelFormat]::Format32bppArgb
            )
            $iconGraphics = [System.Drawing.Graphics]::FromImage($minimizedIconImage)
            $iconGraphics.DrawImageUnscaled($sourceIcon, 0, 0)
            Write-Log -Message (
                'Loaded minimized translation icon from {0}; {1}x{2}.' -f
                $minimizedIconPath, $minimizedIconImage.Width, $minimizedIconImage.Height
            )
        } catch {
            if ($null -ne $minimizedIconImage) {
                $minimizedIconImage.Dispose()
                $minimizedIconImage = $null
            }
            Write-Log -Level WARN -Message 'Unable to load the minimized translation icon.' `
                -Exception $_.Exception
        } finally {
            if ($null -ne $iconGraphics) {
                $iconGraphics.Dispose()
            }
            if ($null -ne $sourceIcon) {
                $sourceIcon.Dispose()
            }
            if ($null -ne $iconStream) {
                $iconStream.Dispose()
            }
        }
    }
    if ($null -eq $minimizedIconImage) {
        $minimizedIconImage = [System.Drawing.Bitmap]::new(128, 128)
        $fallbackGraphics = [System.Drawing.Graphics]::FromImage($minimizedIconImage)
        try {
            $fallbackGraphics.Clear([System.Drawing.Color]::FromArgb(66, 133, 244))
            $fallbackFont = [System.Drawing.Font]::new(
                'Segoe UI Semibold',
                42,
                [System.Drawing.FontStyle]::Regular
            )
            try {
                $textSize = [System.Windows.Forms.TextRenderer]::MeasureText('文', $fallbackFont)
                [System.Windows.Forms.TextRenderer]::DrawText(
                    $fallbackGraphics,
                    '文',
                    $fallbackFont,
                    [System.Drawing.Rectangle]::new(
                        [int](128 - $textSize.Width) / 2,
                        [int](128 - $textSize.Height) / 2,
                        $textSize.Width,
                        $textSize.Height
                    ),
                    [System.Drawing.Color]::White,
                    [System.Windows.Forms.TextFormatFlags]::NoPadding
                )
            } finally {
                $fallbackFont.Dispose()
            }
        } finally {
            $fallbackGraphics.Dispose()
        }
    }

    $minimizedIcon = [DshCapture.ResultImageButton]::new()
    $minimizedIcon.Name = 'ResultMinimizedIcon'
    $minimizedIcon.Text = '谷歌翻译图标'
    $minimizedIcon.AccessibleName = '还原截图翻译结果'
    $minimizedIcon.AccessibleDescription = '单击还原截图翻译窗口，右键或按 Shift+F10 查看更多操作'
    $minimizedIcon.Dock = [System.Windows.Forms.DockStyle]::Fill
    $minimizedIcon.BackColor = $palette.Surface
    $minimizedIcon.FillColor = $palette.Surface
    $minimizedIcon.HoverFillColor = $palette.Surface
    $minimizedIcon.PressedFillColor = $palette.Surface
    $minimizedIcon.OutlineColor = $palette.Border
    $minimizedIcon.CornerRadius = 32
    $minimizedIcon.Image = $minimizedIconImage
    $minimizedIcon.Cursor = [System.Windows.Forms.Cursors]::Hand
    $minimizedIcon.TabStop = $true
    $minimizedPanel.Controls.Add($minimizedIcon)

    $minimizedMenu = [System.Windows.Forms.ContextMenuStrip]::new()
    $minimizedMenu.ShowImageMargin = $false
    $minimizedRestoreItem = [System.Windows.Forms.ToolStripMenuItem]::new('还原截图翻译')
    $minimizedCloseItem = [System.Windows.Forms.ToolStripMenuItem]::new('关闭截图翻译')
    [void]$minimizedMenu.Items.Add($minimizedRestoreItem)
    [void]$minimizedMenu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    [void]$minimizedMenu.Items.Add($minimizedCloseItem)
    $minimizedIcon.ContextMenuStrip = $minimizedMenu

    $minimizedToolTip = [System.Windows.Forms.ToolTip]::new()
    $minimizedToolTip.SetToolTip($minimizedIcon, '单击还原截图翻译 · 右键查看更多')

    $contentLayout = [System.Windows.Forms.TableLayoutPanel]::new()
    $contentLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $contentLayout.ColumnCount = 1
    $contentLayout.RowCount = 3
    $contentLayout.Margin = [System.Windows.Forms.Padding]::new(0)
    $contentLayout.Padding = [System.Windows.Forms.Padding]::new(0)
    [void]$contentLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$contentLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 108))
    [void]$contentLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 9))
    [void]$contentLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    $originalRowStyle = $contentLayout.RowStyles[0]
    $originalSplitterRowStyle = $contentLayout.RowStyles[1]
    $contentHost.Controls.Add($contentLayout)

    $interactionSettingsPanel = [DshCapture.ResultRoundedPanel]::new()
    $interactionSettingsPanel.Name = 'ResultInteractionSettings'
    $interactionSettingsPanel.AccessibleName = '翻译交互设置'
    $interactionSettingsPanel.Bounds = [System.Drawing.Rectangle]::new(
        [Math]::Max(8, $contentWidth - 248),
        50,
        240,
        176
    )
    $interactionSettingsPanel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
    $interactionSettingsPanel.BackColor = $palette.Surface
    $interactionSettingsPanel.FillColor = $palette.Surface
    $interactionSettingsPanel.BorderColor = $palette.Border
    $interactionSettingsPanel.CornerRadius = 14
    $interactionSettingsPanel.Visible = $false
    $form.Controls.Add($interactionSettingsPanel)
    $interactionSettingsPanel.BringToFront()

    $interactionTitle = [System.Windows.Forms.Label]::new()
    $interactionTitle.Text = '阅读交互'
    $interactionTitle.ForeColor = $palette.Text
    $interactionTitle.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9.5)
    $interactionTitle.Bounds = [System.Drawing.Rectangle]::new(12, 9, 120, 22)
    $interactionSettingsPanel.Controls.Add($interactionTitle)

    $hoverLookupLabel = [System.Windows.Forms.Label]::new()
    $hoverLookupLabel.Text = '悬停查词'
    $hoverLookupLabel.ForeColor = $palette.Text
    $hoverLookupLabel.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $hoverLookupLabel.Bounds = [System.Drawing.Rectangle]::new(12, 37, 130, 24)
    $interactionSettingsPanel.Controls.Add($hoverLookupLabel)
    $hoverLookupToggle = [DshCapture.ResultToggleSwitch]::new()
    $hoverLookupToggle.Name = 'ResultHoverLookupToggle'
    $hoverLookupToggle.Text = '悬停查词开关'
    $hoverLookupToggle.AccessibleName = '悬停查词'
    $hoverLookupToggle.TrackOnColor = $palette.Primary
    $hoverLookupToggle.Bounds = [System.Drawing.Rectangle]::new(182, 37, 44, 24)
    $interactionSettingsPanel.Controls.Add($hoverLookupToggle)

    $selectionLookupLabel = [System.Windows.Forms.Label]::new()
    $selectionLookupLabel.Text = '划词查词'
    $selectionLookupLabel.ForeColor = $palette.Text
    $selectionLookupLabel.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $selectionLookupLabel.Bounds = [System.Drawing.Rectangle]::new(12, 70, 130, 24)
    $interactionSettingsPanel.Controls.Add($selectionLookupLabel)
    $selectionLookupToggle = [DshCapture.ResultToggleSwitch]::new()
    $selectionLookupToggle.Name = 'ResultSelectionLookupToggle'
    $selectionLookupToggle.Text = '划词查词开关'
    $selectionLookupToggle.AccessibleName = '划词查词'
    $selectionLookupToggle.TrackOnColor = $palette.Primary
    $selectionLookupToggle.Bounds = [System.Drawing.Rectangle]::new(182, 70, 44, 24)
    $interactionSettingsPanel.Controls.Add($selectionLookupToggle)

    $clipboardLookupLabel = [System.Windows.Forms.Label]::new()
    $clipboardLookupLabel.Text = '剪贴板查词'
    $clipboardLookupLabel.ForeColor = $palette.Text
    $clipboardLookupLabel.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $clipboardLookupLabel.Bounds = [System.Drawing.Rectangle]::new(12, 146, 130, 24)
    $interactionSettingsPanel.Controls.Add($clipboardLookupLabel)
    $clipboardLookupToggle = [DshCapture.ResultToggleSwitch]::new()
    $clipboardLookupToggle.Name = 'ResultClipboardLookupToggle'
    $clipboardLookupToggle.Text = '剪贴板查词开关'
    $clipboardLookupToggle.AccessibleName = '剪贴板查词'
    $clipboardLookupToggle.TrackOnColor = $palette.Primary
    $clipboardLookupToggle.Bounds = [System.Drawing.Rectangle]::new(182, 146, 44, 24)
    $interactionSettingsPanel.Controls.Add($clipboardLookupToggle)

    $fontScaleLabel = [System.Windows.Forms.Label]::new()
    $fontScaleLabel.Text = '字号'
    $fontScaleLabel.ForeColor = $palette.Text
    $fontScaleLabel.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $fontScaleLabel.Bounds = [System.Drawing.Rectangle]::new(12, 108, 50, 24)
    $interactionSettingsPanel.Controls.Add($fontScaleLabel)
    $fontDecreaseButton = [DshCapture.ResultPillButton]::new()
    $fontDecreaseButton.Text = '−'
    $fontDecreaseButton.AccessibleName = '缩小结果字号'
    $fontDecreaseButton.BackColor = $palette.Surface
    $fontDecreaseButton.FillColor = $palette.SurfaceMuted
    $fontDecreaseButton.HoverFillColor = $palette.Hover
    $fontDecreaseButton.PressedFillColor = $palette.Pressed
    $fontDecreaseButton.CaptionColor = $palette.Text
    $fontDecreaseButton.CornerRadius = 8
    $fontDecreaseButton.ForeColor = $palette.Text
    $fontDecreaseButton.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 10)
    $fontDecreaseButton.Bounds = [System.Drawing.Rectangle]::new(80, 106, 36, 26)
    $interactionSettingsPanel.Controls.Add($fontDecreaseButton)
    $fontScaleValueLabel = [System.Windows.Forms.Label]::new()
    $fontScaleValueLabel.Text = '110%'
    $fontScaleValueLabel.ForeColor = $palette.TextMuted
    $fontScaleValueLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $fontScaleValueLabel.Font = [System.Drawing.Font]::new('Segoe UI', 9)
    $fontScaleValueLabel.Bounds = [System.Drawing.Rectangle]::new(120, 108, 52, 22)
    $interactionSettingsPanel.Controls.Add($fontScaleValueLabel)
    $fontIncreaseButton = [DshCapture.ResultPillButton]::new()
    $fontIncreaseButton.Text = '+'
    $fontIncreaseButton.AccessibleName = '放大结果字号'
    $fontIncreaseButton.BackColor = $palette.Surface
    $fontIncreaseButton.FillColor = $palette.SurfaceMuted
    $fontIncreaseButton.HoverFillColor = $palette.Hover
    $fontIncreaseButton.PressedFillColor = $palette.Pressed
    $fontIncreaseButton.CaptionColor = $palette.Text
    $fontIncreaseButton.CornerRadius = 8
    $fontIncreaseButton.ForeColor = $palette.Text
    $fontIncreaseButton.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 10)
    $fontIncreaseButton.Bounds = [System.Drawing.Rectangle]::new(176, 106, 36, 26)
    $interactionSettingsPanel.Controls.Add($fontIncreaseButton)

    $originalBody = [DshCapture.ResultOriginalTextBox]::new()
    $originalBody.Name = 'ResultOriginalBody'
    $originalBody.AccessibleName = '识别原文'
    $originalBody.Dock = [System.Windows.Forms.DockStyle]::Fill
    $originalBody.ReadOnly = $true
    $originalBody.BorderStyle = [System.Windows.Forms.BorderStyle]::None
    $originalBody.BackColor = $palette.SurfaceMuted
    $originalBody.ForeColor = $palette.Text
    $originalBody.Font = [System.Drawing.Font]::new('Segoe UI', 10)
    $originalBody.WordWrap = $true
    $originalBody.AutoWordSelection = $false
    $originalBody.DetectUrls = $false
    $originalBody.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::None
    $originalBody.HideSelection = $false
    $originalBody.Margin = [System.Windows.Forms.Padding]::new(0)
    $originalBody.Text = ''
    $originalPanel = [DshCapture.ResultRoundedPanel]::new()
    $originalPanel.Name = 'ResultOriginalPanel'
    $originalPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $originalPanel.Margin = [System.Windows.Forms.Padding]::new(0)
    $originalPanel.Padding = [System.Windows.Forms.Padding]::new(9, 6, 9, 6)
    $originalPanel.BackColor = $palette.Surface
    $originalPanel.FillColor = $palette.SurfaceMuted
    $originalPanel.BorderColor = $palette.Border
    $originalPanel.CornerRadius = 10
    $originalPanel.Controls.Add($originalBody)
    $contentLayout.Controls.Add($originalPanel, 0, 0)

    $originalSplitter = [System.Windows.Forms.Panel]::new()
    $originalSplitter.Name = 'ResultOriginalSplitter'
    $originalSplitter.Text = '拖动调整原文高度'
    $originalSplitter.AccessibleName = '拖动调整原文区域高度'
    $originalSplitter.Dock = [System.Windows.Forms.DockStyle]::Fill
    $originalSplitter.Cursor = [System.Windows.Forms.Cursors]::SizeNS
    $originalSplitter.BackColor = $palette.Surface
    $originalSplitter.Margin = [System.Windows.Forms.Padding]::new(0)
    $contentLayout.Controls.Add($originalSplitter, 0, 1)

    $tabLayout = [System.Windows.Forms.TableLayoutPanel]::new()
    $tabLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $tabLayout.ColumnCount = 1
    $tabLayout.RowCount = 2
    $tabLayout.Margin = [System.Windows.Forms.Padding]::new(0)
    $tabLayout.Padding = [System.Windows.Forms.Padding]::new(0)
    [void]$tabLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$tabLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Absolute, 40))
    [void]$tabLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    $tabRowStyle = $tabLayout.RowStyles[0]
    $contentLayout.Controls.Add($tabLayout, 0, 2)

    $tabBar = [System.Windows.Forms.FlowLayoutPanel]::new()
    $tabBar.Dock = [System.Windows.Forms.DockStyle]::Fill
    $tabBar.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
    $tabBar.WrapContents = $false
    $tabBar.Padding = [System.Windows.Forms.Padding]::new(0, 4, 0, 0)
    $tabBar.Margin = [System.Windows.Forms.Padding]::new(0)
    $tabBar.BackColor = $palette.Surface
    $tabLayout.Controls.Add($tabBar, 0, 0)

    $tabHost = [System.Windows.Forms.Panel]::new()
    $tabHost.Dock = [System.Windows.Forms.DockStyle]::Fill
    $tabHost.BackColor = $palette.Surface
    $tabHost.Margin = [System.Windows.Forms.Padding]::new(0)
    $tabLayout.Controls.Add($tabHost, 0, 1)

    $bodyText = New-ResultPaneText -Name 'ResultTranslationBody' -AccessibleName '译文' -FontSize 11
    $bodyText.Text = '正在分析选中的屏幕区域…'
    $wordBodyText = New-ResultPaneText -Name 'ResultWordsBody' -AccessibleName '单词释义内容' -FontSize 9.5
    $wordBodyText.Text = '将鼠标移到上方原文，或拖选一个词语，按需查询语境释义。'
    $meaningBodyText = New-ResultPaneText -Name 'ResultMeaningBody' -AccessibleName '意思拆解内容' -FontSize 9.5
    $meaningBodyText.Text = '正在整理意思拆解…'

    $translationPanel = [System.Windows.Forms.Panel]::new()
    $translationPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $translationPanel.BackColor = $palette.Surface
    $translationPanel.Controls.Add($bodyText)
    $wordPanel = [System.Windows.Forms.Panel]::new()
    $wordPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $wordPanel.BackColor = $palette.Surface
    $wordPanel.Controls.Add($wordBodyText)
    $meaningPanel = [System.Windows.Forms.Panel]::new()
    $meaningPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $meaningPanel.BackColor = $palette.Surface
    $meaningPanel.Controls.Add($meaningBodyText)
    $tabHost.Controls.Add($translationPanel)
    $tabHost.Controls.Add($wordPanel)
    $tabHost.Controls.Add($meaningPanel)

    $paneButtons = @{}
    $panePanels = @{
        translation = $translationPanel
        words       = $wordPanel
        meaning     = $meaningPanel
    }
    foreach ($tabDefinition in @(
        [pscustomobject]@{ Kind = 'translation'; Text = '译文' },
        [pscustomobject]@{ Kind = 'words'; Text = '单词释义' },
        [pscustomobject]@{ Kind = 'meaning'; Text = '意思拆解' }
    )) {
        $button = [DshCapture.ResultPillButton]::new()
        $button.Text = $tabDefinition.Text
        $button.AccessibleName = '切换到{0}' -f $tabDefinition.Text
        $button.Width = if ($tabDefinition.Kind -eq 'translation') { 82 } else { 108 }
        $button.Height = 30
        $button.Margin = [System.Windows.Forms.Padding]::new(0, 0, 6, 0)
        $button.BackColor = $palette.Surface
        $button.FillColor = $palette.SurfaceMuted
        $button.HoverFillColor = $palette.Hover
        $button.PressedFillColor = $palette.Pressed
        $button.CaptionColor = $palette.TextMuted
        $button.CornerRadius = 9
        $button.Font = [System.Drawing.Font]::new('Segoe UI Semibold', 9)
        $button.Cursor = [System.Windows.Forms.Cursors]::Hand
        $tabBar.Controls.Add($button)
        $paneButtons[$tabDefinition.Kind] = $button
    }

    $speakButton = [DshCapture.ResultIconButton]::new()
    $speakButton.Name = 'ResultSpeakButton'
    $speakButton.Text = '朗读'
    $speakButton.AccessibleName = '朗读当前词语'
    $speakButton.IconKind = 'speaker'
    $speakButton.Width = 36
    $speakButton.Height = 36
    $speakButton.BackColor = $palette.Surface
    $speakButton.FillColor = $palette.SurfaceMuted
    $speakButton.HoverFillColor = $palette.Hover
    $speakButton.PressedFillColor = $palette.Pressed
    $speakButton.CaptionColor = $palette.Primary
    $speakButton.CornerRadius = 10
    $speakButton.Cursor = [System.Windows.Forms.Cursors]::Hand
    $speakButton.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Right
    $speakButton.Enabled = $false
    $wordPanel.Controls.Add($speakButton)
    $speakButton.BringToFront()
    $positionSpeakButton = {
        $speakButton.Location = [System.Drawing.Point]::new(
            [Math]::Max(3, $wordPanel.ClientSize.Width - $speakButton.Width - 6),
            3
        )
    }.GetNewClosure()
    $wordPanel.Add_Resize({ & $positionSpeakButton }.GetNewClosure())
    & $positionSpeakButton

    $sideForms = New-Object System.Collections.Generic.List[System.Windows.Forms.Form]
    $state = @{
        Id                 = $Id
        Body               = $bodyText
        WordBody           = $wordBodyText
        MeaningBody        = $meaningBodyText
        OriginalBody       = $originalBody
        OriginalSplitter   = $originalSplitter
        OriginalRowStyle   = $originalRowStyle
        OriginalSplitterRowStyle = $originalSplitterRowStyle
        OriginalHeight     = 108
        OriginalWheelAccumulator = 0
        OriginalExpanded   = $true
        FontScale          = [int]$script:ResultFontScale
        HoverLookupEnabled = [bool]$script:HoverLookupEnabled
        SelectionLookupEnabled = [bool]$script:SelectionLookupEnabled
        ClipboardLookupEnabled = $false
        ClipboardSequence = $null
        SyncingInteractionSettings = $false
        Header             = $header
        SettingsPanel      = $interactionSettingsPanel
        SettingsButton     = $settingsButton
        MinimizedPanel     = $minimizedPanel
        MinimizedIcon      = $minimizedIcon
        MinimizedIconImage = $minimizedIconImage
        MinimizedMenu      = $minimizedMenu
        MinimizedRestoreItem = $minimizedRestoreItem
        MinimizedCloseItem = $minimizedCloseItem
        MinimizedToolTip   = $minimizedToolTip
        IsMinimized        = $false
        LastNonMinimizedState = [System.Windows.Forms.FormWindowState]::Normal
        MinimizedState     = [System.Windows.Forms.FormWindowState]::Normal
        MinimizedBounds    = [System.Drawing.Rectangle]::Empty
        MinimizedMinimumSize = [System.Drawing.Size]::Empty
        MinimizedMaximumSize = [System.Drawing.Size]::Empty
        MinimizeButtonOffset = [System.Drawing.Point]::Empty
        MinimizeButton     = $minimizeButton
        MaximizeButton     = $maximizeButton
        CloseButton        = $closeButton
        HoverToggle        = $hoverLookupToggle
        SelectionToggle    = $selectionLookupToggle
        ClipboardToggle    = $clipboardLookupToggle
        ClipboardLookupLabel = $clipboardLookupLabel
        FontScaleLabel     = $fontScaleValueLabel
        FontDecrease       = $fontDecreaseButton
        FontIncrease       = $fontIncreaseButton
        SourceTypeBadge    = $sourceTypeBadge
        Footer             = $footer
        Status             = $statusLabel
        OcrModel           = $ocrModelLabel
        AnalysisModel      = $analysisModelLabel
        Model              = $analysisModelLabel
        SelectedOcrProvider = ''
        SelectedOcrModel   = ''
        SelectedAnalysisProvider = ''
        SelectedAnalysisModel = ''
        SelectedProvider   = ''
        SelectedModel      = ''
        OcrModels          = @()
        AnalysisModels     = @()
        AvailableModels    = @()
        OcrModelMenu       = $null
        AnalysisModelMenu  = $null
        ModelMenu          = $null
        LookupUrl          = ''
        LookupCache        = @{}
        DictionaryLookupCache = @{}
        ProgressiveLookups = @{}
        LookupPending      = @{}
        LookupGeneration   = 0
        LookupEllipsisFrame = 1
        LookupAnimationAt  = [DateTime]::UtcNow
        ActiveLookupKey    = ''
        ResultRevision     = $null
        Copy               = $copyButton
        SpeakButton        = $speakButton
        CurrentSpeechText  = ''
        SpeechSynthesizer  = $null
        SpeechVoiceName    = ''
        TabLayout          = $tabLayout
        TabRowStyle        = $tabRowStyle
        WordRichText       = ''
        MeaningRichText    = ''
        WordPanel          = $wordPanel
        WordTagRows        = New-Object System.Collections.Generic.List[object]
        WordSources        = @()
        Form               = $form
        ResultReady        = $false
        ClipboardText      = ''
        VirtualBounds      = $virtualBounds
        SelectionBounds    = $SelectionBounds
        Layout              = $layout
        ContentHost         = $contentHost
        ContentLayout       = $contentLayout
        SideForms           = $sideForms
        PanePanels          = $panePanels
        PaneButtons         = $paneButtons
        ActivePane          = 'translation'
        WordCard            = $null
        WordEntries         = @()
        WordRenderEntries   = @()
        LookupSegments      = @()
        SourceLanguage      = 'unknown'
        WordLookup          = @{}
        DictionaryLookupReady = $false
        LastHoverWord       = ''
        LastSelectionKey    = ''
        PendingHoverWord    = ''
        PendingSelectionText = ''
        PendingDoubleClickSegment = $null
        LookupTimer         = [System.Windows.Forms.Timer]::new()
        LookupRequestTimer  = [System.Windows.Forms.Timer]::new()
        ResizeLogTimer      = [System.Windows.Forms.Timer]::new()
        UserMoved           = $false
        Closing             = $false
    }
    $updateWordTagPositions = {
        Update-ResultWordTagPositions -ResultState $state
    }.GetNewClosure()
    $wordPanel.Add_Resize({
        & $positionSpeakButton
        & $updateWordTagPositions
    }.GetNewClosure())
    $wordPanel.Add_VisibleChanged({ & $updateWordTagPositions }.GetNewClosure())
    $wordBodyText.Add_VScroll({ & $updateWordTagPositions }.GetNewClosure())
    $wordBodyText.Add_TextChanged({ & $updateWordTagPositions }.GetNewClosure())
    foreach ($kind in @('translation', 'words', 'meaning')) {
        $paneKind = $kind
        $paneButtons[$kind].Add_Click({
            Set-ResultPane -ResultState $state -Kind $paneKind
        }.GetNewClosure())
    }
    $speakButton.Add_Click({
        if ([string]::IsNullOrWhiteSpace([string]$state.CurrentSpeechText)) {
            $selectedText = [string]$state.OriginalBody.SelectedText
            if (-not [string]::IsNullOrWhiteSpace($selectedText)) {
                $state.CurrentSpeechText = $selectedText
            }
        }
        [void](Speak-ResultPronunciation -ResultState $state)
    }.GetNewClosure())
    $ocrModelLabel.Add_Click({
        if (-not $state.OcrModel.Enabled -or $null -eq $state.OcrModelMenu) { return }
        $state.OcrModelMenu.Show(
            $state.OcrModel,
            [System.Drawing.Point]::new(0, $state.OcrModel.Height)
        )
    }.GetNewClosure())
    $analysisModelLabel.Add_Click({
        if (-not $state.AnalysisModel.Enabled -or $null -eq $state.AnalysisModelMenu) {
            return
        }
        $state.AnalysisModelMenu.Show(
            $state.AnalysisModel,
            [System.Drawing.Point]::new(0, $state.AnalysisModel.Height)
        )
    }.GetNewClosure())
    Set-ResultPane -ResultState $state -Kind 'translation'
    Apply-ResultInteractionSettings -ResultState $state
    $originalSplitterDrag = @{
        Active = $false
        StartY = 0
        StartHeight = [int]$state.OriginalHeight
    }
    $publishLookupPreferences = {
        Write-ProtocolEvent -Payload ([ordered]@{
            type             = 'lookup-settings'
            hoverLookup      = [bool]$state.HoverLookupEnabled
            selectionLookup  = [bool]$state.SelectionLookupEnabled
            fontScale        = [int]$state.FontScale
        })
    }.GetNewClosure()

    $settingsButton.Add_Click({
        $state.SettingsPanel.Visible = -not $state.SettingsPanel.Visible
        if ($state.SettingsPanel.Visible) {
            $state.SettingsPanel.BringToFront()
        }
    }.GetNewClosure())

    $clipboardLookupToggle.Add_CheckedChanged({
        param($sender, $eventArgs)
        if ($state.SyncingInteractionSettings) { return }
        $state.ClipboardLookupEnabled = [bool]$sender.Checked
        $state.ClipboardSequence = if ($sender.Checked) { Get-ResultClipboardSequence } else { $null }
        Stop-ResultClipboardLookup -Owner $state.Id
    }.GetNewClosure())

    $hoverLookupToggle.Add_CheckedChanged({
        param($sender, $eventArgs)
        if ($state.SyncingInteractionSettings) { return }
        $state.HoverLookupEnabled = [bool]$sender.Checked
        $script:HoverLookupEnabled = $state.HoverLookupEnabled
        if (-not $state.HoverLookupEnabled) {
            $state.PendingHoverWord = ''
            $state.LastHoverWord = ''
            if ([string]::IsNullOrWhiteSpace([string]$state.PendingSelectionText)) {
                $state.LookupTimer.Stop()
            }
        }
        & $publishLookupPreferences
    }.GetNewClosure())

    $selectionLookupToggle.Add_CheckedChanged({
        param($sender, $eventArgs)
        if ($state.SyncingInteractionSettings) { return }
        $state.SelectionLookupEnabled = [bool]$sender.Checked
        $script:SelectionLookupEnabled = $state.SelectionLookupEnabled
        if (-not $state.SelectionLookupEnabled) {
            $state.PendingSelectionText = ''
            $state.LastSelectionKey = ''
            if ([string]::IsNullOrWhiteSpace([string]$state.PendingHoverWord)) {
                $state.LookupTimer.Stop()
            }
        }
        & $publishLookupPreferences
    }.GetNewClosure())

    $changeResultFontScale = {
        param([int]$Delta)
        $nextScale = [Math]::Min(160, [Math]::Max(80, [int]$state.FontScale + $Delta))
        if ($nextScale -eq [int]$state.FontScale) { return }
        $state.FontScale = $nextScale
        $script:ResultFontScale = $nextScale
        Apply-ResultInteractionSettings -ResultState $state
        & $publishLookupPreferences
    }.GetNewClosure()
    $fontDecreaseButton.Add_Click({ & $changeResultFontScale -Delta -5 }.GetNewClosure())
    $fontIncreaseButton.Add_Click({ & $changeResultFontScale -Delta 5 }.GetNewClosure())

    $state.LookupTimer.Interval = 260
    $state.LookupTimer.Add_Tick({
        $state.LookupTimer.Stop()
        if (-not $state.DictionaryLookupReady) { return }
        $hovered = [string]$state.PendingHoverWord
        $selected = [string]$state.PendingSelectionText
        $state.PendingHoverWord = ''
        $state.PendingSelectionText = ''
        if (-not [string]::IsNullOrWhiteSpace($selected)) {
            $selectionKey = ConvertTo-WordLookupKey -Text $selected
            if (-not [string]::IsNullOrWhiteSpace($selectionKey) -and
                $selectionKey -ne $state.LastSelectionKey) {
                $state.LastSelectionKey = $selectionKey
                $state.LastHoverWord = ''
                [void](Start-ResultWordLookup `
                    -ResultState $state -Query $selected -Mode 'selection')
            }
            return
        }
        if (-not [string]::IsNullOrWhiteSpace($hovered) -and
            $hovered -ne $state.LastHoverWord) {
            if (-not $state.HoverLookupEnabled) {
                $state.LastHoverWord = ''
                return
            }
            $clientPoint = $originalBody.PointToClient(
                [System.Windows.Forms.Cursor]::Position
            )
            if (-not $originalBody.ClientRectangle.Contains($clientPoint) -or
                -not [string]::IsNullOrWhiteSpace([string]$originalBody.SelectedText)) {
                $state.LastHoverWord = ''
                return
            }
            $characterIndex = $originalBody.GetCharIndexFromPosition($clientPoint)
            $currentHoveredWord = Get-WordAtCharacterIndex `
                -TextBox $originalBody `
                -CharacterIndex $characterIndex `
                -KnownWords @($state.WordEntries) `
                -Segments @($state.LookupSegments) `
                -Language ([string]$state.SourceLanguage)
            if ($currentHoveredWord -ne $hovered) {
                $state.LastHoverWord = ''
                return
            }
            $state.LastHoverWord = $hovered
            [void](Start-ResultWordLookup `
                -ResultState $state -Query $hovered -Mode 'hover')
        }
    }.GetNewClosure())
    $state.LookupRequestTimer.Interval = 90
    $state.LookupRequestTimer.Add_Tick({
        Complete-ResultWordLookupRequests -ResultState $state
    }.GetNewClosure())

    $restoreFromMinimizedIcon = {
        Restore-ResultMinimizedWindow -ResultState $state
    }.GetNewClosure()
    $minimizedIconDrag = @{
        Active        = $false
        Dragging      = $false
        SuppressClick = $false
        StartCursor   = [System.Drawing.Point]::Empty
        StartLocation = [System.Drawing.Point]::Empty
    }
    $minimizedIcon.Add_MouseDown({
        param($sender, $eventArgs)
        if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Left) {
            return
        }
        $minimizedIconDrag.Active = $true
        $minimizedIconDrag.Dragging = $false
        $minimizedIconDrag.SuppressClick = $false
        $minimizedIconDrag.StartCursor = [System.Windows.Forms.Cursor]::Position
        $minimizedIconDrag.StartLocation = $form.Location
        $sender.Capture = $true
    }.GetNewClosure())
    $minimizedIcon.Add_MouseMove({
        param($sender, $eventArgs)
        if (-not $minimizedIconDrag.Active -or
            [System.Windows.Forms.Control]::MouseButtons -ne
                [System.Windows.Forms.MouseButtons]::Left) {
            return
        }
        $cursor = [System.Windows.Forms.Cursor]::Position
        $dragSize = [System.Windows.Forms.SystemInformation]::DragSize
        $distanceX = [Math]::Abs(
            $cursor.X - $minimizedIconDrag.StartCursor.X
        )
        $distanceY = [Math]::Abs(
            $cursor.Y - $minimizedIconDrag.StartCursor.Y
        )
        if (-not $minimizedIconDrag.Dragging -and
            $distanceX -lt $dragSize.Width -and
            $distanceY -lt $dragSize.Height) {
            return
        }
        $minimizedIconDrag.Dragging = $true
        $minimizedIconDrag.SuppressClick = $true
        $newX = $minimizedIconDrag.StartLocation.X +
            ($cursor.X - $minimizedIconDrag.StartCursor.X)
        $newY = $minimizedIconDrag.StartLocation.Y +
            ($cursor.Y - $minimizedIconDrag.StartCursor.Y)
        $virtualBounds = $state.VirtualBounds
        $newX = [Math]::Min(
            [Math]::Max($newX, $virtualBounds.Left + 4),
            $virtualBounds.Right - $form.Width - 4
        )
        $newY = [Math]::Min(
            [Math]::Max($newY, $virtualBounds.Top + 4),
            $virtualBounds.Bottom - $form.Height - 4
        )
        $form.Location = [System.Drawing.Point]::new($newX, $newY)
    }.GetNewClosure())
    $minimizedIcon.Add_MouseUp({
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            $wasDragging = [bool]$minimizedIconDrag.Dragging
            $minimizedIconDrag.Active = $false
            $minimizedIconDrag.Dragging = $false
            $sender.Capture = $false
            if ($wasDragging) {
                Write-Log -Message (
                    'Result minimized icon moved for {0}; location={1}.' -f
                    $state.Id, $form.Location
                )
            }
        }
    }.GetNewClosure())
    $minimizedIcon.Add_Click({
        if ($minimizedIconDrag.SuppressClick) {
            $minimizedIconDrag.SuppressClick = $false
            return
        }
        & $restoreFromMinimizedIcon
    }.GetNewClosure())
    $minimizedIcon.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Enter -or
            $eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Space) {
            $eventArgs.SuppressKeyPress = $true
            $sender.PerformClick()
            return
        }
        if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::F10 -and
            $eventArgs.Shift) {
            $eventArgs.SuppressKeyPress = $true
            $state.MinimizedMenu.Show(
                $state.MinimizedIcon,
                [System.Drawing.Point]::new(0, $state.MinimizedIcon.Height)
            )
        }
    }.GetNewClosure())
    $minimizedIcon.Add_MouseEnter({
        $state.MinimizedPanel.BorderColor = $palette.Primary
        $state.MinimizedIcon.OutlineColor = $palette.Primary
        $state.MinimizedIcon.Invalidate()
    }.GetNewClosure())
    $minimizedIcon.Add_MouseLeave({
        $state.MinimizedPanel.BorderColor = $palette.Border
        $state.MinimizedIcon.OutlineColor = $palette.Border
        $state.MinimizedIcon.Invalidate()
    }.GetNewClosure())

    $minimizedRestoreItem.Add_Click({
        & $restoreFromMinimizedIcon
    }.GetNewClosure())

    $minimizedCloseItem.Add_Click({
        Write-Log -Message "Closing result $($state.Id) from its minimized window."
        Close-ResultSideCards -ResultState $state
        $form.Close()
    }.GetNewClosure())

    $form.Add_UserResizeCompleted({
        if ($form.IsDisposed -or $state.IsMinimized -or
            $form.WindowState -ne [System.Windows.Forms.FormWindowState]::Normal) {
            return
        }
        Save-ResultWindowPreferredSize -Form $form
    }.GetNewClosure())

    $state.ResizeLogTimer.Interval = 250
    $state.ResizeLogTimer.Add_Tick({
        $state.ResizeLogTimer.Stop()
        if ($form.IsDisposed) { return }
        Write-Log -Message (
            'Result window resized: {0}x{1}' -f $form.Width, $form.Height
        )
    }.GetNewClosure())
    $form.Add_Resize({
        param($sender, $eventArgs)
        if ($form.IsDisposed -or $state.IsMinimized) { return }
        if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
            $state.LastNonMinimizedState = [System.Windows.Forms.FormWindowState]::Maximized
        } elseif ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Normal) {
            $state.LastNonMinimizedState = [System.Windows.Forms.FormWindowState]::Normal
        }
        if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
            $enterMinimizedState = {
                Enter-ResultMinimizedState -ResultState $state
            }.GetNewClosure()
            try {
                [void]$form.BeginInvoke(
                    [System.Windows.Forms.MethodInvoker]$enterMinimizedState
                )
            } catch {
                & $enterMinimizedState
            }
            return
        }
        $isMaximized = $form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized
        $maximizeButton.Text = if ($isMaximized) { '还原' } else { '最大化' }
        $maximizeButton.AccessibleName = if ($isMaximized) {
            '还原截图翻译结果窗口'
        } else {
            '最大化截图翻译结果'
        }
        $maximizeButton.IconKind = if ($isMaximized) { 'restore' } else { 'maximize' }
        $expectedPadding = if ($isMaximized) {
            [System.Windows.Forms.Padding]::new(0)
        } else {
            [System.Windows.Forms.Padding]::new(7)
        }
        if ($form.Padding.Left -ne $expectedPadding.Left) {
            $form.Padding = $expectedPadding
        }
        if ($state.OriginalExpanded -and $contentLayout.ClientSize.Height -gt 250) {
            $maximumOriginalHeight = [Math]::Max(80, $contentLayout.ClientSize.Height - 190)
            if ([int]$state.OriginalHeight -gt $maximumOriginalHeight) {
                $state.OriginalHeight = $maximumOriginalHeight
                $state.OriginalRowStyle.Height = $maximumOriginalHeight
            }
        }
        $state.ResizeLogTimer.Stop()
        $state.ResizeLogTimer.Start()
    }.GetNewClosure())
    $form.Add_Shown({
        param($sender, $eventArgs)
        Set-ResultWindowTopMost -Form $form
    }.GetNewClosure())

    $form.Tag = $state
    $originalBody.Tag = $state
    $script:ResultWindows[$Id] = $form

    $originalBody.Add_MouseDown({
        param($sender, $eventArgs)
        $state.LookupTimer.Stop()
        $state.PendingHoverWord = ''
        $state.PendingSelectionText = ''
        $state.PendingDoubleClickSegment = $null
    }.GetNewClosure())

    $originalBody.Add_MouseMove({
        param($sender, $eventArgs)
        if (-not $state.DictionaryLookupReady -or
            -not $state.HoverLookupEnabled -or
            [System.Windows.Forms.Control]::MouseButtons -ne [System.Windows.Forms.MouseButtons]::None -or
            -not [string]::IsNullOrWhiteSpace([string]$sender.SelectedText)) { return }
        $clientPoint = $sender.PointToClient([System.Windows.Forms.Cursor]::Position)
        if (-not $sender.ClientRectangle.Contains($clientPoint)) {
            $state.PendingHoverWord = ''
            $state.PendingSelectionText = ''
            $state.LastHoverWord = ''
            $state.LookupTimer.Stop()
            return
        }
        $characterIndex = $sender.GetCharIndexFromPosition($clientPoint)
        $hoveredWord = Get-WordAtCharacterIndex -TextBox $sender `
            -CharacterIndex $characterIndex `
            -KnownWords @($state.WordEntries) `
            -Segments @($state.LookupSegments) `
            -Language ([string]$state.SourceLanguage)
        if ([string]::IsNullOrWhiteSpace($hoveredWord) -or $hoveredWord -eq $state.LastHoverWord) {
            return
        }
        if ($hoveredWord -eq $state.PendingHoverWord -and $state.LookupTimer.Enabled) {
            return
        }
        $state.PendingHoverWord = $hoveredWord
        $state.PendingSelectionText = ''
        $state.LookupTimer.Stop()
        $state.LookupTimer.Start()
    }.GetNewClosure())

    $originalBody.Add_MouseLeave({
        param($sender, $eventArgs)
        $state.PendingHoverWord = ''
        $state.LastHoverWord = ''
        if ([string]::IsNullOrWhiteSpace([string]$state.PendingSelectionText)) {
            $state.LookupTimer.Stop()
        }
    }.GetNewClosure())

    $originalBody.Add_SelectionChanged({
        param($sender, $eventArgs)
        if (-not $state.DictionaryLookupReady -or -not $state.SelectionLookupEnabled) { return }
        $selectedText = [string]$sender.SelectedText
        if ([string]::IsNullOrWhiteSpace($selectedText) -or $selectedText.Length -gt 300) {
            $state.PendingSelectionText = ''
            $state.PendingHoverWord = ''
            $state.LastSelectionKey = ''
            $state.LookupTimer.Stop()
            return
        }
        $selectionKey = ConvertTo-WordLookupKey -Text $selectedText
        if ([string]::IsNullOrWhiteSpace($selectionKey) -or $selectionKey -eq $state.LastSelectionKey) {
            return
        }
        $state.PendingSelectionText = $selectedText
        $state.PendingHoverWord = ''
        if ([System.Windows.Forms.Control]::MouseButtons -eq [System.Windows.Forms.MouseButtons]::None) {
            $state.LookupTimer.Stop()
            $state.LookupTimer.Start()
        }
    }.GetNewClosure())

    $originalBody.Add_MouseUp({
        param($sender, $eventArgs)
        if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        if (-not $state.DictionaryLookupReady -or -not $state.SelectionLookupEnabled) { return }
        $selectedText = [string]$sender.SelectedText
        if ([string]::IsNullOrWhiteSpace($selectedText) -or $selectedText.Length -gt 300) { return }
        $state.PendingSelectionText = $selectedText
        $state.PendingHoverWord = ''
        $state.LookupTimer.Stop()
        $state.LookupTimer.Start()
    }.GetNewClosure())

    $originalBody.Add_NativeDoubleClickCompleted({
        param($sender, $eventArgs)
        if ([string]$state.SourceLanguage -ne 'ja' -or
            -not $state.SelectionLookupEnabled -or
            $state.LookupSegments.Count -eq 0) {
            return
        }
        $clientPoint = $sender.PointToClient([System.Windows.Forms.Cursor]::Position)
        $characterIndex = $sender.GetCharIndexFromPosition($clientPoint)
        $segment = Get-JapaneseLookupSegmentAtCharacterIndex `
            -Segments @($state.LookupSegments) -CharacterIndex $characterIndex
        if ($null -eq $segment) {
            Write-Log -Level DEBUG -Message (
                'Japanese double-click had no dictionary span at character {0}.' -f
                $characterIndex
            )
            return
        }
        $state.PendingDoubleClickSegment = $segment
        $applyLookupSelection = {
            if ($sender.IsDisposed) { return }
            $lookupState = $sender.Tag
            $pendingSegment = $lookupState.PendingDoubleClickSegment
            if ($null -eq $pendingSegment) { return }
            $sender.SelectionStart = [int]$pendingSegment.Start
            $sender.SelectionLength = [int]$pendingSegment.End - [int]$pendingSegment.Start
            $selectedText = [string]$sender.SelectedText
            if ([string]::IsNullOrWhiteSpace($selectedText)) { return }
            $lookupState.PendingSelectionText = $selectedText
            $lookupState.PendingHoverWord = ''
            $lookupState.LookupTimer.Stop()
            $lookupState.LookupTimer.Start()
            Write-Log -Message (
                'Japanese double-click corrected selection at {0}-{1} to {2}.' -f
                $pendingSegment.Start, $pendingSegment.End, $selectedText
            )
        }.GetNewClosure()
        try {
            [void]$sender.BeginInvoke(
                [System.Windows.Forms.MethodInvoker]$applyLookupSelection
            )
        } catch {
            & $applyLookupSelection
        }
    }.GetNewClosure())

    $originalBody.Add_MouseWheel({
        param($sender, $eventArgs)
        if ($sender.TextLength -eq 0 -or $eventArgs.Delta -eq 0) { return }
        $lineCount = [Math]::Max(1, [int][Math]::Ceiling([Math]::Abs($eventArgs.Delta) / 40.0))
        $scrollCommand = if ($eventArgs.Delta -gt 0) { 0 } else { 1 }
        for ($line = 0; $line -lt $lineCount; $line++) {
            [void][DshCapture.NativeMethods]::SendMessage(
                $sender.Handle,
                0x0115,
                [IntPtr]$scrollCommand,
                [IntPtr]::Zero
            )
        }
        if ($eventArgs -is [System.Windows.Forms.HandledMouseEventArgs]) {
            $eventArgs.Handled = $true
        }
    }.GetNewClosure())

    $originalSplitter.Add_MouseDown({
        param($sender, $eventArgs)
        if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $originalSplitterDrag.Active = $true
        $originalSplitterDrag.StartY = [System.Windows.Forms.Cursor]::Position.Y
        $originalSplitterDrag.StartHeight = [int]$state.OriginalHeight
        $sender.BackColor = $palette.PrimarySoft
        $sender.Capture = $true
    }.GetNewClosure())

    $originalSplitter.Add_MouseMove({
        param($sender, $eventArgs)
        if (-not $originalSplitterDrag.Active) { return }
        $maximumHeight = [Math]::Max(80, $contentLayout.ClientSize.Height - 190)
        $requestedHeight = $originalSplitterDrag.StartHeight +
            ([System.Windows.Forms.Cursor]::Position.Y - $originalSplitterDrag.StartY)
        $newHeight = [Math]::Min($maximumHeight, [Math]::Max(56, $requestedHeight))
        if ($newHeight -ne [int]$state.OriginalHeight) {
            $state.OriginalHeight = $newHeight
            $state.OriginalRowStyle.Height = $newHeight
        }
    }.GetNewClosure())

    $originalSplitter.Add_MouseUp({
        param($sender, $eventArgs)
        if ($eventArgs.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $originalSplitterDrag.Active = $false
        $sender.Capture = $false
        $sender.BackColor = $palette.Surface
        Write-Log -Message (
            'Result original text height changed for {0}: {1}px.' -f
            $state.Id, [int]$state.OriginalHeight
        )
    }.GetNewClosure())

    $originalSplitter.Add_MouseEnter({
        param($sender, $eventArgs)
        if (-not $originalSplitterDrag.Active) { $sender.BackColor = $palette.PrimarySoft }
    }.GetNewClosure())

    $originalSplitter.Add_MouseLeave({
        param($sender, $eventArgs)
        if (-not $originalSplitterDrag.Active) { $sender.BackColor = $palette.Surface }
    }.GetNewClosure())

    $originalSplitter.Add_Paint({
        param($sender, $eventArgs)
        $eventArgs.Graphics.Clear($sender.BackColor)
        $pen = [System.Drawing.Pen]::new($palette.Primary, 1)
        try {
            $centerX = [int]($sender.ClientSize.Width / 2)
            $centerY = [int]($sender.ClientSize.Height / 2)
            foreach ($offset in @(-5, 0, 5)) {
                $eventArgs.Graphics.DrawLine(
                    $pen,
                    $centerX - 17,
                    $centerY + $offset,
                    $centerX + 17,
                    $centerY + $offset
                )
            }
        } finally {
            $pen.Dispose()
        }
    }.GetNewClosure())

    $minimizeButton.Add_Click({
        if ($state.SettingsPanel.Visible) {
            $state.SettingsPanel.Visible = $false
        }
        Write-Log -Message "Result minimize button clicked for $($state.Id)."
        Enter-ResultMinimizedState -ResultState $state
    }.GetNewClosure())

    $maximizeButton.Add_Click({
        if ($state.SettingsPanel.Visible) {
            $state.SettingsPanel.Visible = $false
        }
        $nextState = if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Maximized) {
            [System.Windows.Forms.FormWindowState]::Normal
        } else {
            [System.Windows.Forms.FormWindowState]::Maximized
        }
        Write-Log -Message "Result window state changed from $($form.WindowState) to $nextState for $($state.Id)."
        $form.WindowState = $nextState
    }.GetNewClosure())

    $toggleMaximizedState = {
        $maximizeButton.PerformClick()
    }.GetNewClosure()
    $header.Add_MouseDoubleClick({
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            & $toggleMaximizedState
        }
    }.GetNewClosure())
    $titleLabel.Add_MouseDoubleClick({
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            & $toggleMaximizedState
        }
    }.GetNewClosure())

    $closeButton.Add_Click({
        Write-Log -Message "Result close button clicked for $($state.Id)."
        Close-ResultSideCards -ResultState $state
        $form.Close()
    }.GetNewClosure())

    $copyButton.Add_Click({
        try {
            if ([string]::IsNullOrWhiteSpace([string]$state.ClipboardText)) {
                return
            }
            [System.Windows.Forms.Clipboard]::SetText([string]$state.ClipboardText)
            $state.Status.Text = '完整结果已复制'
            $state.Status.ForeColor = $palette.Success
        } catch {
            $state.Status.Text = '复制失败'
            $state.Status.ForeColor = $palette.Error
            Write-Log -Level WARN -Message "Could not copy result $($state.Id)." -Exception $_.Exception
        }
    }.GetNewClosure())

    $form.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
            $eventArgs.SuppressKeyPress = $true
            if ($null -ne $state.SettingsPanel -and $state.SettingsPanel.Visible) {
                $state.SettingsPanel.Visible = $false
                return
            }
            Close-ResultSideCards -ResultState $state
            $form.Close()
        }
    }.GetNewClosure())

    $releaseMinimizedIconResources = {
        foreach ($propertyName in @(
            'MinimizedToolTip',
            'MinimizedMenu',
            'MinimizedIconImage'
        )) {
            $resource = $state[$propertyName]
            if ($null -eq $resource) { continue }
            try {
                $resource.Dispose()
            } catch {
                Write-Log -Level WARN -Message (
                    'Failed to release minimized icon resource {0} for {1}.' -f
                    $propertyName, $state.Id
                ) -Exception $_.Exception
            } finally {
                $state[$propertyName] = $null
            }
        }
    }.GetNewClosure()
    $form.Add_Disposed({
        param($sender, $eventArgs)
        & $releaseMinimizedIconResources
    }.GetNewClosure())

    $resultPendingRegistry = $script:ResultPending
    $resultWindowRegistry = $script:ResultWindows
    $form.Add_FormClosed({
        param($sender, $eventArgs)
        try {
            $state.ClipboardLookupEnabled = $false
            Stop-ResultClipboardLookup -Owner $state.Id
            Cancel-ResultWordLookups -ResultState $state
            Write-ProtocolEvent -Payload ([ordered]@{
                type = 'result-window-closed'
                id   = [string]$Id
            })
            & $releaseMinimizedIconResources
            foreach ($menuProperty in @('OcrModelMenu', 'AnalysisModelMenu')) {
                if ($null -ne $state[$menuProperty]) {
                    $state[$menuProperty].Dispose()
                    $state[$menuProperty] = $null
                }
            }
            $state.ModelMenu = $null
            if ($null -ne $state.SpeechSynthesizer) {
                try {
                    $state.SpeechSynthesizer.SpeakAsyncCancelAll()
                } catch {}
                $state.SpeechSynthesizer.Dispose()
                $state.SpeechSynthesizer = $null
            }
            if ($null -ne $state.LookupTimer) {
                $state.LookupTimer.Stop()
                $state.LookupTimer.Dispose()
            }
            if ($null -ne $state.LookupRequestTimer) {
                $state.LookupRequestTimer.Stop()
                $state.LookupRequestTimer.Dispose()
            }
            if ($null -ne $state.ResizeLogTimer) {
                $state.ResizeLogTimer.Stop()
                $state.ResizeLogTimer.Dispose()
            }
            if (-not $state.Closing) {
                $state.Closing = $true
                Close-ResultSideCards -ResultState $state
            }
            if ($null -ne $resultPendingRegistry -and $resultPendingRegistry.ContainsKey($Id)) {
                $resultPendingRegistry.Remove($Id)
            }
            if ($null -ne $resultWindowRegistry -and $resultWindowRegistry.ContainsKey($Id)) {
                $resultWindowRegistry.Remove($Id)
            }
            Write-Log -Message "Result bubble closed for $Id."
        } catch {
            $failureLine = if ($null -ne $_.InvocationInfo) {
                [int]$_.InvocationInfo.ScriptLineNumber
            } else {
                0
            }
            Write-Log -Level ERROR -Message (
                "Result bubble cleanup failed for {0} at line {1}." -f $Id, $failureLine
            ) -Exception $_.Exception
        }
    }.GetNewClosure())

    Add-CardDragBehavior -Form $form -DragControls @($header, $headerAccent, $titleLabel) `
        -VirtualBounds $virtualBounds -ResultState $state

    $form.Show()
    Set-ResultWindowTopMost -Form $form
    $form.Activate()
    Write-Log -Message ('Result bubble opened for {0}; hwnd=0x{1:X}.' -f $Id, $form.Handle.ToInt64())
    Write-Log -Message (
        'Result layout prepared for {0}: mode={1}; main={2}; words={3}; grammar={4}; virtual={5}; selection={6}.' -f
        $Id, $layout.Mode, $layout.Main, $layout.Words, $layout.Grammar, $virtualBounds, $SelectionBounds
    )
    return $form
}

function Get-ResultModelButtonText {
    param(
        [ValidateSet('ocr', 'analysis')]
        [string]$Kind,
        [string]$Name
    )

    $prefix = if ($Kind -eq 'ocr') { 'OCR' } else { '分析' }
    $safeName = ConvertTo-SafeSingleLineText -Value $Name -MaximumLength 120
    if ([string]::IsNullOrWhiteSpace($safeName)) {
        return '{0}: ▾' -f $prefix
    }
    return '{0}: {1} ▾' -f $prefix, $safeName
}

function Update-ResultModelSelector {
    param(
        [hashtable]$ResultState,
        [ValidateSet('ocr', 'analysis')]
        [string]$Kind = 'analysis'
    )

    if ($null -eq $ResultState) { return }
    $button = if ($Kind -eq 'ocr') {
        $ResultState.OcrModel
    } else {
        $ResultState.AnalysisModel
    }
    if ($null -eq $button) { return }
    $menuProperty = if ($Kind -eq 'ocr') { 'OcrModelMenu' } else { 'AnalysisModelMenu' }
    $existingMenu = $ResultState[$menuProperty]
    if ($null -ne $existingMenu) {
        $existingMenu.Dispose()
        $ResultState[$menuProperty] = $null
    }
    $models = if ($Kind -eq 'ocr') {
        @($ResultState.OcrModels)
    } else {
        @($ResultState.AnalysisModels)
    }
    $selectedProvider = if ($Kind -eq 'ocr') {
        [string]$ResultState.SelectedOcrProvider
    } else {
        [string]$ResultState.SelectedAnalysisProvider
    }
    $selectedModel = if ($Kind -eq 'ocr') {
        [string]$ResultState.SelectedOcrModel
    } else {
        [string]$ResultState.SelectedAnalysisModel
    }

    $menu = [System.Windows.Forms.ContextMenuStrip]::new()
    $menu.Tag = [pscustomobject]@{ State = $ResultState; Kind = $Kind }
    $menu.ShowCheckMargin = $true
    $menu.ShowImageMargin = $false
    $groups = @(
        $models |
            Where-Object {
                $null -ne $_ -and
                -not [string]::IsNullOrWhiteSpace([string]$_.Provider) -and
                -not [string]::IsNullOrWhiteSpace([string]$_.Model)
            } |
            Group-Object -Property Provider
    )
    $modelCount = 0
    foreach ($group in $groups) {
        if ($menu.Items.Count -gt 0) {
            [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
        }
        $providerName = ConvertTo-SafeSingleLineText -Value $group.Group[0].ProviderName -MaximumLength 80
        if ([string]::IsNullOrWhiteSpace($providerName)) { $providerName = [string]$group.Name }
        $providerItem = [System.Windows.Forms.ToolStripMenuItem]::new($providerName)
        $providerItem.Enabled = $false
        $providerItem.Font = [System.Drawing.Font]::new(
            'Segoe UI Semibold',
            8.5,
            [System.Drawing.FontStyle]::Regular
        )
        [void]$menu.Items.Add($providerItem)
        foreach ($modelOption in $group.Group) {
            $modelName = ConvertTo-SafeSingleLineText -Value $modelOption.Name -MaximumLength 120
            if ([string]::IsNullOrWhiteSpace($modelName)) { $modelName = [string]$modelOption.Model }
            $item = [System.Windows.Forms.ToolStripMenuItem]::new($modelName)
            $item.Tag = [pscustomobject]@{
                Provider = [string]$modelOption.Provider
                Model = [string]$modelOption.Model
                Name = $modelName
            }
            $item.Checked =
                $selectedProvider -eq [string]$modelOption.Provider -and
                $selectedModel -eq [string]$modelOption.Model
            $item.ToolTipText = '{0} / {1}' -f $modelOption.Provider, $modelOption.Model
            $item.Add_Click({
                param($sender, $eventArgs)
                $owner = $sender.Owner
                $menuContext = $owner.Tag
                $choice = $sender.Tag
                if ($null -eq $menuContext -or $null -eq $choice) { return }
                $modelState = $menuContext.State
                $selectedKind = [string]$menuContext.Kind
                $currentProvider = if ($selectedKind -eq 'ocr') {
                    [string]$modelState.SelectedOcrProvider
                } else {
                    [string]$modelState.SelectedAnalysisProvider
                }
                $currentModel = if ($selectedKind -eq 'ocr') {
                    [string]$modelState.SelectedOcrModel
                } else {
                    [string]$modelState.SelectedAnalysisModel
                }
                if ($currentProvider -eq [string]$choice.Provider -and
                    $currentModel -eq [string]$choice.Model) {
                    return
                }

                Cancel-ResultWordLookups -ResultState $modelState
                $modelState.LookupCache = @{}
                $modelState.DictionaryLookupCache = @{}
                $modelState.ProgressiveLookups = @{}
                if ($selectedKind -eq 'ocr') {
                    $modelState.SelectedOcrProvider = [string]$choice.Provider
                    $modelState.SelectedOcrModel = [string]$choice.Model
                    $modelState.OcrModel.Text =
                        Get-ResultModelButtonText -Kind ocr -Name ([string]$choice.Name)
                } else {
                    $modelState.SelectedAnalysisProvider = [string]$choice.Provider
                    $modelState.SelectedAnalysisModel = [string]$choice.Model
                    $modelState.SelectedProvider = [string]$choice.Provider
                    $modelState.SelectedModel = [string]$choice.Model
                    $modelState.AnalysisModel.Text =
                        Get-ResultModelButtonText -Kind analysis -Name ([string]$choice.Name)
                }
                foreach ($menuItem in @($owner.Items)) {
                    if ($null -ne $menuItem.Tag) {
                        $menuItem.Checked =
                            [string]$menuItem.Tag.Provider -eq [string]$choice.Provider -and
                            [string]$menuItem.Tag.Model -eq [string]$choice.Model
                    }
                }
                $modelState.Status.ForeColor = (Get-CardPalette).Primary
                $modelState.Status.Text = '模型已切换 · 正在请求重新分析…'
                Write-ProtocolEvent -Payload ([ordered]@{
                    type              = 'model-settings'
                    id                = [string]$modelState.Id
                    ocrProvider       = [string]$modelState.SelectedOcrProvider
                    ocrModel          = [string]$modelState.SelectedOcrModel
                    analysisProvider  = [string]$modelState.SelectedAnalysisProvider
                    analysisModel     = [string]$modelState.SelectedAnalysisModel
                })
            }.GetNewClosure())
            [void]$menu.Items.Add($item)
            $modelCount++
        }
    }
    if ($modelCount -eq 0) {
        $emptyText = if ($Kind -eq 'ocr') {
            '没有可切换的文字识别模型'
        } else {
            '没有可切换的翻译分析模型'
        }
        $empty = [System.Windows.Forms.ToolStripMenuItem]::new($emptyText)
        $empty.Enabled = $false
        [void]$menu.Items.Add($empty)
    }
    $ResultState[$menuProperty] = $menu
    $button.ContextMenuStrip = $menu
    $button.Enabled = $modelCount -gt 0
    $button.AccessibleDescription = if ($modelCount -gt 0) {
        if ($Kind -eq 'ocr') {
            '点击选择截图 OCR 模型'
        } else {
            '点击选择翻译分析模型；切换后立即重新分析当前截图'
        }
    } elseif ($Kind -eq 'ocr') {
        '没有可切换的 OCR 模型'
    } else {
        '没有可切换的翻译分析模型'
    }
    if ($Kind -eq 'analysis') {
        $ResultState.ModelMenu = $menu
    }
}

function Update-ResultBubble {
    param(
        [string]$Id,
        $Result
    )

    $form = $script:ResultWindows[$Id]
    if ($null -eq $form -or $form.IsDisposed) {
        if ($script:ResultPending.ContainsKey($Id)) {
            $script:ResultPending.Remove($Id)
        }
        return
    }

    $state = $form.Tag
    $incomingRevision = Get-ObjectProperty -InputObject $Result -Name 'revision'
    $revisionIdentity = if ($null -eq $incomingRevision -or
        [string]::IsNullOrWhiteSpace([string]$incomingRevision)) {
        '<legacy-unversioned>'
    } else {
        [string]$incomingRevision
    }
    if ([string]$state.ResultRevision -ne $revisionIdentity) {
        Cancel-ResultWordLookups -ResultState $state
        $state.LookupCache = @{}
        $state.DictionaryLookupCache = @{}
        $state.ProgressiveLookups = @{}
        $state.ResultRevision = $revisionIdentity
    }
    $ok = Get-ObjectProperty -InputObject $Result -Name 'ok'
    if ($ok -eq $true) {
        $view = Get-ResultViewContent -Result $Result
        $palette = Get-CardPalette
        $warningText = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $Result -Name 'warning') -MaximumLength 2000
        $wordWarning = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $Result -Name 'wordWarning') -MaximumLength 2000
        $meaningWarning = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $Result -Name 'meaningWarning') -MaximumLength 2000
        $rerunError = Limit-DisplayText -Value (
            Get-ObjectProperty -InputObject $Result -Name 'rerunError'
        ) -MaximumLength 2000
        $rerunPhase = ConvertTo-SafeSingleLineText -Value (
            Get-ObjectPropertyAny $Result @('phase', 'rerunPhase')
        ) -MaximumLength 80
        $rerunPhaseKey = ($rerunPhase.ToLowerInvariant() -replace '[^a-z]+', '-').Trim('-')
        $terminalRerun = -not [string]::IsNullOrWhiteSpace($rerunError) -or
            $rerunPhaseKey -in @(
                'timeout', 'timed-out', 'aborted', 'cancelled', 'canceled',
                'error', 'failed', 'failure'
            )
        $terminalRerunText = if (-not [string]::IsNullOrWhiteSpace($rerunError)) {
            '重新分析失败 · ' + $rerunError.Trim()
        } elseif ($rerunPhaseKey -in @('timeout', 'timed-out')) {
            '重新分析超时 · 请重试'
        } elseif ($rerunPhaseKey -in @('aborted', 'cancelled', 'canceled')) {
            '重新分析已取消 · 请重试'
        } elseif ($rerunPhaseKey -in @('error', 'failed', 'failure')) {
            '重新分析失败'
        } else {
            ''
        }
        $isTruncated = (Get-ObjectProperty -InputObject $Result -Name 'truncated') -eq $true
        $isPartial = (Get-ObjectProperty -InputObject $Result -Name 'partial') -eq $true
        $state.DictionaryLookupReady = $false
        $state.LookupTimer.Stop()
        $state.LastHoverWord = ''
        $state.LastSelectionKey = ''
        $state.PendingHoverWord = ''
        $state.PendingSelectionText = ''
        $state.PendingDoubleClickSegment = $null
        $state.WordLookup = $view.WordLookup
        $state.WordEntries = @($view.WordEntries)
        $state.WordRenderEntries = @()
        $state.LookupSegments = @($view.LookupSegments)
        $state.SourceLanguage = [string]$view.SourceLanguage
        $state.LookupUrl = [string]$view.LookupUrl
        $state.LookupCache = @{}
        $state.DictionaryLookupCache = @{}
        $state.ProgressiveLookups = @{}
        $state.ActiveLookupKey = ''
        $state.CurrentSpeechText = ''
        if ($null -ne $state.SpeakButton) {
            $state.SpeakButton.Enabled = $false
        }
        $state.WordCard = $null
        Close-ResultSideCards -ResultState $state

        $state.Body.ForeColor = $palette.Text
        $state.Body.Text = if ([string]::IsNullOrWhiteSpace($warningText)) {
            $view.MainText
        } else {
            $view.MainText + [Environment]::NewLine + [Environment]::NewLine + '提示：' + $warningText
        }
        $wordLookupAvailable = (
            -not [string]::IsNullOrWhiteSpace([string]$state.LookupUrl) -or
            [int]$view.LookupEntryCount -gt 0 -or
            [int]$view.WordEntryCount -gt 0 -or
            [int]$view.LookupSegmentCount -gt 0
        )
        $wordPrompt = '将鼠标移到上方原文，或拖选一个词语，按需查询语境释义。'
        $state.WordRichText = $wordPrompt
        $state.MeaningRichText = [string]$view.GrammarText
        if (-not $wordLookupAvailable -and
            -not [string]::IsNullOrWhiteSpace($wordWarning)) {
            $state.WordRichText = '暂未生成词义。' + [Environment]::NewLine +
                [Environment]::NewLine + $wordWarning
            $state.WordBody.Text = $state.WordRichText
        } elseif ($wordLookupAvailable) {
            $state.WordBody.Text = $wordPrompt
        } elseif ($isPartial) {
            $state.WordBody.Text = '词义还在整理中…'
        } elseif ($isTruncated) {
            $state.WordBody.Text = '内容较长，未生成完整单词释义。可缩短选区后重试。'
        } else {
            $state.WordBody.Text = '没有返回可查询的词语。可以重新框选更完整的单词或短语。'
        }
        Write-Log -Message (
            'Result word state for {0}: lookup={1}; deferredUrl={2}; entries={3}; segments={4}; warning={5}.' -f
            $Id, $wordLookupAvailable, (-not [string]::IsNullOrWhiteSpace([string]$state.LookupUrl)),
            $view.WordEntryCount, $view.LookupSegmentCount,
            (-not [string]::IsNullOrWhiteSpace($wordWarning))
        )
        Set-ResultWordTags -ResultState $state -Entries @()
        if (-not [string]::IsNullOrWhiteSpace($view.GrammarText)) {
            $state.MeaningBody.Rtf = ConvertTo-SideCardRtf -Kind grammar -BodyText $view.GrammarText `
                -Scale ([Math]::Max(0.8, [Math]::Min(1.6, [int]$state.FontScale / 100.0)))
        } elseif (-not [string]::IsNullOrWhiteSpace($meaningWarning)) {
            $state.MeaningBody.Text = '没有生成可显示的意思拆解。' + [Environment]::NewLine + [Environment]::NewLine + $meaningWarning
        } elseif ($terminalRerun) {
            $state.MeaningBody.Text = $terminalRerunText
        } elseif ($isPartial -and [string]$view.Phase -eq 'ocr') {
            $state.MeaningBody.Text = '等待文字识别和翻译完成后开始意思拆解。'
        } elseif ($isPartial) {
            $state.MeaningBody.Text = '意思拆解还在整理中…'
        } elseif ($isTruncated) {
            $state.MeaningBody.Text = '内容较长，未生成完整意思拆解。可缩短选区，或在提示词管理里要求更简洁的回复。'
        } else {
            $state.MeaningBody.Text = '没有生成可显示的意思拆解。可以重新框选或更换识图模型。'
        }
        if (-not [string]::IsNullOrWhiteSpace($view.OriginalText)) {
            $state.OriginalBody.Text = $view.OriginalText
            $state.OriginalBody.SelectionStart = 0
            $state.OriginalBody.SelectionLength = 0
            $state.OriginalBody.ScrollToCaret()
            Set-ResultOriginalExpanded -State $state -Expanded $true
        } else {
            $state.OriginalBody.Text = ''
            Set-ResultOriginalExpanded -State $state -Expanded $false
        }
        $state.Body.SelectionStart = 0
        $state.Body.SelectionLength = 0
        $state.Body.ScrollToCaret()
        $state.SourceTypeBadge.Text = $view.SourceTypeLabel
        $state.SourceTypeBadge.ForeColor = $palette.Primary
        $state.SourceTypeBadge.BackColor = $palette.Header
        $state.SourceTypeBadge.FillColor = $palette.PrimarySoft
        $state.SourceTypeBadge.FitToText()
        $state.ClipboardText = if ([string]::IsNullOrWhiteSpace($warningText)) {
            $view.ReportText
        } else {
            $view.ReportText + [Environment]::NewLine + [Environment]::NewLine + '提示：' + $warningText
        }
        $state.ResultReady = $true

        $state.SelectedOcrProvider = [string]$view.OcrProvider
        $state.SelectedOcrModel = [string]$view.OcrModel
        $state.OcrModels = @($view.OcrModels)
        $state.SelectedAnalysisProvider = [string]$view.AnalysisProvider
        $state.SelectedAnalysisModel = [string]$view.AnalysisModel
        $state.AnalysisModels = @($view.AnalysisModels)
        $state.SelectedProvider = [string]$view.AnalysisProvider
        $state.SelectedModel = [string]$view.AnalysisModel
        $state.AvailableModels = @($view.AnalysisModels)
        $selectedOcrOption = @(
            $state.OcrModels |
                Where-Object {
                    [string]$_.Provider -eq [string]$state.SelectedOcrProvider -and
                    [string]$_.Model -eq [string]$state.SelectedOcrModel
                } |
                Select-Object -First 1
        )
        $selectedAnalysisOption = @(
            $state.AnalysisModels |
                Where-Object {
                    [string]$_.Provider -eq [string]$state.SelectedAnalysisProvider -and
                    [string]$_.Model -eq [string]$state.SelectedAnalysisModel
                } |
                Select-Object -First 1
        )
        $ocrLabelText = if ($selectedOcrOption.Count -gt 0) {
            [string]$selectedOcrOption[0].Name
        } else {
            [string]$state.SelectedOcrModel
        }
        $analysisLabelText = if ($selectedAnalysisOption.Count -gt 0) {
            [string]$selectedAnalysisOption[0].Name
        } else {
            [string]$state.SelectedAnalysisModel
        }
        $state.OcrModel.Text = Get-ResultModelButtonText -Kind ocr -Name $ocrLabelText
        $state.AnalysisModel.Text =
            Get-ResultModelButtonText -Kind analysis -Name $analysisLabelText
        Update-ResultModelSelector -ResultState $state -Kind 'ocr'
        Update-ResultModelSelector -ResultState $state -Kind 'analysis'
        if ($terminalRerun) {
            $state.Status.ForeColor = $palette.Error
            $state.Status.Text = $terminalRerunText
        } elseif ($isTruncated) {
            $state.Status.ForeColor = $palette.Warning
            $state.Status.Text = '已保留译文 · 详细分析达到输出上限'
        } elseif ($isPartial -and [string]$view.Phase -eq 'ocr') {
            $state.Status.ForeColor = $palette.Primary
            $state.Status.Text = '正在识别文字…'
        } elseif ($isPartial -and -not [bool]$view.HasTranslation) {
            $state.Status.ForeColor = $palette.Primary
            $state.Status.Text = '正在翻译原文…'
        } elseif ($isPartial) {
            $state.Status.ForeColor = $palette.Success
            $state.Status.Text = '译文已生成 · 正在补充词义与意思拆解…'
        } elseif ($view.Mode -eq 'empty') {
            $state.Status.ForeColor = $palette.TextMuted
            $state.Status.Text = '未识别到文字 · 请重新框选'
        } elseif (-not [string]::IsNullOrWhiteSpace($wordWarning) -or
            -not [string]::IsNullOrWhiteSpace($meaningWarning)) {
            $state.Status.ForeColor = $palette.Warning
            $state.Status.Text = '翻译完成 · 部分分析未生成'
        } elseif ($view.Mode -eq 'structured') {
            $state.Status.ForeColor = $palette.Success
            $state.Status.Text = '翻译完成'
        } else {
            $state.Status.ForeColor = $palette.Success
            $state.Status.Text = '已显示文本结果'
        }

        Apply-ResultInteractionSettings -ResultState $state
        $state.DictionaryLookupReady =
            (-not [string]::IsNullOrWhiteSpace($view.OriginalText)) -and
            (-not [string]::IsNullOrWhiteSpace([string]$state.LookupUrl) -or
                ([int]$view.WordEntryCount -gt 0) -or
                ([int]$view.LookupEntryCount -gt 0) -or
                ([int]$view.LookupSegmentCount -gt 0))
        if ($null -ne $form -and -not $form.IsDisposed -and -not $state.IsMinimized) {
            Set-ResultWindowTopMost -Form $form
            $form.Activate()
        }
        if ($view.Mode -eq 'empty') {
            Set-ResultPane -ResultState $state -Kind 'translation'
        }
        $state.Copy.Enabled = -not [string]::IsNullOrWhiteSpace([string]$state.ClipboardText)
        Write-Log -Message (
            'Result panes populated for {0}: mode={1}; layout={2}; words={3}; meanings={4}; original={5}; active={6}.' -f
            $Id, $view.Mode, $state.Layout.Mode, $view.WordEntryCount, $view.GrammarEntryCount,
            (-not [string]::IsNullOrWhiteSpace($view.OriginalText)), $state.ActivePane
        )
        Write-Log -Message "Result bubble updated for $Id."
    } else {
        $palette = Get-CardPalette
        $state.DictionaryLookupReady = $false
        $state.LookupTimer.Stop()
        $state.PendingHoverWord = ''
        $state.PendingSelectionText = ''
        $state.PendingDoubleClickSegment = $null
        $state.LookupSegments = @()
        $state.SourceLanguage = 'unknown'
        $state.CurrentSpeechText = ''
        if ($null -ne $state.SpeakButton) {
            $state.SpeakButton.Enabled = $false
        }
        $state.WordCard = $null
        Close-ResultSideCards -ResultState $state
        $errorText = Limit-DisplayText -Value (Get-ObjectProperty -InputObject $Result -Name 'error')
        if ([string]::IsNullOrWhiteSpace($errorText)) {
            $errorText = 'The host did not provide an error message.'
        }
        $display = '分析失败。' + [Environment]::NewLine + [Environment]::NewLine + $errorText.Trim()
        $state.WordRichText = ''
        $state.MeaningRichText = ''
        $state.WordEntries = @()
        $state.WordRenderEntries = @()
        $state.LookupUrl = ''
        $state.LookupCache = @{}
        $state.DictionaryLookupCache = @{}
        $state.ProgressiveLookups = @{}
        $state.ActiveLookupKey = ''
        $state.WordBody.Text = '没有可用的单词释义。'
        $state.MeaningBody.Text = '没有可用的意思拆解。'
        Set-ResultWordTags -ResultState $state -Entries @()
        $state.Body.ForeColor = $palette.Text
        $state.Body.Text = $display
        $state.Body.SelectionStart = 0
        $state.Body.SelectionLength = 0
        $state.Body.ScrollToCaret()
        Set-ResultPane -ResultState $state -Kind 'translation'
        if ([string]::IsNullOrWhiteSpace([string]$state.OriginalBody.Text)) {
            Set-ResultOriginalExpanded -State $state -Expanded $false
        }
        $state.SourceTypeBadge.Text = '错误'
        $state.SourceTypeBadge.ForeColor = $palette.Error
        $state.SourceTypeBadge.BackColor = $palette.Header
        $state.SourceTypeBadge.FillColor = [System.Drawing.Color]::FromArgb(254, 242, 242)
        $state.SourceTypeBadge.FitToText()
        $state.Status.Text = '分析失败'
        $state.Status.ForeColor = $palette.Error
        $state.SelectedOcrProvider = ''
        $state.SelectedOcrModel = ''
        $state.SelectedAnalysisProvider = ''
        $state.SelectedAnalysisModel = ''
        $state.SelectedProvider = ''
        $state.SelectedModel = ''
        $state.OcrModels = @()
        $state.AnalysisModels = @()
        $state.AvailableModels = @()
        foreach ($menuProperty in @('OcrModelMenu', 'AnalysisModelMenu')) {
            if ($null -ne $state[$menuProperty]) {
                $state[$menuProperty].Dispose()
                $state[$menuProperty] = $null
            }
        }
        $state.ModelMenu = $null
        $state.OcrModel.Text = ''
        $state.AnalysisModel.Text = ''
        $state.OcrModel.Enabled = $false
        $state.AnalysisModel.Enabled = $false
        $state.ClipboardText = $display
        $state.Copy.Enabled = $true
        $state.ResultReady = $true
        Apply-ResultInteractionSettings -ResultState $state
        Write-Log -Level WARN -Message ('Result bubble reported an error for {0}: {1}' -f $Id, $errorText)
    }
}

function Poll-PendingResults {
    $ids = @($script:ResultPending.Keys)
    foreach ($id in $ids) {
        $pending = $script:ResultPending[$id]
        if ($null -eq $pending) {
            continue
        }

        $signature = Get-FileSignature -Path $pending.ResultPath
        if ($null -eq $signature -or $signature -eq $pending.ResultSignature) {
            continue
        }

        try {
            $result = Read-Utf8JsonFile -Path $pending.ResultPath
            $pending.ResultSignature = $signature
            $script:ResultErrorSignatures.Remove($id) | Out-Null
            Update-ResultBubble -Id $id -Result $result
        } catch {
            $lastErrorSignature = $script:ResultErrorSignatures[$id]
            if ($lastErrorSignature -ne $signature) {
                Write-Log -Level WARN -Message "Unable to read result file $($pending.ResultPath)." -Exception $_.Exception
                $script:ResultErrorSignatures[$id] = $signature
            }
        }
    }
}

function Update-HotkeyConfig {
    $signature = Get-FileSignature -Path $script:ConfigPath
    if ($null -eq $signature -or $signature -eq $script:ConfigSignature) {
        return
    }

    try {
        $config = Read-Utf8JsonFile -Path $script:ConfigPath
    } catch {
        Write-Log -Level WARN -Message 'Unable to parse helper-config.json yet.' -Exception $_.Exception
        return
    }

    $configHotkey = Get-ObjectProperty -InputObject $config -Name 'hotkey'
    if (-not [string]::IsNullOrWhiteSpace([string]$configHotkey)) {
        Apply-HotkeyText -Text ([string]$configHotkey) | Out-Null
    }

    $showBubbleValue = Get-ObjectProperty -InputObject $config -Name 'showBubble'
    if ($showBubbleValue -is [bool]) {
        $script:ShowBubble = [bool]$showBubbleValue
    }
    $hoverLookupValue = Get-ObjectProperty -InputObject $config -Name 'hoverLookup'
    if ($hoverLookupValue -is [bool]) {
        $script:HoverLookupEnabled = [bool]$hoverLookupValue
    }
    $selectionLookupValue = Get-ObjectProperty -InputObject $config -Name 'selectionLookup'
    if ($selectionLookupValue -is [bool]) {
        $script:SelectionLookupEnabled = [bool]$selectionLookupValue
    }
    $fontScaleValue = Get-ObjectProperty -InputObject $config -Name 'fontScale'
    if ($fontScaleValue -is [int] -or $fontScaleValue -is [long]) {
        $fontScale = [Math]::Min(160, [Math]::Max(80, [int]$fontScaleValue))
        if ($fontScale -ne $script:ResultFontScale) {
            $script:ResultFontScale = $fontScale
        }
    }
    foreach ($resultForm in @($script:ResultWindows.Values)) {
        if ($null -ne $resultForm -and -not $resultForm.IsDisposed) {
            $resultState = $resultForm.Tag
            if ($null -ne $resultState) {
                $resultState.HoverLookupEnabled = [bool]$script:HoverLookupEnabled
                $resultState.SelectionLookupEnabled = [bool]$script:SelectionLookupEnabled
                $resultState.FontScale = [int]$script:ResultFontScale
                Apply-ResultInteractionSettings -ResultState $resultState
            }
        }
    }

    $script:ConfigSignature = $signature
}

function Update-ControlFile {
    if (-not [System.IO.File]::Exists($script:ControlPath)) {
        return
    }

    try {
        $control = Consume-Utf8JsonFile -Path $script:ControlPath
    } catch {
        Write-Log -Level WARN -Message 'Unable to consume helper-control.json.' -Exception $_.Exception
        return
    }
    if ($null -eq $control) {
        return
    }

    $action = [string](Get-ObjectProperty -InputObject $control -Name 'action')
    if ([string]::IsNullOrWhiteSpace($action)) {
        $action = [string](Get-ObjectProperty -InputObject $control -Name 'type')
    }
    if ([string]::IsNullOrWhiteSpace($action)) {
        $action = [string](Get-ObjectProperty -InputObject $control -Name 'command')
    }

    if ($action -eq 'exit' -or $action -eq 'stop' -or $action -eq 'quit') {
        Write-Log -Message 'Consumed helper-control.json exit command.'
        Request-Shutdown -Reason 'helper-control.json requested exit'
        return
    }

    if ($action -eq 'hotkey' -or $action -eq 'set-hotkey' -or -not [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty -InputObject $control -Name 'hotkey'))) {
        $controlHotkey = [string](Get-ObjectProperty -InputObject $control -Name 'hotkey')
        if (-not [string]::IsNullOrWhiteSpace($controlHotkey)) {
            Apply-HotkeyText -Text $controlHotkey | Out-Null
        }
        Write-Log -Message 'Consumed helper-control.json hotkey command.'
    }
}

function Process-ExitSentinels {
    $sentinelNames = @('helper-exit', 'exit.control', 'exit')
    $detectedNames = New-Object System.Collections.Generic.List[string]
    foreach ($name in $sentinelNames) {
        $path = Join-Path $script:StateDir $name
        if (-not [System.IO.File]::Exists($path)) {
            continue
        }

        [void]$detectedNames.Add($name)
        try {
            [System.IO.File]::Delete($path)
            Write-Log -Message "Consumed exit sentinel $name."
        } catch {
            Write-Log -Level WARN -Message "Could not delete exit sentinel $name." -Exception $_.Exception
        }
    }
    if ($detectedNames.Count -gt 0) {
        Request-Shutdown -Reason ('Exit sentinel detected: {0}' -f ($detectedNames -join ', '))
    }
}

function Process-CaptureRequest {
    if ($null -ne $script:SelectionForm -and -not $script:SelectionForm.IsDisposed) {
        return
    }

    $signature = Get-FileSignature -Path $script:CaptureRequestPath
    if ($null -eq $signature -or $signature -eq $script:CaptureRequestSignature) {
        return
    }

    try {
        $request = Read-Utf8JsonFile -Path $script:CaptureRequestPath
    } catch {
        Write-Log -Level WARN -Message 'Unable to parse capture-request.json yet.' -Exception $_.Exception
        return
    }

    $requestedId = [string](Get-ObjectProperty -InputObject $request -Name 'id')
    if (-not (Test-CaptureId -Id $requestedId)) {
        Write-Log -Level ERROR -Message "capture-request.json contains an invalid id: '$requestedId'."
        $script:CaptureRequestSignature = $signature
        return
    }

    $script:CaptureRequestSignature = $signature
    try {
        [System.IO.File]::Delete($script:CaptureRequestPath)
    } catch {
        Write-Log -Level WARN -Message 'Could not consume capture-request.json.' -Exception $_.Exception
    }

    Write-Log -Message "Host requested a screenshot with id $requestedId."
    Show-SelectionOverlay -RequestedId $requestedId | Out-Null
}

function Test-ResultClipboardText {
    param([string]$Text, [string]$LastText = '')
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $text = $Text.Trim()
    if ($text.Length -gt 64 -or $text -match '[\x00-\x1f\x7f]' -or $text -eq $LastText) { return $false }
    if ($text -match '[\./@\\]|^(?:https?://|www\.|mailto:)') { return $false }
    $letters = 0
    foreach ($character in $text.ToCharArray()) {
        if ([char]::IsLetter($character)) { $letters++ }
        elseif (-not [char]::IsDigit($character) -and $character -ne ' ' -and $character -ne '-' -and $character -ne "'") { return $false }
    }
    return ($letters -gt 0 -and $text -match '[\p{L}\p{M}]')
}

function Stop-ResultClipboardLookup {
    param([string]$Owner = '')
    foreach ($key in @($script:ClipboardPending.Keys)) {
        if ($Owner -and $Owner -ne $key) { continue }
        $request = $script:ClipboardPending[$key]
        $script:ClipboardPending.Remove($key)
        if (-not $request.Task.IsCompleted) { $request.Client.CancelAsync() }
        $request.Client.Dispose()
    }
}

function Invoke-ResultClipboardHousekeeping {
    foreach ($window in @($script:ResultWindows.Values)) {
        if ($window.IsDisposed -or -not $window.Visible) { continue }
        $state = $window.Tag
        if (-not $state.ClipboardLookupEnabled) { continue }
        $id = $state.Id
        $sequence = Get-ResultClipboardSequence
        try {
            if ($sequence -ne $state.ClipboardSequence) {
                try { $text = Read-ResultClipboardText } catch { continue }
                if ($sequence -ne (Get-ResultClipboardSequence)) { continue }
                $state.ClipboardSequence = $sequence
                Stop-ResultClipboardLookup -Owner $id
                if (-not (Test-ResultClipboardText -Text $text)) { continue }
                $text = $text.Trim()
                $language = if ($text -match '[\u3040-\u30ff]') { 'ja' }
                    elseif ($text -match '[\uac00-\ud7af]') { 'ko' }
                    elseif ($text -match '[\u3400-\u9fff]') { 'zh' } else { 'en' }
                $state.ActiveLookupKey = ''
                $payload = @{text=$text; sourceLanguage=$language; dictionaryOnly=$true} | ConvertTo-Json -Compress
                $client = New-ResultLookupClient
                try { $task = $client.UploadStringTaskAsync($script:LookupUri, 'POST', $payload) }
                catch { $client.Dispose(); throw }
                $script:ClipboardPending[$id] = @{Client=$client; Task=$task; Text=$text}
            }
            $pending = $script:ClipboardPending[$id]
            if ($null -eq $pending -or -not $pending.Task.IsCompleted) { continue }
            $text = $pending.Text
            $result = $pending.Task.GetAwaiter().GetResult() | ConvertFrom-Json
            Stop-ResultClipboardLookup -Owner $id
            if (-not $result.ok -or -not $result.dictionaryOnly) { throw 'Lookup failed' }
            if ($result.state -eq 'dictionary') {
                [void](Show-ResultWordLookupEntry -ResultState $state -Entry $result.word -Query $text -Mode 'clipboard' -SkipLog)
            } else {
                [void](Show-ResultWordLookupNotice -ResultState $state -Query $text -BodyText ('本地词典未收录“{0}”。' -f $text) -SummaryText '未收录')
            }
        } catch {
            Stop-ResultClipboardLookup -Owner $id
            [void](Show-ResultWordLookupNotice -ResultState $state -Query '' -BodyText '本地查词暂不可用，请稍后重新复制。' -SummaryText '本地查词失败')
        }
    }
}

function Invoke-Housekeeping {
    if ($script:ShuttingDown) {
        return
    }

    Update-HotkeyConfig
    Update-ControlFile
    if ($script:ShuttingDown) {
        return
    }
    Process-ExitSentinels
    if ($script:ShuttingDown) {
        return
    }
    Process-CaptureRequest
    Poll-PendingResults
    Invoke-ResultClipboardHousekeeping
}

function Request-Shutdown {
    param([string]$Reason)

    if ($script:ShuttingDown) {
        return
    }
    $script:ShuttingDown = $true
    Write-Log -Message "Shutting down: $Reason"

    try {
        Close-SelectionOverlay
        Close-AllResultBubbles
        Stop-ResultClipboardLookup

        if ($null -ne $script:HousekeepingTimer) {
            $script:HousekeepingTimer.Stop()
            $script:HousekeepingTimer.Dispose()
            $script:HousekeepingTimer = $null
        }
        if ($null -ne $script:HotkeyWindow) {
            try {
                $script:HotkeyWindow.UnregisterHotKey()
            } catch {
                Write-Log -Level WARN -Message 'Failed to unregister the global hotkey.' -Exception $_.Exception
            }
            $script:HotkeyRegistered = $false
        }
    } finally {
        if ($null -ne $script:ApplicationContext) {
            [System.Windows.Forms.Application]::ExitThread()
        }
    }
}

Write-Log -Message "Starting Windows screenshot helper with state directory $script:StateDir."
Write-Log -Message ('Windows PowerShell version: {0}' -f $PSVersionTable.PSVersion)

try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Speech

    if (-not ('DshCapture.NativeMethods' -as [type])) {
        $nativeReferences = @(
            [System.Windows.Forms.Form].Assembly.Location,
            [System.Drawing.Bitmap].Assembly.Location
        )
        Add-Type -ReferencedAssemblies $nativeReferences -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace DshCapture
{
    public sealed class LookupClient : System.Net.WebClient
    {
        protected override System.Net.WebRequest GetWebRequest(Uri address)
        {
            var request = (System.Net.HttpWebRequest)base.GetWebRequest(address);
            request.AllowAutoRedirect = false;
            return request;
        }
    }

    public static class NativeMethods
    {
        [DllImport("user32.dll")]
        public static extern uint GetClipboardSequenceNumber();
        private const int SM_XVIRTUALSCREEN = 76;
        private const int SM_YVIRTUALSCREEN = 77;
        private const int SM_CXVIRTUALSCREEN = 78;
        private const int SM_CYVIRTUALSCREEN = 79;

        [StructLayout(LayoutKind.Sequential)]
        private struct NativeScreenPoint
        {
            public int X;
            public int Y;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern int GetSystemMetrics(int index);

        [DllImport("user32.dll")]
        private static extern IntPtr MonitorFromPoint(
            NativeScreenPoint point,
            uint flags
        );

        [DllImport("shcore.dll")]
        private static extern int GetDpiForMonitor(
            IntPtr monitor,
            int dpiType,
            out uint dpiX,
            out uint dpiY
        );

        public static uint GetDpiForPoint(int x, int y)
        {
            const uint MONITOR_DEFAULTTONEAREST = 2;
            const int MDT_EFFECTIVE_DPI = 0;
            NativeScreenPoint point = new NativeScreenPoint();
            point.X = x;
            point.Y = y;
            IntPtr monitor = MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST);
            if (monitor == IntPtr.Zero) return 0;
            uint dpiX;
            uint dpiY;
            if (GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, out dpiX, out dpiY) != 0)
            {
                return 0;
            }
            return dpiX;
        }

        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr window);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetWindowPos(
            IntPtr window,
            IntPtr insertAfter,
            int x,
            int y,
            int width,
            int height,
            uint flags
        );

        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr window, int command);

        [DllImport("user32.dll")]
        public static extern bool ShowScrollBar(IntPtr window, int bar, bool show);

        [DllImport("user32.dll")]
        public static extern uint GetDpiForWindow(IntPtr window);

        [DllImport("user32.dll")]
        public static extern IntPtr SetCapture(IntPtr window);

        [DllImport("user32.dll")]
        public static extern bool ReleaseCapture();

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        public static extern IntPtr SendMessage(IntPtr window, int message, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        private static extern IntPtr SendMessage(
            IntPtr window,
            int message,
            IntPtr wParam,
            ref NativeScreenPoint point
        );

        public static Point GetRichTextScrollPosition(IntPtr window)
        {
            const int EM_GETSCROLLPOS = 0x04DD;
            NativeScreenPoint point = new NativeScreenPoint();
            SendMessage(window, EM_GETSCROLLPOS, IntPtr.Zero, ref point);
            return new Point(point.X, point.Y);
        }

        public static void SetRichTextScrollPosition(IntPtr window, int x, int y)
        {
            const int EM_SETSCROLLPOS = 0x04DE;
            NativeScreenPoint point = new NativeScreenPoint();
            point.X = x;
            point.Y = y;
            SendMessage(window, EM_SETSCROLLPOS, IntPtr.Zero, ref point);
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool RegisterHotKey(IntPtr window, int id, int modifiers, int virtualKey);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool UnregisterHotKey(IntPtr window, int id);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("shcore.dll", SetLastError = true)]
        public static extern int SetProcessDpiAwareness(int awareness);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetProcessDPIAware();

        public static Rectangle GetVirtualScreenBounds()
        {
            int x = GetSystemMetrics(SM_XVIRTUALSCREEN);
            int y = GetSystemMetrics(SM_YVIRTUALSCREEN);
            int width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
            int height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            return new Rectangle(x, y, width, height);
        }
    }

    public sealed class CaptureSelectionEventArgs : EventArgs
    {
        public Rectangle Rectangle { get; private set; }

        public CaptureSelectionEventArgs(Rectangle rectangle)
        {
            Rectangle = rectangle;
        }
    }

    public sealed class CaptureOverlayForm : Form
    {
        private const int WM_KEYDOWN = 0x0100;
        private const int WM_LBUTTONDOWN = 0x0201;
        private const int WM_LBUTTONUP = 0x0202;
        private const int WM_MOUSEMOVE = 0x0200;
        private const int WM_RBUTTONUP = 0x0205;
        private const int VK_ESCAPE = 0x1B;

        private readonly Bitmap background;
        private Point startPoint;
        private Point currentPoint;
        private bool selecting;
        private bool terminalEventQueued;

        public event EventHandler<CaptureSelectionEventArgs> SelectionCompleted;
        public event EventHandler SelectionCancelled;

        public Rectangle Selection { get; private set; }
        public Bitmap Background { get { return background; } }

        public CaptureOverlayForm(Bitmap backgroundBitmap, Rectangle bounds)
        {
            if (backgroundBitmap == null)
            {
                throw new ArgumentNullException("backgroundBitmap");
            }

            background = backgroundBitmap;
            Text = "DSH 截图翻译";
            AccessibleName = "DSH 截图翻译选区";
            AccessibleDescription = "拖动鼠标框选要翻译的区域，右键或 Escape 取消。";
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            Bounds = bounds;
            TopMost = true;
            ShowInTaskbar = false;
            KeyPreview = true;
            AutoScaleMode = AutoScaleMode.None;
            Cursor = Cursors.Cross;
            BackColor = Color.Black;
            Selection = Rectangle.Empty;

            DoubleBuffered = true;
            SetStyle(
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.UserPaint,
                true
            );
            UpdateStyles();
        }

        private Point ClampPoint(Point point)
        {
            int x = Math.Max(0, Math.Min(background.Width, point.X));
            int y = Math.Max(0, Math.Min(background.Height, point.Y));
            return new Point(x, y);
        }

        private static Point PointFromLParam(IntPtr lParam)
        {
            long raw = lParam.ToInt64();
            int x = unchecked((short)(raw & 0xFFFF));
            int y = unchecked((short)((raw >> 16) & 0xFFFF));
            return new Point(x, y);
        }

        private void UpdateSelection(Point point)
        {
            currentPoint = ClampPoint(point);
            int left = Math.Min(startPoint.X, currentPoint.X);
            int top = Math.Min(startPoint.Y, currentPoint.Y);
            int right = Math.Max(startPoint.X, currentPoint.X);
            int bottom = Math.Max(startPoint.Y, currentPoint.Y);
            Selection = Rectangle.FromLTRB(left, top, right, bottom);
            Invalidate();
        }

        private void QueueCancelled()
        {
            if (terminalEventQueued)
            {
                return;
            }
            terminalEventQueued = true;
            selecting = false;
            NativeMethods.ReleaseCapture();
            try
            {
                BeginInvoke((MethodInvoker)delegate
                {
                    EventHandler handler = SelectionCancelled;
                    if (handler != null)
                    {
                        handler(this, EventArgs.Empty);
                    }
                });
            }
            catch (InvalidOperationException)
            {
                // The window is already closing.
            }
        }

        private void QueueCompleted(Rectangle rectangle)
        {
            if (terminalEventQueued)
            {
                return;
            }
            terminalEventQueued = true;
            selecting = false;
            NativeMethods.ReleaseCapture();
            try
            {
                BeginInvoke((MethodInvoker)delegate
                {
                    EventHandler<CaptureSelectionEventArgs> handler = SelectionCompleted;
                    if (handler != null)
                    {
                        handler(this, new CaptureSelectionEventArgs(rectangle));
                    }
                });
            }
            catch (InvalidOperationException)
            {
                // The window is already closing.
            }
        }

        protected override void WndProc(ref Message message)
        {
            if (message.Msg == WM_LBUTTONDOWN && !terminalEventQueued)
            {
                startPoint = ClampPoint(PointFromLParam(message.LParam));
                currentPoint = startPoint;
                Selection = Rectangle.Empty;
                selecting = true;
                NativeMethods.SetCapture(Handle);
                Invalidate();
                message.Result = IntPtr.Zero;
                return;
            }

            if (message.Msg == WM_MOUSEMOVE && selecting)
            {
                UpdateSelection(PointFromLParam(message.LParam));
                message.Result = IntPtr.Zero;
                return;
            }

            if (message.Msg == WM_LBUTTONUP && selecting)
            {
                UpdateSelection(PointFromLParam(message.LParam));
                Rectangle rectangle = Selection;
                selecting = false;
                if (rectangle.Width < 3 || rectangle.Height < 3)
                {
                    QueueCancelled();
                }
                else
                {
                    QueueCompleted(rectangle);
                }
                message.Result = IntPtr.Zero;
                return;
            }

            if (message.Msg == WM_RBUTTONUP)
            {
                QueueCancelled();
                message.Result = IntPtr.Zero;
                return;
            }

            if (message.Msg == WM_KEYDOWN && message.WParam.ToInt32() == VK_ESCAPE)
            {
                QueueCancelled();
                message.Result = IntPtr.Zero;
                return;
            }

            base.WndProc(ref message);
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            Graphics graphics = eventArgs.Graphics;
            graphics.DrawImageUnscaled(background, 0, 0);

            using (SolidBrush mask = new SolidBrush(Color.FromArgb(125, 0, 0, 0)))
            {
                graphics.FillRectangle(mask, new Rectangle(0, 0, background.Width, background.Height));
            }

            if (Selection.Width > 0 && Selection.Height > 0)
            {
                graphics.DrawImage(background, Selection, Selection, GraphicsUnit.Pixel);
                using (Pen pen = new Pen(Color.DodgerBlue, 2))
                {
                    graphics.DrawRectangle(
                        pen,
                        Selection.Left,
                        Selection.Top,
                        Math.Max(0, Selection.Width - 1),
                        Math.Max(0, Selection.Height - 1)
                    );
                }

                using (Font font = new Font("Segoe UI", 9, FontStyle.Bold))
                using (SolidBrush badge = new SolidBrush(Color.FromArgb(215, 20, 87, 155)))
                using (SolidBrush textBrush = new SolidBrush(Color.White))
                {
                    string label = Selection.Width.ToString() + " x " + Selection.Height.ToString();
                    SizeF size = graphics.MeasureString(label, font);
                    int badgeX = Selection.Left;
                    int badgeY = Selection.Top - (int)Math.Ceiling(size.Height) - 5;
                    if (badgeY < 0)
                    {
                        badgeY = Selection.Top + 5;
                    }
                    int badgeWidth = (int)Math.Ceiling(size.Width) + 10;
                    int badgeHeight = (int)Math.Ceiling(size.Height) + 4;
                    int radius = Math.Max(5, badgeHeight / 2);
                    using (GraphicsPath badgePath = new GraphicsPath())
                    {
                        float diameter = radius * 2.0f;
                        badgePath.AddArc(badgeX, badgeY, diameter, diameter, 180.0f, 90.0f);
                        badgePath.AddArc(badgeX + badgeWidth - diameter, badgeY, diameter, diameter, 270.0f, 90.0f);
                        badgePath.AddArc(
                            badgeX + badgeWidth - diameter,
                            badgeY + badgeHeight - diameter,
                            diameter,
                            diameter,
                            0.0f,
                            90.0f
                        );
                        badgePath.AddArc(
                            badgeX,
                            badgeY + badgeHeight - diameter,
                            diameter,
                            diameter,
                            90.0f,
                            90.0f
                        );
                        badgePath.CloseFigure();
                        graphics.FillPath(badge, badgePath);
                    }
                    graphics.DrawString(label, font, textBrush, badgeX + 5, badgeY + 2);
                }
            }
            else
            {
                using (Font font = new Font("Segoe UI", 11, FontStyle.Bold))
                using (SolidBrush brush = new SolidBrush(Color.White))
                {
                    string hint = "拖动框选要翻译的区域 · 右键或 Esc 取消";
                    SizeF size = graphics.MeasureString(hint, font);
                    float hintX = (background.Width - size.Width) / 2.0f;
                    float hintY = Math.Max(28.0f, (background.Height / 2.0f) - size.Height - 20.0f);
                    graphics.DrawString(hint, font, brush, hintX, hintY);
                }
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing && background != null)
            {
                background.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class ResultOriginalTextBox : RichTextBox
    {
        private readonly Timer doubleClickTimer;

        public event EventHandler NativeDoubleClickCompleted;

        public ResultOriginalTextBox()
        {
            doubleClickTimer = new Timer();
            doubleClickTimer.Interval = 90;
            doubleClickTimer.Tick += delegate
            {
                doubleClickTimer.Stop();
                EventHandler handler = NativeDoubleClickCompleted;
                if (handler != null)
                {
                    handler(this, EventArgs.Empty);
                }
            };
        }

        protected override void OnMouseDoubleClick(MouseEventArgs eventArgs)
        {
            base.OnMouseDoubleClick(eventArgs);
            doubleClickTimer.Stop();
            doubleClickTimer.Start();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing && doubleClickTimer != null)
            {
                doubleClickTimer.Stop();
                doubleClickTimer.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    public sealed class ResultBubbleForm : Form
    {
        private const int WM_KEYDOWN = 0x0100;
        private const int WM_NCHITTEST = 0x0084;
        private const int WM_ENTERSIZEMOVE = 0x0231;
        private const int WM_EXITSIZEMOVE = 0x0232;
        private const int VK_ESCAPE = 0x1B;
        private const int CS_DROPSHADOW = 0x00020000;
        private const int HTCLIENT = 1;
        private const int HTLEFT = 10;
        private const int HTRIGHT = 11;
        private const int HTTOP = 12;
        private const int HTTOPLEFT = 13;
        private const int HTTOPRIGHT = 14;
        private const int HTBOTTOM = 15;
        private const int HTBOTTOMLEFT = 16;
        private const int HTBOTTOMRIGHT = 17;
        private const int ResizeBorderWidth = 7;
        private float cornerRadius = 10.0f;
        private Color cardBorderColor = Color.FromArgb(220, 229, 240);
        private bool resizeEnabled = true;
        private bool userWindowMoveActive = false;

        public event EventHandler UserResizeCompleted;

        public ResultBubbleForm()
        {
            BackColor = Color.White;
            DoubleBuffered = true;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            UpdateStyles();
        }

        public Color CardBorderColor
        {
            get { return cardBorderColor; }
            set { cardBorderColor = value; Invalidate(); }
        }

        public bool ResizeEnabled
        {
            get { return resizeEnabled; }
            set { resizeEnabled = value; }
        }

        public float CornerRadius
        {
            get { return cornerRadius; }
            set
            {
                cornerRadius = Math.Max(0.0f, value);
                ApplyRoundedRegion();
                Invalidate();
            }
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams parameters = base.CreateParams;
                parameters.ClassStyle |= CS_DROPSHADOW;
                return parameters;
            }
        }

        private static GraphicsPath CreateRoundedPath(RectangleF rectangle, float radius)
        {
            float diameter = radius * 2.0f;
            GraphicsPath path = new GraphicsPath();
            path.AddArc(rectangle.Left, rectangle.Top, diameter, diameter, 180.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Top, diameter, diameter, 270.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Bottom - diameter, diameter, diameter, 0.0f, 90.0f);
            path.AddArc(rectangle.Left, rectangle.Bottom - diameter, diameter, diameter, 90.0f, 90.0f);
            path.CloseFigure();
            return path;
        }

        private void ApplyRoundedRegion()
        {
            if (IsDisposed || Width <= 0 || Height <= 0) return;
            if (WindowState == FormWindowState.Maximized)
            {
                Region previous = Region;
                Region = null;
                if (previous != null) previous.Dispose();
                return;
            }
            using (GraphicsPath path = CreateRoundedPath(new RectangleF(0.0f, 0.0f, Width, Height), cornerRadius))
            {
                Region previous = Region;
                Region = new Region(path);
                if (previous != null) previous.Dispose();
            }
        }

        private int GetResizeHitTest(IntPtr lParam)
        {
            long rawPoint = lParam.ToInt64();
            int screenX = unchecked((short)(rawPoint & 0xFFFF));
            int screenY = unchecked((short)((rawPoint >> 16) & 0xFFFF));
            Point clientPoint = PointToClient(new Point(screenX, screenY));
            int width = ClientSize.Width;
            int height = ClientSize.Height;

            bool onLeft = clientPoint.X >= 0 && clientPoint.X < ResizeBorderWidth;
            bool onRight = clientPoint.X < width && clientPoint.X >= width - ResizeBorderWidth;
            bool onTop = clientPoint.Y >= 0 && clientPoint.Y < ResizeBorderWidth;
            bool onBottom = clientPoint.Y < height && clientPoint.Y >= height - ResizeBorderWidth;

            if (onTop && onLeft) return HTTOPLEFT;
            if (onTop && onRight) return HTTOPRIGHT;
            if (onBottom && onLeft) return HTBOTTOMLEFT;
            if (onBottom && onRight) return HTBOTTOMRIGHT;
            if (onLeft) return HTLEFT;
            if (onRight) return HTRIGHT;
            if (onTop) return HTTOP;
            if (onBottom) return HTBOTTOM;
            return HTCLIENT;
        }

        protected override void OnResize(EventArgs eventArgs)
        {
            base.OnResize(eventArgs);
            ApplyRoundedRegion();
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            base.OnPaint(eventArgs);
            eventArgs.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            RectangleF bounds = new RectangleF(0.75f, 0.75f, Width - 1.5f, Height - 1.5f);
            using (GraphicsPath path = CreateRoundedPath(bounds, Math.Max(0.5f, cornerRadius - 0.75f)))
            using (Pen border = new Pen(cardBorderColor, 1.0f))
            {
                eventArgs.Graphics.DrawPath(border, path);
            }

            if (resizeEnabled)
            {
                using (Pen grip = new Pen(Color.FromArgb(160, cardBorderColor), 1.0f))
                {
                    for (int offset = 2; offset <= 6; offset += 2)
                    {
                        eventArgs.Graphics.DrawLine(
                            grip,
                            Width - offset - 1,
                            Height - 2,
                            Width - 2,
                            Height - offset - 1
                        );
                    }
                }
            }
        }

        protected override void WndProc(ref Message message)
        {
            if (message.Msg == WM_ENTERSIZEMOVE && resizeEnabled &&
                WindowState == FormWindowState.Normal)
            {
                userWindowMoveActive = true;
            }
            bool notifyResizeCompleted = message.Msg == WM_EXITSIZEMOVE &&
                userWindowMoveActive && resizeEnabled &&
                WindowState == FormWindowState.Normal;
            if (message.Msg == WM_EXITSIZEMOVE)
            {
                userWindowMoveActive = false;
            }
            if (message.Msg == WM_NCHITTEST && resizeEnabled &&
                WindowState == FormWindowState.Normal)
            {
                int resizeHit = GetResizeHitTest(message.LParam);
                if (resizeHit != HTCLIENT)
                {
                    message.Result = new IntPtr(resizeHit);
                    return;
                }
            }

            if (message.Msg == WM_KEYDOWN && message.WParam.ToInt32() == VK_ESCAPE)
            {
                message.Result = IntPtr.Zero;
                try
                {
                    BeginInvoke((MethodInvoker)delegate { Close(); });
                }
                catch (InvalidOperationException)
                {
                    // The window is already closing or its handle is unavailable.
                }
                return;
            }
            base.WndProc(ref message);
            if (notifyResizeCompleted && !IsDisposed)
            {
                EventHandler handler = UserResizeCompleted;
                if (handler != null) handler(this, EventArgs.Empty);
            }
        }
    }

    public class ResultRoundedPanel : Panel
    {
        private Color fillColor = Color.White;
        private Color borderColor = Color.FromArgb(220, 229, 240);
        private int cornerRadius = 12;

        public Color FillColor
        {
            get { return fillColor; }
            set { fillColor = value; Invalidate(); }
        }

        public Color BorderColor
        {
            get { return borderColor; }
            set { borderColor = value; Invalidate(); }
        }

        public int CornerRadius
        {
            get { return cornerRadius; }
            set { cornerRadius = Math.Max(0, value); ApplyRegion(); Invalidate(); }
        }

        public ResultRoundedPanel()
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true
            );
        }

        private static GraphicsPath CreateRoundedPath(RectangleF rectangle, float radius)
        {
            float diameter = Math.Max(0.5f, radius * 2.0f);
            GraphicsPath path = new GraphicsPath();
            path.AddArc(rectangle.Left, rectangle.Top, diameter, diameter, 180.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Top, diameter, diameter, 270.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Bottom - diameter, diameter, diameter, 0.0f, 90.0f);
            path.AddArc(rectangle.Left, rectangle.Bottom - diameter, diameter, diameter, 90.0f, 90.0f);
            path.CloseFigure();
            return path;
        }

        private void ApplyRegion()
        {
            if (Width <= 0 || Height <= 0) return;
            using (GraphicsPath path = CreateRoundedPath(
                new RectangleF(0.0f, 0.0f, Width, Height),
                CornerRadius
            ))
            {
                Region previous = Region;
                Region = new Region(path);
                if (previous != null) previous.Dispose();
            }
        }

        protected override void OnResize(EventArgs eventArgs)
        {
            ApplyRegion();
            base.OnResize(eventArgs);
        }

        protected override void OnPaintBackground(PaintEventArgs eventArgs)
        {
            eventArgs.Graphics.Clear(Parent != null ? Parent.BackColor : BackColor);
            eventArgs.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            RectangleF bounds = new RectangleF(0.0f, 0.0f, Width, Height);
            using (GraphicsPath path = CreateRoundedPath(bounds, CornerRadius))
            using (SolidBrush fill = new SolidBrush(FillColor))
            {
                eventArgs.Graphics.FillPath(fill, path);
            }
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            base.OnPaint(eventArgs);
            eventArgs.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            RectangleF bounds = new RectangleF(0.5f, 0.5f, Width - 1.0f, Height - 1.0f);
            using (GraphicsPath path = CreateRoundedPath(bounds, CornerRadius))
            using (Pen border = new Pen(BorderColor, 1.0f))
            {
                eventArgs.Graphics.DrawPath(border, path);
            }
        }
    }

    public class ResultPillButton : Button
    {
        protected bool hovered;
        protected bool pressed;

        public int CornerRadius { get; set; }
        public Color FillColor { get; set; }
        public Color HoverFillColor { get; set; }
        public Color PressedFillColor { get; set; }
        public Color OutlineColor { get; set; }
        public Color CaptionColor { get; set; }
        public Color HoverCaptionColor { get; set; }
        public Color PressedCaptionColor { get; set; }
        public bool ShowFocusRing { get; set; }
        public bool LeftAlignText { get; set; }

        public ResultPillButton()
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true
            );
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            CornerRadius = 9;
            FillColor = Color.White;
            HoverFillColor = Color.FromArgb(243, 246, 250);
            PressedFillColor = Color.FromArgb(232, 238, 246);
            OutlineColor = Color.Transparent;
            CaptionColor = Color.FromArgb(78, 89, 104);
            HoverCaptionColor = Color.Empty;
            PressedCaptionColor = Color.Empty;
            ShowFocusRing = true;
            UseVisualStyleBackColor = false;
            TabStop = true;
        }

        protected static GraphicsPath CreateRoundedPath(RectangleF rectangle, float radius)
        {
            float diameter = Math.Max(0.5f, radius * 2.0f);
            GraphicsPath path = new GraphicsPath();
            path.AddArc(rectangle.Left, rectangle.Top, diameter, diameter, 180.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Top, diameter, diameter, 270.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Bottom - diameter, diameter, diameter, 0.0f, 90.0f);
            path.AddArc(rectangle.Left, rectangle.Bottom - diameter, diameter, diameter, 90.0f, 90.0f);
            path.CloseFigure();
            return path;
        }

        protected override void OnMouseEnter(EventArgs eventArgs)
        {
            hovered = true;
            Invalidate();
            base.OnMouseEnter(eventArgs);
        }

        protected override void OnMouseLeave(EventArgs eventArgs)
        {
            hovered = false;
            pressed = false;
            Invalidate();
            base.OnMouseLeave(eventArgs);
        }

        protected override void OnMouseDown(MouseEventArgs eventArgs)
        {
            if (eventArgs.Button == MouseButtons.Left) pressed = true;
            Invalidate();
            base.OnMouseDown(eventArgs);
        }

        protected override void OnMouseUp(MouseEventArgs eventArgs)
        {
            pressed = false;
            Invalidate();
            base.OnMouseUp(eventArgs);
        }

        protected void PaintPillSurface(Graphics graphics)
        {
            graphics.Clear(BackColor);
            graphics.SmoothingMode = SmoothingMode.AntiAlias;

            float inset = OutlineColor.A > 0 ? 0.75f : 0.0f;
            RectangleF bounds = new RectangleF(
                inset,
                inset,
                Math.Max(1.0f, Width - (inset * 2.0f)),
                Math.Max(1.0f, Height - (inset * 2.0f))
            );
            Color fill = Enabled
                ? (pressed ? PressedFillColor : (hovered ? HoverFillColor : FillColor))
                : Color.FromArgb(238, 241, 245);
            using (GraphicsPath path = CreateRoundedPath(bounds, CornerRadius))
            using (SolidBrush fillBrush = new SolidBrush(fill))
            {
                graphics.FillPath(fillBrush, path);
                if (OutlineColor.A > 0)
                {
                    using (Pen outline = new Pen(OutlineColor, 1.0f))
                    {
                        graphics.DrawPath(outline, path);
                    }
                }
                else if (Focused && Enabled && ShowFocusRing)
                {
                    using (Pen focus = new Pen(Color.FromArgb(115, CaptionColor), 1.0f))
                    {
                        graphics.DrawPath(focus, path);
                    }
                }
            }
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            Graphics graphics = eventArgs.Graphics;
            PaintPillSurface(graphics);

            Color textColor = Enabled ? CaptionColor : Color.FromArgb(160, 169, 181);
            Rectangle textBounds = LeftAlignText
                ? new Rectangle(10, 0, Math.Max(0, Width - 20), Height)
                : ClientRectangle;
            TextFormatFlags textFlags =
                (LeftAlignText ? TextFormatFlags.Left : TextFormatFlags.HorizontalCenter) |
                TextFormatFlags.VerticalCenter |
                TextFormatFlags.SingleLine |
                TextFormatFlags.EndEllipsis |
                TextFormatFlags.NoPadding;
            TextRenderer.DrawText(
                graphics,
                Text,
                Font,
                textBounds,
                textColor,
                textFlags
            );
        }
    }

    public class ResultImageButton : ResultPillButton
    {
        public ResultImageButton()
        {
            AccessibleRole = AccessibleRole.PushButton;
            ShowFocusRing = true;
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            Graphics graphics = eventArgs.Graphics;
            PaintPillSurface(graphics);
            if (Image == null) return;

            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
            graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
            Rectangle destination = new Rectangle(2, 2, Math.Max(1, Width - 4), Math.Max(1, Height - 4));
            graphics.DrawImage(Image, destination);

            if (Focused && ShowFocusRing)
            {
                using (Pen focus = new Pen(Color.FromArgb(90, Color.Black), 2.0f))
                {
                    graphics.DrawEllipse(focus, 1.5f, 1.5f, Width - 4.0f, Height - 4.0f);
                }
            }
        }
    }

    public class ResultIconButton : ResultPillButton
    {
        public string IconKind { get; set; }

        public ResultIconButton()
        {
            IconKind = "close";
            ShowFocusRing = false;
            AccessibleRole = AccessibleRole.PushButton;
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            Graphics graphics = eventArgs.Graphics;
            PaintPillSurface(graphics);
            graphics.SmoothingMode = SmoothingMode.AntiAlias;

            Color iconColor = Enabled
                ? (pressed && PressedCaptionColor.A > 0
                    ? PressedCaptionColor
                    : (hovered && HoverCaptionColor.A > 0 ? HoverCaptionColor : CaptionColor))
                : Color.FromArgb(160, 169, 181);
            float centerX = Width / 2.0f;
            float centerY = Height / 2.0f;
            using (Pen iconPen = new Pen(iconColor, 1.9f))
            {
                iconPen.StartCap = LineCap.Round;
                iconPen.EndCap = LineCap.Round;

                if (string.Equals(IconKind, "speaker", StringComparison.OrdinalIgnoreCase))
                {
                    float size = Math.Min(Width, Height) * 0.42f;
                    float left = centerX - size * 0.55f;
                    float top = centerY - size * 0.30f;
                    float boxWidth = size * 0.30f;
                    float boxHeight = size * 0.60f;
                    using (SolidBrush speakerBrush = new SolidBrush(iconColor))
                    {
                        graphics.FillRectangle(
                            speakerBrush,
                            left,
                            top,
                            boxWidth,
                            boxHeight
                        );
                        graphics.FillPolygon(
                            speakerBrush,
                            new PointF[]
                            {
                                new PointF(left + boxWidth, centerY - size * 0.12f),
                                new PointF(left + size * 0.58f, centerY - size * 0.48f),
                                new PointF(left + size * 0.58f, centerY + size * 0.48f),
                                new PointF(left + boxWidth, centerY + size * 0.12f)
                            }
                        );
                    }
                    graphics.DrawArc(
                        iconPen,
                        centerX - size * 0.12f,
                        centerY - size * 0.40f,
                        size * 0.56f,
                        size * 0.80f,
                        -52.0f,
                        104.0f
                    );
                    graphics.DrawArc(
                        iconPen,
                        centerX + size * 0.04f,
                        centerY - size * 0.64f,
                        size * 0.82f,
                        size * 1.28f,
                        -45.0f,
                        90.0f
                    );
                }
                else if (string.Equals(IconKind, "gear", StringComparison.OrdinalIgnoreCase))
                {
                    float ringRadius = Math.Min(Width, Height) * 0.23f;
                    float toothInner = ringRadius * 1.12f;
                    float toothOuter = ringRadius * 1.55f;
                    for (int index = 0; index < 8; index++)
                    {
                        double angle = (Math.PI / 4.0) * index;
                        float innerX = centerX + (float)(Math.Cos(angle) * toothInner);
                        float innerY = centerY + (float)(Math.Sin(angle) * toothInner);
                        float outerX = centerX + (float)(Math.Cos(angle) * toothOuter);
                        float outerY = centerY + (float)(Math.Sin(angle) * toothOuter);
                        graphics.DrawLine(iconPen, innerX, innerY, outerX, outerY);
                    }
                    graphics.DrawEllipse(
                        iconPen,
                        centerX - ringRadius,
                        centerY - ringRadius,
                        ringRadius * 2.0f,
                        ringRadius * 2.0f
                    );
                    float hubRadius = ringRadius * 0.38f;
                    graphics.DrawEllipse(
                        iconPen,
                        centerX - hubRadius,
                        centerY - hubRadius,
                        hubRadius * 2.0f,
                        hubRadius * 2.0f
                    );
                }
                else if (string.Equals(IconKind, "minimize", StringComparison.OrdinalIgnoreCase))
                {
                    float halfWidth = Math.Min(Width, Height) * 0.20f;
                    graphics.DrawLine(
                        iconPen,
                        centerX - halfWidth,
                        centerY,
                        centerX + halfWidth,
                        centerY
                    );
                }
                else if (string.Equals(IconKind, "maximize", StringComparison.OrdinalIgnoreCase))
                {
                    float halfSize = Math.Min(Width, Height) * 0.155f;
                    using (Pen squarePen = new Pen(iconColor, 1.45f))
                    {
                        graphics.DrawRectangle(
                            squarePen,
                            centerX - halfSize,
                            centerY - halfSize,
                            halfSize * 2.0f,
                            halfSize * 2.0f
                        );
                    }
                }
                else if (string.Equals(IconKind, "restore", StringComparison.OrdinalIgnoreCase))
                {
                    float halfSize = Math.Min(Width, Height) * 0.135f;
                    float offset = halfSize * 0.72f;
                    using (Pen squarePen = new Pen(iconColor, 1.35f))
                    {
                        graphics.DrawRectangle(
                            squarePen,
                            centerX - halfSize,
                            centerY - halfSize,
                            halfSize * 1.65f,
                            halfSize * 1.65f
                        );
                        graphics.DrawRectangle(
                            squarePen,
                            centerX - halfSize + offset,
                            centerY - halfSize + offset,
                            halfSize * 1.65f,
                            halfSize * 1.65f
                        );
                    }
                }
                else
                {
                    float crossRadius = Math.Min(Width, Height) * 0.20f;
                    graphics.DrawLine(
                        iconPen,
                        centerX - crossRadius,
                        centerY - crossRadius,
                        centerX + crossRadius,
                        centerY + crossRadius
                    );
                    graphics.DrawLine(
                        iconPen,
                        centerX + crossRadius,
                        centerY - crossRadius,
                        centerX - crossRadius,
                        centerY + crossRadius
                    );
                }
            }
        }
    }

    public class ResultPillTag : Control
    {
        private Color fillColor = Color.FromArgb(35, 112, 232);

        public ResultPillTag()
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true
            );
            Font = new Font("Segoe UI Semibold", 8.5f, FontStyle.Regular);
            ForeColor = Color.White;
            BackColor = Color.White;
            Height = 24;
            Margin = new Padding(4, 0, 0, 0);
            AccessibleRole = AccessibleRole.StaticText;
        }

        public Color FillColor
        {
            get { return fillColor; }
            set { fillColor = value; Invalidate(); }
        }

        public void FitToText()
        {
            Size textSize = TextRenderer.MeasureText(
                Text,
                Font,
                new Size(4096, 4096),
                TextFormatFlags.SingleLine | TextFormatFlags.NoPadding
            );
            Width = Math.Max(42, textSize.Width + 22);
            Height = Math.Max(24, textSize.Height + 8);
        }

        private static GraphicsPath CreateRoundedPath(RectangleF rectangle, float radius)
        {
            float diameter = Math.Max(0.5f, radius * 2.0f);
            GraphicsPath path = new GraphicsPath();
            path.AddArc(rectangle.Left, rectangle.Top, diameter, diameter, 180.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Top, diameter, diameter, 270.0f, 90.0f);
            path.AddArc(rectangle.Right - diameter, rectangle.Bottom - diameter, diameter, diameter, 0.0f, 90.0f);
            path.AddArc(rectangle.Left, rectangle.Bottom - diameter, diameter, diameter, 90.0f, 90.0f);
            path.CloseFigure();
            return path;
        }

        protected override void OnTextChanged(EventArgs eventArgs)
        {
            FitToText();
            base.OnTextChanged(eventArgs);
        }

        protected override void OnFontChanged(EventArgs eventArgs)
        {
            FitToText();
            base.OnFontChanged(eventArgs);
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            Graphics graphics = eventArgs.Graphics;
            graphics.Clear(BackColor);
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            RectangleF bounds = new RectangleF(0.0f, 0.0f, Width, Height);
            using (GraphicsPath path = CreateRoundedPath(bounds, Height / 2.0f))
            using (SolidBrush fill = new SolidBrush(FillColor))
            {
                graphics.FillPath(fill, path);
            }
            TextRenderer.DrawText(
                graphics,
                Text,
                Font,
                ClientRectangle,
                ForeColor,
                TextFormatFlags.HorizontalCenter |
                TextFormatFlags.VerticalCenter |
                TextFormatFlags.SingleLine |
                TextFormatFlags.NoPadding
            );
        }
    }

    public class ResultToggleSwitch : Control
    {
        private bool checkedValue;
        private bool hovered;

        public Color TrackOnColor { get; set; }
        public Color TrackOffColor { get; set; }

        public event EventHandler CheckedChanged;

        public bool Checked
        {
            get { return checkedValue; }
            set
            {
                if (checkedValue == value) return;
                checkedValue = value;
                Invalidate();
                OnCheckedChanged(EventArgs.Empty);
            }
        }

        public ResultToggleSwitch()
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer,
                true
            );
            TrackOnColor = Color.FromArgb(52, 199, 89);
            TrackOffColor = Color.FromArgb(196, 201, 209);
            Size = new Size(44, 24);
            TabStop = true;
            Cursor = Cursors.Hand;
            AccessibleRole = AccessibleRole.CheckButton;
        }

        protected virtual void OnCheckedChanged(EventArgs eventArgs)
        {
            EventHandler handler = CheckedChanged;
            if (handler != null) handler(this, eventArgs);
        }

        protected override void OnClick(EventArgs eventArgs)
        {
            base.OnClick(eventArgs);
            if (Enabled) Checked = !Checked;
        }

        protected override void WndProc(ref Message message)
        {
            if (message.Msg == 0x00F5 && Enabled)
            {
                Checked = !Checked;
                return;
            }
            base.WndProc(ref message);
        }

        protected override void OnKeyDown(KeyEventArgs eventArgs)
        {
            if (eventArgs.KeyCode == Keys.Space || eventArgs.KeyCode == Keys.Enter)
            {
                eventArgs.Handled = true;
                eventArgs.SuppressKeyPress = true;
                Checked = !Checked;
                return;
            }
            base.OnKeyDown(eventArgs);
        }

        protected override void OnMouseEnter(EventArgs eventArgs)
        {
            hovered = true;
            Invalidate();
            base.OnMouseEnter(eventArgs);
        }

        protected override void OnMouseLeave(EventArgs eventArgs)
        {
            hovered = false;
            Invalidate();
            base.OnMouseLeave(eventArgs);
        }

        protected override void OnPaint(PaintEventArgs eventArgs)
        {
            eventArgs.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle track = new Rectangle(1, 3, Width - 2, Height - 6);
            Color trackColor = Enabled
                ? (Checked ? TrackOnColor : TrackOffColor)
                : Color.FromArgb(210, 214, 220);
            using (GraphicsPath path = CreateRoundedPath(track, track.Height / 2.0f))
            using (SolidBrush trackBrush = new SolidBrush(trackColor))
            {
                eventArgs.Graphics.FillPath(trackBrush, path);
                if (hovered && Enabled)
                {
                    using (Pen hoverPen = new Pen(Color.FromArgb(70, Color.Black), 1.0f))
                    {
                        eventArgs.Graphics.DrawPath(hoverPen, path);
                    }
                }
            }
            int diameter = Math.Max(14, track.Height - 4);
            int knobX = Checked ? Width - diameter - 3 : 3;
            Rectangle knob = new Rectangle(knobX, (Height - diameter) / 2, diameter, diameter);
            using (SolidBrush knobBrush = new SolidBrush(Color.White))
            {
                eventArgs.Graphics.FillEllipse(knobBrush, knob);
            }
        }

        private static GraphicsPath CreateRoundedPath(Rectangle bounds, float radius)
        {
            GraphicsPath path = new GraphicsPath();
            float diameter = radius * 2.0f;
            RectangleF arc = new RectangleF(bounds.X, bounds.Y, diameter, diameter);
            path.AddArc(arc, 180, 90);
            arc.X = bounds.Right - diameter;
            path.AddArc(arc, 270, 90);
            arc.Y = bounds.Bottom - diameter;
            path.AddArc(arc, 0, 90);
            arc.X = bounds.Left;
            path.AddArc(arc, 90, 90);
            path.CloseFigure();
            return path;
        }
    }

    public sealed class HotkeyWindow : NativeWindow, IDisposable
    {
        private const int WM_HOTKEY = 0x0312;
        private const int HotkeyId = 1;
        private bool registered;

        public event EventHandler HotkeyPressed;

        public HotkeyWindow()
        {
            CreateParams parameters = new CreateParams();
            parameters.Caption = "DshScreenshotCaptureHotkey";
            parameters.Parent = new IntPtr(-3);
            CreateHandle(parameters);
        }

        public bool TryRegisterHotKey(int modifiers, int virtualKey)
        {
            UnregisterHotKey();
            registered = NativeMethods.RegisterHotKey(Handle, HotkeyId, modifiers, virtualKey);
            return registered;
        }

        public void UnregisterHotKey()
        {
            if (registered)
            {
                NativeMethods.UnregisterHotKey(Handle, HotkeyId);
                registered = false;
            }
        }

        protected override void WndProc(ref Message message)
        {
            if (message.Msg == WM_HOTKEY && message.WParam.ToInt64() == HotkeyId)
            {
                EventHandler handler = HotkeyPressed;
                if (handler != null)
                {
                    handler(this, EventArgs.Empty);
                }
            }
            base.WndProc(ref message);
        }

        public void Dispose()
        {
            UnregisterHotKey();
            if (Handle != IntPtr.Zero)
            {
                DestroyHandle();
            }
        }
    }
}
'@
    }
} catch {
    Write-Log -Level ERROR -Message 'Unable to initialize WinForms and native helpers.' -Exception $_.Exception
    Write-ProtocolEvent -Payload ([ordered]@{ type = 'exit' })
    $script:ExitEmitted = $true
    exit 1
}

try {
    # Must be set before any WinForms control is created.
    [System.Windows.Forms.Application]::SetUnhandledExceptionMode(
        [System.Windows.Forms.UnhandledExceptionMode]::CatchException
    )
} catch {
    Write-Log -Level WARN -Message 'Unable to enable caught UI exception mode.' -Exception $_.Exception
}

$dpiMode = 'unknown'
try {
    if ([DshCapture.NativeMethods]::SetProcessDpiAwarenessContext([IntPtr]::new(-4))) {
        $dpiMode = 'PerMonitorV2'
    }
} catch {
    Write-Log -Level DEBUG -Message 'SetProcessDpiAwarenessContext is unavailable.' -Exception $_.Exception
}
if ($dpiMode -eq 'unknown') {
    try {
        $hr = [DshCapture.NativeMethods]::SetProcessDpiAwareness(2)
        if ($hr -eq 0) {
            $dpiMode = 'PerMonitor'
        }
    } catch {
        Write-Log -Level DEBUG -Message 'Shared DPI awareness API is unavailable.' -Exception $_.Exception
    }
}
if ($dpiMode -eq 'unknown') {
    try {
        if ([DshCapture.NativeMethods]::SetProcessDPIAware()) {
            $dpiMode = 'SystemAware'
        }
    } catch {
        Write-Log -Level DEBUG -Message 'SetProcessDPIAware is unavailable.' -Exception $_.Exception
    }
}
Write-Log -Message "Requested DPI awareness: $dpiMode."

try {
    $initialConfig = $null
    if ([System.IO.File]::Exists($script:ConfigPath)) {
        $script:ConfigSignature = Get-FileSignature -Path $script:ConfigPath
        try {
            $initialConfig = Read-Utf8JsonFile -Path $script:ConfigPath
        } catch {
            Write-Log -Level WARN -Message 'Initial helper-config.json could not be read; using the command-line hotkey.' -Exception $_.Exception
            $script:ConfigSignature = $null
        }
    }

    if ($null -ne $initialConfig) {
        $configuredHotkey = [string](Get-ObjectProperty -InputObject $initialConfig -Name 'hotkey')
        if (-not [string]::IsNullOrWhiteSpace($configuredHotkey)) {
            $Hotkey = $configuredHotkey
        }
        $configuredShowBubble = Get-ObjectProperty -InputObject $initialConfig -Name 'showBubble'
        if ($configuredShowBubble -is [bool]) {
            $script:ShowBubble = [bool]$configuredShowBubble
        }
        $configuredHoverLookup = Get-ObjectProperty -InputObject $initialConfig -Name 'hoverLookup'
        if ($configuredHoverLookup -is [bool]) {
            $script:HoverLookupEnabled = [bool]$configuredHoverLookup
        }
        $configuredSelectionLookup = Get-ObjectProperty -InputObject $initialConfig -Name 'selectionLookup'
        if ($configuredSelectionLookup -is [bool]) {
            $script:SelectionLookupEnabled = [bool]$configuredSelectionLookup
        }
        $configuredFontScale = Get-ObjectProperty -InputObject $initialConfig -Name 'fontScale'
        if ($configuredFontScale -is [int] -or $configuredFontScale -is [long]) {
            $script:ResultFontScale = [Math]::Min(160, [Math]::Max(80, [int]$configuredFontScale))
        }
    }

    $script:HotkeyWindow = New-Object DshCapture.HotkeyWindow
    if (-not (Apply-HotkeyText -Text $Hotkey -Initial)) {
        if ($Hotkey -ne 'Ctrl+Alt+D') {
            Write-Log -Level WARN -Message "Falling back to Ctrl+Alt+D after $Hotkey failed."
            if (-not (Apply-HotkeyText -Text 'Ctrl+Alt+D' -Initial)) {
                throw 'Unable to register either the configured hotkey or Ctrl+Alt+D.'
            }
        } else {
            throw 'Unable to register the default hotkey Ctrl+Alt+D.'
        }
    }

    $script:HotkeyWindow.add_HotkeyPressed({
        if ($script:ShuttingDown) {
            return
        }
        if ($null -ne $script:SelectionForm -and -not $script:SelectionForm.IsDisposed) {
            Write-Log -Level DEBUG -Message 'Ignoring hotkey because a selection is already active.'
            return
        }

        try {
            Show-SelectionOverlay | Out-Null
        } catch {
            Write-Log -Level ERROR -Message 'Hotkey handler failed to open the screenshot overlay.' -Exception $_.Exception
        }
    })

    $script:ApplicationContext = [System.Windows.Forms.ApplicationContext]::new()
    $script:HousekeepingTimer = [System.Windows.Forms.Timer]::new()
    $script:HousekeepingTimer.Interval = 350
    $script:HousekeepingTimer.add_Tick({
        try {
            Invoke-Housekeeping
        } catch {
            Write-Log -Level ERROR -Message 'Housekeeping failed.' -Exception $_.Exception
        }
    })
    $script:HousekeepingTimer.Start()

    Write-Log -Message "Ready. Active hotkey is $script:ActiveHotkey."
    Write-ProtocolEvent -Payload ([ordered]@{
        type   = 'ready'
        hotkey = $script:ActiveHotkey
    })

    # Keep a malformed UI callback from opening the generic Windows Forms
    # unhandled-exception dialog over the user's screen. The helper logs the
    # fault and remains available for the next capture.
    [System.Windows.Forms.Application]::add_ThreadException({
        param($sender, $eventArgs)
        Write-Log -Level ERROR -Message 'Unhandled UI callback error.' -Exception $eventArgs.Exception
    })
    [AppDomain]::CurrentDomain.add_UnhandledException({
        param($sender, $eventArgs)
        Write-Log -Level ERROR -Message 'Unhandled background error.' -Exception $eventArgs.ExceptionObject
    })

    [System.Windows.Forms.Application]::Run($script:ApplicationContext)
} catch {
    Write-Log -Level ERROR -Message 'Fatal screenshot helper error.' -Exception $_.Exception
} finally {
    $script:ShuttingDown = $true
    try {
        Close-SelectionOverlay
        Close-AllResultBubbles
        if ($null -ne $script:HousekeepingTimer) {
            $script:HousekeepingTimer.Stop()
            $script:HousekeepingTimer.Dispose()
            $script:HousekeepingTimer = $null
        }
        if ($null -ne $script:HotkeyWindow) {
            try {
                $script:HotkeyWindow.UnregisterHotKey()
                $script:HotkeyWindow.Dispose()
            } catch {
                Write-Log -Level WARN -Message 'Hotkey cleanup failed.' -Exception $_.Exception
            }
            $script:HotkeyWindow = $null
        }
        if ($null -ne $script:ApplicationContext) {
            $script:ApplicationContext.Dispose()
            $script:ApplicationContext = $null
        }
    } catch {
        Write-Log -Level WARN -Message 'Final cleanup failed.' -Exception $_.Exception
    }

    if (-not $script:ExitEmitted) {
        Write-ProtocolEvent -Payload ([ordered]@{ type = 'exit' })
        $script:ExitEmitted = $true
    }
    Write-Log -Message 'Screenshot helper stopped.'
}