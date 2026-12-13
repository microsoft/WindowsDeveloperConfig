<#
.SYNOPSIS
  Configures the OpenCode CLI's global MCP servers.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-DevConfigOpencodeConfigPath {
    param([string] $UserProfile = $env:USERPROFILE)
    if ([string]::IsNullOrWhiteSpace($UserProfile)) {
        throw 'USERPROFILE is not set; the OpenCode configuration cannot be located.'
    }
    return (Join-Path $UserProfile '.config\opencode\opencode.json')
}

# The MCP servers the developer environment expects, rooted at the current user profile.
function Get-DevConfigOpencodeMcpServers {
    param([string] $UserProfile = $env:USERPROFILE)
    return [ordered]@{
        'context7'            = [ordered]@{ type = 'local'; command = @('npx', '-y', '@upstash/context7-mcp@latest') }
        'memory'              = [ordered]@{ type = 'local'; command = @('npx', '-y', '@modelcontextprotocol/server-memory@latest') }
        'sequential-thinking' = [ordered]@{ type = 'local'; command = @('npx', '-y', '@modelcontextprotocol/server-sequential-thinking@latest') }
        'git'                 = [ordered]@{ type = 'local'; command = @('uvx', 'mcp-server-git'); protocol = '2026-07-28' }
        'github'              = [ordered]@{ type = 'local'; command = @('npx', '-y', '@modelcontextprotocol/server-github@latest') }
        'vercel'              = [ordered]@{ type = 'remote'; url = 'https://mcp.vercel.com' }
        'opencode'            = [ordered]@{ type = 'local'; command = @('npx', '-y', 'opencode-mcp@latest') }
        'desktop-commander'   = [ordered]@{ type = 'local'; command = @('npx', '-y', '@wonderwhy-er/desktop-commander@latest') }
        'filesystem'          = [ordered]@{ type = 'local'; command = @('npx', '-y', '@modelcontextprotocol/server-filesystem@latest', $UserProfile) }
        'fetch'               = [ordered]@{ type = 'local'; command = @('uvx', 'mcp-server-fetch'); protocol = '2026-07-28' }
        'browse'              = [ordered]@{
            type        = 'local'
            command     = @((Join-Path $UserProfile '.local\bin\browse.exe'), 'mcp')
            cwd         = $UserProfile
            pool        = $true
            environment = [ordered]@{ OPENCODE_BROWSER_RUNTIME = 'auto-update' }
        }
        'nvidia-app'          = [ordered]@{ type = 'remote'; url = 'http://127.0.0.1:13508/mcp' }
    }
}

# The model providers a terminal-first setup expects: local servers plus cloud APIs.
# Entries reference environment variables and never contain keys.
function Get-DevConfigOpencodeProviders {
    return [ordered]@{
        'llama-app'  = [ordered]@{ name = 'Llama App (local)'; env = @(); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'http://127.0.0.1:9931/v1' } }
        'local-gpu'  = [ordered]@{ name = 'Local GPU (llama.cpp)'; env = @(); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'http://127.0.0.1:9999/v1' } }
        'local-npu'  = [ordered]@{ name = 'Local NPU (OpenVINO)'; env = @(); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'http://127.0.0.1:9999/v1' } }
        'openai'     = [ordered]@{ name = 'OpenAI'; env = @('OPENAI_API_KEY'); package = '@ai-sdk/openai' }
        'anthropic'  = [ordered]@{ name = 'Anthropic'; env = @('ANTHROPIC_API_KEY'); package = '@ai-sdk/anthropic' }
        'google'     = [ordered]@{ name = 'Google'; env = @('GEMINI_API_KEY'); package = '@ai-sdk/google' }
        'deepseek'   = [ordered]@{ name = 'DeepSeek'; env = @('DEEPSEEK_API_KEY'); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'https://api.deepseek.com' } }
        'moonshotai' = [ordered]@{ name = 'Moonshot AI'; env = @('MOONSHOT_API_KEY'); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'https://api.moonshot.ai/v1' } }
        'nvidia'     = [ordered]@{ name = 'NVIDIA'; env = @('NVIDIA_API_KEY'); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'https://integrate.api.nvidia.com/v1' } }
        'openrouter' = [ordered]@{ name = 'OpenRouter'; env = @('OPENROUTER_API_KEY'); package = '@openrouter/ai-sdk-provider'; settings = [ordered]@{ baseURL = 'https://openrouter.ai/api/v1' } }
        'mistral'    = [ordered]@{ name = 'Mistral'; env = @('MISTRAL_API_KEY'); package = '@ai-sdk/mistral' }
        'zai'        = [ordered]@{ name = 'Z.AI'; env = @('ZAI_API_KEY'); package = '@ai-sdk/openai-compatible'; settings = [ordered]@{ baseURL = 'https://api.z.ai/api/paas/v4' } }
    }
}

