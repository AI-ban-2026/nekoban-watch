# 番猫（ばんねこ） - おとりファイル監視（Watch-Decoy v1.0 2026-12-31）
# 旧名: 猫盤（v18まで）。台帳の保存先などの内部名 Nekoban は、旧版の記録の引き継ぎと二重起動の防止のため残している
# 使い方: powershell -ExecutionPolicy Bypass -File Watch-Decoy-v1.0.ps1 -Folder "C:\守りたいフォルダ"
# 注意: このファイルは UTF-8（BOM付き）で保存すること。
#       BOMなしだと Windows PowerShell 5.1 が日本語を誤読して文字化けする。
# できること: おとりファイルの変更・作成・削除・名前変更を検知して画面表示＋ログ＋音で知らせる
# 自己防衛: ログ・ハッシュ記録・台帳・スクリプト自身の書き換えと、監視の強制終了を知らせる
# できないこと: 読み取りだけの検知（Windows監査設定が必要。使用マニュアル参照）
#       同じユーザーの権限を持つ相手が、記録と見張り役をすべて同時に消す・止めることは防げない
# スクリプト自身は外部送信しない。ただしログ保存先がOneDrive同期フォルダの場合は同期される。管理者権限は不要。
[CmdletBinding(DefaultParameterSetName = "Watch")]
param(
    [Parameter(Mandatory = $true, ParameterSetName = "Watch")][string]$Folder,
    [Parameter(ParameterSetName = "Watch")][string]$DecoyName = "確認事項メモ.txt",
    [Parameter(ParameterSetName = "Watch")][string]$LogFile = (Join-Path ([Environment]::GetFolderPath("Desktop")) "decoy-watch.log"),
    # 台帳の置き場所。-LogFile を変えても履歴が途切れないように、ログとは別の固定の場所に置く
    [Parameter(ParameterSetName = "Watch")][string]$StateFolder = (Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "Nekoban"),
    # 強制終了されたときの画面の通知を出さない（音とログは出る）
    [switch]$NoPopup,
    # 次の2つは見張り役の起動用。手では指定しない
    [Parameter(Mandatory = $true, ParameterSetName = "Guard")][int]$GuardPid,
    [Parameter(Mandatory = $true, ParameterSetName = "Guard")][string]$GuardLedger
)

$ErrorActionPreference = "Stop"

# ---- 共通の部品 ----

# 番猫が書くファイルは、すべて UTF-8（BOM付き）にそろえる。読むときは BOM を自動で取り除く
$utf8 = New-Object System.Text.UTF8Encoding($true)

# ほかのプログラムの読み書きを邪魔しない開き方でハッシュを計算する。
# Length を指定すると先頭からその長さだけを計算し、ファイルがそれより短ければ空文字を返す
function Get-StreamHash([string]$Path, [long]$Length = -1) {
    $stream = [System.IO.File]::Open($Path, "Open", "Read", "ReadWrite, Delete")
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            if ($Length -lt 0) {
                $bytes = $sha.ComputeHash($stream)
            } else {
                if ($stream.Length -lt $Length) { return "" }
                $buffer = New-Object byte[] 65536
                $left = $Length
                while ($left -gt 0) {
                    $read = $stream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $left))
                    if ($read -le 0) { return "" }
                    [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
                    $left -= $read
                }
                [void]$sha.TransformFinalBlock($buffer, 0, 0)
                $bytes = $sha.Hash
            }
            return [BitConverter]::ToString($bytes).Replace("-", "")
        } finally { $sha.Dispose() }
    } finally { $stream.Dispose() }
}

function Read-SharedText([string]$Path) {
    $stream = [System.IO.File]::Open($Path, "Open", "Read", "ReadWrite, Delete")
    try {
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        return $reader.ReadToEnd()
    } finally { $stream.Dispose() }
}

