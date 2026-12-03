<#
.SYNOPSIS
Cleans approved Windows Start Menu folders.

.DESCRIPTION
Loads private rules from the local policy data file. A folder is changed only when its complete layout matches its rule. Real Common Start Menu changes require an elevated PowerShell; -WhatIf does not.
#>
[CmdletBinding(SupportsShouldProcess)]
param()

Set-StrictMode -Version Latest

$policyPath = Join-Path (Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) "StartMenuCleanup") "policy.psd1"
$roots = @{
	Common = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)
	User = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
}
$conflictActions = @("ReplaceDestination", "KeepDestination", "Block")
$linkFields = @("TargetPath", "Arguments", "WorkingDirectory", "IconLocation", "Description", "Hotkey", "WindowStyle", "RelativePath")
$pathFields = @("TargetPath", "WorkingDirectory", "IconLocation", "RelativePath")

function Test-RelativePath($Value, [switch]$Leaf) {
	if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or [IO.Path]::IsPathRooted($Value) -or $Value.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0) {
		return $false
	}
	$parts = @($Value -split "[\\/]")
	return $parts -notcontains "." -and $parts -notcontains ".." -and $parts -notcontains "" -and (-not $Leaf -or $parts.Count -eq 1)
}

function Assert-Policy($Policy) {
	if ($Policy -isnot [hashtable] -or $Policy.DestinationConflictAction -notin $conflictActions -or
		$Policy.ProtectedFolders -isnot [array] -or $Policy.FolderRules -isnot [array] -or $Policy.StaleRootShortcutRules -isnot [array]) {
		throw "Policy is missing required collections or has an invalid DestinationConflictAction."
	}
	foreach ($folder in $Policy.ProtectedFolders) {
		if (-not (Test-RelativePath $folder -Leaf)) { throw "ProtectedFolders contains an invalid name." }
	}
	foreach ($rule in $Policy.FolderRules) {
		foreach ($key in @("Scope", "Folder", "Disposition", "Expected", "Promote", "Remove")) {
			if ($rule -isnot [hashtable] -or -not $rule.ContainsKey($key)) { throw "A folder rule is malformed or missing $key." }
		}
		if ($rule.Scope -notin @("Common", "User") -or $rule.Disposition -notin @("Retain", "Flatten", "Remove") -or -not (Test-RelativePath $rule.Folder -Leaf) -or
			$rule.Expected -isnot [array] -or $rule.Promote -isnot [array] -or $rule.Remove -isnot [array]) {
			throw "A folder rule has an invalid scope, path, or collection."
		}
		foreach ($entry in $rule.Expected) {
			if ($entry -isnot [string] -or $entry -notmatch "^(Directory|Shortcut|File)\|(.+)$" -or -not (Test-RelativePath $Matches[2])) { throw "A folder rule has an invalid expected entry." }
		}
		foreach ($move in $rule.Promote) {
			if ($move -isnot [hashtable] -or -not $move.ContainsKey("Source") -or -not $move.ContainsKey("Destination") -or
				-not (Test-RelativePath $move.Source) -or -not (Test-RelativePath $move.Destination -Leaf) -or
				($move.ContainsKey("Action") -and $move.Action -notin $conflictActions)) { throw "A folder rule has an invalid move." }
		}
		foreach ($remove in $rule.Remove) {
			if (-not (Test-RelativePath $remove)) { throw "A folder rule has an invalid deletion." }
		}
	}
	foreach ($rule in $Policy.StaleRootShortcutRules) {
		if ($rule -isnot [hashtable] -or $rule.Scope -notin @("Common", "User") -or -not (Test-RelativePath $rule.Name -Leaf) -or
			$rule.Metadata -isnot [hashtable] -or -not $rule.Metadata.ContainsKey("TargetPath") -or $rule.Metadata.TargetPath -isnot [string] -or @($rule.Metadata.Keys | Where-Object { $_ -notin $linkFields }).Count) {
			throw "A root shortcut deletion rule is invalid."
		}
	}
}

function Get-FolderLayout($Path) {
	return @(Get-ChildItem -LiteralPath $Path -Force -Recurse -ErrorAction Stop | ForEach-Object {
		$relative = $_.FullName.Substring($Path.Length).TrimStart([IO.Path]::DirectorySeparatorChar)
		$type = if ($_.PSIsContainer) { "Directory" } elseif ($_.Extension -ieq ".lnk") { "Shortcut" } else { "File" }
		"$type|$relative"
	} | Sort-Object)
}

