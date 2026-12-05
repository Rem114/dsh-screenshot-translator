#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$Port,
    [Parameter(Mandatory = $true)]
    [string]$ReadyPath,
    [Parameter(Mandatory = $true)]
    [string]$RequestLogPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$encoding = [System.Text.UTF8Encoding]::new($false)

Add-Type -TypeDefinition @'
using System;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public static class DshLookupConcurrentResponse
{
    public static void SendAfter(
        TcpClient client,
        string json,
        int statusCode,
        int delayMilliseconds
    )
    {
        Thread thread = new Thread(delegate()
        {
            try
            {
                if (delayMilliseconds > 0) Thread.Sleep(delayMilliseconds);
                byte[] body = Encoding.UTF8.GetBytes(json);
                string reason = statusCode == 503 ? "Service Unavailable" : "OK";
                string headers =
                    "HTTP/1.1 " + statusCode + " " + reason + "\r\n" +
                    "Content-Type: application/json; charset=utf-8\r\n" +
                    "Connection: close\r\n" +
                    "Content-Length: " + body.Length + "\r\n\r\n";
                byte[] headerBytes = Encoding.ASCII.GetBytes(headers);
                NetworkStream stream = client.GetStream();
                stream.Write(headerBytes, 0, headerBytes.Length);
                stream.Write(body, 0, body.Length);
                stream.Flush();
            }
            catch
            {
            }
            finally
            {
                client.Close();
            }
        });
        thread.IsBackground = true;
        thread.Start();
    }
}
'@

function Read-HttpRequest {
    param([System.Net.Sockets.TcpClient]$Client)

    $stream = $Client.GetStream()
    $buffer = New-Object System.IO.MemoryStream
    $delimiter = [byte[]](13, 10, 13, 10)
    $headerEnd = -1
    while ($headerEnd -lt 0) {
        $chunk = New-Object byte[] 4096
        $read = $stream.Read($chunk, 0, $chunk.Length)
        if ($read -le 0) { throw 'Client disconnected before request headers were complete.' }
        $buffer.Write($chunk, 0, $read)
        $bytes = $buffer.ToArray()
        for ($index = 0; $index -le ($bytes.Length - $delimiter.Length); $index++) {
            $isDelimiter = $true
            for ($offset = 0; $offset -lt $delimiter.Length; $offset++) {
                if ($bytes[$index + $offset] -ne $delimiter[$offset]) {
                    $isDelimiter = $false
                    break
                }
            }
            if ($isDelimiter) {
                $headerEnd = $index
                break
            }
        }
    }

    $bytes = $buffer.ToArray()
    $headerText = [System.Text.Encoding]::ASCII.GetString($bytes, 0, $headerEnd)
    $contentLength = 0
    foreach ($line in @($headerText -split '\r\n')) {
        if ($line -match '^Content-Length:\s*(\d+)\s*$') {
            $contentLength = [int]$Matches[1]
        }
    }
    while ($bytes.Length -lt ($headerEnd + 4 + $contentLength)) {
        $chunk = New-Object byte[] 4096
        $read = $stream.Read($chunk, 0, $chunk.Length)
        if ($read -le 0) { break }
        $buffer.Write($chunk, 0, $read)
        $bytes = $buffer.ToArray()
    }
    $bytes = $buffer.ToArray()
    $bodyStart = $headerEnd + 4
    $available = [Math]::Min($contentLength, $bytes.Length - $bodyStart)
    $body = if ($available -gt 0) {
        [System.Text.Encoding]::UTF8.GetString($bytes, $bodyStart, $available)
    } else {
        ''
    }
    $buffer.Dispose()
    return $body
}

