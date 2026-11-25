<#
.SYNOPSIS
    このディレクトリにある PowerShell スクリプトの一覧を説明付きで表示・検索する。

.DESCRIPTION
    スクリプトと同じディレクトリにある .ps1 を一覧表示します。
    説明は README.md のファイル一覧表の「概要」欄から取り、
    表にないものはスクリプトの .SYNOPSIS を使います。

    -Filter を付けると、名前か説明に検索語を含むものだけを表示します
    （空白区切りで複数指定すると AND、大文字小文字は区別しない）。
    -Pick を付けると fzf で絞り込んで 1 件選び、そのスクリプト名を出力します。

    プロファイルで PSReadLine のキーハンドラーに登録しておくと、
    どのディレクトリにいても Ctrl+Shift+? で fzf の選択画面を開けます（README.md 参照）。
    Enter で選んだスクリプトを実行し、Tab でスクリプト名をコマンドラインに挿入します。
    fzf がない場合は、入力中の行を検索語にして一覧を表示します。

.PARAMETER Filter
    名前か説明に含まれる文字列。空白で区切ると、すべてを含むものだけに絞り込みます。

.PARAMETER Pick
    fzf で 1 件選び、そのスクリプト名をパイプラインに出力します。キャンセル時は何も出力しません。

.PARAMETER Preview
    fzf のプレビュー用。指定したスクリプトの先頭のヘルプコメントを表示します。

.PARAMETER KeyHandler
    PSReadLine のキーハンドラーから呼ぶ用。Enter で選んだスクリプトを実行し、
    Tab で「スクリプト名＋空白」をカーソル位置に挿入します。

.EXAMPLE
    Show-ScriptList.ps1

.EXAMPLE
    Show-ScriptList.ps1 png

.EXAMPLE
    & (Show-ScriptList.ps1 -Pick)
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'List', Position = 0)]
    [string]$Filter,

    [Parameter(ParameterSetName = 'Pick', Mandatory)]
    [switch]$Pick,

    [Parameter(ParameterSetName = 'Preview', Mandatory)]
    [string]$Preview,

    [Parameter(ParameterSetName = 'KeyHandler', Mandatory)]
    [switch]$KeyHandler
)

$scriptDir = $PSScriptRoot

# スクリプトごとの { Name, Description } を名前順に返す
function Get-ScriptEntry {
    $readme = Join-Path $scriptDir '..\README.md'

    # README のファイル一覧表から「ファイル名 -> 概要」を作る
    #   | [`powershell/Foo.ps1`](#foops1) | 概要 | 依存 |
    $descriptions = @{}
    if (Test-Path -LiteralPath $readme) {
        foreach ($line in Get-Content -LiteralPath $readme -Encoding utf8) {
            if ($line -match '^\|\s*\[`powershell/([^`]+)`\]\([^)]*\)\s*\|\s*([^|]+?)\s*\|') {
                $descriptions[$Matches[1]] = $Matches[2] -replace '`', ''
            }
        }
    }

    $scripts = Get-ChildItem -LiteralPath $scriptDir -Filter *.ps1 -File | Sort-Object Name
    foreach ($s in $scripts) {
        $desc = $descriptions[$s.Name]
        if (-not $desc) {
            # README にない場合は .SYNOPSIS の次の行を使う
            $lines = Get-Content -LiteralPath $s.FullName -TotalCount 30 -Encoding utf8
            for ($i = 0; $i -lt $lines.Count - 1; $i++) {
                if ($lines[$i] -match '^\s*\.SYNOPSIS\s*$') { $desc = $lines[$i + 1].Trim(); break }
            }
        }
        [pscustomobject]@{ Name = $s.Name; Description = [string]$desc }
    }
}