# 書いている間は、ほかの番猫の書き込みを待たせる（同時に書くと行が重なって壊れるため）
function Add-LogLines([string]$Path, [string[]]$Lines) {
    $stream = [System.IO.File]::Open($Path, "Append", "Write", "Read")
    try {
        $text = ($Lines -join "`r`n") + "`r`n"
        if ($stream.Length -eq 0) { $text = [string][char]0xFEFF + $text }
        $bytes = $utf8.GetBytes($text)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
}

# 番猫を始められないときの案内。throw だと赤く長い英語まじりの表示になるので、
# 「何が起きたか」と「次にすること」だけを短く出して終了する（終了コードは throw と同じ 1）
function Stop-Nekoban([string]$Reason, [string[]]$NextSteps, [string]$Target = "") {
    Write-Host ""
    Write-Host "【番猫を始められませんでした】" -ForegroundColor Yellow
    Write-Host "理由: $Reason" -ForegroundColor Yellow
    if ($Target) { Write-Host "対象: $Target" }
    Write-Host "次にすること:"
    foreach ($step in $NextSteps) { Write-Host "  ・$step" }
    Write-Host ""
    # 開いたままのPowerShellから直接起動したときに、二重起動の防止が残らないようにする
    if ($script:singleOwned) {
        try { $script:singleMutex.ReleaseMutex() } catch { }
        $script:singleMutex.Dispose()
    }
    exit 1
}

function Get-TimeText { Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff" }

# 番号は使い回されるので、開始時刻も合っているときだけ同じプロセスとみなす
function Get-SameProcess([int]$Id, [string]$StartTicks) {
    try {
        $process = Get-Process -Id $Id -ErrorAction Stop
        if ([string]$process.StartTime.ToUniversalTime().Ticks -eq $StartTicks) { return $process }
    } catch { }
    return $null
}

# 終了時に台帳がほかのプログラムに使われていると、「正常に終了」は控え（.tmp）にだけ残る。
# 同じ起動の控えに正常終了の記録があれば返す
function Get-CleanEndCopy([string]$Ledger, [int]$Id, [string]$StartTicks) {
    try {
        $copy = Read-SharedText "$Ledger.tmp" | ConvertFrom-Json
        if ($copy.Running -eq $false -and $copy.ProcessId -eq $Id -and [string]$copy.ProcessStart -eq $StartTicks) { return $copy }
    } catch { }
    return $null
}

# ---- 見張り役: 本体が正常に終わらずに消えたら知らせる（再起動はしない） ----

if ($PSCmdlet.ParameterSetName -eq "Guard") {
    try { $Host.UI.RawUI.WindowTitle = "番猫の見張り役（閉じないでください）" } catch { }
    $info = Read-SharedText $GuardLedger | ConvertFrom-Json
    Write-Host "番猫の見張り役です。監視を終えると、この画面も自動で閉じます。"
    Write-Host "監視中のおとり: $($info.Decoy)"
    $main = Get-SameProcess $GuardPid $info.ProcessStart
    if ($main) { $main.WaitForExit() }

    # 本体が正常に終わったときは、台帳の Running が False になっている
    try {
        $after = Read-SharedText $GuardLedger | ConvertFrom-Json
        if (-not $after.Running -or $after.ProcessId -ne $GuardPid) { exit 0 }
    } catch { }
    if (Get-CleanEndCopy $GuardLedger $GuardPid $info.ProcessStart) { exit 0 }
    $message = "アラーム: 監視が強制終了されました（ウィンドウを閉じた場合も含む）: $($info.Decoy)"
    for ($i = 0; $i -lt 20; $i++) {
        try { Add-LogLines $info.LogFile @("[$(Get-TimeText)] $message"); break } catch { Start-Sleep -Milliseconds 500 }
    }
    for ($i = 0; $i -lt 3; $i++) { try { [console]::Beep(1000, 500) } catch { } }
    if (-not $NoPopup) {
        try { [void](New-Object -ComObject WScript.Shell).Popup("$message`n`n心当たりがなければ、おとりとログを確認してください。", 0, "番猫", 48) } catch { }
    }
    exit 1
}

# ---- 指定の確認 ----

if ($DecoyName.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $DecoyName -match '\.\.' -or $DecoyName -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$' -or $DecoyName -match '[. ]$') {
    Stop-Nekoban "おとりの名前に使えない文字や名前が入っています" @("-DecoyName で別の名前を指定してください（例: メモ.txt）", "記号（\ / : * ? < > | など）、CON や NUL などの名前、末尾の「.」や空白は使えません") $DecoyName
}

# フォルダは既存のものだけを受け付ける（打ち間違いで新しいフォルダを作って
# 「守れているつもり」になる事故を防ぐため、自動作成はしない）
if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
    Stop-Nekoban "指定したフォルダが見つかりません" @("フォルダの場所と名前が合っているか確認してください", "番猫はフォルダを自動では作りません。先にフォルダを作ってから起動してください") $Folder
}
if ((Get-Item -LiteralPath $Folder -Force).PSProvider.Name -ne "FileSystem") {
    Stop-Nekoban "指定した場所は、ふつうのフォルダではありません" @("C:\守りたいフォルダ のように、ドライブ名から始まる場所を指定してください") $Folder
}
$Folder = (Resolve-Path -LiteralPath $Folder).ProviderPath
$decoy = Join-Path $Folder $DecoyName

# ファイル名だけの指定は、いまPowerShellで開いているフォルダを基準にする
$LogFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogFile)
$StateFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StateFolder)
$logDir = Split-Path -Parent $LogFile
if (-not $logDir -or -not (Test-Path -LiteralPath $logDir -PathType Container)) {
    Stop-Nekoban "ログを保存するフォルダが見つかりません" @("-LogFile で指定した場所を確認してください", "-LogFile を付けなければ、デスクトップに保存します") $logDir
}
$hashFile = Join-Path $logDir "decoy-watch.hash"
if ($LogFile -eq $decoy -or $hashFile -eq $decoy -or $LogFile -eq $hashFile) {
    Stop-Nekoban "ログ・ハッシュ記録・おとりが、同じファイルになっています" @("-LogFile か -DecoyName で、別の名前を指定してください") $LogFile
}
[void][System.IO.Directory]::CreateDirectory($StateFolder)

