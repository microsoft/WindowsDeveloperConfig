<#
.SYNOPSIS
  Configures PSScriptAnalyzer settings for the VS Code PowerShell extension.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:DevConfigPowerShellAnalyzerRuleNames = @(
    'PSAvoidDefaultValueSwitchParameter'
    'PSAvoidGlobalVars'
    'PSAvoidUsingCmdletAliases'
    'PSAvoidUsingComputerNameHardcoded'
    'PSAvoidUsingConvertToSecureStringWithPlainText'
    'PSAvoidUsingEmptyCatchBlock'
    'PSAvoidUsingInvokeExpression'
    'PSAvoidUsingPlainTextForPassword'
    'PSAvoidUsingPositionalParameters'
    'PSAvoidUsingUsernameAndPasswordParams'
    'PSAvoidUsingWMICmdlet'
    'PSAvoidUsingWriteHost'
    'PSDSCDscExamplesPresent'
    'PSDSCDscTestsPresent'
    'PSDSCReturnCorrectTypesForDSCFunctions'
    'PSDSCStandardDSCFunctionsInResource'
    'PSDSCUseIdenticalMandatoryParametersForDSC'
    'PSDSCUseIdenticalParametersForDSC'
    'PSMissingModuleManifestField'
    'PSProvideCommentHelp'
    'PSReservedCmdletChar'
    'PSReservedParams'
    'PSShouldProcess'
    'PSUseApprovedVerbs'
    'PSUseCmdletCorrectly'
    'PSUseDeclaredVarsMoreThanAssignments'
    'PSUsePSCredentialType'
    'PSUseShouldProcessForStateChangingFunctions'
    'PSUseSingularNouns'
    'PSUseSupportsShouldProcess'
)

function Get-DevConfigVSCodeUserDirectory {
    if ([string]::IsNullOrWhiteSpace($env:APPDATA)) {
        throw 'APPDATA is not set; VS Code user settings cannot be located.'
    }
    Join-Path $env:APPDATA 'Code\User'
}

function Get-DevConfigVSCodeSettingsPath {
    Join-Path (Get-DevConfigVSCodeUserDirectory) 'settings.json'
}

function Skip-DevConfigJsoncTrivia {
    param([string]$Text, [int]$Index)
    while ($Index -lt $Text.Length) {
        $char = $Text[$Index]
        $next = if ($Index + 1 -lt $Text.Length) { $Text[$Index + 1] } else { [char]0 }
        if ([char]::IsWhiteSpace($char)) {
            $Index++
        } elseif ($char -eq '/' -and $next -eq '/') {
            $end = $Text.IndexOfAny([char[]]"`r`n", $Index)
            $Index = if ($end -lt 0) { $Text.Length } else { $end }
        } elseif ($char -eq '/' -and $next -eq '*') {
            $end = $Text.IndexOf('*/', $Index + 2, [StringComparison]::Ordinal)
            if ($end -lt 0) {
                throw 'VS Code settings contain an unterminated block comment.'
            }
            $Index = $end + 2
        } else {
            break
        }
    }
    $Index
}

function Get-DevConfigJsoncStringEnd {
    param([string]$Text, [int]$Index)
    $Index++
    while ($Index -lt $Text.Length) {
        $Index = $Text.IndexOfAny([char[]]'\"', $Index)
        if ($Index -lt 0) {
            break
        }
        if ($Text[$Index] -eq '"') {
            return $Index + 1
        }
        $Index += 2
    }
    throw 'VS Code settings contain an unterminated string.'
}

function Get-DevConfigJsoncValueEnd {
    param([string]$Text, [int]$Index)
    if ($Index -ge $Text.Length) {
        throw 'VS Code settings end before a value.'
    }
    $char = $Text[$Index]
    if ($char -eq '"') {
        return Get-DevConfigJsoncStringEnd -Text $Text -Index $Index
    }
    if ($char -eq '{' -or $char -eq '[') {
        $depth = 0
        while ($Index -lt $Text.Length) {
            $Index = $Text.IndexOfAny([char[]]'"/{}[]', $Index)
            if ($Index -lt 0) {
                break
            }
            $char = $Text[$Index]
            if ($char -eq '"') {
                $Index = Get-DevConfigJsoncStringEnd -Text $Text -Index $Index
                continue
            }
            if ($char -eq '/') {
                $afterComment = Skip-DevConfigJsoncTrivia -Text $Text -Index $Index
                $Index = if ($afterComment -gt $Index) { $afterComment } else { $Index + 1 }
                continue
            }
            $depth += if ($char -eq '{' -or $char -eq '[') { 1 } else { -1 }
            $Index++
            if ($depth -eq 0) {
                return $Index
            }
        }
        throw 'VS Code settings contain an unterminated object or array.'
    }
    $end = $Text.IndexOfAny([char[]]",}]/ `t`r`n", $Index)
    if ($end -lt 0) {
        $end = $Text.Length
    }
    if ($end -eq $Index) {
        throw "VS Code settings contain an unexpected '$char'."
    }
    $end
}