# 空白区切りの語をすべて（大文字小文字を区別せず）含むものだけを返す
function Select-ScriptEntry {
    param([object[]]$Entries, [string]$Query)
    $terms = @($Query -split '\s+' | Where-Object { $_ })
    foreach ($e in $Entries) {
        $text = "$($e.Name) $($e.Description)"
        $hit = $true
        foreach ($t in $terms) {
            if ($text.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { $hit = $false; break }
        }
        if ($hit) { $e }
    }
}

function Write-ScriptList {
    param([object[]]$Entries, [string]$Query)
    Write-Host ''
    $title = "  スクリプト一覧 ($scriptDir)"
    if ($Query) { $title += "  検索: $Query" }
    Write-Host $title -ForegroundColor DarkGray
    if (-not $Entries) {
        Write-Host '  該当するスクリプトはありません' -ForegroundColor Yellow
    } else {
        $width = ($Entries.Name | Measure-Object -Maximum -Property Length).Maximum
        foreach ($r in $Entries) {
            Write-Host ('  ' + $r.Name.PadRight($width + 2)) -ForegroundColor Cyan -NoNewline
            Write-Host $r.Description
        }
    }
    Write-Host ''
}

function Get-FzfPath {
    (Get-Command fzf -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source
}

# fzf に渡す 1 行ずつの文字列（「名前  説明」）を作る
function Format-FzfLine {
    param([object[]]$Entries)
    $width = ($Entries.Name | Measure-Object -Maximum -Property Length).Maximum
    foreach ($e in $Entries) { $e.Name.PadRight($width) + '  ' + $e.Description }
}

# fzf で 1 件選び、{ Name, Key } を返す（キャンセル時は $null）
#   Key は確定に使ったキー: 'enter' または 'tab'
function Invoke-ScriptPicker {
    param([string]$FzfPath, [string]$Header = 'Enter: 実行 / Tab: 挿入して編集 / Esc: 閉じる')
    $lines = @(Format-FzfLine -Entries @(Get-ScriptEntry))
    $self  = $PSCommandPath -replace "'", "''"
    $fzfArgs = @(
        # 入力欄は下側（FZF_DEFAULT_OPTS に --reverse があっても上書きする）
        '--height=50%', '--layout=default', '--prompt=script> '
        "--header=$Header"
        # Tab でも確定する。出力の 1 行目が押したキー（Enter なら空）、2 行目が選んだ行になる
        '--expect=tab'
        '--with-shell=pwsh -NoProfile -NoLogo -Command'
        "--preview=& '$self' -Preview {1}"
        '--preview-window=right,50%,wrap'
    )
    $out = @($lines | & $FzfPath @fzfArgs)
    if ($out.Count -lt 2 -or -not $out[1]) { return $null }
    [pscustomobject]@{
        # 呼び出し元の設定によっては BOM が混ざるので、念のため取り除く
        Name = ($out[1].TrimStart([char]0xFEFF) -split '\s+', 2)[0]
        Key  = if ($out[0] -eq 'tab') { 'tab' } else { 'enter' }
    }
}

# 先頭のヘルプコメント（<# ... #>）を表示する。なければ先頭 40 行
function Show-ScriptPreview {
    param([string]$Name)
    $path = Join-Path $scriptDir $Name
    # このディレクトリ直下の .ps1 以外は扱わない
    if ($Name -ne (Split-Path $Name -Leaf) -or $Name -notlike '*.ps1' -or
        -not (Test-Path -LiteralPath $path -PathType Leaf)) { return }

    $text = Get-Content -LiteralPath $path -Raw -Encoding utf8
    if ($text -match '(?s)<#(.*?)#>') {
        $Matches[1].Trim("`r", "`n")
    } else {
        Get-Content -LiteralPath $path -TotalCount 40 -Encoding utf8
    }
}

# fzf とのパイプやプレビューの出力が文字化けしないよう、実行中だけ UTF-8 にする
$prevConsoleEncoding = [Console]::OutputEncoding
$prevOutputEncoding  = $OutputEncoding
# [System.Text.Encoding]::UTF8 は BOM 付きで、$OutputEncoding に使うと外部プログラム（fzf）への
# 入力の先頭に BOM（U+FEFF）が付き、1 件目の名前に混ざってしまう。必ず BOM なしを使う
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
try {
    [Console]::OutputEncoding = $utf8NoBom
    $OutputEncoding           = $utf8NoBom

    switch ($PSCmdlet.ParameterSetName) {
        'List' {
            $entries = @(Get-ScriptEntry)
            if ($Filter) { $entries = @(Select-ScriptEntry -Entries $entries -Query $Filter) }
            Write-ScriptList -Entries $entries -Query $Filter
        }
        'Pick' {
            $fzf = Get-FzfPath
            if (-not $fzf) { Write-Warning 'fzf が見つかりません。-Filter で絞り込んでください。'; return }
            (Invoke-ScriptPicker -FzfPath $fzf -Header 'Enter / Tab: 選択 / Esc: 閉じる').Name
        }
        'Preview' {
            Show-ScriptPreview -Name $Preview
        }
        'KeyHandler' {
            $line = $null; $cursor = $null
            [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
            $fzf = Get-FzfPath
            if ($fzf) {
                $picked = Invoke-ScriptPicker -FzfPath $fzf
                [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt()
                if ($picked -and $picked.Key -eq 'tab') {
                    # Tab: 「名前＋空白」をカーソル位置に挿入し、引数を足して実行できるようにする
                    [Microsoft.PowerShell.PSConsoleReadLine]::Insert("$($picked.Name) ")
                } elseif ($picked) {
                    # Enter: 入力行を選んだスクリプト名に置き換えてそのまま実行する（履歴にも残る）
                    [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, $picked.Name)
                    [Microsoft.PowerShell.PSConsoleReadLine]::AcceptLine()
                }
            } else {
                # fzf がなければ入力中の行で絞り込んだ一覧を表示し、入力行を元に戻す
                [Microsoft.PowerShell.PSConsoleReadLine]::SetCursorPosition($line.Length)
                Write-Host ''
                $entries = @(Get-ScriptEntry)
                if ($line.Trim()) { $entries = @(Select-ScriptEntry -Entries $entries -Query $line) }
                Write-ScriptList -Entries $entries -Query $line.Trim()
                [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt($null, $Host.UI.RawUI.CursorPosition.Y)
                [Microsoft.PowerShell.PSConsoleReadLine]::SetCursorPosition($cursor)
            }
        }
    }
} finally {
    [Console]::OutputEncoding = $prevConsoleEncoding
    $OutputEncoding           = $prevOutputEncoding
}
