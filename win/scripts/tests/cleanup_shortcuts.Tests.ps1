[CmdletBinding(SupportsShouldProcess)]
param(
	[Parameter(Mandatory)]
	[string]$TestDirectory
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

if (Test-Path -LiteralPath $TestDirectory) { throw "The test directory must not already exist." }
$testRoot = [IO.Path]::GetFullPath($TestDirectory)
New-Item -ItemType Directory -Path $testRoot | Out-Null
$roots = @{ User = $testRoot; Common = $testRoot }
$policy = @{ DestinationConflictAction = "Block" }
$policyPath = Join-Path $testRoot "policy.psd1"
$linkFields = @("TargetPath", "Arguments", "WorkingDirectory", "IconLocation", "Description", "Hotkey", "WindowStyle", "RelativePath")
$pathFields = @("TargetPath", "WorkingDirectory", "IconLocation", "RelativePath")
$script:shortcutShell = New-Object -ComObject WScript.Shell

function Assert-TestPath($Path) {
	if (-not [IO.Path]::GetFullPath($Path).StartsWith($testRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
		throw "A test attempted to modify a path outside its isolated directory."
	}
}

function Remove-Item {
	param($LiteralPath, [switch]$Force, $ErrorAction)
	Assert-TestPath $LiteralPath
	Microsoft.PowerShell.Management\Remove-Item -LiteralPath $LiteralPath -Force:$Force -ErrorAction Stop
}

function Move-Item {
	param($LiteralPath, $Destination, $ErrorAction)
	Assert-TestPath $LiteralPath
	Assert-TestPath $Destination
	Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination -ErrorAction Stop
}

$sourcePath = Join-Path (Split-Path -Parent $PSScriptRoot) "cleanup_shortcuts.ps1"
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0] }
$functions = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)
. ([scriptblock]::Create(($functions.Extent.Text -join "`n")))

function New-TestShortcut($Path, $Arguments = "") {
	Assert-TestPath $Path
	$shortcut = $script:shortcutShell.CreateShortcut($Path)
	$shortcut.TargetPath = Join-Path $testRoot "target.exe"
	$shortcut.Arguments = $Arguments
	$shortcut.Save()
}

function New-TestRule($Name) {
	$folder = Join-Path $testRoot $Name
	New-Item -ItemType Directory -Path $folder | Out-Null
	New-TestShortcut (Join-Path $folder "source.lnk")
	return @{
		Scope = "User"; Folder = $Name; Disposition = "Flatten"
		Expected = @("Shortcut|source.lnk")
		Promote = @(@{ Source = "source.lnk"; Destination = "$Name.lnk" })
		Remove = @()
	}
}

function Invoke-TestRule {
	[CmdletBinding(SupportsShouldProcess)]
	param($Rule)
	Invoke-FolderRule $Rule
}

$rule = New-TestRule "missing-source"
New-TestShortcut (Join-Path $testRoot "missing-source.lnk") "different"
$destinationHash = (Get-FileHash -LiteralPath (Join-Path $testRoot "missing-source.lnk")).Hash
$rule.Promote[0].Source = "missing.lnk"
$rule.Promote[0].Action = "ReplaceDestination"
if (Invoke-FolderRule $rule) { throw "A missing promotion source must fail." }
if (-not (Test-Path -LiteralPath (Join-Path $testRoot "missing-source.lnk")) -or
	(Get-FileHash -LiteralPath (Join-Path $testRoot "missing-source.lnk")).Hash -ne $destinationHash) {
	throw "A missing promotion source must not remove or change the destination."
}

$rule = New-TestRule "flatten"
if (-not (Invoke-FolderRule $rule)) { throw "An approved shortcut must be promoted." }
if (-not (Test-Path -LiteralPath (Join-Path $testRoot "flatten.lnk")) -or
	(Test-Path -LiteralPath (Join-Path $testRoot "flatten"))) { throw "Flattening must move the shortcut and remove its empty folder." }
if (-not (Invoke-FolderRule $rule)) { throw "Repeating a completed rule must succeed." }

$rule = New-TestRule "blocked"
New-TestShortcut (Join-Path $testRoot "blocked.lnk") "different"
if (Invoke-FolderRule $rule) { throw "A differing destination must block the rule." }
if (-not (Test-Path -LiteralPath (Join-Path $testRoot "blocked\source.lnk"))) { throw "A blocked rule must retain the source." }

$rule = New-TestRule "preview"
if (-not (Invoke-TestRule $rule -WhatIf)) { throw "A preview must succeed." }
if (-not (Test-Path -LiteralPath (Join-Path $testRoot "preview\source.lnk")) -or
	(Test-Path -LiteralPath (Join-Path $testRoot "preview.lnk"))) { throw "A preview must not modify shortcuts." }

Write-Output "Passed: missing-source preservation, flattening, repeat run, conflict blocking, and preview isolation."