function Get-LookupResponse {
    param($Request)

    $text = [string]$Request.text
    $dictionaryOnly = (
        $null -ne $Request.PSObject.Properties['dictionaryOnly'] -and
        $Request.dictionaryOnly -eq $true
    )
    if ($dictionaryOnly) {
        if ($text -eq 'quick') {
            return [ordered]@{
                ok = $true
                state = 'dictionary-hit'
                words = @(
                    [ordered]@{
                        word = 'quick'
                        dictionaryForm = 'quick'
                        phonetic = 'kwɪk'
                        partOfSpeech = '形容词 (Adjective) · 程度副词'
                        meaningsZh = @(@'
🔈 UK/US: /kwɪk/
① SPEED (A1)
moving fast or doing something in a short time
快的；迅速的；敏捷的
• She gave him a quick glance.
她迅速瞥了他一眼。
• a quick learner
学得快的人
• quick dictionary example 01
词典滚动测试 01
• quick dictionary example 02
词典滚动测试 02
• quick dictionary example 03
词典滚动测试 03
• quick dictionary example 04
词典滚动测试 04
• quick dictionary example 05
词典滚动测试 05
• quick dictionary example 06
词典滚动测试 06
• quick dictionary example 07
词典滚动测试 07
• quick dictionary example 08
词典滚动测试 08
• quick dictionary example 09
词典滚动测试 09
• quick dictionary example 10
词典滚动测试 10
• quick dictionary example 11
词典滚动测试 11
• quick dictionary example 12
词典滚动测试 12
'@)
                        modelMeaningsZh = @()
                        definitionEn = 'moving fast or doing something in a short time'
                        dictionarySource = 'OALD 10'
                        dictionaryAttribution = 'Oxford University Press'
                        dictionaryHeadword = 'quick'
                    }
                )
            }
        }
        if ($text -eq 'lazy') {
            return [ordered]@{
                ok = $true
                state = 'dictionary-hit'
                words = @(
                    [ordered]@{
                        word = 'lazy'
                        dictionaryForm = 'lazy'
                        phonetic = 'ˈleɪzi'
                        partOfSpeech = 'adj.'
                        meaningsZh = @('懒惰的')
                        modelMeaningsZh = @()
                        definitionEn = 'not willing to work'
                        dictionarySource = 'OALD 10'
                        dictionaryHeadword = 'lazy'
                    }
                )
            }
        }
        if ($text -eq 'brown') {
            return [ordered]@{
                ok = $true
                state = 'dictionary-hit'
                delay = 500
                words = @(
                    [ordered]@{
                        word = 'brown'
                        dictionaryForm = 'brown'
                        phonetic = 'braʊn'
                        partOfSpeech = '形容词'
                        meaningsZh = @('棕色的')
                        modelMeaningsZh = @()
                        definitionEn = 'having a brown color'
                        dictionarySource = 'OALD 10'
                        dictionaryHeadword = 'brown'
                    }
                )
            }
        }
        if ($text -eq 'jumps') {
            return [ordered]@{
                ok = $true
                state = 'dictionary-hit'
                delay = 700
                words = @(
                    [ordered]@{
                        word = 'jumps'
                        dictionaryForm = 'jump'
                        phonetic = 'dʒʌmps'
                        partOfSpeech = '动词'
                        meaningsZh = @('跳跃')
                        modelMeaningsZh = @()
                        definitionEn = 'springs into the air'
                        dictionarySource = 'OALD 10'
                        dictionaryHeadword = 'jump'
                    }
                )
            }
        }
        return [ordered]@{ ok = $true; state = 'dictionary-miss'; word = $null; words = @() }
    }

    if ($text -eq 'quick') {
        return [ordered]@{
            ok = $true
            state = 'resolved'
            delay = 5000
            words = @(
                [ordered]@{
                    word = 'quick'
                    dictionaryForm = 'quick'
                    phonetic = 'kwɪk'
                    partOfSpeech = '形容词 (Adjective) · 程度副词'
                    meaningsZh = @(@'
🔈 UK/US: /kwɪk/
① SPEED (A1)
moving fast or doing something in a short time
快的；迅速的；敏捷的
• She gave him a quick glance.
她迅速瞥了他一眼。
• a quick learner
学得快的人
• quick dictionary example 01
词典滚动测试 01
• quick dictionary example 02
词典滚动测试 02
• quick dictionary example 03
词典滚动测试 03
• quick dictionary example 04
词典滚动测试 04
• quick dictionary example 05
词典滚动测试 05
• quick dictionary example 06
词典滚动测试 06
• quick dictionary example 07
词典滚动测试 07
• quick dictionary example 08
词典滚动测试 08
• quick dictionary example 09
词典滚动测试 09
• quick dictionary example 10
词典滚动测试 10
• quick dictionary example 11
词典滚动测试 11
• quick dictionary example 12
词典滚动测试 12
'@)
                    modelMeaningsZh = @('此处形容动作轻快')
                    definitionEn = 'moving fast or doing something in a short time'
                    dictionarySource = 'OALD 10'
                    dictionaryAttribution = 'Oxford University Press'
                    dictionaryHeadword = 'quick'
                }
            )
        }
    }
    if ($text -eq '渡さ') {
        return [ordered]@{
            ok = $true
            words = @(
                [ordered]@{
                    word = '渡さ'
                    dictionaryForm = '渡す'
                    phonetic = 'わたさ'
                    partOfSpeech = '五段动词'
                    meaningsZh = @(@'
渡すわたす
1〔物を相手に手渡す〕递交；交给．
本を渡す
把书交过去．
'@)
                    modelMeaningsZh = @('这里表示必须交出去')
                    definitionEn = ''
                    dictionarySource = '小学館3日中'
                    dictionaryAttribution = '小学館／商務印書館'
                    dictionaryHeadword = '渡す'
                    dictionaryReading = 'わたす'
                }
            )
        }
    }
    if ($text -eq 'lazy') {
        return [ordered]@{
            ok = $false
            state = 'error'
            error = 'context model failed'
            words = @()
            status = 503
            delay = 350
        }
    }
    if ($text -eq 'jumps') {
        return [ordered]@{
            ok = $true
            state = 'resolved'
            words = @(
                [ordered]@{
                    word = 'jumps'
                    dictionaryForm = 'jump'
                    phonetic = 'dʒʌmps'
                    partOfSpeech = '动词'
                    meaningsZh = @('跳跃')
                    modelMeaningsZh = @('这里表示狐狸跃过狗')
                    definitionEn = 'springs into the air'
                    dictionarySource = 'OALD 10'
                    dictionaryHeadword = 'jump'
                }
            )
        }
    }
    if ($text -eq 'brown') {
        $brownWord = [ordered]@{
            word = 'brown'
            dictionaryForm = 'brown'
            phonetic = 'braʊn'
            partOfSpeech = '形容词'
            meaningsZh = @('这里指狐狸毛色是棕色')
            modelMeaningsZh = @('这里指狐狸毛色是棕色')
            contextMeaningZh = '这里指狐狸毛色是棕色'
            definitionEn = 'having the color of chocolate or earth'
            dictionarySource = ''
            dictionaryHeadword = ''
        }
        return [ordered]@{
            ok = $true
            state = 'resolved'
            word = $brownWord
            words = @()
            sourceLanguage = [string]$Request.sourceLanguage
            provider = [string]$Request.provider
            model = [string]$Request.model
        }
    }
    if ($text -eq 'fox') {
        return [ordered]@{
            ok = $false
            state = 'error'
            error = 'lookup service exploded'
            words = @()
            status = 503
        }
    }
    if ($text -eq 'dog') {
        return [ordered]@{
            drop = $true
        }
    }
    return [ordered]@{ ok = $true; state = 'miss'; word = $null; words = @() }
}

function Write-HttpResponse {
    param(
        [System.Net.Sockets.TcpClient]$Client,
        [string]$Json,
        [int]$StatusCode = 200
    )

    $bodyBytes = $encoding.GetBytes($Json)
    $reason = if ($StatusCode -eq 503) { 'Service Unavailable' } else { 'OK' }
    $headers = (
        ("HTTP/1.1 {0} {1}`r`n" -f $StatusCode, $reason) +
        "Content-Type: application/json; charset=utf-8`r`n" +
        "Connection: close`r`n" +
        ("Content-Length: {0}`r`n`r`n" -f $bodyBytes.Length)
    )
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headers)
    $stream = $Client.GetStream()
    $stream.Write($headerBytes, 0, $headerBytes.Length)
    $stream.Write($bodyBytes, 0, $bodyBytes.Length)
    $stream.Flush()
}

$listener = [System.Net.Sockets.TcpListener]::new(
    [System.Net.IPAddress]::Loopback,
    $Port
)
try {
    $listener.Start()
    [System.IO.File]::WriteAllText($ReadyPath, 'ready', $encoding)
    while ($true) {
        $client = $listener.AcceptTcpClient()
        $clientOwned = $true
        try {
            $body = Read-HttpRequest -Client $client
            if (-not [string]::IsNullOrWhiteSpace($body)) {
                [System.IO.File]::AppendAllText(
                    $RequestLogPath,
                    ($body -replace '\r?\n', '') + [Environment]::NewLine,
                    $encoding
                )
                $request = ConvertFrom-Json -InputObject $body
                $response = Get-LookupResponse -Request $request
                if ($response.Contains('drop') -and [bool]$response.drop) {
                    $client.Close()
                    $clientOwned = $false
                    continue
                }
                $statusCode = if ($response.Contains('status')) {
                    [int]$response.status
                } else {
                    200
                }
                $delayMilliseconds = if ($response.Contains('delay')) {
                    [int]$response.delay
                } else {
                    0
                }
                $response.Remove('status')
                $response.Remove('drop')
                $response.Remove('delay')
                $json = $response | ConvertTo-Json -Compress -Depth 8
                if ($delayMilliseconds -gt 0) {
                    [DshLookupConcurrentResponse]::SendAfter(
                        $client,
                        $json,
                        $statusCode,
                        $delayMilliseconds
                    )
                    $clientOwned = $false
                    continue
                }
                Write-HttpResponse `
                    -Client $client `
                    -Json $json `
                    -StatusCode $statusCode
            } else {
                Write-HttpResponse -Client $client -Json '{"ok":false,"error":"Missing request body"}'
            }
        } catch {
            try {
                Write-HttpResponse -Client $client -Json (
                    [ordered]@{ ok = $false; error = $_.Exception.Message } |
                        ConvertTo-Json -Compress
                )
            } catch {}
        } finally {
            if ($clientOwned) { $client.Dispose() }
        }
    }
} finally {
    $listener.Stop()
}