# 台帳はおとりごとに別のファイルにする（複数のフォルダを同時に監視しても、書き込みがぶつからない）
$nameSha = [System.Security.Cryptography.SHA256]::Create()
$nameHash = [BitConverter]::ToString($nameSha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($decoy.ToLowerInvariant()))).Replace("-", "").Substring(0, 16)
$nameSha.Dispose()
$ledgerFile = Join-Path $StateFolder "$nameHash.json"

# 同じおとりの二重起動を防ぐ。台帳が壊されたり -StateFolder が違ったりしても効くように、
# Windowsの仕組み（ミューテックス）を使う。強制終了されたときも自動で解放される
$busySteps = @("監視はもう動いています。このウィンドウは閉じてかまいません", "起動し直したいときは、先に監視中のウィンドウで Ctrl+C を押して終えてください")
$singleMutex = New-Object System.Threading.Mutex($false, "Local\Nekoban.$nameHash")
try { $singleOwned = $singleMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $singleOwned = $true }
if (-not $singleOwned) {
    $singleMutex.Dispose()
    Stop-Nekoban "同じおとりを、別のウィンドウの番猫がすでに監視しています" $busySteps $decoy
}

# ---- ログ（書き換え・削除の検知つき） ----

# 最後に確かめた時点のログの長さとハッシュ。ほかの番猫が後ろに書き足すのは正常なので、
# 「前に確かめた部分が変わっていないか」だけを見る
$logLength = [long]0
$logHash = ""
$logStamp = ""
$pendingLines = New-Object System.Collections.Generic.List[string]
$logBusyShown = $false
$lastBeep = [datetime]::MinValue
$ledger = $null
$ledgerText = ""
$ledgerDirty = $false
$ledgerTampered = $false
$ledgerError = ""
$ledgerCopySaved = $false
$ledgerBusyCount = 0

function Invoke-Beep {
    # 大量の変更で音が鳴り続け、検知が遅れるのを防ぐ
    if (((Get-Date) - $script:lastBeep).TotalSeconds -lt 1) { return }
    try { [console]::Beep(1000, 500) } catch { }
    $script:lastBeep = Get-Date
}

function Update-LogBaseline {
    try {
        $item = New-Object System.IO.FileInfo($LogFile)
        if (-not $item.Exists) { return }
        $length = $item.Length
        $hash = Get-StreamHash $LogFile $length
        if ($hash) {
            $script:logLength = $length
            $script:logHash = $hash
            $script:logStamp = "$length|$($item.LastWriteTimeUtc.Ticks)"
            if ($script:ledger) {
                $script:ledger.LogLength = $length
                $script:ledger.LogHash = $hash
                Save-Ledger
            }
        }
    } catch { }
}

function Test-LogIntact {
    if ($script:logLength -le 0) { return "ok" }
    if (-not (Test-Path -LiteralPath $LogFile)) { return "missing" }
    try {
        if ((Get-StreamHash $LogFile $script:logLength) -eq $script:logHash) { return "ok" }
        return "changed"
    } catch { return "busy" }
}

# 書けなかった行は捨てずにためておき、書けるようになったら書く
function Write-PendingLog {
    if ($script:pendingLines.Count -eq 0) { return }
    $status = Test-LogIntact
    if ($status -eq "missing" -or $status -eq "changed") {
        $what = if ($status -eq "missing") { "削除・移動された" } else { "書き換えられた" }
        $line = "[$(Get-TimeText)] アラーム: ログが${what}可能性 $LogFile"
        Write-Host $line -ForegroundColor Red
        $script:pendingLines.Insert(0, $line)
        $script:logLength = [long]0
        Invoke-Beep
    }
    try {
        if ($status -eq "busy") { throw "ログがほかのプログラムに使われています" }
        Add-LogLines $LogFile $script:pendingLines.ToArray()
        $script:pendingLines.Clear()
        $script:logBusyShown = $false
        Update-LogBaseline
    } catch {
        if (-not $script:logBusyShown) {
            Write-Host "ログ書き込み失敗（監視は継続。書けるようになったら記録します）: $($_.Exception.Message)" -ForegroundColor Yellow
            $script:logBusyShown = $true
        }
    }
}