function Get-DevConfigJsoncObjectLayout {
    param([string]$Text)
    $index = Skip-DevConfigJsoncTrivia -Text $Text -Index 0
    if ($index -ge $Text.Length) {
        return $null
    }
    if ($Text[$index] -ne '{') {
        throw 'VS Code settings must contain a JSON object.'
    }
    $open = $index
    $properties = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $first = $null
    $last = $null
    $index = Skip-DevConfigJsoncTrivia -Text $Text -Index ($index + 1)
    while ($index -lt $Text.Length -and $Text[$index] -ne '}') {
        if ($Text[$index] -ne '"') {
            throw "VS Code settings contain an unexpected '$($Text[$index])'."
        }
        $nameStart = $index
        $nameEnd = Get-DevConfigJsoncStringEnd -Text $Text -Index $nameStart
        $name = $Text.Substring($nameStart + 1, $nameEnd - $nameStart - 2)
        if ($name.Contains('\')) {
            $name = [regex]::Unescape($name)
        }
        $index = Skip-DevConfigJsoncTrivia -Text $Text -Index $nameEnd
        if ($index -ge $Text.Length -or $Text[$index] -ne ':') {
            throw "VS Code settings are missing ':' after '$name'."
        }
        $valueStart = Skip-DevConfigJsoncTrivia -Text $Text -Index ($index + 1)
        $valueEnd = Get-DevConfigJsoncValueEnd -Text $Text -Index $valueStart
        $last = [pscustomobject]@{
            NameStart  = $nameStart
            ValueStart = $valueStart
            ValueEnd   = $valueEnd
            CommaIndex = -1
        }
        if ($null -eq $first) {
            $first = $last
        }
        $properties[$name] = $last
        $index = Skip-DevConfigJsoncTrivia -Text $Text -Index $valueEnd
        if ($index -lt $Text.Length -and $Text[$index] -eq ',') {
            $last.CommaIndex = $index
            $index = Skip-DevConfigJsoncTrivia -Text $Text -Index ($index + 1)
        } elseif ($index -lt $Text.Length -and $Text[$index] -ne '}') {
            throw "VS Code settings are missing ',' after '$name'."
        }
    }
    if ($index -ge $Text.Length) {
        throw 'VS Code settings contain an unterminated object.'
    }
    if ((Skip-DevConfigJsoncTrivia -Text $Text -Index ($index + 1)) -lt $Text.Length) {
        throw 'VS Code settings contain text after the top-level object.'
    }
    [pscustomobject]@{
        Open       = $open
        Close      = $index
        Properties = $properties
        First      = $first
        Last       = $last
    }
}

function Read-DevConfigVSCodeSettings {
    $path = Get-DevConfigVSCodeSettingsPath
    if (-not (Test-Path -LiteralPath $path)) {
        return [ordered]@{}
    }
    $content = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
    if ($null -eq (Get-DevConfigJsoncObjectLayout -Text $content)) {
        return [ordered]@{}
    }
    # PowerShell 7 accepts the comments and trailing commas VS Code allows in settings.json.
    ConvertFrom-Json -InputObject $content -AsHashtable -ErrorAction Stop
}

# Edits only the requested top-level values in place so comments and formatting elsewhere survive.
function Set-DevConfigVSCodeSettingValues {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Values)
    $path = Get-DevConfigVSCodeSettingsPath
    $text = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw -ErrorAction Stop } else { '' }
    if ($null -eq $text) {
        $text = ''
    }
    $layout = Get-DevConfigJsoncObjectLayout -Text $text
    $newLine = if ($text.Contains("`r`n")) { "`r`n" } elseif ($text.Contains("`n")) { "`n" } else { [Environment]::NewLine }
    $indent = '    '
    if ($layout -and $layout.First) {
        $lineStart = $text.LastIndexOfAny([char[]]"`r`n", $layout.First.NameStart) + 1
        $leading = $text.Substring($lineStart, $layout.First.NameStart - $lineStart)
        if ($leading.Length -gt 0 -and [string]::IsNullOrWhiteSpace($leading)) {
            $indent = $leading
        }
    }

    $edits = [System.Collections.Generic.List[object]]::new()
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $Values.Keys) {
        $json = ConvertTo-Json -InputObject $Values[$name] -Compress
        if ($layout -and $layout.Properties.ContainsKey($name)) {
            $property = $layout.Properties[$name]
            $length = $property.ValueEnd - $property.ValueStart
            if ($text.Substring($property.ValueStart, $length) -cne $json) {
                $edits.Add([pscustomobject]@{ Start = $property.ValueStart; Length = $length; Text = $json })
            }
        } else {
            $missing.Add("$(ConvertTo-Json -InputObject ([string]$name) -Compress): $json")
        }
    }

    if ($null -eq $layout) {
        $body = ($missing | ForEach-Object { $indent + $_ }) -join (',' + $newLine)
        $object = '{' + $newLine + $body + $newLine + '}' + $newLine
        $prefix = $text.TrimEnd()
        $newText = if ($prefix) { $prefix + $newLine + $object } else { $object }
    } else {
        if ($missing.Count -gt 0) {
            $body = $newLine + $indent + ($missing -join (',' + $newLine + $indent))
            $last = $layout.Last
            if ($null -eq $last) {
                $interiorStart = $layout.Open + 1
                $interior = $text.Substring($interiorStart, $layout.Close - $interiorStart)
                if ([string]::IsNullOrWhiteSpace($interior)) {
                    $edits.Add([pscustomobject]@{ Start = $interiorStart; Length = $interior.Length; Text = $body + $newLine })
                } else {
                    $edits.Add([pscustomobject]@{ Start = $interiorStart; Length = 0; Text = $body })
                }
            } else {
                $anchor = $last.ValueEnd
                if ($last.CommaIndex -ge 0) {
                    $anchor = $last.CommaIndex + 1
                    $body += ','
                } else {
                    $edits.Add([pscustomobject]@{ Start = $last.ValueEnd; Length = 0; Text = ',' })
                }
                # Keep a trailing same-line comment attached to the property it annotates.
                $insertAt = $anchor
                $lineEnd = $text.IndexOfAny([char[]]"`r`n", $anchor)
                if ($lineEnd -ge 0 -and $lineEnd -lt $layout.Close) {
                    $rest = $text.Substring($anchor, $lineEnd - $anchor)
                    $restIsTrivia = try { (Skip-DevConfigJsoncTrivia -Text $rest -Index 0) -eq $rest.Length } catch { $false }
                    if ($restIsTrivia) {
                        $insertAt = $lineEnd
                    }
                }
                $edits.Add([pscustomobject]@{ Start = $insertAt; Length = 0; Text = $body })
            }
        }
        $newText = $text
        # Apply from the end so offsets stay valid; same-offset edits apply last-added first.
        $sortedEdits = @($edits | Sort-Object -Property Start -Stable)
        for ($i = $sortedEdits.Count - 1; $i -ge 0; $i--) {
            $edit = $sortedEdits[$i]
            $newText = $newText.Remove($edit.Start, $edit.Length).Insert($edit.Start, $edit.Text)
        }
    }

    if ($newText -ceq $text) {
        return
    }
    $null = Get-DevConfigJsoncObjectLayout -Text $newText
    $null = ConvertFrom-Json -InputObject $newText -AsHashtable -ErrorAction Stop
    Set-Content -LiteralPath $path -Value $newText -NoNewline -Encoding utf8 -ErrorAction Stop
}

