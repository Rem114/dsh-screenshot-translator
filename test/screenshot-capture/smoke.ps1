#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$ExerciseUi,
    [int]$TimeoutSeconds = 15,
    [ValidateRange(80, 160)]
    [int]$ResultFontScale = 110,
    [string]$PreviewPath = '',
    [string]$WordPreviewPath = '',
    [string]$JapaneseWordPreviewPath = '',
    [string]$InteractionPreviewPath = '',
    [string]$MinimizedPreviewPath = '',
    [string]$SmallWindowPreviewPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-Utf8JsonAtomic {
    param([string]$Path, $Value)
    $encoding = [System.Text.UTF8Encoding]::new($false)
    $temporaryPath = '{0}.{1}.tmp' -f $Path, [Guid]::NewGuid().ToString('N')
    $backupPath = '{0}.{1}.bak' -f $Path, [Guid]::NewGuid().ToString('N')
    try {
        [System.IO.File]::WriteAllText($temporaryPath, ($Value | ConvertTo-Json -Depth 10), $encoding)
        if ([System.IO.File]::Exists($Path)) {
            [System.IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
        } else {
            [System.IO.File]::Move($temporaryPath, $Path)
        }
    } finally {
        if ([System.IO.File]::Exists($temporaryPath)) { [System.IO.File]::Delete($temporaryPath) }
        if ([System.IO.File]::Exists($backupPath)) { [System.IO.File]::Delete($backupPath) }
    }
}

function Write-Utf8TextAtomic {
    param([string]$Path, [string]$Text)
    $temporaryPath = '{0}.{1}.tmp' -f $Path, [Guid]::NewGuid().ToString('N')
    $backupPath = '{0}.{1}.bak' -f $Path, [Guid]::NewGuid().ToString('N')
    try {
        [System.IO.File]::WriteAllText($temporaryPath, $Text, [System.Text.UTF8Encoding]::new($false))
        if ([System.IO.File]::Exists($Path)) {
            [System.IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
        } else {
            [System.IO.File]::Move($temporaryPath, $Path)
        }
    } finally {
        if ([System.IO.File]::Exists($temporaryPath)) { [System.IO.File]::Delete($temporaryPath) }
        if ([System.IO.File]::Exists($backupPath)) { [System.IO.File]::Delete($backupPath) }
    }
}

function Read-NextProtocolLine {
    param([System.Diagnostics.Process]$Process, [int]$Timeout)
    $task = $Process.StandardOutput.ReadLineAsync()
    if (-not $task.Wait($Timeout * 1000)) {
        throw "Timed out waiting for helper stdout after $Timeout seconds."
    }
    return $task.Result
}

function Wait-Until {
    param([scriptblock]$Condition, [int]$Timeout, [string]$Description)
    $deadline = [DateTime]::UtcNow.AddSeconds($Timeout)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 100
    }
    throw "Timed out waiting for $Description."
}

function Read-LogSafe {
    param([string]$Path)
    try {
        if ([System.IO.File]::Exists($Path)) {
            return [System.IO.File]::ReadAllText($Path)
        }
    } catch {}
    return ''
}

function Get-WindowHandleFromLog {
    param([string]$Log, [string]$Pattern)
    $match = [System.Text.RegularExpressions.Regex]::Match($Log, $Pattern)
    if (-not $match.Success) { return [IntPtr]::Zero }
    return [IntPtr]::new([Convert]::ToInt64($match.Groups[1].Value, 16))
}

function ConvertTo-MouseLParam {
    param([int]$X, [int]$Y)
    return [IntPtr](($Y -shl 16) -bor ($X -band 0xFFFF))
}

function Test-JsonEvent {
    param([string]$Line, [string]$ExpectedType)
    if ([string]::IsNullOrWhiteSpace($Line)) {
        throw "Expected a $ExpectedType protocol line, but stdout ended."
    }
    $event = ConvertFrom-Json -InputObject $Line
    if ([string]$event.type -ne $ExpectedType) {
        throw "Expected protocol event $ExpectedType, got: $Line"
    }
    return $event
}

function Start-HelperProcess {
    param(
        [System.Diagnostics.ProcessStartInfo]$StartInfo,
        [System.Collections.Generic.List[object]]$HelperRuns
    )
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $StartInfo
    if (-not $process.Start()) { throw 'The helper process did not start.' }
    $record = [pscustomobject]@{
        Process = $process
        StderrTask = $process.StandardError.ReadToEndAsync()
    }
    [void]$HelperRuns.Add($record)
    return $record
}

function Complete-HelperRun {
    param($Record, [int]$Timeout)
    $process = $Record.Process
    if (-not $process.WaitForExit($Timeout * 1000)) {
        throw 'The helper did not exit.'
    }
    $remaining = $process.StandardOutput.ReadToEnd()
    if (-not [string]::IsNullOrWhiteSpace($remaining)) {
        throw "Unexpected extra stdout: $remaining"
    }
    if ($Record.StderrTask.Wait($Timeout * 1000)) {
        $stderr = $Record.StderrTask.Result
        if (-not [string]::IsNullOrWhiteSpace($stderr)) {
            throw "Helper wrote to stderr: $stderr"
        }
    }
    if ($process.ExitCode -ne 0) {
        throw "Helper exited with code $($process.ExitCode)."
    }
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class DshCaptureSmokeNative
{
    private const int SM_XVIRTUALSCREEN = 76;
    private const int SM_YVIRTUALSCREEN = 77;
    private const int SM_CXVIRTUALSCREEN = 78;
    private const int SM_CYVIRTUALSCREEN = 79;
    private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    private const uint MOUSEEVENTF_LEFTUP = 0x0004;
    private const uint WM_GETTEXT = 0x000D;
    private const uint WM_GETTEXTLENGTH = 0x000E;
    private const uint WM_NCHITTEST = 0x0084;
    private const uint WM_KEYDOWN = 0x0100;
    private const uint WM_LBUTTONDOWN = 0x0201;
    private const uint WM_MOUSEMOVE = 0x0200;
    private const uint WM_LBUTTONUP = 0x0202;
    private const uint WM_MOUSEWHEEL = 0x020A;
    private const uint BM_CLICK = 0x00F5;
    private const uint EM_GETSEL = 0x00B0;
    private const uint EM_SETSEL = 0x00B1;
    private const uint EM_GETFIRSTVISIBLELINE = 0x00CE;
    private const uint SMTO_ABORTIFHUNG = 0x0002;

    [StructLayout(LayoutKind.Sequential)]
    public struct NativeRect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public delegate bool EnumChildProc(IntPtr window, IntPtr parameter);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr window);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr window);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr window);

    [DllImport("user32.dll")]
    public static extern bool IsZoomed(IntPtr window);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    private static extern int GetWindowLong(IntPtr window, int index);

    [DllImport("user32.dll")]
    private static extern bool IsWindowEnabled(IntPtr window);

    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr dpiContext);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll")]
    private static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extraInfo);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetWindowRect(IntPtr window, out NativeRect rectangle);

    [DllImport("user32.dll")]
    private static extern IntPtr GetParent(IntPtr window);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(
        IntPtr window, IntPtr insertAfter, int x, int y, int width, int height, uint flags);

    [DllImport("user32.dll")]
    public static extern bool EnumChildWindows(IntPtr parent, EnumChildProc callback, IntPtr parameter);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int index);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessageTimeout(
        IntPtr window, uint message, IntPtr wParam, StringBuilder lParam,
        uint flags, uint timeout, out IntPtr result);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessageTimeout(
        IntPtr window, uint message, IntPtr wParam, IntPtr lParam,
        uint flags, uint timeout, out IntPtr result);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern bool DeleteObject(IntPtr objectHandle);

    [DllImport("gdi32.dll")]
    private static extern bool PtInRegion(IntPtr region, int x, int y);

    [DllImport("user32.dll")]
    private static extern int GetWindowRgn(IntPtr window, IntPtr region);

    private static string GetControlText(IntPtr window)
    {
        IntPtr lengthResult;
        IntPtr lengthValue = SendMessageTimeout(
            window, WM_GETTEXTLENGTH, IntPtr.Zero, IntPtr.Zero,
            SMTO_ABORTIFHUNG, 1000, out lengthResult);
        if (lengthValue == IntPtr.Zero) return string.Empty;

        int reportedLength = unchecked((int)lengthValue.ToInt64());
        int capacity = Math.Min(Math.Max(reportedLength + 2, 65536), 1024 * 1024);
        StringBuilder buffer = new StringBuilder(capacity);
        IntPtr textResult;
        SendMessageTimeout(
            window, WM_GETTEXT, new IntPtr(buffer.Capacity), buffer,
            SMTO_ABORTIFHUNG, 1000, out textResult);
        return buffer.ToString();
    }

    public static string GetDescendantText(IntPtr parent)
    {
        StringBuilder combined = new StringBuilder();
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            string text = GetControlText(child);
            if (!string.IsNullOrWhiteSpace(text)) combined.AppendLine(text);
            return true;
        }, IntPtr.Zero);
        return combined.ToString();
    }

    public static bool ClickDescendantByText(IntPtr parent, string text)
    {
        bool clicked = false;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (IsWindowVisible(child) &&
                string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal))
            {
                SendMessage(child, BM_CLICK, IntPtr.Zero, IntPtr.Zero);
                clicked = true;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return clicked;
    }

    public static bool SendKeyToDescendantByText(IntPtr parent, string text, int virtualKey)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (IsWindowVisible(child) &&
                string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal))
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return false;
        SendMessage(target, WM_KEYDOWN, new IntPtr(virtualKey), IntPtr.Zero);
        SendMessage(target, 0x0101, new IntPtr(virtualKey), IntPtr.Zero);
        return true;
    }

    public static int CountDescendantByText(IntPtr parent, string text)
    {
        int count = 0;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal)) count++;
            return true;
        }, IntPtr.Zero);
        return count;
    }

    public static bool IsDescendantEnabledByText(IntPtr parent, string text)
    {
        bool enabled = false;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal))
            {
                enabled = IsWindowEnabled(child);
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return enabled;
    }

    public static bool SelectDescendantText(IntPtr parent, string containingText, string selectionText)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            string text = GetControlText(child);
            if (text.IndexOf(containingText, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return false;

        string content = GetControlText(target);
        int start = content.IndexOf(selectionText, StringComparison.OrdinalIgnoreCase);
        if (start < 0) return false;
        SendMessage(target, EM_SETSEL, new IntPtr(start), new IntPtr(start + selectionText.Length));
        return true;
    }

    public static int GetDescendantSelectionLength(IntPtr parent, string containingText)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (GetControlText(child).IndexOf(containingText, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return -1;

        long packed = SendMessage(target, EM_GETSEL, IntPtr.Zero, IntPtr.Zero).ToInt64();
        int start = (int)(packed & 0xFFFF);
        int end = (int)((packed >> 16) & 0xFFFF);
        return Math.Max(0, end - start);
    }

    public static NativeRect GetWindowBounds(IntPtr window)
    {
        NativeRect rectangle;
        GetWindowRect(window, out rectangle);
        return rectangle;
    }

    public static IntPtr MakeLParam(int x, int y)
    {
        return new IntPtr((y << 16) | (x & 0xFFFF));
    }

    public static int SendMessageValue(IntPtr window, uint message, IntPtr wParam, IntPtr lParam)
    {
        return unchecked((int)SendMessage(window, message, wParam, lParam).ToInt64());
    }

    public static bool DragDescendantByText(IntPtr parent, string text, int deltaY, int occurrence = 0)
    {
        IntPtr target = IntPtr.Zero;
        int seen = 0;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal))
            {
                if (seen == occurrence)
                {
                    target = child;
                    return false;
                }
                seen++;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return false;

        NativeRect rectangle;
        if (!GetWindowRect(target, out rectangle)) return false;
        int x = (rectangle.Left + rectangle.Right) / 2;
        int y = (rectangle.Top + rectangle.Bottom) / 2;
        SetCursorPos(x, y);
        PostMessage(target, WM_LBUTTONDOWN, new IntPtr(1), MakeLParam(15, 5));
        SetCursorPos(x, y + deltaY);
        PostMessage(target, WM_MOUSEMOVE, new IntPtr(1), MakeLParam(15, 5 + deltaY));
        PostMessage(target, WM_LBUTTONUP, IntPtr.Zero, MakeLParam(15, 5 + deltaY));
        return true;
    }

    public static bool ClickDescendantPhysicalByText(IntPtr parent, string text)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal))
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return false;

        NativeRect rectangle;
        if (!GetWindowRect(target, out rectangle)) return false;
        int x = (rectangle.Left + rectangle.Right) / 2;
        int y = (rectangle.Top + rectangle.Bottom) / 2;
        if (!SetCursorPos(x, y)) return false;
        mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
        Thread.Sleep(60);
        mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero);
        return true;
    }

    public static bool DragDescendantPhysicalByText(IntPtr parent, string text, int deltaY)
    {
        return DragDescendantPhysicalByText(parent, text, deltaY, 0);
    }

    public static bool DragDescendantPhysicalByText(
        IntPtr parent, string text, int deltaY, int extraDeltaY)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            if (string.Equals(GetControlText(child).Trim(), text, StringComparison.Ordinal))
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return false;

        NativeRect rectangle;
        if (!GetWindowRect(target, out rectangle)) return false;
        int x = (rectangle.Left + rectangle.Right) / 2;
        int y = (rectangle.Top + rectangle.Bottom) / 2;
        if (!SetCursorPos(x, y)) return false;
        mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, UIntPtr.Zero);
        Thread.Sleep(60);
        SetCursorPos(x, y + deltaY);
        Thread.Sleep(60);
        if (extraDeltaY != 0)
        {
            SetCursorPos(x, y + deltaY + extraDeltaY);
            Thread.Sleep(60);
        }
        mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, UIntPtr.Zero);
        return true;
    }

    public static NativeRect GetDescendantBoundsForText(IntPtr parent, string containingText)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            string text = GetControlText(child);
            if (IsWindowVisible(child) &&
                text.IndexOf(containingText, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        NativeRect rectangle;
        if (target == IntPtr.Zero || !GetWindowRect(target, out rectangle))
        {
            return new NativeRect();
        }
        return rectangle;
    }

    public static NativeRect GetParentBoundsForDescendantText(IntPtr parent, string containingText)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            string text = GetControlText(child);
            if (text.IndexOf(containingText, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        NativeRect rectangle;
        IntPtr targetParent = target == IntPtr.Zero ? IntPtr.Zero : GetParent(target);
        if (targetParent == IntPtr.Zero || !GetWindowRect(targetParent, out rectangle))
        {
            return new NativeRect();
        }
        return rectangle;
    }

    public static int GetDescendantHeightForText(IntPtr parent, string containingText)
    {
        NativeRect rectangle = GetDescendantBoundsForText(parent, containingText);
        if (rectangle.Right <= rectangle.Left || rectangle.Bottom <= rectangle.Top) return -1;
        return rectangle.Bottom - rectangle.Top;
    }

    public static int GetFirstVisibleLineForText(IntPtr parent, string containingText)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            string text = GetControlText(child);
            if (text.IndexOf(containingText, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return -1;
        return SendMessageValue(target, EM_GETFIRSTVISIBLELINE, IntPtr.Zero, IntPtr.Zero);
    }

    public static bool WheelDescendantByText(IntPtr parent, string containingText, int delta)
    {
        IntPtr target = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr child, IntPtr parameter)
        {
            string text = GetControlText(child);
            if (text.IndexOf(containingText, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                target = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        if (target == IntPtr.Zero) return false;
        return PostMessage(target, WM_MOUSEWHEEL, new IntPtr(delta << 16), IntPtr.Zero);
    }

    public static bool ResizeWindow(IntPtr window, int width, int height)
    {
        const uint SWP_NOMOVE = 0x0002;
        const uint SWP_NOZORDER = 0x0004;
        return SetWindowPos(window, IntPtr.Zero, 0, 0, width, height, SWP_NOMOVE | SWP_NOZORDER);
    }

    public static int GetWindowHeight(IntPtr window)
    {
        NativeRect rectangle;
        if (!GetWindowRect(window, out rectangle)) return 0;
        return Math.Max(0, rectangle.Bottom - rectangle.Top);
    }

    public static bool IsWindowCurrentlyVisible(IntPtr window)
    {
        return IsWindow(window) && IsWindowVisible(window);
    }

    public static bool IsPointInWindowRegion(IntPtr window, int x, int y)
    {
        IntPtr region = CreateRectRgn(0, 0, 0, 0);
        try
        {
            if (GetWindowRgn(window, region) <= 0) return false;
            return PtInRegion(region, x, y);
        }
        finally
        {
            if (region != IntPtr.Zero) DeleteObject(region);
        }
    }

    public static bool IsWindowInsideVirtualScreen(IntPtr window)
    {
        NativeRect rectangle;
        if (!GetWindowRect(window, out rectangle)) return false;
        int left = GetSystemMetrics(SM_XVIRTUALSCREEN);
        int top = GetSystemMetrics(SM_YVIRTUALSCREEN);
        int right = left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
        int bottom = top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
        return rectangle.Left >= left && rectangle.Top >= top
            && rectangle.Right <= right && rectangle.Bottom <= bottom
            && rectangle.Right > rectangle.Left && rectangle.Bottom > rectangle.Top;
    }

    public static bool HasAppWindowStyle(IntPtr window)
    {
        const int GWL_EXSTYLE = -20;
        const int WS_EX_APPWINDOW = 0x00040000;
        return (GetWindowLong(window, GWL_EXSTYLE) & WS_EX_APPWINDOW) != 0;
    }

    public static bool HasTopMostStyle(IntPtr window)
    {
        const int GWL_EXSTYLE = -20;
        const int WS_EX_TOPMOST = 0x00000008;
        return (GetWindowLong(window, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0;
    }
}
'@

$helperPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\lib\screenshot-capture.ps1'))
if (-not [System.IO.File]::Exists($helperPath)) { throw "Helper not found: $helperPath" }
$minimizedIconAsset = [System.IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..\..\lib\assets\google-translate.png')
)
if (-not [System.IO.File]::Exists($minimizedIconAsset)) {
    throw "Minimized translation icon not found: $minimizedIconAsset"
}

$tokens = $null
$parseErrors = $null
$helperAst = [System.Management.Automation.Language.Parser]::ParseFile(
    $helperPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    $formatted = $parseErrors | ForEach-Object {
        '{0}:{1} {2}' -f $_.Extent.StartLineNumber, $_.Extent.StartColumnNumber, $_.Message
    }
    throw ('PowerShell 5.1 parse failed:' + [Environment]::NewLine + ($formatted -join [Environment]::NewLine))
}

Add-Type -AssemblyName System.Windows.Forms
$layoutNames = @('Get-RectangleIntersectionArea', 'Get-ResultCardLayout')
$layoutFunctions = @($helperAst.FindAll({
    param($node)
    return ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $layoutNames -contains $node.Name)
}, $true))
if ($layoutFunctions.Count -ne $layoutNames.Count) { throw 'Could not load layout functions.' }
foreach ($layoutFunction in $layoutFunctions) { Invoke-Expression $layoutFunction.Extent.Text }
$wideLayout = Get-ResultCardLayout `
    -VirtualBounds ([System.Drawing.Rectangle]::new(0, 0, 1100, 900)) `
    -SelectionBounds ([System.Drawing.Rectangle]::new(40, 80, 240, 120))
$narrowLayout = Get-ResultCardLayout `
    -VirtualBounds ([System.Drawing.Rectangle]::new(0, 0, 680, 900)) `
    -SelectionBounds ([System.Drawing.Rectangle]::new(40, 80, 240, 120))
if ($wideLayout.Mode -ne 'single' -or
    $wideLayout.Main.Width -lt 760 -or
    $wideLayout.Main.Height -lt 560 -or
    -not $wideLayout.Words.IsEmpty -or
    -not $wideLayout.Grammar.IsEmpty) {
    throw 'Wide layout did not use one large unified result window.'
}
if ($narrowLayout.Mode -ne 'single' -or
    $narrowLayout.Main.Width -ne 656 -or
    $narrowLayout.Main.Height -lt 560) {
    throw 'Narrow layout did not shrink the unified result window safely.'
}

$stateDir = Join-Path ([System.IO.Path]::GetTempPath()) ('dsh-capture-smoke-' + [Guid]::NewGuid().ToString('N'))
[System.IO.Directory]::CreateDirectory($stateDir) | Out-Null
$logPath = Join-Path $stateDir 'helper.log'
$controlPath = Join-Path $stateDir 'helper-control.json'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$initialHotkey = 'Ctrl+Alt+Shift+F20'
$updatedHotkey = 'Ctrl+Alt+Shift+F21'
$controlHotkey = 'Ctrl+Alt+Shift+F22'
$restartHotkey = 'Ctrl+Alt+Shift+F19'
Write-Utf8JsonAtomic -Path (Join-Path $stateDir 'helper-config.json') -Value ([ordered]@{
    hotkey = $initialHotkey; showBubble = [bool]$ExerciseUi
})
Write-Utf8JsonAtomic -Path (Join-Path $stateDir 'settings.json') -Value ([ordered]@{ smokeMarker = 'preserve-me' })
Write-Utf8JsonAtomic -Path (Join-Path $stateDir 'user-state.json') -Value ([ordered]@{ smokeMarker = 'preserve-me-too' })

$helperRuns = New-Object System.Collections.Generic.List[object]
$currentRecord = $null
$succeeded = $false
$summary = [ordered]@{
    helperPath = $helperPath; stateDir = $stateDir; exerciseUi = [bool]$ExerciseUi
    wideLayoutMode = $wideLayout.Mode; narrowLayoutMode = $narrowLayout.Mode
    controlHotkey = $false; controlExit = $false; restartAfterExit = $false
    sentinelsRemoved = $false; userStatePreserved = $false
    originalTextWheel = $false; originalTextResize = $false; interactionSettings = $false
    japaneseVerbStemSelection = $false
}

try {
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $windowsPowerShell
    $startInfo.Arguments = '-NoLogo -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File "{0}" -StateDir "{1}"' -f $helperPath, $stateDir
    $startInfo.WorkingDirectory = $stateDir
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    $currentRecord = Start-HelperProcess -StartInfo $startInfo -HelperRuns $helperRuns
    $process = $currentRecord.Process
    $summary.ready = Read-NextProtocolLine -Process $process -Timeout $TimeoutSeconds
    [void](Test-JsonEvent -Line $summary.ready -ExpectedType 'ready')

    Write-Utf8JsonAtomic -Path (Join-Path $stateDir 'helper-config.json') -Value ([ordered]@{
        hotkey = $updatedHotkey
        showBubble = [bool]$ExerciseUi
        fontScale = [int]$ResultFontScale
    })
    $configHotkey = Test-JsonEvent -Line (Read-NextProtocolLine $process $TimeoutSeconds) -ExpectedType 'hotkey'
    if ([string]$configHotkey.hotkey -ne $updatedHotkey) { throw 'Config hotkey event mismatch.' }

    Write-Utf8JsonAtomic -Path $controlPath -Value ([ordered]@{ action = 'hotkey'; hotkey = $controlHotkey })
    $controlEvent = Test-JsonEvent -Line (Read-NextProtocolLine $process $TimeoutSeconds) -ExpectedType 'hotkey'
    if ([string]$controlEvent.hotkey -ne $controlHotkey) { throw 'Control hotkey event mismatch.' }
    Wait-Until -Timeout $TimeoutSeconds -Description 'control hotkey consumption' -Condition { -not [System.IO.File]::Exists($controlPath) }
    $summary.controlHotkey = $true

    if ($ExerciseUi) {
        $captureId = 'smoke-' + [Guid]::NewGuid().ToString('N')
        Write-Utf8JsonAtomic -Path (Join-Path $stateDir 'capture-request.json') -Value ([ordered]@{ id = $captureId })
        $overlay = [IntPtr]::Zero
        Wait-Until -Timeout $TimeoutSeconds -Description 'overlay window' -Condition {
            $overlay = Get-WindowHandleFromLog (Read-LogSafe $logPath) 'Selection overlay opened .*; hwnd=0x([0-9A-Fa-f]+)'
            return ($overlay -ne [IntPtr]::Zero -and [DshCaptureSmokeNative]::IsWindow($overlay))
        }
        $overlay = Get-WindowHandleFromLog (Read-LogSafe $logPath) 'Selection overlay opened .*; hwnd=0x([0-9A-Fa-f]+)'
        $startPoint = ConvertTo-MouseLParam 48 48
        $endPoint = ConvertTo-MouseLParam 320 240
        $previousDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
        try {
            [void][DshCaptureSmokeNative]::PostMessage($overlay, 0x0201, [IntPtr]1, $startPoint)
            Start-Sleep -Milliseconds 120
            [void][DshCaptureSmokeNative]::PostMessage($overlay, 0x0200, [IntPtr]1, $endPoint)
            Start-Sleep -Milliseconds 120
            [void][DshCaptureSmokeNative]::PostMessage($overlay, 0x0202, [IntPtr]0, $endPoint)
        } finally {
            if ($previousDpiContext -ne [IntPtr]::Zero) {
                [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext($previousDpiContext)
            }
        }

        $captureLine = Read-NextProtocolLine $process $TimeoutSeconds
        $capture = Test-JsonEvent $captureLine 'capture'
        if ([string]$capture.id -ne $captureId) { throw 'Capture id mismatch.' }

        $originalMarker = 'The quick brown fox jumps over the lazy dog.'
        $translationMarker = '敏捷的棕色狐狸跃过了那只懒狗。'
        $resultPath = Join-Path $stateDir ('result-{0}.json' -f $captureId)
        Write-Utf8JsonAtomic -Path $resultPath -Value ([ordered]@{
            ok = $true; model = 'smoke-model'; partial = $true; markdown = ''
            structured = [ordered]@{
                sourceType = 'sentence'; recognizedText = $originalMarker; translationZh = $translationMarker
                translationEn = ''; words = @(); grammar = @(); collocations = @(); pitfalls = @(); markdown = ''
            }
        })
        Wait-Until -Timeout $TimeoutSeconds -Description 'progressive translation preview' -Condition {
            (Read-LogSafe $logPath).Contains(
                ('Result panes populated for {0}: mode=structured; layout=single; words=0; meanings=0; original=True; active=translation.' -f $captureId))
        }
        $previewLog = Read-LogSafe $logPath
        $previewWindow = Get-WindowHandleFromLog $previewLog ('Result bubble opened for ' + [Regex]::Escape($captureId) + '; hwnd=0x([0-9A-Fa-f]+)')
        $previewText = [DshCaptureSmokeNative]::GetDescendantText($previewWindow)
        if (-not $previewText.Contains($translationMarker) -or
            -not $previewText.Contains('译文已生成 · 正在补充词义与意思拆解')) {
            throw 'The progressive translation preview was not shown before the full result.'
        }
        $summary.partialResultShown = $true

        $fullResult = [ordered]@{
            ok = $true; provider = 'smoke-provider'; model = 'smoke-model'
            availableModels = @(
                [ordered]@{ provider='smoke-provider'; providerName='Smoke Provider'; model='smoke-model'; name='Smoke Vision'; imageCapability='supported' },
                [ordered]@{ provider='alternate-provider'; providerName='Alternate Provider'; model='alternate-vision'; name='Alternate Vision'; imageCapability='supported' }
            )
            markdown = "# 完整报告`n$translationMarker"
            structured = [ordered]@{
                sourceLanguage = 'en'; sourceType = 'sentence'; recognizedText = $originalMarker; translationZh = $translationMarker
                translationEn = 'The fast brown fox jumps over the lazy dog.'
                explanation = '这句话用轻快的节奏描写一只敏捷的狐狸越过懒狗，画面感很强，并没有额外的命令或警告意味。'
                words = @(
                    [ordered]@{
                        word='quick'; dictionaryForm='quick'; phonetic='kwɪk'; partOfSpeech='形容词 (Adjective) · 形容词'
                        meaningsZh=@(@'
🔈 UK/US: /kwɪk/
① SPEED (A1)
moving fast or doing something in a short time
快的；迅速的；敏捷的
• She gave him a quick glance.
她迅速瞥了他一眼。
• a quick learner
学得快的人
'@); modelMeaningsZh=@('此处形容动作轻快')
                        definitionEn='moving fast'; dictionarySource='OALD 10'; dictionaryAttribution='Oxford University Press'; dictionaryHeadword='quick'
                    },
                    [ordered]@{ word='lazy'; dictionaryForm='lazy'; phonetic='ˈleɪzi'; partOfSpeech='adj.'; meaningsZh=@('懒惰的', '𠮷野家'); definitionEn='not willing to work' }
                )
                grammar = @(); collocations = @(); pitfalls = @()
                markdown = "# 完整报告`n$translationMarker"
            }
        }
        Write-Utf8JsonAtomic -Path $resultPath -Value $fullResult

        Wait-Until -Timeout $TimeoutSeconds -Description 'unified result panes' -Condition {
            (Read-LogSafe $logPath).Contains(
                ('Result panes populated for {0}: mode=structured; layout=single; words=2; meanings=1; original=True; active=translation.' -f $captureId))
        }
        $log = Read-LogSafe $logPath
        $resultWindow = Get-WindowHandleFromLog $log ('Result bubble opened for ' + [Regex]::Escape($captureId) + '; hwnd=0x([0-9A-Fa-f]+)')
        if (-not [DshCaptureSmokeNative]::IsWindow($resultWindow) -or
            -not [DshCaptureSmokeNative]::IsWindowInsideVirtualScreen($resultWindow)) {
            throw 'The unified result window is missing or outside the virtual screen.'
        }
        if ($log.Contains('Result words card opened') -or $log.Contains('Result grammar card opened')) {
            throw 'The helper opened legacy side-card windows instead of the unified result window.'
        }
        $resultBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        $rightHit = [DshCaptureSmokeNative]::SendMessageValue(
            $resultWindow, 0x0084, [IntPtr]::Zero,
            [DshCaptureSmokeNative]::MakeLParam($resultBounds.Right - 2, [int](($resultBounds.Top + $resultBounds.Bottom) / 2))
        )
        $cornerHit = [DshCaptureSmokeNative]::SendMessageValue(
            $resultWindow, 0x0084, [IntPtr]::Zero,
            [DshCaptureSmokeNative]::MakeLParam($resultBounds.Right - 2, $resultBounds.Bottom - 2)
        )
        $centerHit = [DshCaptureSmokeNative]::SendMessageValue(
            $resultWindow, 0x0084, [IntPtr]::Zero,
            [DshCaptureSmokeNative]::MakeLParam([int](($resultBounds.Left + $resultBounds.Right) / 2), [int](($resultBounds.Top + $resultBounds.Bottom) / 2))
        )
        if ($rightHit -ne 11 -or $cornerHit -ne 17 -or $centerHit -ne 1) {
            throw "Frameless resize hit-test failed: right=$rightHit corner=$cornerHit center=$centerHit"
        }

        $allText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if (-not $allText.Contains($translationMarker) -or -not $allText.Contains($originalMarker)) {
            throw 'Unified result window did not contain translation and source text.'
        }
        if ($allText.Contains('顶部固定显示') -or $allText.Contains('可悬停或划选单词')) {
            throw 'The obsolete original-text instruction label is still visible.'
        }
        foreach ($label in @('译文', '单词释义', '意思拆解', '复制全部', 'Model: Smoke Vision')) {
            if (-not $allText.Contains($label)) { throw "Unified result window is missing $label." }
        }
        if (-not [DshCaptureSmokeNative]::IsDescendantEnabledByText(
            $resultWindow,
            'Model: Smoke Vision ▾'
        )) {
            throw 'The result model selector is not enabled despite an available model catalog.'
        }
        $minimizeBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText(
            $resultWindow,
            '最小化'
        )
        $maximizeBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText(
            $resultWindow,
            '最大化'
        )
        $closeBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText($resultWindow, '关闭')
        $settingsBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText($resultWindow, '设置')
        $captionControls = @($minimizeBounds, $maximizeBounds, $closeBounds)
        foreach ($captionBounds in $captionControls) {
            $captionWidth = $captionBounds.Right - $captionBounds.Left
            $captionHeight = $captionBounds.Bottom - $captionBounds.Top
            if ($captionWidth -lt 24 -or $captionWidth -gt 52 -or
                $captionHeight -lt 22 -or $captionHeight -gt 50 -or
                [Math]::Abs($captionBounds.Top - $minimizeBounds.Top) -gt 1) {
                throw (
                    'Window caption button sizing failed: {0}x{1}@{2},{3}' -f
                    $captionWidth, $captionHeight, $captionBounds.Left, $captionBounds.Top
                )
            }
        }
        $minimizeToMaximizeGap = $maximizeBounds.Left - $minimizeBounds.Right
        $maximizeToCloseGap = $closeBounds.Left - $maximizeBounds.Right
        $closeRightMargin = $resultBounds.Right - $closeBounds.Right
        $settingsLeftMargin = $settingsBounds.Left - $resultBounds.Left
        $settingsBottomMargin = $resultBounds.Bottom - $settingsBounds.Bottom
        if ([Math]::Abs($minimizeToMaximizeGap) -gt 1 -or
            [Math]::Abs($maximizeToCloseGap) -gt 1 -or
            $closeRightMargin -lt 4 -or $closeRightMargin -gt 12 -or
            $settingsLeftMargin -lt 4 -or $settingsLeftMargin -gt 24 -or
            $settingsBottomMargin -lt 4 -or $settingsBottomMargin -gt 30) {
            throw (
                'Result window control placement failed: gaps={0},{1}; close right={2}; settings margins={3},{4}' -f
                $minimizeToMaximizeGap, $maximizeToCloseGap, $closeRightMargin,
                $settingsLeftMargin, $settingsBottomMargin
            )
        }
        if (-not [DshCaptureSmokeNative]::HasAppWindowStyle($resultWindow)) {
            throw 'The minimizable result window is not exposed in the taskbar.'
        }

        if (-not [string]::IsNullOrWhiteSpace($WordPreviewPath)) {
            if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '单词释义')) {
                throw 'Could not switch the unified result window to the word tab for preview.'
            }
            Start-Sleep -Milliseconds 300
            $earlyWordText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
            if (-not $earlyWordText.Contains('quick') -or
                -not $earlyWordText.Contains('OALD 10') -or
                -not $earlyWordText.Contains('她迅速瞥了他一眼。')) {
                throw ('The early word preview did not render dictionary content: ' +
                    $earlyWordText.Replace([Environment]::NewLine, ' | '))
            }
            $earlyPreviewDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
            try {
                $earlyPreviewBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
                $earlyPreviewWidth = $earlyPreviewBounds.Right - $earlyPreviewBounds.Left
                $earlyPreviewHeight = $earlyPreviewBounds.Bottom - $earlyPreviewBounds.Top
                $earlyPreviewFullPath = [System.IO.Path]::GetFullPath($WordPreviewPath)
                [System.IO.Directory]::CreateDirectory(
                    [System.IO.Path]::GetDirectoryName($earlyPreviewFullPath)
                ) | Out-Null
                $earlyPreviewBitmap = New-Object System.Drawing.Bitmap($earlyPreviewWidth, $earlyPreviewHeight)
                $earlyPreviewGraphics = [System.Drawing.Graphics]::FromImage($earlyPreviewBitmap)
                try {
                    $earlyPreviewGraphics.CopyFromScreen(
                        $earlyPreviewBounds.Left,
                        $earlyPreviewBounds.Top,
                        0,
                        0,
                        [System.Drawing.Size]::new($earlyPreviewWidth, $earlyPreviewHeight)
                    )
                    $earlyPreviewBitmap.Save($earlyPreviewFullPath, [System.Drawing.Imaging.ImageFormat]::Png)
                } finally {
                    $earlyPreviewGraphics.Dispose()
                    $earlyPreviewBitmap.Dispose()
                }
            } finally {
                if ($earlyPreviewDpiContext -ne [IntPtr]::Zero) {
                    [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext($earlyPreviewDpiContext)
                }
            }
            $summary.wordPreview = $earlyPreviewFullPath
            if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '译文')) {
                throw 'Could not return to the translation tab after the early word preview.'
            }
        }

        $normalBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '最大化')) {
            throw 'Could not maximize the result window.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'maximized result window' -Condition {
            [DshCaptureSmokeNative]::IsZoomed($resultWindow)
        }
        $maximizedBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        if (-not [DshCaptureSmokeNative]::DragDescendantPhysicalByText(
            $resultWindow,
            '截图翻译',
            80,
            48
        )) {
            throw 'Could not drag the maximized result window by its title.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'drag-restored result window' -Condition {
            -not [DshCaptureSmokeNative]::IsZoomed($resultWindow)
        }
        $draggedBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        if ([Math]::Abs($draggedBounds.Top - $maximizedBounds.Top) -lt 80 -or
            [Math]::Abs(($draggedBounds.Right - $draggedBounds.Left) -
                ($normalBounds.Right - $normalBounds.Left)) -gt 2 -or
            [Math]::Abs(($draggedBounds.Bottom - $draggedBounds.Top) -
                ($normalBounds.Bottom - $normalBounds.Top)) -gt 2) {
            throw 'Dragging a maximized result did not restore and move it.'
        }
        $summary.maximizedDragRestore = $true

        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '最大化')) {
            throw 'Could not maximize the result window again.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'second maximized result window' -Condition {
            [DshCaptureSmokeNative]::IsZoomed($resultWindow)
        }
        $minimizeFromMaximizedLogBefore = (Read-LogSafe $logPath).Length
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '最小化')) {
            throw 'Could not minimize the maximized result window.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'minimize from maximized state' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring(
                [Math]::Min($minimizeFromMaximizedLogBefore, $currentLog.Length)
            ).Contains(('Result minimized to floating window for {0}; bounds=' -f $captureId))
        }
        $maximizedRestoreLogBefore = (Read-LogSafe $logPath).Length
        if (-not [DshCaptureSmokeNative]::SendKeyToDescendantByText(
            $resultWindow,
            '谷歌翻译图标',
            0x0D
        )) {
            throw 'Could not restore a minimized maximized result with Enter.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'maximized floating-window restore' -Condition {
            $currentLog = Read-LogSafe $logPath
            return ($currentLog.Substring(
                [Math]::Min($maximizedRestoreLogBefore, $currentLog.Length)
            ).Contains(('Result restored from floating window for {0}; state=' -f $captureId)) -and
                [DshCaptureSmokeNative]::IsZoomed($resultWindow))
        }
        $summary.minimizeFromMaximizedRestoresMaximized = $true
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '还原')) {
            throw 'Could not restore the maximized result window.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'restored result window' -Condition {
            -not [DshCaptureSmokeNative]::IsZoomed($resultWindow)
        }
        $restoredBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        if ([Math]::Abs(($restoredBounds.Right - $restoredBounds.Left) -
                ($normalBounds.Right - $normalBounds.Left)) -gt 2 -or
            [Math]::Abs(($restoredBounds.Bottom - $restoredBounds.Top) -
                ($normalBounds.Bottom - $normalBounds.Top)) -gt 2) {
            throw 'The result window did not return to its original size after restoring.'
        }

        $preMinimizeBoundsContext =
            [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
        try {
            $preMinimizePhysicalBounds =
                [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        } finally {
            if ($preMinimizeBoundsContext -ne [IntPtr]::Zero) {
                [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext(
                    $preMinimizeBoundsContext
                )
            }
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '最小化')) {
            throw 'Could not minimize the result window.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'minimized result window' -Condition {
            (Read-LogSafe $logPath).Contains(
                ('Result minimized to floating window for {0}; bounds=' -f $captureId)
            )
        }
        $minimizedDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext(
            [IntPtr]::new(-4)
        )
        $minimizedBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        $minimizedWidth = $minimizedBounds.Right - $minimizedBounds.Left
        $minimizedHeight = $minimizedBounds.Bottom - $minimizedBounds.Top
        $minimizedText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        $minimizedForeground = [DshCaptureSmokeNative]::GetForegroundWindow()
        $windowDpi = [DshCaptureSmokeNative]::GetDpiForWindow($resultWindow)
        $windowDpiScale = [Math]::Max(1.0, [double]$windowDpi / 96.0)
        $expectedMinimizedSize = [Math]::Max(
            64,
            [int][Math]::Round(64 * $windowDpiScale)
        )
        if (-not (Read-LogSafe $logPath).Contains('Loaded minimized translation icon from')) {
            throw 'The bundled minimized translation icon was not loaded.'
        }
        $iconLockProbe = [System.IO.File]::Open(
            $minimizedIconAsset,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::None
        )
        $iconLockProbe.Dispose()
        $summary.minimizedIconUnlocked = $true
        if ($minimizedForeground -eq $resultWindow -or
            [Math]::Abs(
                $minimizedBounds.Left - $preMinimizePhysicalBounds.Left
            ) -gt 2 -or
            [Math]::Abs(
                $minimizedBounds.Top - $preMinimizePhysicalBounds.Top
            ) -gt 2 -or
            [Math]::Abs($minimizedWidth - $expectedMinimizedSize) -gt 2 -or
            [Math]::Abs($minimizedHeight - $expectedMinimizedSize) -gt 2 -or
            -not [DshCaptureSmokeNative]::IsWindowCurrentlyVisible($resultWindow) -or
            -not [DshCaptureSmokeNative]::HasTopMostStyle($resultWindow) -or
            -not [DshCaptureSmokeNative]::IsWindowInsideVirtualScreen($resultWindow) -or
            -not $minimizedText.Contains('谷歌翻译图标')) {
            throw (
                'The circular minimized window is invalid: bounds={0},{1}-{2},{3}; expectedPos={4},{5}; expectedSize={6}; dpi={7}; foreground=0x{8:X}; text={9}' -f
                $minimizedBounds.Left, $minimizedBounds.Top,
                $minimizedBounds.Right, $minimizedBounds.Bottom,
                $preMinimizePhysicalBounds.Left, $preMinimizePhysicalBounds.Top,
                $expectedMinimizedSize, $windowDpi,
                $minimizedForeground.ToInt64(),
                $minimizedText.Replace([Environment]::NewLine, ' | ')
            )
        }
        $regionCornerInside = [DshCaptureSmokeNative]::IsPointInWindowRegion(
            $resultWindow, 1, 1
        )
        $regionCenterInside = [DshCaptureSmokeNative]::IsPointInWindowRegion(
            $resultWindow,
            [int]($minimizedWidth / 2),
            [int]($minimizedHeight / 2)
        )
        $regionTopInside = [DshCaptureSmokeNative]::IsPointInWindowRegion(
            $resultWindow,
            [int]($minimizedWidth / 2),
            1
        )
        $regionShoulderInside = [DshCaptureSmokeNative]::IsPointInWindowRegion(
            $resultWindow,
            [int]($minimizedWidth * 0.05),
            [int]($minimizedHeight * 0.21)
        )
        if ($regionCornerInside -or $regionShoulderInside -or
            -not $regionCenterInside -or -not $regionTopInside) {
            throw (
                'The minimized window region is not circular: corner={0}; shoulder={1}; center={2}; top={3}.' -f
                $regionCornerInside, $regionShoulderInside,
                $regionCenterInside, $regionTopInside
            )
        }

        $minimizedDragLogBefore = (Read-LogSafe $logPath).Length
        if (-not [DshCaptureSmokeNative]::DragDescendantPhysicalByText(
            $resultWindow,
            '谷歌翻译图标',
            80
        )) {
            throw 'Could not drag the circular minimized icon.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'minimized icon drag' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring(
                [Math]::Min($minimizedDragLogBefore, $currentLog.Length)
            ).Contains(('Result minimized icon moved for {0};' -f $captureId))
        }
        $draggedMinimizedBounds =
            [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        if ($draggedMinimizedBounds.Top - $minimizedBounds.Top -lt 40 -or
            [Math]::Abs(
                ($draggedMinimizedBounds.Right - $draggedMinimizedBounds.Left) -
                $minimizedWidth
            ) -gt 2 -or
            [Math]::Abs(
                ($draggedMinimizedBounds.Bottom - $draggedMinimizedBounds.Top) -
                $minimizedHeight
            ) -gt 2) {
            throw 'Dragging the circular icon moved or restored the wrong window.'
        }
        $summary.minimizedIconDragged = $true

        $minimizedUpdateLogBefore = (Read-LogSafe $logPath).Length
        $minimizedUpdateForegroundBefore = [DshCaptureSmokeNative]::GetForegroundWindow()
        Start-Sleep -Milliseconds 80
        Write-Utf8JsonAtomic -Path $resultPath -Value $fullResult
        Wait-Until -Timeout $TimeoutSeconds -Description 'minimized background result update' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring(
                [Math]::Min($minimizedUpdateLogBefore, $currentLog.Length)
            ).Contains(('Result bubble updated for {0}.' -f $captureId))
        }
        $boundsAfterMinimizedUpdate =
            [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        $minimizedUpdateForegroundAfter = [DshCaptureSmokeNative]::GetForegroundWindow()
        if ($minimizedUpdateForegroundAfter -ne $minimizedUpdateForegroundBefore -or
            [Math]::Abs(
                $boundsAfterMinimizedUpdate.Left - $draggedMinimizedBounds.Left
            ) -gt 2 -or
            [Math]::Abs(
                $boundsAfterMinimizedUpdate.Top - $draggedMinimizedBounds.Top
            ) -gt 2 -or
            [Math]::Abs(
                ($boundsAfterMinimizedUpdate.Right - $boundsAfterMinimizedUpdate.Left) -
                $minimizedWidth
            ) -gt 2 -or
            [Math]::Abs(
                ($boundsAfterMinimizedUpdate.Bottom - $boundsAfterMinimizedUpdate.Top) -
                $minimizedHeight
            ) -gt 2) {
            throw (
                'A background result update expanded or activated the minimized window: bounds={0},{1}-{2},{3}; expected={4}x{5}; foreground=0x{6:X}->0x{7:X}' -f
                $boundsAfterMinimizedUpdate.Left, $boundsAfterMinimizedUpdate.Top,
                $boundsAfterMinimizedUpdate.Right, $boundsAfterMinimizedUpdate.Bottom,
                $minimizedWidth, $minimizedHeight,
                $minimizedUpdateForegroundBefore.ToInt64(),
                $minimizedUpdateForegroundAfter.ToInt64()
            )
        }
        $summary.minimizedUpdateStable = $true
        $minimizedEdgeHit = [DshCaptureSmokeNative]::SendMessageValue(
            $resultWindow,
            0x0084,
            [IntPtr]::Zero,
            [DshCaptureSmokeNative]::MakeLParam(
                $draggedMinimizedBounds.Left + 1,
                [int](
                    ($draggedMinimizedBounds.Top + $draggedMinimizedBounds.Bottom) / 2
                )
            )
        )
        if ($minimizedEdgeHit -ne 1) {
            throw "The minimized window still exposed a resize edge: hit=$minimizedEdgeHit"
        }
        $summary.minimizedResizeDisabled = $true
        if ($minimizedDpiContext -ne [IntPtr]::Zero) {
            [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext(
                $minimizedDpiContext
            )
        }

        if (-not [string]::IsNullOrWhiteSpace($MinimizedPreviewPath)) {
            Start-Sleep -Milliseconds 250
            $minimizedPreviewDpiContext =
                [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext(
                    [IntPtr]::new(-4)
                )
            try {
                $minimizedPreviewBounds =
                    [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
                $minimizedPreviewWidth =
                    $minimizedPreviewBounds.Right - $minimizedPreviewBounds.Left
                $minimizedPreviewHeight =
                    $minimizedPreviewBounds.Bottom - $minimizedPreviewBounds.Top
                $minimizedFullPath = [System.IO.Path]::GetFullPath($MinimizedPreviewPath)
                [System.IO.Directory]::CreateDirectory(
                    [System.IO.Path]::GetDirectoryName($minimizedFullPath)
                ) | Out-Null
                $minimizedBitmap = New-Object System.Drawing.Bitmap(
                    $minimizedPreviewWidth,
                    $minimizedPreviewHeight
                )
                $minimizedGraphics = [System.Drawing.Graphics]::FromImage($minimizedBitmap)
                try {
                    $minimizedGraphics.CopyFromScreen(
                        $minimizedPreviewBounds.Left,
                        $minimizedPreviewBounds.Top,
                        0,
                        0,
                        [System.Drawing.Size]::new(
                            $minimizedPreviewWidth,
                            $minimizedPreviewHeight
                        )
                    )
                    $minimizedBitmap.Save(
                        $minimizedFullPath,
                        [System.Drawing.Imaging.ImageFormat]::Png
                    )
                } finally {
                    $minimizedGraphics.Dispose()
                    $minimizedBitmap.Dispose()
                }
            } finally {
                if ($minimizedPreviewDpiContext -ne [IntPtr]::Zero) {
                    [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext(
                        $minimizedPreviewDpiContext
                    )
                }
            }
            $summary.minimizedPreview = $minimizedFullPath
        }

        $circularRestoreLogBefore = (Read-LogSafe $logPath).Length
        if (-not [DshCaptureSmokeNative]::ClickDescendantPhysicalByText(
            $resultWindow,
            '谷歌翻译图标'
        )) {
            throw 'Could not restore the result from its circular floating window.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'floating-window restore' -Condition {
            $currentLog = Read-LogSafe $logPath
            return ($currentLog.Substring(
                [Math]::Min($circularRestoreLogBefore, $currentLog.Length)
            ).Contains(('Result restored from floating window for {0}; state=' -f $captureId)) -and
                [DshCaptureSmokeNative]::IsWindowCurrentlyVisible($resultWindow))
        }
        $restoredBoundsContext =
            [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
        try {
            $restoredFromMinimizedBounds =
                [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        } finally {
            if ($restoredBoundsContext -ne [IntPtr]::Zero) {
                [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext(
                    $restoredBoundsContext
                )
            }
        }
        if ([Math]::Abs(
                $restoredFromMinimizedBounds.Left - $draggedMinimizedBounds.Left
            ) -gt 2 -or
            [Math]::Abs(
                $restoredFromMinimizedBounds.Top - $draggedMinimizedBounds.Top
            ) -gt 2 -or
            [Math]::Abs(
                ($restoredFromMinimizedBounds.Right - $restoredFromMinimizedBounds.Left) -
                ($preMinimizePhysicalBounds.Right - $preMinimizePhysicalBounds.Left)
            ) -gt 2 -or
            [Math]::Abs(
                ($restoredFromMinimizedBounds.Bottom - $restoredFromMinimizedBounds.Top) -
                ($preMinimizePhysicalBounds.Bottom - $preMinimizePhysicalBounds.Top)
            ) -gt 2) {
            throw 'The floating window did not restore at the icon position and original size.'
        }
        $summary.windowCaptionControls = $true
        $summary.floatingMinimizeWindow = $true

        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '设置')) {
            throw 'Could not open the result interaction settings.'
        }
        Start-Sleep -Milliseconds 100
        $interactionText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        foreach ($label in @('阅读交互', '悬停查词', '划词查词', '字号', "$ResultFontScale%")) {
            if (-not $interactionText.Contains($label)) {
                throw "Result interaction settings are missing $label."
            }
        }
        $currentResultBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        $currentSettingsBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText(
            $resultWindow,
            '设置'
        )
        $currentStatusBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText(
            $resultWindow,
            '翻译完成'
        )
        $currentModelBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText(
            $resultWindow,
            'Model: Smoke Vision'
        )
        $currentPanelBounds = [DshCaptureSmokeNative]::GetParentBoundsForDescendantText(
            $resultWindow,
            '阅读交互'
        )
        if ($currentSettingsBounds.Right -gt $currentStatusBounds.Left -or
            $currentSettingsBounds.Right -gt $currentModelBounds.Left -or
            $currentPanelBounds.Left -lt $currentResultBounds.Left -or
            $currentPanelBounds.Right -gt $currentResultBounds.Right -or
            $currentPanelBounds.Top -lt $currentResultBounds.Top -or
            $currentPanelBounds.Bottom -gt $currentStatusBounds.Top) {
            throw (
                'Footer or settings-panel geometry overlaps: settings={0},{1}-{2},{3}; status={4},{5}; model={6},{7}; panel={8},{9}-{10},{11}' -f
                $currentSettingsBounds.Left, $currentSettingsBounds.Top,
                $currentSettingsBounds.Right, $currentSettingsBounds.Bottom,
                $currentStatusBounds.Left, $currentStatusBounds.Top,
                $currentModelBounds.Left, $currentModelBounds.Top,
                $currentPanelBounds.Left, $currentPanelBounds.Top,
                $currentPanelBounds.Right, $currentPanelBounds.Bottom
            )
        }
        if (-not [string]::IsNullOrWhiteSpace($InteractionPreviewPath)) {
            Start-Sleep -Milliseconds 300
            $interactionDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
            try {
                $interactionBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
                $interactionWidth = $interactionBounds.Right - $interactionBounds.Left
                $interactionHeight = $interactionBounds.Bottom - $interactionBounds.Top
                $interactionFullPath = [System.IO.Path]::GetFullPath($InteractionPreviewPath)
                [System.IO.Directory]::CreateDirectory(
                    [System.IO.Path]::GetDirectoryName($interactionFullPath)
                ) | Out-Null
                $interactionBitmap = New-Object System.Drawing.Bitmap($interactionWidth, $interactionHeight)
                $interactionGraphics = [System.Drawing.Graphics]::FromImage($interactionBitmap)
                try {
                    $interactionGraphics.CopyFromScreen(
                        $interactionBounds.Left,
                        $interactionBounds.Top,
                        0,
                        0,
                        [System.Drawing.Size]::new($interactionWidth, $interactionHeight)
                    )
                    $interactionBitmap.Save($interactionFullPath, [System.Drawing.Imaging.ImageFormat]::Png)
                } finally {
                    $interactionGraphics.Dispose()
                    $interactionBitmap.Dispose()
                }
            } finally {
                if ($interactionDpiContext -ne [IntPtr]::Zero) {
                    [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext($interactionDpiContext)
                }
            }
            $summary.interactionPreview = $interactionFullPath
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText(
            $resultWindow,
            '悬停查词开关'
        )) {
            throw 'Could not disable hover lookup.'
        }
        $hoverOff = Test-JsonEvent -Line (Read-NextProtocolLine $process $TimeoutSeconds) `
            -ExpectedType 'lookup-settings'
        if ($hoverOff.hoverLookup -ne $false -or $hoverOff.selectionLookup -ne $true) {
            throw "Unexpected hover preference event: $($hoverOff | ConvertTo-Json -Compress)"
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText(
            $resultWindow,
            '划词查词开关'
        )) {
            throw 'Could not disable selection lookup.'
        }
        $selectionOff = Test-JsonEvent -Line (Read-NextProtocolLine $process $TimeoutSeconds) `
            -ExpectedType 'lookup-settings'
        if ($selectionOff.hoverLookup -ne $false -or $selectionOff.selectionLookup -ne $false) {
            throw "Unexpected selection preference event: $($selectionOff | ConvertTo-Json -Compress)"
        }
        if ($ResultFontScale -lt 160) {
            if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '+')) {
                throw 'Could not increase the result font size.'
            }
            $fontChanged = Test-JsonEvent -Line (Read-NextProtocolLine $process $TimeoutSeconds) `
                -ExpectedType 'lookup-settings'
            $expectedFontScale = $ResultFontScale + 5
            if ([int]$fontChanged.fontScale -ne $expectedFontScale) {
                throw "Unexpected font preference event: $($fontChanged | ConvertTo-Json -Compress)"
            }
            $summary.fontScale = [int]$fontChanged.fontScale
        } else {
            $summary.fontScale = 160
        }
        foreach ($toggleText in @('悬停查词开关', '划词查词开关')) {
            if (-not [DshCaptureSmokeNative]::ClickDescendantByText(
                $resultWindow,
                $toggleText
            )) {
                throw "Could not restore $toggleText."
            }
            $restoredEvent = Test-JsonEvent -Line (Read-NextProtocolLine $process $TimeoutSeconds) `
                -ExpectedType 'lookup-settings'
        }
        if ($restoredEvent.hoverLookup -ne $true -or $restoredEvent.selectionLookup -ne $true) {
            throw "Lookup modes did not coexist after restore: $($restoredEvent | ConvertTo-Json -Compress)"
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '设置')) {
            throw 'Could not close the result interaction settings.'
        }
        [void][DshCaptureSmokeNative]::SetCursorPos(0, 0)
        Start-Sleep -Milliseconds 200
        $summary.interactionSettings = $true

        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '单词释义')) {
            throw 'Could not switch the unified result window to the word tab.'
        }
        Start-Sleep -Milliseconds 100
        if (-not [DshCaptureSmokeNative]::IsDescendantEnabledByText($resultWindow, '朗读')) {
            throw 'The offline speech button is not enabled for the available word.'
        }
        $wordText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if (-not $wordText.Contains('quick') -or -not $wordText.Contains('kwɪk') -or
            -not $wordText.Contains('快的') -or -not $wordText.Contains('Adjective') -or
            -not $wordText.Contains('OALD 10') -or
            -not $wordText.Contains('• She gave him a quick glance.') -or
            -not $wordText.Contains('她迅速瞥了他一眼。') -or
            -not $wordText.Contains('𠮷野家') -or
            -not $wordText.Contains('语境补充') -or
            $wordText.Contains('Oxford University Press') -or
            $wordText.Contains([char]::ConvertFromUtf32(0x1F508)) -or
            $wordText.Contains('%s')) {
            throw ('Word tab did not contain correctly formatted dictionary content: ' +
                $wordText.Replace([Environment]::NewLine, ' | '))
        }
        $sourcePillCount = [DshCaptureSmokeNative]::CountDescendantByText($resultWindow, 'OALD 10')
        $sourcePillBounds = [DshCaptureSmokeNative]::GetDescendantBoundsForText($resultWindow, 'OALD 10')
        $sourcePillWidth = $sourcePillBounds.Right - $sourcePillBounds.Left
        $sourcePillHeight = $sourcePillBounds.Bottom - $sourcePillBounds.Top
        if ($sourcePillCount -ne 1 -or $sourcePillWidth -lt 70 -or
            $sourcePillHeight -lt 22) {
            throw "Rounded dictionary-source pill is missing or invalid: count=$sourcePillCount size=${sourcePillWidth}x${sourcePillHeight}"
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '意思拆解')) {
            throw 'Could not switch the unified result window to the meaning tab.'
        }
        Start-Sleep -Milliseconds 100
        $grammarText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if (-not $grammarText.Contains('这句话用轻快的节奏描写') -or
            $grammarText.Contains('语义块与用法') -or
            $grammarText.Contains('理解提醒') -or
            $grammarText.Contains('1. 整体意思')) {
            throw 'Meaning tab did not contain one coherent explanation paragraph.'
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '译文')) {
            throw 'Could not switch the unified result window back to the translation tab.'
        }

        if (-not [string]::IsNullOrWhiteSpace($PreviewPath)) {
            # Let all three top-level WinForms finish their first paint before
            # taking the optional visual-regression capture.
            Start-Sleep -Milliseconds 600
            $layoutLine = ($log -split '\r?\n' | Where-Object {
                $_ -match ('Result layout prepared for ' + [Regex]::Escape($captureId) + ':')
            } | Select-Object -Last 1)
            $layoutPattern = 'mode=single; main=\{X=(-?\d+),Y=(-?\d+),Width=(\d+),Height=(\d+)\}'
            if ($layoutLine -notmatch $layoutPattern) {
                throw 'Could not parse the unified result rectangle for the preview.'
            }
            $left = [int]$Matches[1]
            $top = [int]$Matches[2]
            $width = [Math]::Max(1, [int]$Matches[3])
            $height = [Math]::Max(1, [int]$Matches[4])
            $fullPreviewPath = [System.IO.Path]::GetFullPath($PreviewPath)
            $previewDirectory = [System.IO.Path]::GetDirectoryName($fullPreviewPath)
            [System.IO.Directory]::CreateDirectory($previewDirectory) | Out-Null
            $previewBitmap = New-Object System.Drawing.Bitmap($width, $height)
            $previewGraphics = [System.Drawing.Graphics]::FromImage($previewBitmap)
            $previewDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
            try {
                $previewGraphics.CopyFromScreen($left, $top, 0, 0, [System.Drawing.Size]::new($width, $height))
                $previewBitmap.Save($fullPreviewPath, [System.Drawing.Imaging.ImageFormat]::Png)
            } finally {
                if ($previewDpiContext -ne [IntPtr]::Zero) {
                    [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext($previewDpiContext)
                }
                $previewGraphics.Dispose()
                $previewBitmap.Dispose()
            }
            $summary.resultPreview = $fullPreviewPath
        }

        $resizeLogBefore = (Read-LogSafe $logPath).Length
        $beforeWindowResize = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        $targetWidth = [Math]::Max(600, ($beforeWindowResize.Right - $beforeWindowResize.Left) - 40)
        $targetHeight = [Math]::Max(520, ($beforeWindowResize.Bottom - $beforeWindowResize.Top) + 30)
        if (-not [DshCaptureSmokeNative]::ResizeWindow($resultWindow, $targetWidth, $targetHeight)) {
            throw 'Could not resize the unified result window.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'window resize log' -Condition {
            (Read-LogSafe $logPath).Substring([Math]::Min($resizeLogBefore, (Read-LogSafe $logPath).Length)).Contains(
                'Result window resized:'
            )
        }
        $afterWindowResize = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
        if (($afterWindowResize.Right - $afterWindowResize.Left) -ne $targetWidth -or
            ($afterWindowResize.Bottom - $afterWindowResize.Top) -ne $targetHeight) {
            throw 'The unified result window did not apply the requested size.'
        }
        if (-not [string]::IsNullOrWhiteSpace($SmallWindowPreviewPath)) {
            if (-not [DshCaptureSmokeNative]::ResizeWindow($resultWindow, 560, 420)) {
                throw 'Could not resize the unified result window to its compact size.'
            }
            Start-Sleep -Milliseconds 250
            $smallWindowDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
            try {
                $smallWindowBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
                $smallWindowWidth = $smallWindowBounds.Right - $smallWindowBounds.Left
                $smallWindowHeight = $smallWindowBounds.Bottom - $smallWindowBounds.Top
                if ($smallWindowWidth -lt 560 -or $smallWindowHeight -lt 420) {
                    throw "Compact result window is smaller than its supported minimum: ${smallWindowWidth}x${smallWindowHeight}"
                }
                $smallWindowText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
                foreach ($label in @('译文', '单词释义', '意思拆解', '复制全部', '翻译完成')) {
                    if (-not $smallWindowText.Contains($label)) {
                        throw "Compact result window is missing $label."
                    }
                }
                $smallWindowFullPath = [System.IO.Path]::GetFullPath($SmallWindowPreviewPath)
                [System.IO.Directory]::CreateDirectory(
                    [System.IO.Path]::GetDirectoryName($smallWindowFullPath)
                ) | Out-Null
                $smallWindowBitmap = New-Object System.Drawing.Bitmap($smallWindowWidth, $smallWindowHeight)
                $smallWindowGraphics = [System.Drawing.Graphics]::FromImage($smallWindowBitmap)
                try {
                    $smallWindowGraphics.CopyFromScreen(
                        $smallWindowBounds.Left,
                        $smallWindowBounds.Top,
                        0,
                        0,
                        [System.Drawing.Size]::new($smallWindowWidth, $smallWindowHeight)
                    )
                    $smallWindowBitmap.Save($smallWindowFullPath, [System.Drawing.Imaging.ImageFormat]::Png)
                } finally {
                    $smallWindowGraphics.Dispose()
                    $smallWindowBitmap.Dispose()
                }
            } finally {
                if ($smallWindowDpiContext -ne [IntPtr]::Zero) {
                    [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext($smallWindowDpiContext)
                }
            }
            $summary.smallWindowPreview = $smallWindowFullPath
        }
        [void][DshCaptureSmokeNative]::ResizeWindow(
            $resultWindow,
            $beforeWindowResize.Right - $beforeWindowResize.Left,
            $beforeWindowResize.Bottom - $beforeWindowResize.Top
        )
        $summary.windowResize = $true
        [void][DshCaptureSmokeNative]::SetCursorPos(0, 0)

        # Park the real pointer away from the result cards. Otherwise a hover
        # event can replace a programmatic selection while WM_GETTEXT polls the
        # word card, making the assertion race with the user's cursor.
        [void][DshCaptureSmokeNative]::SetCursorPos(0, 0)
        Start-Sleep -Milliseconds 200
        if (-not [DshCaptureSmokeNative]::SelectDescendantText($resultWindow, $originalMarker, 'over')) {
            throw 'Could not select unmatched text in the top original control.'
        }
        $unmatchedDeadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        $unmatchedObserved = ''
        $unmatchedReady = $false
        while ([DateTime]::UtcNow -lt $unmatchedDeadline) {
            $unmatchedObserved = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
            $unmatchedNormalized = $unmatchedObserved.ToLowerInvariant()
            if ($unmatchedNormalized.Contains('未找到匹配词条') -and
                $unmatchedNormalized.Contains('未在结构化词表中找到“over”')) {
                $unmatchedReady = $true
                break
            }
            Start-Sleep -Milliseconds 100
        }
        if (-not $unmatchedReady) {
            throw ('Timed out waiting for unmatched selection notice. Unified pane text: ' +
                $unmatchedObserved.Replace([Environment]::NewLine, ' | '))
        }
        if (-not [DshCaptureSmokeNative]::SelectDescendantText($resultWindow, $originalMarker, 'quick')) {
            throw 'Could not select quick in the top original control.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'selection dictionary lookup' -Condition {
            $text = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
            $logText = Read-LogSafe $logPath
            return ($text.Contains('/kwɪk/') -and $text.Contains('moving fast') -and
                $logText.Contains('section=words'))
        }
        $selectedText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if ($selectedText.Contains('not willing to work')) {
            throw 'Selected word pane retained another entry.'
        }
        foreach ($tabTitle in @('意思拆解', '译文', '单词释义')) {
            if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, $tabTitle)) {
                throw "Could not switch to $tabTitle."
            }
            Start-Sleep -Milliseconds 100
            $tabText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
            if (-not $tabText.Contains($originalMarker)) {
                throw "The top original disappeared while switching to $tabTitle."
            }
        }
        if (-not [DshCaptureSmokeNative]::IsWindow($resultWindow)) {
            throw 'Switching result tabs closed the unified result window.'
        }

        $japaneseOriginalMarker = '人知れず渡さねばならない。'
        $japaneseLongText = (@(1..40 | ForEach-Object { $japaneseOriginalMarker }) -join "`n")
        $japaneseLogBefore = (Read-LogSafe $logPath).Length
        Write-Utf8JsonAtomic -Path (Join-Path $stateDir ('result-{0}.json' -f $captureId)) -Value ([ordered]@{
            ok = $true; model = 'dictionary-model'; markdown = ''
            structured = [ordered]@{
                sourceLanguage = 'ja'; sourceType = 'paragraph'
                recognizedText = $japaneseLongText; translationZh = '必须不为人知地交出去。'
                translationEn = 'It must be handed over without anyone knowing.'
                explanation = '「渡さ」是「渡す」的未然形，和后面的「ねばならない」构成必须做的表达。'
                words = @(
                    [ordered]@{
                        word='人知れず'; dictionaryForm='人知れず'; phonetic='ひとしれず'; partOfSpeech='副词'
                        meaningsZh=@('不为人知地'); modelMeaningsZh=@('悄悄地')
                        dictionarySource='小学館3日中'; dictionaryAttribution='小学館／商務印書館'; dictionaryHeadword='人知れず'
                    },
                    [ordered]@{
                        word='渡さ'; dictionaryForm='渡す'; phonetic='わたさ'; partOfSpeech='五段动词'
                        meaningsZh=@(@'
渡すわたす
1〔物を相手に手渡す〕递交；交给．
本を渡す
把书交过去．
'@); dictionarySource='小学館3日中'; dictionaryAttribution='小学館／商務印書館'; dictionaryHeadword='渡す'; dictionaryReading='わたす'
                    }
                )
                lookupSegments = @(
                    [ordered]@{ text='人知れず'; start=0; end=4; kind='fallback' },
                    [ordered]@{ text='渡'; start=4; end=5; kind='fallback' },
                    [ordered]@{ text='さ'; start=5; end=6; kind='fallback' },
                    [ordered]@{ text='ね'; start=6; end=7; kind='fallback' },
                    [ordered]@{ text='ば'; start=7; end=8; kind='fallback' },
                    [ordered]@{ text='なら'; start=8; end=10; kind='fallback' },
                    [ordered]@{ text='ない'; start=10; end=12; kind='fallback' },
                    [ordered]@{ text='渡'; start=4; end=5; kind='dictionary' },
                    [ordered]@{ text='渡さ'; start=4; end=6; kind='dictionary' },
                    [ordered]@{ text='さ'; start=5; end=6; kind='dictionary' }
                )
                lookupWords = @(
                    [ordered]@{
                        word='渡さ'; dictionaryForm='渡す'; phonetic='わたさ'; partOfSpeech='五段动词'
                        meaningsZh=@(@'
渡すわたす
1〔物を相手に手渡す〕递交；交给．
本を渡す
把书交过去．
'@); dictionarySource='小学館3日中'
                        dictionaryAttribution='小学館／商務印書館'; dictionaryHeadword='渡す'
                    }
                )
                grammar = @(); collocations = @(); pitfalls = @(); markdown = ''
            }
        })
        Wait-Until -Timeout $TimeoutSeconds -Description 'Japanese dictionary result' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring([Math]::Min($japaneseLogBefore, $currentLog.Length)).Contains(
                ('Result panes populated for {0}: mode=structured; layout=single; words=2; meanings=1; original=True;' -f $captureId))
        }
        $japaneseSelectionLogBefore = (Read-LogSafe $logPath).Length
        if (-not [DshCaptureSmokeNative]::SelectDescendantText(
            $resultWindow,
            $japaneseOriginalMarker,
            '渡さ'
        )) {
            throw 'Could not select the Japanese verb stem 渡さ.'
        }
        $selectedCharacterLength = [DshCaptureSmokeNative]::GetDescendantSelectionLength(
            $resultWindow,
            $japaneseOriginalMarker
        )
        if ($selectedCharacterLength -ne 2) {
            throw "Japanese selection expanded unexpectedly: length=$selectedCharacterLength"
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'Japanese verb-stem selection lookup' -Condition {
            $currentLog = Read-LogSafe $logPath
            $newLog = $currentLog.Substring([Math]::Min($japaneseSelectionLogBefore, $currentLog.Length))
            return $newLog.Contains('mode=selection; matched=True')
        }
        $japaneseWordText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if ($japaneseWordText.Contains('渡すわたす') -or
            -not $japaneseWordText.Contains('递交；交给') -or
            $japaneseWordText -notmatch '本を渡す\r?\n把书交过去．') {
            throw ('Japanese word-card structure was not normalized: ' +
                $japaneseWordText.Replace([Environment]::NewLine, ' | '))
        }
        $summary.japaneseVerbStemSelection = $true
        if (-not [string]::IsNullOrWhiteSpace($JapaneseWordPreviewPath)) {
            Start-Sleep -Milliseconds 300
            $japanesePreviewDpiContext = [DshCaptureSmokeNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
            try {
                $japanesePreviewBounds = [DshCaptureSmokeNative]::GetWindowBounds($resultWindow)
                $japanesePreviewWidth = $japanesePreviewBounds.Right - $japanesePreviewBounds.Left
                $japanesePreviewHeight = $japanesePreviewBounds.Bottom - $japanesePreviewBounds.Top
                $japanesePreviewFullPath = [System.IO.Path]::GetFullPath($JapaneseWordPreviewPath)
                [System.IO.Directory]::CreateDirectory(
                    [System.IO.Path]::GetDirectoryName($japanesePreviewFullPath)
                ) | Out-Null
                $japanesePreviewBitmap = New-Object System.Drawing.Bitmap($japanesePreviewWidth, $japanesePreviewHeight)
                $japanesePreviewGraphics = [System.Drawing.Graphics]::FromImage($japanesePreviewBitmap)
                try {
                    $japanesePreviewGraphics.CopyFromScreen(
                        $japanesePreviewBounds.Left,
                        $japanesePreviewBounds.Top,
                        0,
                        0,
                        [System.Drawing.Size]::new($japanesePreviewWidth, $japanesePreviewHeight)
                    )
                    $japanesePreviewBitmap.Save($japanesePreviewFullPath, [System.Drawing.Imaging.ImageFormat]::Png)
                } finally {
                    $japanesePreviewGraphics.Dispose()
                    $japanesePreviewBitmap.Dispose()
                }
            } finally {
                if ($japanesePreviewDpiContext -ne [IntPtr]::Zero) {
                    [void][DshCaptureSmokeNative]::SetThreadDpiAwarenessContext($japanesePreviewDpiContext)
                }
            }
            $summary.japaneseWordPreview = $japanesePreviewFullPath
        }
        [void][DshCaptureSmokeNative]::SetCursorPos(0, 0)
        $previewFirstVisibleLine = [DshCaptureSmokeNative]::GetFirstVisibleLineForText(
            $resultWindow,
            $japaneseOriginalMarker
        )
        if ($previewFirstVisibleLine -lt 0 -or
            -not [DshCaptureSmokeNative]::WheelDescendantByText(
                $resultWindow,
                $japaneseOriginalMarker,
                -120
            )) {
            throw 'Could not locate or wheel-scroll the pinned original text.'
        }
        Start-Sleep -Milliseconds 120
        $previewScrolledLine = [DshCaptureSmokeNative]::GetFirstVisibleLineForText(
            $resultWindow,
            $japaneseOriginalMarker
        )
        if ($previewScrolledLine -le $previewFirstVisibleLine) {
            throw 'The pinned original text did not scroll with the mouse wheel.'
        }
        $originalHeightBeforeDrag = [DshCaptureSmokeNative]::GetDescendantHeightForText(
            $resultWindow,
            $japaneseOriginalMarker
        )
        $splitterLogBefore = (Read-LogSafe $logPath).Length
        if ($originalHeightBeforeDrag -le 0 -or
            -not [DshCaptureSmokeNative]::DragDescendantPhysicalByText(
                $resultWindow,
                '拖动调整原文高度',
                72
            )) {
            throw 'Could not locate the original-text height splitter.'
        }
        Start-Sleep -Milliseconds 120
        $originalHeightAfterDrag = [DshCaptureSmokeNative]::GetDescendantHeightForText(
            $resultWindow,
            $japaneseOriginalMarker
        )
        if ($originalHeightAfterDrag -le $originalHeightBeforeDrag) {
            throw "The original text area did not grow: before=$originalHeightBeforeDrag after=$originalHeightAfterDrag"
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'original text resize log' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring([Math]::Min($splitterLogBefore, $currentLog.Length)).Contains(
                'Result original text height changed'
            )
        }
        $summary.originalTextWheel = $true
        $summary.originalTextResize = $true
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '意思拆解')) {
            throw 'Could not switch the Japanese result to the meaning tab.'
        }
        Start-Sleep -Milliseconds 100
        $japaneseMeaning = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if (-not $japaneseMeaning.Contains('未然形') -or
            $japaneseMeaning.Contains('It must be handed over without anyone knowing.') -or
            $japaneseMeaning.Contains('可理解英文')) {
            throw ('A Japanese meaning tab contained English simplification or lacked the Chinese explanation: ' +
                $japaneseMeaning.Replace([Environment]::NewLine, ' | '))
        }

        $longParagraph = (@(1..60 | ForEach-Object {
            '滚动测试第{0}行：这段文字用于确认放大字号后仍可用鼠标滚轮读到内容末尾。' -f $_
        }) -join [Environment]::NewLine)
        $longWordMeaning = (@(1..45 | ForEach-Object {
            '滚动测试词义第{0}行：释义较长时，隐藏滚动条也要能够继续阅读。' -f $_
        }) -join [Environment]::NewLine)
        $longScrollLogBefore = (Read-LogSafe $logPath).Length
        Write-Utf8JsonAtomic -Path (Join-Path $stateDir ('result-{0}.json' -f $captureId)) -Value ([ordered]@{
            ok = $true; model = 'scroll-model'; markdown = ''
            structured = [ordered]@{
                sourceLanguage = 'en'; sourceType = 'sentence'; recognizedText = $originalMarker
                translationZh = $longParagraph
                translationEn = ''; explanation = '用于验证放大字号后的长内容滚动。'
                grammar = @(); collocations = @(); pitfalls = @(); markdown = ''
                words = @(
                    [ordered]@{
                        word='scrolling'; dictionaryForm='scrolling'; partOfSpeech='n.'
                        meaningsZh=@($longWordMeaning); modelMeaningsZh=@()
                        dictionarySource='ECDICT'; dictionaryHeadword='scrolling'
                    }
                )
            }
        })
        Wait-Until -Timeout $TimeoutSeconds -Description 'long scroll result' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring([Math]::Min($longScrollLogBefore, $currentLog.Length)).Contains(
                ('Result panes populated for {0}: mode=structured; layout=single; words=1; meanings=1; original=True; active=meaning.' -f $captureId)
            )
        }
        [void][DshCaptureSmokeNative]::SetCursorPos(0, 0)
        Start-Sleep -Milliseconds 200
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '译文')) {
            throw 'Could not switch to the long translation result.'
        }
        Start-Sleep -Milliseconds 120
        $translationScrollBefore = [DshCaptureSmokeNative]::GetFirstVisibleLineForText(
            $resultWindow,
            '滚动测试第1行'
        )
        if ($translationScrollBefore -lt 0 -or
            -not [DshCaptureSmokeNative]::WheelDescendantByText(
                $resultWindow,
                '滚动测试第1行',
                -120
            )) {
            throw 'Could not wheel-scroll long translation content.'
        }
        Start-Sleep -Milliseconds 120
        $translationScrollAfter = [DshCaptureSmokeNative]::GetFirstVisibleLineForText(
            $resultWindow,
            '滚动测试第1行'
        )
        if ($translationScrollAfter -le $translationScrollBefore) {
            throw 'Long translation content did not scroll with the mouse wheel.'
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '单词释义')) {
            throw 'Could not switch to the long word result.'
        }
        Start-Sleep -Milliseconds 120
        $wordScrollBefore = [DshCaptureSmokeNative]::GetFirstVisibleLineForText(
            $resultWindow,
            '滚动测试词义第1行'
        )
        if ($wordScrollBefore -lt 0 -or
            -not [DshCaptureSmokeNative]::WheelDescendantByText(
                $resultWindow,
                '滚动测试词义第1行',
                -120
            )) {
            throw 'Could not wheel-scroll long word content.'
        }
        Start-Sleep -Milliseconds 120
        $wordScrollAfter = [DshCaptureSmokeNative]::GetFirstVisibleLineForText(
            $resultWindow,
            '滚动测试词义第1行'
        )
        if ($wordScrollAfter -le $wordScrollBefore) {
            throw 'Long word content did not scroll with the mouse wheel.'
        }
        $summary.hiddenScrollbars = $true

        $wordFailureLogBefore = (Read-LogSafe $logPath).Length
        Write-Utf8JsonAtomic -Path (Join-Path $stateDir ('result-{0}.json' -f $captureId)) -Value ([ordered]@{
            ok = $true; model = 'dictionary-model'; markdown = ''
            wordWarning = '单词释义生成失败：模拟超时'
            structured = [ordered]@{
                sourceLanguage = 'ja'; sourceType = 'sentence'
                recognizedText = '目瞑んな'; translationZh = '别闭上眼睛。'
                explanation = '这句话是在直接要求对方不要闭眼。'
                translationEn = ''; words = @(); grammar = @(); collocations = @(); pitfalls = @(); markdown = ''
            }
        })
        Wait-Until -Timeout $TimeoutSeconds -Description 'localized word failure state' -Condition {
            $currentLog = Read-LogSafe $logPath
            return $currentLog.Substring([Math]::Min($wordFailureLogBefore, $currentLog.Length)).Contains(
                ('Result panes populated for {0}: mode=structured; layout=single; words=0; meanings=1; original=True;' -f $captureId))
        }
        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '单词释义')) {
            throw 'Could not switch to the failed word tab.'
        }
        Start-Sleep -Milliseconds 100
        $failedWordText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if ($failedWordText.Contains('词义还在整理中') -or
            -not $failedWordText.Contains('没有生成可显示的词义') -or
            -not $failedWordText.Contains('模拟超时')) {
            throw 'The completed word request remained in a loading state.'
        }

        Write-Utf8JsonAtomic -Path (Join-Path $stateDir ('result-{0}.json' -f $captureId)) -Value ([ordered]@{
            ok = $true; model = 'smoke-model'; structured = [ordered]@{ sourceType = 'mixed' }
        })
        Wait-Until -Timeout $TimeoutSeconds -Description 'localized empty result state' -Condition {
            (Read-LogSafe $logPath).Contains(
                ('Result panes populated for {0}: mode=empty; layout=single; words=0; meanings=0; original=False; active=translation.' -f $captureId))
        }
        $emptyMainText = [DshCaptureSmokeNative]::GetDescendantText($resultWindow)
        if (-not $emptyMainText.Contains('未识别到文字') -or
            -not $emptyMainText.Contains('请重新框选更清晰、完整的单词或句子') -or
            -not $emptyMainText.Contains('未识别到文字 · 请重新框选')) {
            throw 'Empty result did not show a localized recovery state.'
        }
        $summary.emptyResultState = $true

        if (-not [DshCaptureSmokeNative]::ClickDescendantByText($resultWindow, '关闭')) {
            throw 'Could not close the result window from its upper-right close control.'
        }
        Wait-Until -Timeout $TimeoutSeconds -Description 'closed result window' -Condition {
            -not [DshCaptureSmokeNative]::IsWindow($resultWindow)
        }
        $summary.mainCloseButton = $true

        $cancelId = 'cancel-' + [Guid]::NewGuid().ToString('N')
        $overlayCountBefore = [regex]::Matches(
            (Read-LogSafe $logPath),
            'Selection overlay opened over virtual screen').Count
        Write-Utf8JsonAtomic -Path (Join-Path $stateDir 'capture-request.json') -Value ([ordered]@{ id = $cancelId })
        Wait-Until -Timeout $TimeoutSeconds -Description 'cancellable host request overlay' -Condition {
            [regex]::Matches(
                (Read-LogSafe $logPath),
                'Selection overlay opened over virtual screen').Count -gt $overlayCountBefore
        }
        $cancelLog = Read-LogSafe $logPath
        $cancelMatches = [regex]::Matches(
            $cancelLog,
            'Selection overlay opened .*; hwnd=0x([0-9A-Fa-f]+)'
        )
        if ($cancelMatches.Count -eq 0) {
            throw 'Could not locate the second selection overlay.'
        }
        $cancelOverlay = [IntPtr]::new(
            [Convert]::ToInt64($cancelMatches[$cancelMatches.Count - 1].Groups[1].Value, 16)
        )
        [void][DshCaptureSmokeNative]::PostMessage($cancelOverlay, 0x0100, [IntPtr]0x1B, [IntPtr]0)
        $cancelLine = Read-NextProtocolLine -Process $process -Timeout $TimeoutSeconds
        $cancelEvent = Test-JsonEvent -Line $cancelLine -ExpectedType 'capture-cancelled'
        if ([string]$cancelEvent.id -ne $cancelId) {
            throw "Capture cancellation id mismatch: $cancelLine"
        }
        $summary.cancelledRequestEvent = $true

        $summary.capture = $captureLine
        $summary.unifiedResultTextBytes = [System.Text.Encoding]::UTF8.GetByteCount($allText)
        $summary.selectionLookupMatched = $true
        $summary.selectionLookupNotFound = $true
        $summary.singleResultWindow = $true
        $summary.tabbedPanes = $true
        if ((Read-LogSafe $logPath).Contains('Unhandled UI callback error')) {
            throw 'A UI callback raised an unhandled error during the interaction smoke.'
        }
        $summary.uiResult = 'single resizable result window, pinned original, tabbed translation/words/meaning, and lookup update passed'
    }

    $sentinelPaths = @(
        (Join-Path $stateDir 'helper-exit'),
        (Join-Path $stateDir 'exit.control'),
        (Join-Path $stateDir 'exit')
    )
    foreach ($sentinelPath in $sentinelPaths) { Write-Utf8TextAtomic $sentinelPath '' }
    $summary.firstExit = Read-NextProtocolLine $process $TimeoutSeconds
    [void](Test-JsonEvent $summary.firstExit 'exit')
    Complete-HelperRun $currentRecord $TimeoutSeconds
    Wait-Until -Timeout $TimeoutSeconds -Description 'sentinel cleanup' -Condition {
        foreach ($sentinelPath in $sentinelPaths) {
            if ([System.IO.File]::Exists($sentinelPath)) { return $false }
        }
        return $true
    }
    $summary.sentinelsRemoved = $true

    $currentRecord = Start-HelperProcess $startInfo $helperRuns
    $process = $currentRecord.Process
    $summary.restartAfterSentinels = Read-NextProtocolLine $process $TimeoutSeconds
    [void](Test-JsonEvent $summary.restartAfterSentinels 'ready')
    Start-Sleep -Milliseconds 650
    if ($process.HasExited) { throw 'Restart exited immediately after sentinel shutdown.' }

    Write-Utf8JsonAtomic $controlPath ([ordered]@{ action = 'exit' })
    $summary.secondExit = Read-NextProtocolLine $process $TimeoutSeconds
    [void](Test-JsonEvent $summary.secondExit 'exit')
    Complete-HelperRun $currentRecord $TimeoutSeconds
    if ([System.IO.File]::Exists($controlPath)) { throw 'Exit control file remained.' }
    $summary.controlExit = $true

    $currentRecord = Start-HelperProcess $startInfo $helperRuns
    $process = $currentRecord.Process
    [void](Test-JsonEvent (Read-NextProtocolLine $process $TimeoutSeconds) 'ready')
    Start-Sleep -Milliseconds 650
    if ($process.HasExited) { throw 'Restart after exit control exited immediately.' }
    $summary.restartAfterExit = $true

    Write-Utf8JsonAtomic $controlPath ([ordered]@{ action = 'hotkey'; hotkey = $restartHotkey })
    $restartEvent = Test-JsonEvent (Read-NextProtocolLine $process $TimeoutSeconds) 'hotkey'
    if ([string]$restartEvent.hotkey -ne $restartHotkey) { throw 'Restart hotkey mismatch.' }
    Wait-Until -Timeout $TimeoutSeconds -Description 'restart hotkey consumption' -Condition { -not [System.IO.File]::Exists($controlPath) }

    Write-Utf8TextAtomic (Join-Path $stateDir 'exit') ''
    $summary.thirdExit = Read-NextProtocolLine $process $TimeoutSeconds
    [void](Test-JsonEvent $summary.thirdExit 'exit')
    Complete-HelperRun $currentRecord $TimeoutSeconds
    if ([System.IO.File]::Exists((Join-Path $stateDir 'exit'))) { throw 'Exit sentinel remained.' }

    foreach ($preservedPath in @(
        (Join-Path $stateDir 'helper-config.json'),
        (Join-Path $stateDir 'settings.json'),
        (Join-Path $stateDir 'user-state.json')
    )) {
        if (-not [System.IO.File]::Exists($preservedPath)) { throw "User state removed: $preservedPath" }
    }
    $summary.userStatePreserved = $true
    $summary.exitCode = $currentRecord.Process.ExitCode
    $summary.log = Read-LogSafe $logPath
    if ($summary.log.Contains('Result bubble cleanup failed') -or
        $summary.log.Contains('Unhandled UI callback error')) {
        throw 'A result window cleanup callback raised an unhandled error.'
    }
    $summary.passed = $true
    $succeeded = $true
    $summary | ConvertTo-Json -Depth 6
} catch {
    [pscustomobject]@{
        passed = $false
        error = $_.Exception.Message
        stateDir = $stateDir
        log = Read-LogSafe $logPath
    } | ConvertTo-Json -Depth 4
    throw
} finally {
    foreach ($record in $helperRuns) {
        $process = $record.Process
        if ($null -ne $process -and -not $process.HasExited) {
            try { $process.Kill(); $process.WaitForExit(3000) | Out-Null } catch {}
        }
        if ($null -ne $process) { $process.Dispose() }
    }
    if ($succeeded) {
        $resolvedState = [System.IO.Path]::GetFullPath($stateDir)
        $tempRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\') + '\'
        if ($resolvedState.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
            [System.IO.Path]::GetFileName($resolvedState).StartsWith('dsh-capture-smoke-')) {
            Remove-Item -LiteralPath $resolvedState -Recurse -Force
        }
    }
}
