import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { setTimeout as delay } from 'node:timers/promises';
import { applyScreenshotTranslator } from '../../lib/screenshot-translator.js';

// Stop before hotkey registration. Construct real controls without showing the form.
test('private lookup, offline clipboard and manual lookup on Windows', { skip: process.platform !== 'win32' }, async t => {
  const source = await fs.readFile(new URL('../../lib/screenshot-capture.ps1', import.meta.url), 'utf8');
  const end = source.indexOf("\n}", source.indexOf("'@", source.indexOf('public static class NativeMethods')));
  const stop = source.indexOf('\n}', end + 2);
  assert.ok(stop > end && end > 0);
  const prefix = source.slice(0, stop + 2).replace(/    \$form\.Show\(\)\s+Set-ResultWindowTopMost -Form \$form\s+\$form\.Activate\(\)/, '    [void]$form.Handle');
  assert.ok(!prefix.includes('$script:HotkeyWindow = New-Object') && !prefix.slice(prefix.indexOf('function Show-ResultBubble')).includes('$form.Show()'));
  const script = prefix + String.raw`
function Get-ResultClipboardSequence { return $script:seq }
function Read-ResultClipboardText { $script:reads++; return 'species' }
try {
    $script:seq = 1
    $script:reads = 0
    $anonymous = [Net.WebClient]::new()
    $anonymous.Proxy = $null
    try { $anonymous.UploadString($script:LookupUri, '{}'); throw 'anonymous accepted' }
    catch { if ($_.Exception.GetBaseException().Response.StatusCode -ne 401) { throw } }
    finally { $anonymous.Dispose() }
    $form = Show-ResultBubble -Id 'test-species' -SelectionBounds ([Drawing.Rectangle]::new(100,100,100,50))
    $state = $form.Tag
    $state.SourceLanguage = 'en'
    $state.LookupUrl = 'http://127.0.0.1:1/obsolete'
    $script:ResultWindows[$state.Id] = [pscustomobject]@{Tag=$state; Visible=$true; IsDisposed=$false}
    Invoke-ResultClipboardHousekeeping
    if ($state.ClipboardToggle.Checked -or $script:reads) { throw 'default on' }
    $state.ClipboardToggle.Checked = $true
    Invoke-ResultClipboardHousekeeping
    if ($script:reads) { throw 'old clipboard read' }
    foreach ($bad in @('https://example.com','C:\data','1234',('a'*65),('a'+[char]10+'b'))) {
        if (Test-ResultClipboardText $bad) { throw 'filter' }
    }
    $script:seq++
    Invoke-ResultClipboardHousekeeping
    for ($i=0; $i -lt 150 -and $script:ClipboardPending.Count; $i++) {
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 20
        Invoke-ResultClipboardHousekeeping
    }
    if ($script:reads -ne 1 -or $state.WordBody.Text -notmatch '物种') { throw ('clipboard: '+$state.WordBody.Text) }
    if ($state.WordTagRows.Count -lt 1 -or !$state.WordBody.Text.Contains([string]$state.WordTagRows[0].Anchor)) { throw 'missing tags' }
    $script:seq++
    Invoke-ResultClipboardHousekeeping
    $state.ClipboardToggle.Checked = $false
    $script:seq++
    Invoke-ResultClipboardHousekeeping
    if ($script:reads -ne 2 -or $script:ClipboardPending.Count) { throw 'off' }
    $state.WordBody.Clear()
    $state.OriginalBody.Text = 'A species.'
    $state.SelectedAnalysisProvider = 'test'
    $state.SelectedAnalysisModel = 'offline'
    [void](Start-ResultWordLookup -ResultState $state -Query species -Mode selection)
    for ($i=0; $i -lt 150 -and $state.LookupPending.Count; $i++) {
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 20
        Complete-ResultWordLookupRequests -ResultState $state
    }
    if ($state.WordBody.Text -notmatch '物种') { throw ('manual: '+$state.WordBody.Text) }
    $report = 'ok'
} catch { $report = $_.Exception.Message + ' ' + $_.ScriptStackTrace }
[IO.File]::WriteAllText((Join-Path $StateDir 'verified'),$report)
`;
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'translator-lookup-'));
  const helperScriptPath = path.join(root, 'probe.ps1');
  const bundledDictionaryDir = path.join(root, 'sample');
  await fs.mkdir(bundledDictionaryDir);
  await fs.writeFile(helperScriptPath, script);
  await fs.writeFile(path.join(bundledDictionaryDir, 'ecdict.csv'), 'id,word,sw,phonetic,definition,translation,pos,collins,oxford,tag,bnc,frq,exchange,detail,audio\n1,species,species,spiːʃiːz,kind,物种,n:100,5,1,cet4,1000,900,,,');
  let models = 0;
  const handle = applyScreenshotTranslator({
    webServer: {register() {}}, logger: {info() {}, warn: console.warn},
    llm: {stream() { models++; throw Error('offline'); }},
  }, { dataDir: root, dictionaryDataDir: path.join(root,'dict'), helperScriptPath, bundledDictionaryDir,
    autoImportDictionaries: true, bundledDictionaries: ['ecdict.csv'] });
  t.after(async () => {
    await handle.dispose();
    await fs.rm(root, {recursive:true, force:true, maxRetries:5});
  });
  await handle.ready;
  for (let i=0; i<100; i++) {
    const result = await fs.readFile(path.join(root,'verified'),'utf8').catch(() => '');
    if (result) { assert.equal(result, 'ok'); assert.equal(models, 1); return; }
    await delay(100);
  }
  assert.fail(await fs.readFile(path.join(root,'helper.log'),'utf8').catch(() => 'no report'));
});