# Recursively turns dictionaries into objects so ConvertTo-Json and property lookups agree.
function ConvertTo-DevConfigJsonObject {
    param($Value)
    if ($null -eq $Value) {
        return $null
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $object = [pscustomobject]@{}
        foreach ($key in $Value.Keys) {
            $object | Add-Member -NotePropertyName $key -NotePropertyValue (ConvertTo-DevConfigJsonObject -Value $Value[$key])
        }
        return $object
    }
    if ($Value -is [System.Collections.IList]) {
        return @($Value | ForEach-Object { ConvertTo-DevConfigJsonObject -Value $_ })
    }
    return $Value
}

# Adds only the servers that are missing so a customized entry is never replaced.
function Merge-DevConfigOpencodeMcp {
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Servers
    )
    if (-not $Config.PSObject.Properties['mcp']) {
        $Config | Add-Member -NotePropertyName mcp -NotePropertyValue ([pscustomobject]@{})
    }
    if (-not $Config.mcp.PSObject.Properties['servers']) {
        $Config.mcp | Add-Member -NotePropertyName servers -NotePropertyValue ([pscustomobject]@{})
    }
    $target = $Config.mcp.servers
    foreach ($name in $Servers.Keys) {
        # The top-level mcp entries are deprecated but still honored, so they count as configured.
        if ($Config.mcp.PSObject.Properties[$name] -or $target.PSObject.Properties[$name]) {
            continue
        }
        $target | Add-Member -NotePropertyName $name -NotePropertyValue (ConvertTo-DevConfigJsonObject -Value $Servers[$name])
    }
    return $Config
}

# Adds only the providers that are missing so a customized entry is never replaced.
function Merge-DevConfigOpencodeProviders {
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Providers
    )
    if (-not $Config.PSObject.Properties['providers']) {
        $Config | Add-Member -NotePropertyName providers -NotePropertyValue ([pscustomobject]@{})
    }
    $target = $Config.providers
    foreach ($name in $Providers.Keys) {
        if ($target.PSObject.Properties[$name]) {
            continue
        }
        $target | Add-Member -NotePropertyName $name -NotePropertyValue (ConvertTo-DevConfigJsonObject -Value $Providers[$name])
    }
    return $Config
}

function Test-DevConfigOpencodeConfig {
    param(
        [string] $Path = (Get-DevConfigOpencodeConfigPath),
        [switch] $IncludeProviders
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return $false
    }
    try {
        $config = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return $false
    }
    if (-not $config.PSObject.Properties['mcp'] -or -not $config.mcp.PSObject.Properties['servers']) {
        return $false
    }
    foreach ($name in (Get-DevConfigOpencodeMcpServers).Keys) {
        # The top-level mcp entries are deprecated but still honored, so they count as configured.
        if (-not ($config.mcp.PSObject.Properties[$name] -or $config.mcp.servers.PSObject.Properties[$name])) {
            return $false
        }
    }
    if ($IncludeProviders) {
        if (-not $config.PSObject.Properties['providers']) {
            return $false
        }
        foreach ($name in (Get-DevConfigOpencodeProviders).Keys) {
            if (-not $config.providers.PSObject.Properties[$name]) {
                return $false
            }
        }
    }
    return $true
}

function Set-DevConfigOpencodeConfig {
    param(
        [string] $Path = (Get-DevConfigOpencodeConfigPath),
        [switch] $IncludeProviders
    )
    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null

    $config = $null
    if (Test-Path -LiteralPath $Path) {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ($raw.Trim()) {
            # Keep a backup before rewriting a user's configuration.
            Copy-Item -LiteralPath $Path -Destination "$Path.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')" -Force
            $config = $raw | ConvertFrom-Json -ErrorAction Stop
        }
    }
    if ($null -eq $config) {
        $config = [pscustomobject]@{ '$schema' = 'https://opencode.ai/config.json' }
    } elseif (-not $config.PSObject.Properties['$schema']) {
        $config | Add-Member -NotePropertyName '$schema' -NotePropertyValue 'https://opencode.ai/config.json'
    }

    $merged = Merge-DevConfigOpencodeMcp -Config $config -Servers (Get-DevConfigOpencodeMcpServers)
    if ($IncludeProviders) {
        $merged = Merge-DevConfigOpencodeProviders -Config $merged -Providers (Get-DevConfigOpencodeProviders)
    }
    $json = $merged | ConvertTo-Json -Depth 20
    [IO.File]::WriteAllText($Path, $json, [Text.UTF8Encoding]::new($false))
}

function Invoke-OpencodePhase {
    param([switch] $IncludeProviders)
    Show-DevConfigPhaseHeader
    $steps = @(
        New-DevConfigStep -Name 'OpencodeConfig' -Description 'Configure OpenCode MCP servers and model providers.' `
            -Check { param($WithProviders) Test-DevConfigOpencodeConfig -IncludeProviders:$WithProviders } `
            -Apply { param($WithProviders) Set-DevConfigOpencodeConfig -IncludeProviders:$WithProviders } `
            -ArgumentList @([bool]$IncludeProviders)
    )
    Invoke-DevConfigSteps -Steps $steps
}
