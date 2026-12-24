param(
    [Parameter(Mandatory = $true)]
    [string]$Source,

    [Parameter(Mandatory = $true)]
    [string]$Destination
)

$ErrorActionPreference = 'Stop'

$word = $null
$doc = $null
$tempPdf = $null
$backupPdf = $null
$destinationPath = $null
$exitCode = 1

try {
    $sourceItem = Get-Item -LiteralPath $Source -ErrorAction Stop
    if ($sourceItem.PSIsContainer) {
        throw "Source is a directory."
    }

    $destinationPath = [System.IO.Path]::GetFullPath($Destination)
    $destinationDirectory = [System.IO.Path]::GetDirectoryName($destinationPath)
    if (-not $destinationDirectory -or -not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
        throw "Destination directory does not exist."
    }

    $fileName = [System.IO.Path]::GetFileName($Destination)
    $tempPdf = Join-Path $destinationDirectory (
        $fileName + '.' + [System.Guid]::NewGuid().ToString('N') + '.tmp.pdf'
    )
    $backupPdf = $tempPdf + '.bak'
    $sourcePath = $sourceItem.FullName
    $word = New-Object -ComObject Word.Application
    $word.Visible = $false
    $word.DisplayAlerts = 0
    try {
        $word.Options.ConfirmConversions = $false
    } catch {
    }

    $doc = $word.Documents.Open($sourcePath, $false, $true, $false)
    $doc.ExportAsFixedFormat($tempPdf,17,$false,0,0,0,0,0,$true,$true,0,$true,$true,$false)

    if (-not (Test-Path -LiteralPath $tempPdf -PathType Leaf)) {
        throw "Word did not create a PDF."
    }
    if ((Get-Item -LiteralPath $tempPdf).Length -le 0) {
        throw "Word created an empty PDF."
    }

    if ([System.IO.File]::Exists($destinationPath)) {
        [System.IO.File]::Replace($tempPdf, $destinationPath, $backupPdf, $true)
        try { [System.IO.File]::Delete($backupPdf) } catch {}
    } else {
        [System.IO.File]::Move($tempPdf, $destinationPath)
    }

    Write-Host ('[OK] ' + $destinationPath)
    $exitCode = 0
} catch {
    Write-Host ('[FAILED] ' + $_.Exception.Message)
    $exitCode = 1
} finally {
    if ($null -ne $doc) {
        try { [void]$doc.Close(0) } catch {}
        $doc = $null
    }
    if ($null -ne $word) {
        try {
            [void]$word.Quit(0)
        } catch {
            try { [void]$word.Quit() } catch {}
        }
        $word = $null
    }
    if ($tempPdf -and (Test-Path -LiteralPath $tempPdf)) {
        Remove-Item -LiteralPath $tempPdf -Force -ErrorAction SilentlyContinue
    }
    if ($backupPdf -and (Test-Path -LiteralPath $backupPdf)) {
        if ($destinationPath -and -not (Test-Path -LiteralPath $destinationPath)) {
            Move-Item -LiteralPath $backupPdf -Destination $destinationPath -Force -ErrorAction SilentlyContinue
        } else {
            Remove-Item -LiteralPath $backupPdf -Force -ErrorAction SilentlyContinue
        }
    }
}

exit $exitCode