function Get-ShortcutData($Path) {
	$shortcut = $script:shortcutShell.CreateShortcut($Path)
	return @{
		TargetPath = [string]$shortcut.TargetPath; Arguments = [string]$shortcut.Arguments
		WorkingDirectory = [string]$shortcut.WorkingDirectory; IconLocation = [string]$shortcut.IconLocation
		Description = [string]$shortcut.Description; Hotkey = [string]$shortcut.Hotkey
		WindowStyle = [int]$shortcut.WindowStyle; RelativePath = [string]$shortcut.RelativePath
	}
}

function Get-ShortcutDifferences($Source, $Destination, $Fields = $linkFields) {
	return @($Fields | ForEach-Object {
		$field = $_
		$equal = if ($field -in $pathFields) {
			[StringComparer]::OrdinalIgnoreCase.Equals([string]$Source[$field], [string]$Destination[$field])
		} else { $Source[$field] -ceq $Destination[$field] }
		if (-not $equal) {
			$sourceValue = if ([string]::IsNullOrEmpty([string]$Source[$field])) { "<empty>" } else { [string]$Source[$field] }
			$destinationValue = if ([string]::IsNullOrEmpty([string]$Destination[$field])) { "<empty>" } else { [string]$Destination[$field] }
			"$field`: source='$sourceValue'; destination='$destinationValue'"
		}
	})
}

function Invoke-FolderRule($Rule) {
	$folder = Join-Path $roots[$Rule.Scope] $Rule.Folder
	if (-not (Test-Path -LiteralPath $folder -PathType Container)) { return $true }
	if (@(Compare-Object @($Rule.Expected | Sort-Object) @(Get-FolderLayout $folder)).Count) {
		Write-Warning "$($Rule.Scope) folder '$folder' changed and was left unchanged."
		return $false
	}
	if ($Rule.Disposition -eq "Retain") {
		try {
			foreach ($entry in @($Rule.Expected | Where-Object { $_ -like "Shortcut|*" })) {
				$relative = ($entry -split "\|", 2)[1]
				$source = Join-Path $folder $relative
				$rootCopy = Join-Path $roots[$Rule.Scope] ([IO.Path]::GetFileName($relative))
				if (-not (Test-Path -LiteralPath $rootCopy -PathType Leaf)) { continue }
				$differences = @(Get-ShortcutDifferences (Get-ShortcutData $source) (Get-ShortcutData $rootCopy))
				if ($differences.Count) {
					Write-Warning "Retained shortcut '$source' differs from root copy '$rootCopy': $($differences -join '; '). Choose which copy to keep; both were left unchanged."
					return $false
				}
				if ($PSCmdlet.ShouldProcess($rootCopy, "Remove duplicate root shortcut retained in suite folder")) { Remove-Item -LiteralPath $rootCopy -Force -ErrorAction Stop }
			}
			return $true
		} catch { Write-Warning $_.Exception.Message; return $false }
	}

	$moves = @()
	foreach ($move in $Rule.Promote) {
		$source = Join-Path $folder $move.Source
		$destination = Join-Path $roots[$Rule.Scope] $move.Destination
		if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
			Write-Warning "Source '$source' is missing or is not a shortcut file; folder '$folder' was left unchanged."
			return $false
		}
		$action = "Move"
		if (Test-Path -LiteralPath $destination) {
			if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) {
				Write-Warning "Destination '$destination' is not a shortcut file; folder '$folder' was left unchanged."
				return $false
			}
			$differences = @(Get-ShortcutDifferences (Get-ShortcutData $source) (Get-ShortcutData $destination))
			$action = if (-not $differences.Count) { "KeepDestination" } elseif ($move.ContainsKey("Action")) { $move.Action } else { $policy.DestinationConflictAction }
			if ($action -eq "Block") {
				Write-Warning "Folder '$folder' was left unchanged because source '$source' conflicts with destination '$destination': $($differences -join '; '). Set this move's Action='ReplaceDestination' or Action='KeepDestination' in private policy '$policyPath'."
				return $false
			}
		}
		$moves += @{ Source = $source; Destination = $destination; Action = $action }
	}

	try {
		foreach ($move in $moves) {
			if ($move.Action -eq "ReplaceDestination") {
				if ($WhatIfPreference) {
					[void]$PSCmdlet.ShouldProcess($move.Destination, "Remove conflicting destination shortcut")
					[void]$PSCmdlet.ShouldProcess($move.Source, "Move source shortcut to destination")
				} elseif ($PSCmdlet.ShouldProcess($move.Destination, "Replace destination with source shortcut")) {
					Remove-Item -LiteralPath $move.Destination -Force -ErrorAction Stop
					if (Test-Path -LiteralPath $move.Destination) { throw "Could not remove destination '$($move.Destination)'." }
					Move-Item -LiteralPath $move.Source -Destination $move.Destination -ErrorAction Stop
				} else { return $true }
			} elseif ($move.Action -eq "KeepDestination") {
				if ($PSCmdlet.ShouldProcess($move.Source, "Remove source and keep destination shortcut")) {
					Remove-Item -LiteralPath $move.Source -Force -ErrorAction Stop
				} elseif (-not $WhatIfPreference) { return $true }
			} elseif ($PSCmdlet.ShouldProcess($move.Source, "Move shortcut to Start Menu root")) {
				Move-Item -LiteralPath $move.Source -Destination $move.Destination -ErrorAction Stop
			} elseif (-not $WhatIfPreference) { return $true }
		}
		foreach ($relative in $Rule.Remove) {
			$path = Join-Path $folder $relative
			if ($PSCmdlet.ShouldProcess($path, "Remove approved shortcut")) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
		}
		$directories = @($Rule.Expected | Where-Object { $_ -like "Directory|*" } | ForEach-Object { Join-Path $folder (($_ -split "\|", 2)[1]) } | Sort-Object Length -Descending) + $folder
		foreach ($directory in $directories) {
			if (-not $WhatIfPreference -and @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop).Count) { throw "Folder is not empty: '$directory'." }
			if ($PSCmdlet.ShouldProcess($directory, "Remove empty Start Menu folder")) { Remove-Item -LiteralPath $directory -Force -ErrorAction Stop }
		}
		return $true
	} catch {
		Write-Warning $_.Exception.Message
		return $false
	}
}

