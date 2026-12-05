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
    'ConvertTo-ResultExplanationText',
    'ConvertTo-SafeSingleLineText',
    'ConvertTo-ResultModelOptions',
    'Test-WindowsDarkApps',
    'Get-CardPalette',
    'Get-ResultModelButtonText',
    'Cancel-ResultWordLookups',
    'Complete-ResultWordLookupRequests',
    'Update-ResultLookupAnimation',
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

$truncatedExplanation = ConvertTo-ResultExplanationText -Value (
    '{"translationEn":"","explanation":"力を失えば、私たちには価値がない。' +
    '这里把力量看成价值的前提。'
)
Assert-Equal `
    $truncatedExplanation `
    '力を失えば、私たちには価値がない。这里把力量看成价值的前提。' `
    'truncated explanation recovery'
$jsonOnlyExplanation = ConvertTo-ResultExplanationText -Value (
    '{"translationEn":"","words":[]}'
)
Assert-Equal $jsonOnlyExplanation '' 'JSON-only explanation suppression'
$escapedExplanation = ConvertTo-ResultExplanationText -Value (
    '{"translationEn":"","explanation":"第一行\n第二行"}'
)
if ($escapedExplanation -notmatch '^第一行\r?\n第二行$') {
    throw "escaped explanation recovery failed: $escapedExplanation"
}

$startLookupDefinition = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Start-ResultWordLookup'
}, $true)
if ($null -eq $startLookupDefinition) {
    throw 'Missing helper function: Start-ResultWordLookup'
}
$startLookupText = $startLookupDefinition.Extent.Text
$activeLookupPosition = $startLookupText.IndexOf(
    '$ResultState.ActiveLookupKey = $lookupKey',
    [StringComparison]::Ordinal
)
$cacheLookupPosition = $startLookupText.IndexOf(
    'if ($ResultState.LookupCache.ContainsKey($lookupKey))',
    [StringComparison]::Ordinal
)
$localLookupPosition = $startLookupText.IndexOf(
    'if ([string]::IsNullOrWhiteSpace([string]$ResultState.LookupUrl))',
    [StringComparison]::Ordinal
)
if ($activeLookupPosition -lt 0 -or
    $cacheLookupPosition -lt 0 -or
    $localLookupPosition -lt 0 -or
    $activeLookupPosition -gt $cacheLookupPosition -or
    $activeLookupPosition -gt $localLookupPosition) {
    throw 'ActiveLookupKey must be set before cached or local lookup returns.'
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
    $ocrButton = [System.Windows.Forms.Button]::new()
    $analysisButton = [System.Windows.Forms.Button]::new()
    $statusLabel = [System.Windows.Forms.Label]::new()
    $modelState = @{
        Id = 'smoke-model-switch'
        OcrModel = $ocrButton
        AnalysisModel = $analysisButton
        Model = $analysisButton
        OcrModelMenu = $null
        AnalysisModelMenu = $null
        ModelMenu = $null
        Status = $statusLabel
        SelectedOcrProvider = 'provider-one'
        SelectedOcrModel = 'vision-one'
        SelectedAnalysisProvider = 'analysis-one'
        SelectedAnalysisModel = 'text-one'
        SelectedProvider = 'analysis-one'
        SelectedModel = 'text-one'
        OcrModels = @(
            [pscustomobject]@{
                Provider='provider-one'; ProviderName='Provider One'
                Model='vision-one'; Name='Vision One'
            },
            [pscustomobject]@{
                Provider='provider-two'; ProviderName='Provider Two'
                Model='vision-two'; Name='Vision Two'
            }
        )
        AnalysisModels = @(
            [pscustomobject]@{
                Provider='analysis-one'; ProviderName='Analysis One'
                Model='text-one'; Name='Text One'
            },
            [pscustomobject]@{
                Provider='analysis-two'; ProviderName='Analysis Two'
                Model='text-two'; Name='Text Two'
            }
        )
        AvailableModels = @()
        LookupCache = @{ quick = [pscustomobject]@{ Word = 'quick' } }
        LookupPending = @{}
        LookupGeneration = 0
        LookupRequestTimer = $null
        ActiveLookupKey = 'quick'
    }
    try {
        Update-ResultModelSelector -ResultState $modelState -Kind 'ocr'
        Update-ResultModelSelector -ResultState $modelState -Kind 'analysis'
        Assert-Equal `
            -Actual $modelState.OcrModelMenu.Items.Count `
            -Expected 5 `
            -Label 'OCR model menu item count'
        Assert-Equal `
            -Actual $modelState.AnalysisModelMenu.Items.Count `
            -Expected 5 `
            -Label 'analysis model menu item count'
        $alternateOcr = @(
            $modelState.OcrModelMenu.Items |
                Where-Object {
                    $null -ne $_.Tag -and
                    [string]$_.Tag.Provider -eq 'provider-two' -and
                    [string]$_.Tag.Model -eq 'vision-two'
                }
        )
        if ($alternateOcr.Count -ne 1) { throw 'Alternate OCR model menu item was not created.' }
        $alternateOcr[0].PerformClick()
        Assert-Equal `
            -Actual $modelState.SelectedOcrModel `
            -Expected 'vision-two' `
            -Label 'OCR model menu selection'
        Assert-Equal `
            -Actual $protocolEvents.Count `
            -Expected 1 `
            -Label 'OCR model protocol event count'
        $firstEvent = $protocolEvents[0]
        Assert-Equal $firstEvent.type 'model-settings' 'OCR event type'
        Assert-Equal $firstEvent.id 'smoke-model-switch' 'OCR event capture id'
        Assert-Equal $firstEvent.ocrProvider 'provider-two' 'OCR event provider'
        Assert-Equal $firstEvent.ocrModel 'vision-two' 'OCR event model'
        Assert-Equal $firstEvent.analysisProvider 'analysis-one' 'OCR event analysis provider'
        Assert-Equal $firstEvent.analysisModel 'text-one' 'OCR event analysis model'

        $statusLabel.Text = '稳定状态'
        $alternateOcr[0].PerformClick()
        Assert-Equal `
            -Actual $protocolEvents.Count `
            -Expected 1 `
            -Label 'same OCR model event count'
        Assert-Equal `
            -Actual $statusLabel.Text `
            -Expected '稳定状态' `
            -Label 'same OCR model status'

        $alternateAnalysis = @(
            $modelState.AnalysisModelMenu.Items |
                Where-Object {
                    $null -ne $_.Tag -and
                    [string]$_.Tag.Provider -eq 'analysis-two' -and
                    [string]$_.Tag.Model -eq 'text-two'
                }
        )
        if ($alternateAnalysis.Count -ne 1) {
            throw 'Alternate analysis model menu item was not created.'
        }
        $alternateAnalysis[0].PerformClick()
        Assert-Equal `
            -Actual $modelState.SelectedAnalysisModel `
            -Expected 'text-two' `
            -Label 'analysis model menu selection'
        Assert-Equal `
            -Actual $protocolEvents.Count `
            -Expected 2 `
            -Label 'combined model protocol event count'
        $secondEvent = $protocolEvents[1]
        Assert-Equal $secondEvent.type 'model-settings' 'analysis event type'
        Assert-Equal $secondEvent.id 'smoke-model-switch' 'analysis event capture id'
        Assert-Equal $secondEvent.ocrProvider 'provider-two' 'analysis event OCR provider'
        Assert-Equal $secondEvent.ocrModel 'vision-two' 'analysis event OCR model'
        Assert-Equal $secondEvent.analysisProvider 'analysis-two' 'analysis event provider'
        Assert-Equal $secondEvent.analysisModel 'text-two' 'analysis event model'
        Assert-Equal $modelState.LookupCache.Count 0 'model change lookup cache reset'
        if ($statusLabel.Text -notlike '*重新分析*') {
            throw 'Model change did not request an immediate host rerun in the status line.'
        }

        $statusLabel.Text = '分析完成'
        $alternateAnalysis[0].PerformClick()
        Assert-Equal `
            -Actual $protocolEvents.Count `
            -Expected 2 `
            -Label 'same analysis model event count'
        Assert-Equal `
            -Actual $statusLabel.Text `
            -Expected '分析完成' `
            -Label 'same analysis model status'

        $fakeClient = [System.Net.WebClient]::new()
        $modelState.LookupPending['quick'] = [pscustomobject]@{
            Key = 'quick'; Query = 'quick'; Mode = 'selection'
            Client = $fakeClient; Task = $null
            StartedAt = [DateTime]::UtcNow; Generation = 0
        }
        $modelState.ActiveLookupKey = 'quick'
        $generationBeforeCancel = [int]$modelState.LookupGeneration
        Cancel-ResultWordLookups -ResultState $modelState
        Assert-Equal `
            $modelState.LookupGeneration `
            ($generationBeforeCancel + 1) `
            'lookup generation increment'
        Assert-Equal $modelState.LookupPending.Count 0 'in-flight lookup cancellation'
        Assert-Equal $modelState.ActiveLookupKey '' 'active lookup reset'

        $staleClient = [System.Net.WebClient]::new()
        $modelState.LookupPending['stale'] = [pscustomobject]@{
            Key = 'stale'; Query = 'stale'; Mode = 'selection'
            Client = $staleClient; Task = $null
            StartedAt = [DateTime]::UtcNow; Generation = 0
        }
        Complete-ResultWordLookupRequests -ResultState $modelState
        Assert-Equal $modelState.LookupPending.Count 0 'stale lookup removal'
        Assert-Equal $modelState.LookupCache.Count 0 'stale lookup not cached'
    } finally {
        if ($null -ne $modelState.OcrModelMenu) {
            $modelState.OcrModelMenu.Dispose()
        }
        if ($null -ne $modelState.AnalysisModelMenu) {
            $modelState.AnalysisModelMenu.Dispose()
        }
        $ocrButton.Dispose()
        $analysisButton.Dispose()
        $statusLabel.Dispose()
    }

    [ordered]@{
        ok = $true
        segmentedJapanese = '使'
        unsegmentedJapanese = '使'
        japaneseNegativeForm = '使わず'
        japaneseVerbStem = '渡さ'
        englishFallback = 'quick'
        ocrQuickSwitch = 'provider-two/vision-two'
        analysisQuickSwitch = 'analysis-two/text-two'
        modelSettingsEvent = 'ocr+analysis pairs'
        sameModelNoop = $true
        lookupCancellation = $true
        staleLookupIgnored = $true
        activeSelectionBeforeCache = $true
    } | ConvertTo-Json
} finally {
    $box.Dispose()
}
