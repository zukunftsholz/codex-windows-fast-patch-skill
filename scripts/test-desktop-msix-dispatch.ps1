[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$SourceAsarRoot,
  [Parameter(Mandatory=$true)][string]$TemporaryRoot,
  [string]$PinnedAppRoot,
  [string]$SplitResourcesRoot,
  [ValidateSet('full','models','marketplace','heartbeat','full-heartbeat')]
  [string[]]$Modes = @('full','models','marketplace','heartbeat','full-heartbeat')
)
$ErrorActionPreference='Stop'
$script:patcherRoot=$PSScriptRoot
$source=[IO.Path]::GetFullPath($SourceAsarRoot)
$root=Join-Path ([IO.Path]::GetFullPath($TemporaryRoot)) ('desktop-dispatch-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root -Force|Out-Null
$ast=[Management.Automation.Language.Parser]::ParseFile(
  (Join-Path $PSScriptRoot 'patch_codex_fast_mode_windows_msix.ps1'),[ref]$null,[ref]$null)
foreach($name in @('Fail','Get-RequiredCommand','Write-PatcherFiles','Invoke-NodePatcher','Assert-PinnedSplitDesktop4107','Invoke-PatchAppAsar')) {
  $function=$ast.Find({param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
  },$true)
  if(-not $function){throw "Missing patcher function: $name"}
  Invoke-Expression $function.Extent.Text.Replace('$PSScriptRoot','$script:patcherRoot')
}
function Write-Log([string]$Message){$script:reports.Add($Message)}
. (Join-Path $PSScriptRoot 'lib\asar-integrity.ps1')
function Invoke-NpxAsar([string]$Action,[string]$Source,[string]$Target) {
  if($Action -ne 'extract'){throw 'Dry-run dispatcher attempted repacking'}
  New-Item -ItemType Directory -Path $Target|Out-Null
  if ($PinnedAppRoot) {
    Get-ChildItem -LiteralPath $script:source -Force | Where-Object Name -cne 'webview' | Copy-Item -Destination $Target -Recurse
  } elseif ($SplitResourcesRoot) {
    Copy-Item -LiteralPath (Join-Path $script:source '.vite') -Destination $Target -Recurse
  } else {
    Get-ChildItem -LiteralPath $script:source -Force|Copy-Item -Destination $Target -Recurse
  }
}
function Assert-Rejected([scriptblock]$Action, [string]$Pattern) {
  try {
    & $Action | Out-Null
  } catch {
    if ($_.Exception.Message -notmatch $Pattern) { throw }
    return
  }
  throw "Expected rejection matching: $Pattern"
}
$CustomModels=@('fixture-model')
$DryRun=$true
$LogPrefix='fixture'
$names=@($ast.ParamBlock.Parameters.Name.VariablePath.UserPath|Where-Object{$_ -like 'Only*' -or $_ -like 'Patch*' -or $_ -eq 'AddLocalPluginMarketplace'})
$checks=0
try {
  foreach($mode in $Modes) {
    foreach($name in $names){Set-Variable -Name $name -Value $false -Scope Script}
    switch($mode) {
      'models' {$OnlyModelExperience=$true}
      'marketplace' {$OnlyBundledMarketplaceCopy=$true}
      'heartbeat' {$OnlyThreadAutomations=$true}
      'full-heartbeat' {$PatchThreadAutomations=$true}
    }
    $script:reports=[Collections.Generic.List[string]]::new()
    $work=Join-Path $root $mode
    $app=Join-Path $work 'app'
    New-Item -ItemType Directory -Path (Join-Path $app 'resources') -Force|Out-Null
    if ($PinnedAppRoot) {
      $pinnedApp=(Resolve-Path -LiteralPath $PinnedAppRoot).Path
      Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $pinnedApp) 'AppxManifest.xml') -Destination $work
      Copy-Item -LiteralPath (Join-Path $pinnedApp 'ChatGPT.exe') -Destination $app
      foreach ($file in @('app.asar','webview.asar')) {
        Copy-Item -LiteralPath (Join-Path $pinnedApp "resources\$file") -Destination (Join-Path $app 'resources')
      }
    } elseif ($SplitResourcesRoot) {
      Copy-Item -LiteralPath (Join-Path $SplitResourcesRoot 'webview.asar') -Destination (Join-Path $app 'resources\webview.asar')
    }
    if(Invoke-PatchAppAsar $app $app $work){throw 'DryRun requested package replacement'}
    $entry=$reports|Where-Object{$_ -match '^(Pinned desktop|Model Experience pinned desktop|bundled marketplace copy pinned desktop|Thread automation instructions) patch result:'}
    if(-not $entry){throw "Dispatcher skipped the pinned $mode profile"}
    foreach($line in $entry) {
      $report=$line.Substring($line.IndexOf(':')+1)|ConvertFrom-Json
      if($report.file) {
        if($report.status -ne 'patched' -and -not ($report.version -in @('26.1201.5006.0','26.1209.2770.0') -and $report.status -eq 'already-open-native')){throw 'Unexpected original heartbeat status'}
      } else {
        if(@($report.files|Where-Object status -ne 'patched').Count){throw 'Original desktop files were not patched'}
        if($mode -eq 'models' -and @($report.files.kinds|Where-Object{$_ -eq 'trusted-paths'}).Count){throw 'Model-only mode included trust edits'}
        if($mode -eq 'marketplace' -and $report.files.Count -ne 1){throw 'Marketplace-only mode changed unrelated files'}
      }
      $checks++
    }
    if(Test-Path -LiteralPath (Join-Path $work 'app.asar')){throw 'DryRun repacked an ASAR'}
    $checks++
    if ($PinnedAppRoot -and $mode -eq 'models') {
      $OnlyModelExperience=$false
      Assert-Rejected { Assert-PinnedSplitDesktop4107 -AppRoot $app -OptionsOnly } 'supports -OnlyModelExperience only'
      $OnlyModelExperience=$true
      $AddLocalPluginMarketplace=$true
      Assert-Rejected { Assert-PinnedSplitDesktop4107 -AppRoot $app -OptionsOnly } 'without marketplace registration'
      $AddLocalPluginMarketplace=$false
      $checks+=2

      $webviewPath=Join-Path $app 'resources\webview.asar'
      $stream=[IO.File]::Open($webviewPath,[IO.FileMode]::Append)
      try { $stream.WriteByte(0) } finally { $stream.Dispose() }
      $rejectedWork=Join-Path $work 'rejected'
      Assert-Rejected { Invoke-PatchAppAsar $app $app $rejectedWork } 'asset hash mismatch: resources\\webview\.asar'
      if (Test-Path -LiteralPath $rejectedWork) { throw 'Hash rejection wrote scratch files' }
      $stream=[IO.File]::OpenWrite($webviewPath)
      try { $stream.SetLength($stream.Length-1) } finally { $stream.Dispose() }
      $checks++

      $manifestPath=Join-Path $work 'AppxManifest.xml'
      [xml]$fixtureManifest=Get-Content -Raw -LiteralPath $manifestPath
      $fixtureManifest.Package.Identity.Version='26.1209.4108.0'
      $fixtureManifest.Save($manifestPath)
      New-Item -ItemType Directory -Path $rejectedWork | Out-Null
      Assert-Rejected { Invoke-PatchAppAsar $app $app $rejectedWork } 'asset requires the exact pinned package'
      if (Test-Path -LiteralPath (Join-Path $rejectedWork 'app.asar')) { throw 'Version rejection repacked an ASAR' }
      $checks++

      $node=(Get-RequiredCommand 'node.exe').Source
      $appAsar=Join-Path $app 'resources\app.asar'
      $appHash=(Get-FileHash -LiteralPath $appAsar).Hash
      $hostPath=Join-Path $app 'ChatGPT.exe'
      $before=(Get-AsarIntegrityRecords -ExePath $hostPath -AppRoot $app).Records
      $rebuild=Invoke-NodePatcher $node (Join-Path $PSScriptRoot 'split-desktop-asar.cjs') @(
        'repack', (Join-Path $pinnedApp 'resources\app.asar'), (Join-Path $work 'asar'), (Join-Path $work 'app.asar')
      ) | ConvertFrom-Json
      if (@($rebuild.app.changed | Where-Object { $_ }).Count -ne 0 -or @($rebuild.webview.changed).Count -ne 18) {
        throw 'Repack changed assets outside the expected scope'
      }
      Copy-Item -LiteralPath (Join-Path $work 'app.asar') -Destination $appAsar -Force
      Copy-Item -LiteralPath (Join-Path $work 'webview.asar') -Destination $webviewPath -Force
      Update-ElectronAsarIntegrity $app
      $after=(Get-AsarIntegrityRecords -ExePath $hostPath -AppRoot $app).Records
      if ((Get-FileHash -LiteralPath $appAsar).Hash -cne $appHash -or $before.Count -ne 2 -or $after.Count -ne 2) {
        throw 'Expected a byte-identical app.asar and both launcher records'
      }
      foreach ($record in $after) {
        $old=$before | Where-Object RelativePath -ceq $record.RelativePath
        $shouldChange=$record.RelativePath -ceq 'resources\webview.asar'
        if (-not $old -or ($old.Value -cne $record.Value) -ne $shouldChange -or
            $record.Value -cne (Get-AsarHeaderSha256 $record.AsarPath)) {
          throw "Unexpected launcher integrity record: $($record.RelativePath)"
        }
        $checks++
      }
      Write-Output 'PINNED_DESKTOP_4107_LAUNCHER_PASSED app=unchanged webview=updated records=2'
    }
  }
  Write-Output "PINNED_DESKTOP_DISPATCH_PASSED checks=$checks modes=$($Modes.Count)"
} finally {
  $full=[IO.Path]::GetFullPath($root)
  $parent=[IO.Path]::GetFullPath($TemporaryRoot).TrimEnd('\')
  if((Split-Path -Parent $full) -ine $parent -or (Resolve-Path -LiteralPath $full).ProviderPath -ine $full -or
      @((Get-Item -LiteralPath $full -Force), (Get-Item -LiteralPath $parent -Force) | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) {
    throw 'Temporary cleanup path mismatch'
  }
  Remove-Item -LiteralPath $full -Recurse -Force
}