function Write-Log([string]$Message, [string]$Color = "Red") {
    $line = "[$(Get-TimeText)] $Message"
    Write-Host $line -ForegroundColor $Color
    $script:pendingLines.Add($line)
    Write-PendingLog
}

function Invoke-Alarm([string]$Message) {
    Write-Log $Message
    Invoke-Beep
}

# ---- 台帳 ----

# 最後に保存した内容のままかを確かめる（まだ保存していないときや、いま読めないときは判断しない）
function Test-LedgerIntact {
    if (-not $script:ledgerText -or $script:ledgerDirty) { return $true }
    if (-not (Test-Path -LiteralPath $ledgerFile)) { return $false }
    # 保存できているときに控えは残らない。あれば、正常終了に見せかけるために置かれた可能性がある
    if (Test-Path -LiteralPath "$ledgerFile.tmp") { return $false }
    try { return (Read-SharedText $ledgerFile) -ceq $script:ledgerText } catch { return $true }
}

function Show-LedgerAlarm {
    if (-not $script:ledgerTampered) { return }
    $script:ledgerTampered = $false
    Invoke-Alarm "アラーム: 台帳が書き換え・削除されたため、元に戻しました $ledgerFile"
}

# 一時ファイルに書いてから入れ替える（途中で止まっても、壊れた台帳が残らない）
function Save-Ledger {
    # 上書きすると書き換えの跡が消えるので、保存する前に確かめておく
    if (-not (Test-LedgerIntact)) { $script:ledgerTampered = $true }
    $script:ledgerText = $script:ledger | ConvertTo-Json
    $script:ledgerDirty = $true
    $script:ledgerCopySaved = $false
    $temp = "$ledgerFile.tmp"
    try {
        [System.IO.File]::WriteAllText($temp, $script:ledgerText, $utf8)
        $script:ledgerCopySaved = $true
        if (Test-Path -LiteralPath $ledgerFile) {
            [System.IO.File]::Replace($temp, $ledgerFile, [NullString]::Value)
        } else {
            [System.IO.File]::Move($temp, $ledgerFile)
        }
        $script:ledgerDirty = $false
    } catch {
        # 監視は止めない。ledgerDirty が残るので書き直しが続き、失敗が続けば理由を知らせる
        $script:ledgerError = $_.Exception.GetBaseException().Message
    }
}

# ---- ハッシュ記録（ログの横に置く控え） ----

# 1行に「ハッシュ|おとりのパス」。フォルダごとに別の行にして、
# 別フォルダの記録と取り違えないようにする（| はパスに使えない文字なので区切りに使える）
function Get-HashRecords {
    if (Test-Path -LiteralPath $hashFile) {
        (Read-SharedText $hashFile) -split "\r?\n" | Where-Object { $_ -match '\|' }
    }
}

function Get-RecordedHash {
    $found = $null
    foreach ($record in @(Get-HashRecords)) {
        $parts = $record.Split([char[]]'|', 2)
        if ($parts[1] -eq $decoy) { $found = $parts[0].Trim() }
    }
    return $found
}

