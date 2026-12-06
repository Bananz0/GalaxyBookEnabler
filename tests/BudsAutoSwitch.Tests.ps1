$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$installerPath = Join-Path $repoRoot 'Install-GalaxyBookEnabler.ps1'
$helperPath = Join-Path $repoRoot 'tools\BudsAutoSwitch.ps1'
$standaloneInstallerPath = Join-Path $repoRoot 'tools\Install-BudsAutoSwitch.ps1'

function Get-InstallerFunctionText {
    param([string]$Name)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($installerPath, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        throw "Installer has parse errors: $($errors[0].Message)"
    }

    $function = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true) | Select-Object -First 1
    if (-not $function) {
        throw "Function '$Name' not found in installer."
    }

    return $function.Extent.Text
}

function ConvertTo-NormalizedText {
    param([string]$Text)
    return ($Text -replace "`r`n", "`n").TrimEnd("`n")
}

Describe 'Buds auto switch helper' {
    It 'parses as valid PowerShell' {
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($helperPath, [ref]$null, [ref]$errors)
        @($errors).Count | Should Be 0
    }

    It 'standalone installer parses as valid PowerShell' {
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($standaloneInstallerPath, [ref]$null, [ref]$errors)
        @($errors).Count | Should Be 0
    }

    It 'is embedded verbatim in the installer' {
        $generatorText = Get-InstallerFunctionText -Name 'New-BudsAutoSwitchScript'
        $generator = [scriptblock]::Create($generatorText + "`nNew-BudsAutoSwitchScript -OutputPath `$args[0]")

        $outputPath = Join-Path $env:TEMP ("gbe-buds-helper.{0}.ps1" -f [guid]::NewGuid())
        try {
            & $generator $outputPath
            $generated = ConvertTo-NormalizedText -Text ([System.IO.File]::ReadAllText($outputPath))
            $expected = ConvertTo-NormalizedText -Text ([System.IO.File]::ReadAllText($helperPath))
            $generated | Should Be $expected
        }
        finally {
            if (Test-Path $outputPath) { Remove-Item -Path $outputPath -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'generated helper contains no leftover here-string tokens' {
        $generatorText = Get-InstallerFunctionText -Name 'New-BudsAutoSwitchScript'
        $generator = [scriptblock]::Create($generatorText + "`nNew-BudsAutoSwitchScript -OutputPath `$args[0]")

        $outputPath = Join-Path $env:TEMP ("gbe-buds-helper.{0}.ps1" -f [guid]::NewGuid())
        try {
            & $generator $outputPath
            $generated = [System.IO.File]::ReadAllText($outputPath)
            ($generated -match '__GBE_') | Should Be $false

            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($outputPath, [ref]$null, [ref]$errors)
            @($errors).Count | Should Be 0
        }
        finally {
            if (Test-Path $outputPath) { Remove-Item -Path $outputPath -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'launcher generator hides the helper behind wscript' {
        $generatorText = Get-InstallerFunctionText -Name 'New-BudsAutoSwitchLauncher'
        $generator = [scriptblock]::Create($generatorText + "`nNew-BudsAutoSwitchLauncher -OutputPath `$args[0] -ScriptPath 'C:\Users\Some One\.galaxy-book-enabler\BudsAutoSwitch.ps1' -PwshPath 'C:\Program Files\PowerShell\7\pwsh.exe' -HelperArguments @('-DeviceName', '*Buds*', '-NoDefaultSwitch')")

        $outputPath = Join-Path $env:TEMP ("gbe-buds-launcher.{0}.vbs" -f [guid]::NewGuid())
        try {
            & $generator $outputPath
            $launcher = [System.IO.File]::ReadAllText($outputPath)
            ($launcher -match 'CreateObject\("WScript\.Shell"\)') | Should Be $true
            ($launcher -match '-WindowStyle Hidden -File ""C:\\Users\\Some One\\\.galaxy-book-enabler\\BudsAutoSwitch\.ps1"" -DeviceName ""\*Buds\*"" -NoDefaultSwitch", 0, True') | Should Be $true
        }
        finally {
            if (Test-Path $outputPath) { Remove-Item -Path $outputPath -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'installer exposes the autonomous Buds actions' {
        $installerText = [System.IO.File]::ReadAllText($installerPath)
        ($installerText -match '"InstallBudsAutoSwitch", "UninstallBudsAutoSwitch"') | Should Be $true
        ($installerText -match '\[bool\]\$AutonomousInstallBudsAutoSwitch = \$false') | Should Be $true
    }
}