function Test-DevConfigPowerShellAnalyzerSettings {
    $userDirectory = Get-DevConfigVSCodeUserDirectory
    $settings = Read-DevConfigVSCodeSettings
    $analyzerSettingsPath = Join-Path $userDirectory 'PSScriptAnalyzerSettings.psd1'
    if ($settings['powershell.scriptAnalysis.enable'] -ne $true -or
        $settings['powershell.scriptAnalysis.settingsPath'] -ne $analyzerSettingsPath -or
        -not (Test-Path -LiteralPath $analyzerSettingsPath)) {
        return $false
    }

    $analyzerSettings = Import-PowerShellDataFile -LiteralPath $analyzerSettingsPath -ErrorAction Stop
    if ($analyzerSettings.IncludeDefaultRules -ne $true) {
        return $false
    }
    foreach ($ruleName in $Script:DevConfigPowerShellAnalyzerRuleNames) {
        if ($ruleName -notin $analyzerSettings.IncludeRules) {
            return $false
        }
    }
    return $true
}

function Set-DevConfigPowerShellAnalyzerSettings {
    $userDirectory = Get-DevConfigVSCodeUserDirectory
    New-Item -ItemType Directory -Path $userDirectory -Force | Out-Null
    $analyzerSettingsPath = Join-Path $userDirectory 'PSScriptAnalyzerSettings.psd1'
    $lines = @(
        '@{'
        '    IncludeDefaultRules = $true'
        '    IncludeRules = @('
        foreach ($ruleName in $Script:DevConfigPowerShellAnalyzerRuleNames) {
            "        '$ruleName'"
        }
        '    )'
        '}'
    )
    Set-Content -LiteralPath $analyzerSettingsPath -Value ($lines -join [Environment]::NewLine) -Encoding utf8 -ErrorAction Stop

    Set-DevConfigVSCodeSettingValues -Values ([ordered]@{
            'powershell.scriptAnalysis.enable'       = $true
            'powershell.scriptAnalysis.settingsPath' = $analyzerSettingsPath
        })

    if (-not (Test-DevConfigPowerShellAnalyzerSettings)) {
        throw 'The VS Code PowerShell analyzer settings did not reach the desired state.'
    }
}

function Invoke-PowerShellAnalyzerPhase {
    Show-DevConfigPhaseHeader
    $steps = @(
        New-DevConfigStep -Name 'PowerShellAnalyzerSettings' -Description 'Configure PSScriptAnalyzer in VS Code.' `
            -Check { Test-DevConfigPowerShellAnalyzerSettings } `
            -Apply { Set-DevConfigPowerShellAnalyzerSettings }
    )
    Invoke-DevConfigSteps -Steps $steps
}