# 複数の番猫が同時に書いて、互いの行を消さないように順番を待つ
function Set-RecordedHash([string]$Hash) {
    $mutex = New-Object System.Threading.Mutex($false, "Local\Nekoban.HashFile")
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(10000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw "ほかの番猫がハッシュ記録を使用中です" }
        $records = @(Get-HashRecords | Where-Object { $_.Split([char[]]'|', 2)[1] -ne $decoy })
        $records += "$Hash|$decoy"
        [System.IO.File]::WriteAllText($hashFile, ($records -join "`r`n") + "`r`n", $utf8)
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# 保存中などで一時的に開けないことがあるので、少し待って試し直す
function Get-DecoyHash {
    for ($i = 1; ; $i++) {
        try { return Get-StreamHash $decoy } catch {
            if ($i -ge 5) { throw }
            Start-Sleep -Milliseconds 300
        }
    }
}

function Get-DecoyState {
    if (-not (Test-Path -LiteralPath $decoy)) { return "なし" }
    return Get-StreamHash $decoy
}

# ---- 前回の記録との照合 ----

$previous = $null
$ledgerBroken = $false
if (Test-Path -LiteralPath $ledgerFile) {
    try {
        $previous = Read-SharedText $ledgerFile | ConvertFrom-Json
        if (-not $previous -or $previous.Decoy -ne $decoy -or $previous.Hash -notmatch '^[0-9A-F]{64}$') { throw "内容が正しくありません" }
    } catch {
        $previous = $null
        $ledgerBroken = $true
    }
}

# 前回の終了時に台帳へ書けなかったときは、控えのほうが新しい
if ($previous -and $previous.Running) {
    $copy = Get-CleanEndCopy $ledgerFile $previous.ProcessId $previous.ProcessStart
    if ($copy -and $copy.Decoy -eq $decoy -and $copy.Hash -eq $previous.Hash) { $previous = $copy }
}

if ($previous -and $previous.Running -and (Get-SameProcess $previous.ProcessId $previous.ProcessStart)) {
    Stop-Nekoban "同じおとりを、別のウィンドウの番猫がすでに監視しています" $busySteps $decoy
}

$sameLog = $previous -and $previous.LogFile -eq $LogFile
if ($sameLog) {
    $logLength = [long]$previous.LogLength
    $logHash = [string]$previous.LogHash
    $status = Test-LogIntact
    if ($status -eq "missing" -or $status -eq "changed") {
        # どちらだったかの記録は Write-PendingLog が先頭に付ける
        Write-Log "監視停止中のログの変化を見つけました（自分で整理した場合は問題ありません）" "Yellow"
    }
}
if ($logLength -le 0) { Update-LogBaseline }

$recorded = Get-RecordedHash
$expectedHash = $recorded
if ($ledgerBroken) {
    Invoke-Alarm "アラーム: 台帳が壊れているか、書き換えられた可能性 $ledgerFile"
}
if ($previous) {
    $expectedHash = $previous.Hash
    if ($previous.Running) {
        Invoke-Alarm "アラーム: 前回の監視は正常に終了していません（強制終了・ウィンドウを閉じた・PCの電源断など）。最後に確認できた時刻: $($previous.LastAlive)"
    }
    if ($recorded -and $recorded -ne $previous.Hash) {
        Invoke-Alarm "アラーム: 監視停止中にハッシュ記録が書き換えられた可能性 $hashFile"
    } elseif (-not $recorded -and $sameLog) {
        Invoke-Alarm "アラーム: 監視停止中にハッシュ記録が削除された可能性 $hashFile"
    }
} elseif ($recorded -and -not $ledgerBroken) {
    Write-Log "台帳がないため作り直します（v14から更新した直後なら正常。そうでなければ台帳が削除された可能性）: $ledgerFile" "Yellow"
}

if (-not (Test-Path -LiteralPath $decoy)) {
    if ($expectedHash) {
        Invoke-Alarm "アラーム: 監視停止中におとりが削除・移動された可能性 $decoy （新しく作り直して監視を始めます）"
    }
    [System.IO.File]::WriteAllText($decoy, "メモ`r`n", $utf8)
    try {
        $expectedHash = Get-DecoyHash
        Set-RecordedHash $expectedHash
    } catch {
        # 記録できないままおとりだけ残ると次回起動できないので、いま作ったおとりを片付ける
        Remove-Item -LiteralPath $decoy -ErrorAction SilentlyContinue
        Stop-Nekoban "ハッシュ記録を書き込めませんでした（$($_.Exception.Message)）" @("ほかのソフトで decoy-watch.hash を開いていたら閉じて、もう一度起動してください", "ディスクの空きと、保存先に書き込めるかを確認してください") $hashFile
    }
    Write-Host "おとりファイルを作成しました: $decoy" -ForegroundColor Yellow
} elseif (-not $expectedHash) {
    Stop-Nekoban "おとりと同じ名前のファイルが、すでにあります（番猫が作った記録はありません）" @("自分のファイルなら、そのまま残し、-DecoyName で別の名前を指定してください", "前の版（旧名：猫盤）が作ったおとりだと確かめられたら、削除してから起動してください") $decoy
} elseif ($expectedHash -eq (Get-DecoyHash)) {
    if ($recorded -ne $expectedHash) { Set-RecordedHash $expectedHash }
    Write-Host "前回のおとりファイルを再利用します: $decoy" -ForegroundColor Yellow
} else {
    Invoke-Alarm "アラーム: 監視停止中におとりが変更された可能性 $decoy"
    Stop-Nekoban "監視を止めている間に、おとりの中身が変わっていました" @("おとりを開いて、中身を確認してください", "心当たりがなければ、おとりの写しを別の場所に残し、ログの時刻も確認してください", "監視を再開するときは、おとりを削除して、同じコマンドで起動してください（「削除・移動された可能性」のアラームが1回出ますが、自分で削除したためです）") $decoy
}

# ---- 監視の準備 ----

$scriptFile = $PSCommandPath
$scriptHash = Get-StreamHash $scriptFile
if ($previous -and $previous.ScriptHash -and $previous.ScriptHash -ne $scriptHash) {
    Write-Log "スクリプトの中身が前回と違います（自分で更新した場合は正常）: $scriptFile" "Yellow"
}

$ledger = [ordered]@{
    Decoy        = $decoy
    Hash         = $expectedHash
    LogFile      = $LogFile
    LogLength    = $logLength
    LogHash      = $logHash
    ScriptHash   = $scriptHash
    ProcessId    = $PID
    ProcessStart = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    Running      = $true
    LastAlive    = Get-TimeText
}
Save-Ledger
if ($ledgerDirty) { Stop-Nekoban "台帳を書き込めませんでした（$ledgerError）" @("台帳をほかのソフトで開いていたら閉じて、もう一度起動してください", "ディスクの空きを確認してください") $ledgerFile }

$guard = $null
$guardFailures = 0
$guardFailTime = [datetime]::MinValue
$guardResetMinutes = 60
function Start-Guard {
    $exe = Join-Path $PSHOME $(if ($PSVersionTable.PSVersion.Major -ge 6) { "pwsh.exe" } else { "powershell.exe" })
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptFile`" -GuardPid $PID -GuardLedger `"$ledgerFile`""
    if ($NoPopup) { $arguments += " -NoPopup" }
    $script:guard = Start-Process -FilePath $exe -ArgumentList $arguments -WindowStyle Minimized -PassThru
}

$watcher = New-Object System.IO.FileSystemWatcher
$watcher.Path = $Folder
$watcher.Filter = $DecoyName
# LastAccess は入れない。Windowsでは最終アクセス時刻の更新が無効なことが多く、
# 読み取り検知には当てにならないため（読み取りは監査設定で拾う）
$watcher.NotifyFilter = [System.IO.NotifyFilters]'LastWrite, FileName, Size, Attributes, Security, CreationTime'
$watcher.IncludeSubdirectories = $false
$folderCreated = [System.IO.Directory]::GetCreationTimeUtc($Folder)

$lastKey = ""
$lastTime = [datetime]::MinValue
$suppressed = 0
$lastSeen = $expectedHash
$scriptSeen = $scriptHash
$decoyBusyCount = 0
$shownErrors = @{}
$lastCheck = [datetime]::MinValue
$lastSlowCheck = Get-Date
$lastAliveSave = Get-Date
$lastHeartbeat = Get-Date

# 番猫自身と監視の仕組みが無事かを確かめる。監視を続けられないときは理由を返す
function Invoke-SelfCheck {
    $now = Get-Date

    # 監視が実際に生きているかを毎回確かめる。確かめずに動作記録を出すと、
    # 監視が止まったあとも「監視中」と記録し続けてしまう
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
        return "監視フォルダが見つかりません（削除・移動・名前変更・切断の可能性）"
    }
    if ([System.IO.Directory]::GetCreationTimeUtc($Folder) -ne $folderCreated) {
        return "監視フォルダが、同じ名前の別のフォルダに入れ替えられた可能性があります"
    }
    if (-not $watcher.EnableRaisingEvents) { return "Windows側の監視が停止しました" }

    # 見張り役。最後に止められてから1時間たったら、回数を数え直す（長く使ううちに上限に達するのを防ぐ）。
    # 起動し直すのをやめていたときは、ここでもう一度起動する
    if ($script:guardFailures -gt 0 -and ($now - $script:guardFailTime).TotalMinutes -ge $guardResetMinutes) {
        $gaveUp = $script:guardFailures -ge 3
        $script:guardFailures = 0
        if ($gaveUp) {
            Start-Guard
            Write-Log "見張り役をもう一度起動しました" "Green"
        }
    }
    if ($script:guardFailures -lt 3 -and ($null -eq $script:guard -or $script:guard.HasExited)) {
        $script:guardFailures++
        $script:guardFailTime = $now
        Invoke-Alarm "アラーム: 見張り役が止められました（$($script:guardFailures)回目）"
        if ($script:guardFailures -lt 3) {
            Start-Guard
        } else {
            Write-Log "見張り役を起動し直すのをやめました。監視は続けますが、強制終了されてもすぐには知らせられません" "Yellow"
        }
    }

    # ログ。ふだんは長さと更新時刻だけを見て、変わったときと1分ごとに中身を確かめる
    $slow = ($now - $script:lastSlowCheck).TotalSeconds -ge 10
    if ($script:pendingLines.Count -gt 0) { Write-PendingLog }
    $item = New-Object System.IO.FileInfo($LogFile)
    $stamp = if ($item.Exists) { "$($item.Length)|$($item.LastWriteTimeUtc.Ticks)" } else { "なし" }
    $alive = ($now - $script:lastAliveSave).TotalSeconds -ge 60
    if ($stamp -ne $script:logStamp -or $alive) {
        $status = Test-LogIntact
        if ($status -eq "ok") {
            Update-LogBaseline
        } elseif ($status -ne "busy") {
            # ログが変えられたことは Write-PendingLog が記録する
            Write-Log "ログを確認してください。この行より前は当てにならない可能性があります" "Red"
        }
    }

    # 台帳
    if ($script:ledgerDirty -or -not (Test-LedgerIntact)) { Save-Ledger }
    Show-LedgerAlarm
    if ($script:ledgerDirty) {
        $script:ledgerBusyCount++
        if ($script:ledgerBusyCount -eq 10) {
            Write-Log "台帳に書き込めない状態が続いています（監視は継続。書けるようになったら保存します）: $($script:ledgerError)" "Yellow"
        }
    } else {
        $script:ledgerBusyCount = 0
    }

    if ($slow) {
        $script:lastSlowCheck = $now

        # おとり。通知が来ないまま中身が変わっていないかを確かめる
        try {
            $seen = Get-DecoyState
            $script:decoyBusyCount = 0
            if ($seen -ne $script:lastSeen) {
                $script:lastSeen = $seen
                $result = if ($seen -eq "なし") { "おとりが見つかりません" } elseif ($seen -eq $expectedHash) { "元の中身に戻っています" } else { "中身が変更されています" }
                Invoke-Alarm "アラーム: 定期照合で変化を見つけました。$result : $decoy"
            }
        } catch {
            $script:decoyBusyCount++
            if ($script:decoyBusyCount -eq 3) {
                Invoke-Alarm "アラーム: おとりを開けない状態が続いています（ほかのプログラムが占有している可能性）: $decoy"
            }
        }

        # ハッシュ記録
        try {
            if ((Get-RecordedHash) -ne $expectedHash) {
                Set-RecordedHash $expectedHash
                Invoke-Alarm "アラーム: ハッシュ記録が書き換え・削除されたため、元に戻しました $hashFile"
            }
        } catch [System.IO.IOException] { }

        # スクリプト自身。動いている監視には影響しないが、次回の起動で使われる
        $nowHash = if (Test-Path -LiteralPath $scriptFile) { try { Get-StreamHash $scriptFile } catch { $script:scriptSeen } } else { "なし" }
        if ($nowHash -ne $script:scriptSeen) {
            $script:scriptSeen = $nowHash
            if ($nowHash -ne $scriptHash) {
                Invoke-Alarm "アラーム: 番猫のスクリプトが書き換え・削除された可能性。次に起動する前に確認してください: $scriptFile"
            }
        }
    }

    if ($alive) {
        $script:lastAliveSave = $now
        $script:ledger.LastAlive = Get-TimeText
        Save-Ledger
    }
    if (($now - $script:lastHeartbeat).TotalMinutes -ge 5) {
        $script:lastHeartbeat = $now
        Write-Log "監視中（動作記録）: $decoy" "Green"
    }
    return $null
}

