#Requires -Version 5.1
# Canonical copy: D:\Scoop\buckets\dsh\scripts\scoop-bucket-autoupdate-dryrun.ps1 (CI uses this one; edit here, then sync the mirror)
# Mirror: D:\USER_ENV\.dsh\scripts\scoop-bucket-autoupdate-dryrun.ps1
<#
.SYNOPSIS
  Re-run checkver/autoupdate for checkver.script manifests in an isolated bucket copy and probe generated URLs/hashes.
.DESCRIPTION
  Static audits cannot see upstream schema changes. This script copies each manifest with checkver.script to a temp bucket,
  runs scoop checkver.ps1 -Update -ForceUpdate there, then requires every generated asset URL and hash URL to be reachable
  (200/206). Literal $match/$version leftovers and asset basenames missing from SHA256SUMS.txt are failures.
  The real bucket is never modified. Exit 0 = all checked manifests healthy; 1 = failure; 2 = guard itself failed.
#>
param(
  [string]$BucketDir = '',
  [string[]]$App,
  [string]$ScoopHome = ''
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$nl = [Environment]::NewLine
function Write-Line([string]$s) { [Console]::WriteLine($s) }
function Fail([string]$name, [string]$message) {
  Write-Line ('DRYRUN|' + $name + '|FAIL|' + ($message -replace '\s+', ' '))
  $script:failures++
}
if (-not $BucketDir) { $BucketDir = 'D:\Scoop\buckets\dsh\bucket' }
if (-not (Test-Path -LiteralPath $BucketDir -PathType Container)) { [Console]::Error.WriteLine('bucket not found: ' + $BucketDir); exit 2 }
$script:BucketDir = (Resolve-Path -LiteralPath $BucketDir).Path
if (-not $ScoopHome) { $ScoopHome = if ($env:SCOOP_HOME) { $env:SCOOP_HOME } else { 'D:\Scoop\apps\scoop\current' } }
$checkver = Join-Path $ScoopHome 'bin\checkver.ps1'
if (-not (Test-Path -LiteralPath $checkver)) { [Console]::Error.WriteLine('checkver not found: ' + $checkver); exit 2 }
$script:Checkver = $checkver
$script:failures = 0
function Invoke-Checkver([string]$name, [string]$dir) {
  $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $raw = & $script:Checkver -App $name -Dir $dir -Update -ForceUpdate *>&1 }
  catch { $raw = @('EXCEPTION: ' + $_.Exception.Message) }
  finally { $ErrorActionPreference = $prev }
  return ((@($raw) | ForEach-Object { [string]$_ }) -join $nl)
}
if ($App) { $names = @($App | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) } else { $names = Get-ChildItem -LiteralPath $script:BucketDir -Filter *.json -File | ForEach-Object { $_.BaseName } | Sort-Object }
$checked = 0
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('scoop-dryrun-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
try {
  foreach ($n in $names) {
    $src = Join-Path $script:BucketDir ($n + '.json')
    if (-not (Test-Path -LiteralPath $src)) { Fail $n 'manifest not found'; continue }
    $j = Get-Content -LiteralPath $src -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $j.checkver -or -not $j.checkver.script) { continue }
    $checked++
    $tmpBucket = Join-Path $tmpRoot $n
    New-Item -ItemType Directory -Path $tmpBucket -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination (Join-Path $tmpBucket ($n + '.json')) -Force
    $out = Invoke-Checkver $n $tmpBucket
    if ($out -match 'EXCEPTION|ERROR|Could not|couldn''t match|is not valid|\(404\)') { Fail $n ('checkver threw: ' + $out); continue }
    $updatedPath = Join-Path $tmpBucket ($n + '.json')
    $u = Get-Content -LiteralPath $updatedPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $assets = @()
    if ($u.url) { $assets += @($u.url) }
    if ($u.architecture) {
      foreach ($a in @('64bit','32bit','arm64')) { $node = $u.architecture.$a; if ($node -and $node.url) { $assets += @($node.url) } }
    }
    $assets = @($assets | Where-Object { $_ -and $_ -is [string] } | Select-Object -Unique)
    if ($assets.Count -eq 0) { Fail $n 'no generated asset URL'; continue }
    $bad = @($assets | Where-Object { $_ -match '[\$](version|match|version)' })
    if ($bad.Count -gt 0) { Fail $n ('unsubstituted placeholder in generated url: ' + ($bad -join ', ')); continue }
    $hashes = @()
    if ($u.autoupdate) {
      if ($u.autoupdate.hash -and $u.autoupdate.hash.url) { $hashes += [string]$u.autoupdate.hash.url }
      elseif ($u.autoupdate.hash -is [string] -and $u.autoupdate.hash -match '^https?://') { $hashes += [string]$u.autoupdate.hash }
    }
    $versionNow = [string]$u.version
    $hashes = @($hashes | Where-Object { $_ } | ForEach-Object { $_ -replace '\$version', $versionNow })
    $probe = @($assets) + @($hashes)
    foreach ($url in $probe) {
      $code = ''; $note = ''
      try {
        $req = [Net.HttpWebRequest]::Create($url)
        $req.Method = 'HEAD'; $req.AllowAutoRedirect = $true; $req.Timeout = 20000
        $res = $req.GetResponse(); $code = [string][int]$res.StatusCode; $res.Close()
      } catch {
        $r = $_.Exception.Response; if ($r) { $code = [string][int]$r.StatusCode } else { $code = 'ERR' }
        $note = $_.Exception.Message
      }
      if ($code -notin @('200','206','301','302')) { Fail $n ('URL ' + $code + ' ' + ($note -replace '\s+',' ') + ' ' + $url) }
    }
    if ($hashes.Count -gt 0) {
      $hashText = ''
      try {
        $wc = New-Object Net.WebClient; $hashText = $wc.DownloadString($hashes[0])
      } catch { Fail $n ('hash source unreadable: ' + $_.Exception.Message); continue }
      foreach ($a in $assets) {
        $bn = [IO.Path]::GetFileName(([uri]$a).AbsolutePath)
        if ($hashText -notmatch [regex]::Escape($bn)) { Fail $n ('asset basename missing in hash source: ' + $bn) }
      }
    }
    Write-Line ('DRYRUN|' + $n + '|OK|' + $assets.Count + ' assets, ' + $hashes.Count + ' hash sources')
  }
} finally {
  try { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}
Write-Line ('DRYRUN|checked=' + $checked + '|failures=' + $script:failures)
if ($script:failures -gt 0) { exit 1 }
exit 0