# SIG # Begin signature block
# MIInUAYJKoZIhvcNAQcCoIInQTCCJz0CAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCDgg8B/FPLEAhX
# jyLGNgWgnmhKxpbB1Is+csot/DX0n6CCDMkwggYEMIID7KADAgECAhMzAAACHPrN
# xZvoL37EAAAAAAIcMA0GCSqGSIb3DQEBCwUAMFcxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKDAmBgNVBAMTH01pY3Jvc29mdCBD
# b2RlIFNpZ25pbmcgUENBIDIwMjQwHhcNMjYwNDE2MTg1OTQxWhcNMjcwNDE1MTg1
# OTQxWjB0MQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UE
# BxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMR4wHAYD
# VQQDExVNaWNyb3NvZnQgQ29ycG9yYXRpb24wggEiMA0GCSqGSIb3DQEBAQUAA4IB
# DwAwggEKAoIBAQDVsZfgOKmM31HPfoWOoNEiw0SlCiIxUMC0I9NMWbucKOw/e9lP
# oAoehQVu6SG65V4EPzrYsnBnFPNoi4/HoOdjhz1qkrEt4I6tEcxXU6oOeY9zGveC
# /3iBeuhLYxM3M/PkcUoebF+Nednm8OkdSPoDu8imViHPQq/8CQUu0WRR4rE+dMRf
# rpVqfmNi2qWCX94T4MsepijGVkwE//tJg0ryAiYdHT34LSnlG/RSBZmQRGWZ5g8j
# qnKjRParSqMft1gvjuUTVgtWNZfgcLFSK5Wa0myrq8OPcgTGGsRgun+tnSS+IxDT
# xVsAPH1OzvPjwomguByhUe/OcvUN0D5Wmp7xAgMBAAGjggGqMIIBpjAOBgNVHQ8B
# Af8EBAMCB4AwHwYDVR0lBBgwFgYKKwYBBAGCN0wIAQYIKwYBBQUHAwMwHQYDVR0O
# BBYEFNoH7a2YDjOSwpkp6DHcmUS7J+0yMFQGA1UdEQRNMEukSTBHMS0wKwYDVQQL
# EyRNaWNyb3NvZnQgSXJlbGFuZCBPcGVyYXRpb25zIExpbWl0ZWQxFjAUBgNVBAUT
# DTIzMDAxMis1MDc1NjkwHwYDVR0jBBgwFoAUf1k/VCHarU/vBeXmo9ctBpQSCDEw
# YAYDVR0fBFkwVzBVoFOgUYZPaHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9w
# cy9jcmwvTWljcm9zb2Z0JTIwQ29kZSUyMFNpZ25pbmclMjBQQ0ElMjAyMDI0LmNy
# bDBtBggrBgEFBQcBAQRhMF8wXQYIKwYBBQUHMAKGUWh0dHA6Ly93d3cubWljcm9z
# b2Z0LmNvbS9wa2lvcHMvY2VydHMvTWljcm9zb2Z0JTIwQ29kZSUyMFNpZ25pbmcl
# MjBQQ0ElMjAyMDI0LmNydDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IC
# AQAUnEqhaRXe0T3hIJjvdQErEkrA/7bByjn6t5IArODkkRjzkYwtKMc2yYj2quaN
# rLutWw2YZcngKPy1b71YyDJQTy4NDRwaSh9Tw5thrk3NmcPrAHia5vtcBJ1CgtKK
# 7mQbIcQ22d/N3813ayCDDFewu1+jsZmX+r/aTEqaOM4TVxVtRSkuCy8nAXKuChOK
# Li/zA4XuH8iEYqIsj2YoNaeSxVmeGiERXpKdo3dDmYi0kO5w2D8VS4c3+9h6gElY
# BaAAg/dYErBg27qT3vv0zRDJhJufvCNylA8S7/+8H5E/PV5cng6na9VV/w9OV3qu
# uND6zdGa2EX38Glp50F9AIQk3p2xXmcvorDeM4XJ7UlWYBi6g80J1SSOQnInCYFE
# msfUNn3+1AaTJKSJL83quKArTac2pKhu0Yzzzrzo6HrsRiQKzpnRBb1/dMa6P3hz
# 75XbMRBctNsFhZC07WCmjExdLg2eHW5uV0TY8D5+6wozJf7vF3+WHkYPO85Z+BC6
# U4FkNbYNycZ9cE4j1tXRdyDCfml6c0HWPHjNVDObrv9lKt3qUqFpX38VCqVCyNOO
# 1UcXfQiVjJw32U2WUKZjt/neJKHEBsm9kFsLuWzkQ53+qcaSaytmsCnk2gOglrlD
# 5d3kKyvvAw+rzm0lT8K38P6PLxfZQHhu4W8dV7Av8N2ZmDCCBr0wggSloAMCAQIC
# EzMAAAA5O7Y3Gb8GHWcAAAAAADkwDQYJKoZIhvcNAQEMBQAwgYgxCzAJBgNVBAYT
# AlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29mdCBS
# b290IENlcnRpZmljYXRlIEF1dGhvcml0eSAyMDExMB4XDTI0MDgwODIwNTQxOFoX
# DTM2MDMyMjIyMTMwNFowVzELMAkGA1UEBhMCVVMxHjAcBgNVBAoTFU1pY3Jvc29m
# dCBDb3Jwb3JhdGlvbjEoMCYGA1UEAxMfTWljcm9zb2Z0IENvZGUgU2lnbmluZyBQ
# Q0EgMjAyNDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBANgBnB7jOMeq
# lRYHNa265v4IY9fH8TKhemHfPINe1gpLaV3dhg324WwH06LcHbpnsBukCDNitryo
# 0dtS/EW6I/yEL/bLSY8hKpbfQuWusBPr9qazYcDxCW/qnjb5JsI1s8bNOg3bVATv
# QVL4tcf03aTycsz8QeCdM0l/yHRObJ9QqazM1r6VPEOJ7LL+uEEb73w6QCuhs89a
# 1uv1zerOYMnsneRRwCbpyW11IcggU0cRKDDq1pjVJzIbIF6+oiXXbReOsgeI8zu1
# FyQfK0fVkaya8SmVHQ/tOf23mZ4W9k0Ri22QW9p3UgSC5OUDktKxxcCmGL6tXLfO
# GSWHIIV4YrTJTT6PNty5REojHJuZHArkF9VnHTERWoTjAzfI3kP+5b4alUdhgAZ7
# ttOu1bVnXfHaqPYl2rPs20ji03LOVWsh/radgE17es5hL+t6lV0eVHrVhsssROWJ
# uz2MXMCt7iw7lFPG9LXKGjsmonn2gotGdHIuEg5JnJMJVmixd5LRlkmgYRZKzhxS
# CwyoGIq0PhaA7Y+VPct5pCHkijcIIDm0nlkK+0KyepolcqGm0T/GYQRMhHJlGOOm
# VQop36wUVUYklUy++vDWeEgEo4s7hxN6mIbf2MSIQ/iIfMZgJxC69oukMUXCrOC3
# SkE/xIkgpfl22MM1itkZ35nNXkMolU1lAgMBAAGjggFOMIIBSjAOBgNVHQ8BAf8E
# BAMCAYYwEAYJKwYBBAGCNxUBBAMCAQAwHQYDVR0OBBYEFH9ZP1Qh2q1P7wXl5qPX
# LQaUEggxMBkGCSsGAQQBgjcUAgQMHgoAUwB1AGIAQwBBMA8GA1UdEwEB/wQFMAMB
# Af8wHwYDVR0jBBgwFoAUci06AjGQQ7kUBU7h6qfHMdEjiTQwWgYDVR0fBFMwUTBP
# oE2gS4ZJaHR0cDovL2NybC5taWNyb3NvZnQuY29tL3BraS9jcmwvcHJvZHVjdHMv
# TWljUm9vQ2VyQXV0MjAxMV8yMDExXzAzXzIyLmNybDBeBggrBgEFBQcBAQRSMFAw
# TgYIKwYBBQUHMAKGQmh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2kvY2VydHMv
# TWljUm9vQ2VyQXV0MjAxMV8yMDExXzAzXzIyLmNydDANBgkqhkiG9w0BAQwFAAOC
# AgEAFJQfOChP7onn6fLIMKrSlN1WYKwDFgAddymOUO3FrM8d7B/W/iQ6DxXsDn7D
# 5W4wMwYeLystcEqfkjz4NURRgazyMu5yRzQh4LqjA4tStTcJh1opExo7nn5PuPBY
# nbu0+THSuVHTe0VTTPVhily/piFrDo3axQ9P4C+Ol5yet+2gTfekICS5xS+cYfSI
# vgn0JksVBVMYVI5QFu/qhnLhsEFEUzG8fvv0hjgkO+lkpV9ty6GkN4vdnd7ya6Q6
# aR9y34aiM1qmxaxBi6OUnyNl6fkuun/diTFnYDLTppOkr/mg5WSfCiDVMNCxtj4w
# PKC5OmHm1DQIt/MNokbbH3UGsFP1QbzsLocuSqLCvH09Io3fDPTmscR9Y75G4qX7
# RTX8AdBPo0I6OEojf39zuFZt0qOHm65YWQE69cZM2ueE1MB05dNNgHK9gTE7zKvK
# /fg8B2qjW88MT/WF5V5uvZGtqa9FSL2RazArA+rDPuf6JGYz4HpgMZHB4S6szWSK
# YBv0VisCzfxgeU+dquXW9bd0auYlOB58DPcOYKdc3Se94g+xL4pcEhbB54JOgAkw
# YTu/9dLeH2pDqeJZAABVDWRQCaXfO5LgyKwKCLYXpigrZYCjUSBcr+Ve8PFWMhVT
# Ql0v4q8J/AUmQN5W4n101cY2L4A7GTQG1h32HHAvfQESWP0xghndMIIZ2QIBATBu
# MFcxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
# KDAmBgNVBAMTH01pY3Jvc29mdCBDb2RlIFNpZ25pbmcgUENBIDIwMjQCEzMAAAIc
# +s3Fm+gvfsQAAAAAAhwwDQYJYIZIAWUDBAIBBQCggZAwGQYJKoZIhvcNAQkDMQwG
# CisGAQQBgjcCAQQwLwYJKoZIhvcNAQkEMSIEIDTWbS/NmBj+p7MyltVspuuaxq9o
# 2zleYMiG4j064tnJMEIGCisGAQQBgjcCAQwxNDAyoBSAEgBNAGkAYwByAG8AcwBv
# AGYAdKEagBhodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20wDQYJKoZIhvcNAQEBBQAE
# ggEAZXN62J88EVmPVrmATD77jOmn6S/7oa9+wrLvGi7PYiMb0ru+ESKJLCE5mPir
# VNYVFnF/apBtfg62XKwIcXb34PAGDIFzHzi3XHB9DSstQzhZTybxEcCTj+J8SDGy
# cxPJi++H8QaSMcPSQborD3NlZxc0zW9n+EmLmWm5vFkA8Y7mBuSURB8p7xnb7+PD
# yTxudcbC8NDRzJYzejpoE8XptJzxZrS1RrpwRPbycJGOOvuUMoOnAzGh8Y0fJKcJ
# mhwwYMUYD+RAA3tflXIiWE9ZeSlA25CIE8Vder372ZMcKu1FquoxTkZmp2lGT1mS
# DSAOgraf1FfYaLpneZ15raDrDKGCF60wghepBgorBgEEAYI3AwMBMYIXmTCCF5UG
# CSqGSIb3DQEHAqCCF4YwgheCAgEDMQ8wDQYJYIZIAWUDBAIBBQAwggFaBgsqhkiG
# 9w0BCRABBKCCAUkEggFFMIIBQQIBAQYKKwYBBAGEWQoDATAxMA0GCWCGSAFlAwQC
# AQUABCAWIz5xjCuNFfskDyCUsMm1WlzhZ307wVIWpjNmlGeC+QIGawGYEtqxGBMy
# MDI2MTIwODE4MzIxNy43ODFaMASAAgH0oIHZpIHWMIHTMQswCQYDVQQGEwJVUzET
# MBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMV
# TWljcm9zb2Z0IENvcnBvcmF0aW9uMS0wKwYDVQQLEyRNaWNyb3NvZnQgSXJlbGFu
# ZCBPcGVyYXRpb25zIExpbWl0ZWQxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo0
# MzFBLTA1RTAtRDk0NzElMCMGA1UEAxMcTWljcm9zb2Z0IFRpbWUtU3RhbXAgU2Vy
# dmljZaCCEfswggcoMIIFEKADAgECAhMzAAACNZsWed5GYdQrAAEAAAI1MA0GCSqG
# SIb3DQEBCwUAMHwxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAw
# DgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
# JjAkBgNVBAMTHU1pY3Jvc29mdCBUaW1lLVN0YW1wIFBDQSAyMDEwMB4XDTI2MTAx
# NTE4Mzc0M1oXDTI4MDExMTE4Mzc0M1owgdMxCzAJBgNVBAYTAlVTMRMwEQYDVQQI
# EwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3Nv
# ZnQgQ29ycG9yYXRpb24xLTArBgNVBAsTJE1pY3Jvc29mdCBJcmVsYW5kIE9wZXJh
# dGlvbnMgTGltaXRlZDEnMCUGA1UECxMeblNoaWVsZCBUU1MgRVNOOjQzMUEtMDVF
# MC1EOTQ3MSUwIwYDVQQDExxNaWNyb3NvZnQgVGltZS1TdGFtcCBTZXJ2aWNlMIIC
# IjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAvA2sNh2bPpbdonwoPppQdy7r
# BQU2AYvZmVhKyXoLox21OwvocY4P+BvqLOAtL67cWoekZxO9MMZ66lvqROg6EI8f
# sWbHn+OT/RYZps9h4drAIPhiE3fUzjwVM3XdZ90VvxutuVbCaj0z2xAbfGJnC1em
# XUNnZ/1BR85NvWen44bCrJYtghstvh4So+UpUZg2ZdVDpR1n7spqnkG5hJBwK1pS
# om46V/SwisMIhfcY7Ie89Na9TJ5S47U1Nwf9JWEdrFLsCwrnh+65fAdfOzGy9oBd
# jSn/HEBE4H/7mgHIO+vkx2/q2TRWjNdSIi2Sj+THCRPZe+c+LBM925/pncGt42JE
# /gH1QcAKtF6x0sLIh9yyUfJZom5ZiD5s4aq/QDxEQZLA1UcWHIqFc5z+Aartxjre
# 04B3bvwiVC6C5Yt7yxgzZHsQlLsOoVKPwS2fO2yA5XWNEKpuomBjICT9owmvSW/d
# pVGSwbypHDZt5kWO3PrNiOTjpQXijznyE5bXFi9JlQF5Bm/BaF2Sxg7sLHstgxpP
# 5SYoRoBjOPLqVWqtQfGEG7G1qxJL0YfaFnhWM8U0M90oQvV5jeGwAYq+ArsvGsYA
# V8r2po/xCK8R7eaNTzL5cjPzt23S0AO224NZnGmqm5G/QXVQOX3YI/NvqSoH6kYU
# mqmx6n22W9B7vq9jGYUCAwEAAaOCAUkwggFFMB0GA1UdDgQWBBQwSUMAYtxdCS9t
# vQtArQCayL3kLDAfBgNVHSMEGDAWgBSfpxVdAF5iXYP05dJlpxtTNRnpcjBfBgNV
# HR8EWDBWMFSgUqBQhk5odHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2Ny
# bC9NaWNyb3NvZnQlMjBUaW1lLVN0YW1wJTIwUENBJTIwMjAxMCgxKS5jcmwwbAYI
# KwYBBQUHAQEEYDBeMFwGCCsGAQUFBzAChlBodHRwOi8vd3d3Lm1pY3Jvc29mdC5j
# b20vcGtpb3BzL2NlcnRzL01pY3Jvc29mdCUyMFRpbWUtU3RhbXAlMjBQQ0ElMjAy
# MDEwKDEpLmNydDAMBgNVHRMBAf8EAjAAMBYGA1UdJQEB/wQMMAoGCCsGAQUFBwMI
# MA4GA1UdDwEB/wQEAwIHgDANBgkqhkiG9w0BAQsFAAOCAgEApX6cT9hL8p3gSnGd
# vnoPm07DiccGrmj2SFZYaPRyraviUBiKmjVy3jLXKQT0Mfbzkf8zfm5l2kr0YFQ9
# JW/LB/zt4p4cIVCAe+EdoxIJVzTGeLDkHDcvmZqhIFeh33uPrbtX9HQc5QU5TpOW
# ute7AfohT6tqTblNLlz5OLKVKFEJBQGFh/Mnw2t9ZLeCm4Gf1DeZ1sWNft/rHbzk
# wudXBh280BFKVG3AoyHbOMo3W5GwAyVq7IAAI39QcThuYKxNHPoVrL36WHcyfjk9
# eIDz6GMQhOoWI7MdgQHr0jOf9UQHWhN0jG6pBMKnfgPWFXUL6XlHCGYROaETJVxp
# zmmKQblHmWmnCTYNWb0QPWiQb5ZNNYD+zWI6KcpsGcRC6cYITgwYw+OfjejWV4wQ
# W6V5mvN7e87RSMMjcMtRFoy8FULlM8l/B6hlnFiBbrCO24X57A0SO1TTFPn3dSx/
# 37bjhI9ABaHuiGZlDe9IjsEVLTzfOdE59i9ZhooyUsO/ceSZp4x0Icw3PJzq1r4/
# 1AOlG8mQDbCsddauUM6n8VSfq8rBJCdqdrcWpRqUerFnyAp0S+97C0YfBsaVpXUG
# VBPfqF+KwKlGGjxP32s3qcUiTM8Mqt1OwRbp66d6k4/8XXLPrfqx1StgUwDjd/N8
# vzMPFj1pDYt1GiVXwjKNNvnRei8wggdxMIIFWaADAgECAhMzAAAAFcXna54Cm0mZ
# AAAAAAAVMA0GCSqGSIb3DQEBCwUAMIGIMQswCQYDVQQGEwJVUzETMBEGA1UECBMK
# V2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0
# IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUm9vdCBDZXJ0aWZpY2F0
# ZSBBdXRob3JpdHkgMjAxMDAeFw0yMTA5MzAxODIyMjVaFw0zMDA5MzAxODMyMjVa
# MHwxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdS
# ZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJjAkBgNVBAMT
# HU1pY3Jvc29mdCBUaW1lLVN0YW1wIFBDQSAyMDEwMIICIjANBgkqhkiG9w0BAQEF
# AAOCAg8AMIICCgKCAgEA5OGmTOe0ciELeaLL1yR5vQ7VgtP97pwHB9KpbE51yMo1
# V/YBf2xK4OK9uT4XYDP/XE/HZveVU3Fa4n5KWv64NmeFRiMMtY0Tz3cywBAY6GB9
# alKDRLemjkZrBxTzxXb1hlDcwUTIcVxRMTegCjhuje3XD9gmU3w5YQJ6xKr9cmmv
# Haus9ja+NSZk2pg7uhp7M62AW36MEBydUv626GIl3GoPz130/o5Tz9bshVZN7928
# jaTjkY+yOSxRnOlwaQ3KNi1wjjHINSi947SHJMPgyY9+tVSP3PoFVZhtaDuaRr3t
# pK56KTesy+uDRedGbsoy1cCGMFxPLOJiss254o2I5JasAUq7vnGpF1tnYN74kpEe
# HT39IM9zfUGaRnXNxF803RKJ1v2lIH1+/NmeRd+2ci/bfV+AutuqfjbsNkz2K26o
# ElHovwUDo9Fzpk03dJQcNIIP8BDyt0cY7afomXw/TNuvXsLz1dhzPUNOwTM5TI4C
# vEJoLhDqhFFG4tG9ahhaYQFzymeiXtcodgLiMxhy16cg8ML6EgrXY28MyTZki1ug
# poMhXV8wdJGUlNi5UPkLiWHzNgY1GIRH29wb0f2y1BzFa/ZcUlFdEtsluq9QBXps
# xREdcu+N+VLEhReTwDwV2xo3xwgVGD94q0W29R6HXtqPnhZyacaue7e3PmriLq0C
# AwEAAaOCAd0wggHZMBIGCSsGAQQBgjcVAQQFAgMBAAEwIwYJKwYBBAGCNxUCBBYE
# FCqnUv5kxJq+gpE8RjUpzxD/LwTuMB0GA1UdDgQWBBSfpxVdAF5iXYP05dJlpxtT
# NRnpcjBcBgNVHSAEVTBTMFEGDCsGAQQBgjdMg30BATBBMD8GCCsGAQUFBwIBFjNo
# dHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5o
# dG0wEwYDVR0lBAwwCgYIKwYBBQUHAwgwGQYJKwYBBAGCNxQCBAweCgBTAHUAYgBD
# AEEwCwYDVR0PBAQDAgGGMA8GA1UdEwEB/wQFMAMBAf8wHwYDVR0jBBgwFoAU1fZW
# y4/oolxiaNE9lJBb186aGMQwVgYDVR0fBE8wTTBLoEmgR4ZFaHR0cDovL2NybC5t
# aWNyb3NvZnQuY29tL3BraS9jcmwvcHJvZHVjdHMvTWljUm9vQ2VyQXV0XzIwMTAt
# MDYtMjMuY3JsMFoGCCsGAQUFBwEBBE4wTDBKBggrBgEFBQcwAoY+aHR0cDovL3d3
# dy5taWNyb3NvZnQuY29tL3BraS9jZXJ0cy9NaWNSb29DZXJBdXRfMjAxMC0wNi0y
# My5jcnQwDQYJKoZIhvcNAQELBQADggIBAJ1VffwqreEsH2cBMSRb4Z5yS/ypb+pc
# FLY+TkdkeLEGk5c9MTO1OdfCcTY/2mRsfNB1OW27DzHkwo/7bNGhlBgi7ulmZzpT
# Td2YurYeeNg2LpypglYAA7AFvonoaeC6Ce5732pvvinLbtg/SHUB2RjebYIM9W0j
# VOR4U3UkV7ndn/OOPcbzaN9l9qRWqveVtihVJ9AkvUCgvxm2EhIRXT0n4ECWOKz3
# +SmJw7wXsFSFQrP8DJ6LGYnn8AtqgcKBGUIZUnWKNsIdw2FzLixre24/LAl4FOmR
# sqlb30mjdAy87JGA0j3mSj5mO0+7hvoyGtmW9I/2kQH2zsZ0/fZMcm8Qq3UwxTSw
# ethQ/gpY3UA8x1RtnWN0SCyxTkctwRQEcb9k+SS+c23Kjgm9swFXSVRk2XPXfx5b
# RAGOWhmRaw2fpCjcZxkoJLo4S5pu+yFUa2pFEUep8beuyOiJXk+d0tBMdrVXVAmx
# aQFEfnyhYWxz/gq77EFmPWn9y8FBSX5+k77L+DvktxW/tM4+pTFRhLy/AsGConsX
# HRWJjXD+57XQKBqJC4822rpM+Zv/Cuk0+CQ1ZyvgDbjmjJnW4SLq8CdCPSWU5nR0
# W2rRnj7tfqAxM328y+l7vzhwRNGQ8cirOoo6CGJ/2XBjU02N7oJtpQUQwXEGahC0
# HVUzWLOhcGbyoYIDVjCCAj4CAQEwggEBoYHZpIHWMIHTMQswCQYDVQQGEwJVUzET
# MBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMV
# TWljcm9zb2Z0IENvcnBvcmF0aW9uMS0wKwYDVQQLEyRNaWNyb3NvZnQgSXJlbGFu
# ZCBPcGVyYXRpb25zIExpbWl0ZWQxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo0
# MzFBLTA1RTAtRDk0NzElMCMGA1UEAxMcTWljcm9zb2Z0IFRpbWUtU3RhbXAgU2Vy
# dmljZaIjCgEBMAcGBSsOAwIaAxUAWss3eoS1rlla0gVyedUYK2xMzzCggYMwgYCk
# fjB8MQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMH
# UmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSYwJAYDVQQD
# Ex1NaWNyb3NvZnQgVGltZS1TdGFtcCBQQ0EgMjAxMDANBgkqhkiG9w0BAQsFAAIF
# AO7CfkcwIhgPMjAyNjEyMDgxMzAxNTlaGA8yMDI2MTIwOTEzMDE1OVowdDA6Bgor
# BgEEAYRZCgQBMSwwKjAKAgUA7sJ+RwIBADAHAgEAAgISCzAHAgEAAgISsTAKAgUA
# 7sPPxwIBADA2BgorBgEEAYRZCgQCMSgwJjAMBgorBgEEAYRZCgMCoAowCAIBAAID
# B6EgoQowCAIBAAIDAYagMA0GCSqGSIb3DQEBCwUAA4IBAQAgfDK9pCTkJrTphyui
# Ch2GjuLoXXGqFKM7NKtUcEV07uS0a2VwzUYzm858kszuKhY3LtaRC6Ajq27kJRwo
# yWYx15g3Us2pj7fLJpgimVFwQGIDwn203oZkZu1/Mth29PCkq6Q7o9+vdxB6Ujjb
# 7gSzMMEFZoO/Cn2YbkB9nTI2pnmRAaJO0PYcb9IzZDVcDYqGapv/+7Ar5l3lp51W
# YOXu2zw1Nj1u7ZyFjTOUz2whT/Ii02COKkokKJeeCM2hYnbR/5dQD0/rZsZppr1M
# ZFM8q/+9jbznmCIBWelw5yvUlls6+vt51wyG3EDdLNwLt8jDicQIDzU+4x6rghWS
# xqCNMYIEDTCCBAkCAQEwgZMwfDELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hp
# bmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jw
# b3JhdGlvbjEmMCQGA1UEAxMdTWljcm9zb2Z0IFRpbWUtU3RhbXAgUENBIDIwMTAC
# EzMAAAI1mxZ53kZh1CsAAQAAAjUwDQYJYIZIAWUDBAIBBQCgggFKMBoGCSqGSIb3
# DQEJAzENBgsqhkiG9w0BCRABBDAvBgkqhkiG9w0BCQQxIgQg1BofS1d7vCW2vRMd
# 9tsdnISmtOE2Sxvi11+JBp64+dgwgfoGCyqGSIb3DQEJEAIvMYHqMIHnMIHkMIG9
# BCC0prgqLL0fJ/QFvLoAJjPkKYKBTfY+qqYaz/ZOSnMQyjCBmDCBgKR+MHwxCzAJ
# BgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25k
# MR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJjAkBgNVBAMTHU1pY3Jv
# c29mdCBUaW1lLVN0YW1wIFBDQSAyMDEwAhMzAAACNZsWed5GYdQrAAEAAAI1MCIE
# INVjUhk1ujZytHhnx07QQcPnHEbcWjRbkKaWwyLQwEA0MA0GCSqGSIb3DQEBCwUA
# BIICAFHk3FyyXPUcQWLewzAWCtfqZ59pntSkJWhTDg6fDnocN3CTbCL0y6QJsIJU
# QbbOP2YRoVtmy/LCWwNtjFcZr7esAa77JbZrToKDfJ6daxQDLnOmDmWfvA70R9tV
# ajI6FgrAXKC3fg4fGBacJ3CWrjDzfV00uzC98hReDXQol85g0mn+gf4oIwJnbR42
# F17bYbt86lzY3NKqPcZL2azzN9RwN/SN3KwYcb6m+LX/nz+XX9ZCrWfeO8LMH2s2
# eSdjMB09lupthchPbfMiGDc9D2V4stfJ6bOFnd9VQ1KztwXHU1WN6AwDnUBPUKgB
# 8Fewg5AEGXi3lYO5Jz3Jhj8ku7Yblx6p0AAhZCxFVMx581+ulK+wKIKmCjlOvBkq
# CM5CQN9GA7s9BQiPCJ2lNWXXp2WmURA79K5NgYBFfx7HorVd9ZwhBrtrE4R76TLG
# jgxeHNuyu3d8OanVHK/4iDMcTfGRxmmBjqUIN6Z+dbArHJpYo4I9J5UvM60lQVm3
# FAJzV/4s3YiDQhg0a/VbarfDYQLmiIV9APUUPUPebbnaLtNmhcT/rZG2btMDkskd
# 8ypCNEJNhsbNjRO/FNsNzjd9od2LFUBAN18CMDMPyGngn9RTB7HZ3HzOKZKrqmxA
# BG12fzr56zSRwPLQHiqJfyD0PhTD53nJq6AwgniQifYRuchb
# SIG # End signature block
