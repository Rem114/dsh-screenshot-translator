#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$HelperPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms

if ([string]::IsNullOrWhiteSpace($HelperPath)) {
    $HelperPath = Join-Path $PSScriptRoot '..\..\lib\screenshot-capture.ps1'
}
$resolvedHelper = [System.IO.Path]::GetFullPath($HelperPath)
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $resolvedHelper,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) {
    throw ("Could not parse helper: " + ($parseErrors[0].Message))
}

$requiredFunctions = @(
    'Get-TextElementAtCharacterIndex',
    'Get-JapaneseLookupSegmentAtCharacterIndex',
    'Get-WordAtCharacterIndex',
    'Get-ObjectProperty',
    'ConvertTo-SafeDisplayText',
    'Limit-DisplayText',
    'ConvertTo-SafeSingleLineText',
    'ConvertTo-ResultModelOptions',
    'Update-ResultModelSelector'
)
$functionAsts = @(
    $ast.FindAll(
        {
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -in $requiredFunctions
        },
        $true
    )
)
foreach ($name in $requiredFunctions) {
    $definition = $functionAsts | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if ($null -eq $definition) { throw "Missing helper function: $name" }
    Invoke-Expression $definition.Extent.Text
}

function Assert-Equal {
    param([object]$Actual, [object]$Expected, [string]$Label)
    if (-not [object]::Equals($Actual, $Expected)) {
        throw "$Label expected '$Expected', got '$Actual'."
    }
}

$box = [System.Windows.Forms.RichTextBox]::new()
try {
    $box.Text = '彼は使っている。'
    $segments = @(
        [pscustomobject]@{ Text = '彼'; Start = 0; End = 1; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'は'; Start = 1; End = 2; Kind = 'fallback' },
        [pscustomobject]@{ Text = '使'; Start = 2; End = 3; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'って'; Start = 3; End = 5; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'いる'; Start = 5; End = 7; Kind = 'fallback' }
    )
    $knownWords = @(
        [pscustomobject]@{ Word = '使っている' }
    )

    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 2 `
            -KnownWords $knownWords -Segments $segments -Language 'ja') `
        -Expected '使' `
        -Label 'segmented Japanese hover'
    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 2 `
            -KnownWords $knownWords -Segments @() -Language 'ja') `
        -Expected '使' `
        -Label 'unsegmented Japanese fallback'
    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 7 `
            -Segments $segments -Language 'ja') `
        -Expected '' `
        -Label 'Japanese punctuation hover'

    $box.Text = 'これで気を使わずに済む'
    $negativeSegments = @(
        [pscustomobject]@{ Text = '気'; Start = 3; End = 4; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'を'; Start = 4; End = 5; Kind = 'fallback' },
        [pscustomobject]@{ Text = '使'; Start = 5; End = 6; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'わ'; Start = 6; End = 7; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'ず'; Start = 7; End = 8; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'に'; Start = 8; End = 9; Kind = 'fallback' },
        [pscustomobject]@{ Text = '済む'; Start = 9; End = 11; Kind = 'fallback' },
        [pscustomobject]@{ Text = '気を使'; Start = 3; End = 6; Kind = 'dictionary' },
        [pscustomobject]@{ Text = '使'; Start = 5; End = 6; Kind = 'dictionary' },
        [pscustomobject]@{ Text = '使わ'; Start = 5; End = 7; Kind = 'dictionary' },
        [pscustomobject]@{ Text = '使わず'; Start = 5; End = 8; Kind = 'dictionary' }
    )
    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 5 `
            -Segments $negativeSegments -Language 'ja') `
        -Expected '使わず' `
        -Label 'Japanese negative verb span'
    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 7 `
            -Segments $negativeSegments -Language 'ja') `
        -Expected '使わず' `
        -Label 'Japanese negative verb span from suffix'

    $box.Text = '渡さねばならない'
    $verbStemSegments = @(
        [pscustomobject]@{ Text = '渡'; Start = 0; End = 1; Kind = 'fallback' },
        [pscustomobject]@{ Text = 'さ'; Start = 1; End = 2; Kind = 'fallback' },
        [pscustomobject]@{ Text = '渡'; Start = 0; End = 1; Kind = 'dictionary' },
        [pscustomobject]@{ Text = '渡さ'; Start = 0; End = 2; Kind = 'dictionary' },
        [pscustomobject]@{ Text = 'さ'; Start = 1; End = 2; Kind = 'dictionary' }
    )
    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 1 `
            -Segments $verbStemSegments -Language 'ja') `
        -Expected '渡さ' `
        -Label 'Japanese verb stem over kana suffix'

    $box.Text = 'The quick brown fox'
    Assert-Equal `
        -Actual (Get-WordAtCharacterIndex -TextBox $box -CharacterIndex 5 -Language 'en') `
        -Expected 'quick' `
        -Label 'English fallback'

    $protocolEvents = New-Object System.Collections.Generic.List[object]
    function Write-ProtocolEvent {
        param([System.Collections.IDictionary]$Payload)
        [void]$protocolEvents.Add($Payload)
    }
    $modelButton = [System.Windows.Forms.Button]::new()
    $modelState = @{
        Model = $modelButton
        ModelMenu = $null
        SelectedProvider = 'provider-one'
        SelectedModel = 'vision-one'
        AvailableModels = @(
            [pscustomobject]@{
                Provider='provider-one'; ProviderName='Provider One'
                Model='vision-one'; Name='Vision One'
            },
            [pscustomobject]@{
                Provider='provider-two'; ProviderName='Provider Two'
                Model='vision-two'; Name='Vision Two'
            }
        )
    }
    try {
        Update-ResultModelSelector -ResultState $modelState
        Assert-Equal `
            -Actual $modelState.ModelMenu.Items.Count `
            -Expected 5 `
            -Label 'model menu item count'
        $alternate = @(
            $modelState.ModelMenu.Items |
                Where-Object {
                    $null -ne $_.Tag -and
                    [string]$_.Tag.Provider -eq 'provider-two' -and
                    [string]$_.Tag.Model -eq 'vision-two'
                }
        )
        if ($alternate.Count -ne 1) { throw 'Alternate model menu item was not created.' }
        $alternate[0].PerformClick()
        Assert-Equal `
            -Actual $modelState.SelectedModel `
            -Expected 'vision-two' `
            -Label 'model menu selection'
        Assert-Equal `
            -Actual $protocolEvents.Count `
            -Expected 1 `
            -Label 'model protocol event count'
        Assert-Equal `
            -Actual $protocolEvents[0].type `
            -Expected 'model-settings' `
            -Label 'model protocol event type'
        Assert-Equal `
            -Actual $protocolEvents[0].provider `
            -Expected 'provider-two' `
            -Label 'model protocol provider'
    } finally {
        if ($null -ne $modelState.ModelMenu) { $modelState.ModelMenu.Dispose() }
        $modelButton.Dispose()
    }

    [ordered]@{
        ok = $true
        segmentedJapanese = '使'
        unsegmentedJapanese = '使'
        japaneseNegativeForm = '使わず'
        japaneseVerbStem = '渡さ'
        englishFallback = 'quick'
        modelQuickSwitch = 'provider-two/vision-two'
    } | ConvertTo-Json
} finally {
    $box.Dispose()
}