# ---- 監視 ----

$sourceIds = @()
$stopReason = $null
try {
    foreach ($eventName in @("Changed", "Created", "Deleted", "Renamed", "Error")) {
        $id = "DecoyWatch.$eventName"
        # 同じPowerShellで前に動かしたときの登録が残っていれば片付ける
        Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue
        Register-ObjectEvent -InputObject $watcher -EventName $eventName -SourceIdentifier $id | Out-Null
        $sourceIds += $id
    }

    # イベント登録が終わってから監視を有効化する（有効化が先だと取りこぼす隙ができる）
    $watcher.EnableRaisingEvents = $true
    Start-Guard

    Write-Log "監視開始: $decoy （ユーザー: $env:USERNAME / Ctrl+Cで終了）" "Green"
    Write-Host "監視中です。終えるときは Ctrl+C を押してください（ウィンドウを閉じると、強制終了として知らせます）。" -ForegroundColor Green

    while ($true) {
        $queuedEvent = Wait-Event -Timeout 1
        if ($null -ne $queuedEvent) {
            try {
                # 番猫と関係のないイベントは扱わない
                if ($sourceIds -contains $queuedEvent.SourceIdentifier) {
                    $watchEvent = $queuedEvent.SourceEventArgs
                    if ($queuedEvent.SourceIdentifier -eq "DecoyWatch.Error") {
                        # エラーの間の変更は通知されないことがあるので、起動時のハッシュと照合する
                        $detail = "監視エラー: $($watchEvent.GetException().Message)"
                        try {
                            if (-not (Test-Path -LiteralPath $decoy)) {
                                $detail += " / 照合結果: おとりが見つかりません"
                            } elseif ((Get-DecoyHash) -eq $expectedHash) {
                                $detail += " / 照合結果: 一致（中身の変更なし）"
                            } else {
                                $detail += " / 照合結果: 不一致（中身が変更されています）"
                            }
                        } catch { $detail += " / 照合できませんでした: $($_.Exception.Message)" }
                    } elseif ($queuedEvent.SourceIdentifier -eq "DecoyWatch.Renamed") {
                        $detail = "アラーム: 名前変更 $($watchEvent.OldFullPath) -> $($watchEvent.FullPath)"
                    } else {
                        $detail = "アラーム: $($watchEvent.ChangeType) $($watchEvent.FullPath)"
                    }

                    # 1回の保存で Changed が複数回飛ぶことがあるので、2秒以内の同じ Changed だけまとめる
                    $now = Get-Date
                    if ($queuedEvent.SourceIdentifier -eq "DecoyWatch.Changed" -and $detail -eq $lastKey -and ($now - $lastTime).TotalSeconds -lt 2) {
                        $suppressed++
                    } else {
                        $lastKey = $detail
                        $lastTime = $now
                        Invoke-Alarm $detail
                    }
                    try { $lastSeen = Get-DecoyState } catch { }
                }
            } finally {
                Remove-Event -EventIdentifier $queuedEvent.EventIdentifier -ErrorAction SilentlyContinue
            }
        }

        if ($suppressed -gt 0 -and ((Get-Date) - $lastTime).TotalSeconds -ge 2) {
            Write-Log "直前の変更に続く通知を $suppressed 件まとめました（1回の保存でも数件出ます）" "Yellow"
            $suppressed = 0
        }

        # 変更が続けて起きている間も、確認は止めない
        if (((Get-Date) - $lastCheck).TotalSeconds -ge 1) {
            $lastCheck = Get-Date
            try {
                $stopReason = Invoke-SelfCheck
            } catch {
                # 確認の失敗で監視そのものを止めない。同じ内容は1回だけ記録する
                $text = $_.Exception.Message
                if (-not $shownErrors.ContainsKey($text)) {
                    $shownErrors[$text] = $true
                    Write-Log "自己確認に失敗しました（監視は継続）: $text" "Yellow"
                }
            }
            if ($stopReason) {
                Invoke-Alarm "アラーム: 監視が止まりました。$stopReason : $Folder"
                break
            }
        }
    }
} finally {
    # 先に台帳へ「正常に終了」を書く（見張り役が強制終了と取り違えないように）
    $ledger.Running = $false
    $ledger.LastAlive = Get-TimeText
    for ($i = 0; $i -lt 10; $i++) {
        Save-Ledger
        if (-not $ledgerDirty) { break }
        [System.Threading.Thread]::Sleep(200)
    }
    foreach ($id in $sourceIds) {
        Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue
    }
    $watcher.Dispose()
    try { Show-LedgerAlarm } catch { }
    try { Write-Log "監視終了: $decoy" "Green" } catch { }
    for ($i = 0; $i -lt 10 -and $pendingLines.Count -gt 0; $i++) {
        [System.Threading.Thread]::Sleep(200)
        try { Write-PendingLog } catch { }
    }
    # 台帳に「正常に終了」を書けていなければ、もう一度試す。控えに書けていれば誤アラームにはならない。
    # 控えにも書けなければ、強制終了の誤アラームになるので知らせる
    for ($i = 0; $i -lt 10 -and $ledgerDirty; $i++) {
        [System.Threading.Thread]::Sleep(200)
        Save-Ledger
    }
    if ($ledgerDirty) {
        $text = if ($ledgerCopySaved) {
            "台帳が使用中のため、正常に終了したことを控えに記録しました: $ledgerFile.tmp"
        } else {
            "正常に終了しましたが、台帳に書き込めませんでした。このあとや次の起動時に「強制終了」のアラームが出ることがあります: $ledgerError"
        }
        try { Write-Log $text "Yellow" } catch { }
    }
    try { $singleMutex.ReleaseMutex() } catch { }
    $singleMutex.Dispose()
}
if ($stopReason) { exit 1 }