try {
	if (-not (Test-Path -LiteralPath $policyPath -PathType Leaf)) { throw "Policy file is missing at '$policyPath'." }
	$policy = Import-PowerShellDataFile -LiteralPath $policyPath -ErrorAction Stop
	Assert-Policy $policy
} catch {
	Write-Error "Start Menu cleanup policy is unavailable or invalid: $($_.Exception.Message)"
	exit 1
}

$script:shortcutShell = New-Object -ComObject WScript.Shell
$failed = $false
foreach ($scope in @("Common", "User")) {
	$known = @($policy.ProtectedFolders) + @($policy.FolderRules | Where-Object Scope -eq $scope | ForEach-Object { $_.Folder })
	foreach ($folder in @(Get-ChildItem -LiteralPath $roots[$scope] -Directory -Force -ErrorAction Stop)) {
		if ($known -notcontains $folder.Name) { Write-Warning "Unknown $scope Start Menu folder '$($folder.Name)' was left unchanged."; $failed = $true }
	}
}

$retainedCommonWork = @($policy.FolderRules | Where-Object { $_.Scope -eq "Common" -and $_.Disposition -eq "Retain" } | ForEach-Object {
	$folder = Join-Path $roots.Common $_.Folder
	foreach ($entry in @($_.Expected | Where-Object { $_ -like "Shortcut|*" })) {
		$relative = ($entry -split "\|", 2)[1]
		if ((Test-Path -LiteralPath (Join-Path $folder $relative) -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $roots.Common ([IO.Path]::GetFileName($relative))) -PathType Leaf)) { $true }
	}
}).Count -gt 0
$commonWork = $retainedCommonWork -or (@($policy.FolderRules | Where-Object { $_.Scope -eq "Common" -and $_.Disposition -ne "Retain" -and (Test-Path -LiteralPath (Join-Path $roots.Common $_.Folder)) }).Count -gt 0) -or
	(@($policy.StaleRootShortcutRules | Where-Object { $_.Scope -eq "Common" -and (Test-Path -LiteralPath (Join-Path $roots.Common $_.Name)) }).Count -gt 0)
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($commonWork -and -not ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -and -not $WhatIfPreference) {
	Write-Error "Common Start Menu changes require an elevated PowerShell. No changes were made."
	exit 1
}

foreach ($rule in $policy.FolderRules) {
	if (-not (Invoke-FolderRule $rule)) { $failed = $true }
}
foreach ($rule in $policy.StaleRootShortcutRules) {
	$path = Join-Path $roots[$rule.Scope] $rule.Name
	if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
	try {
		$actual = Get-ShortcutData $path
		if (@(Get-ShortcutDifferences $actual $rule.Metadata @($rule.Metadata.Keys)).Count) { Write-Warning "Root shortcut '$path' changed and was left unchanged."; $failed = $true; continue }
		if (Test-Path -LiteralPath $actual.TargetPath) { continue }
		if ($PSCmdlet.ShouldProcess($path, "Remove approved stale shortcut")) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
	} catch {
		Write-Warning $_.Exception.Message
		$failed = $true
	}
}
if ($failed) { exit 1 }
