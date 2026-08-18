<#
        .SYNOPSIS
        Create a New Azure DevOps Build Agent (Ubuntu)

        .DESCRIPTION
        Create an Ubuntu Azure DevOps build agent.  This script utilizes provisioning from the GitHub Actions
        Runner Images repository (https://github.com/actions/runner-images).  Make sure you initialize the submodules
        in this repository before running this script.

        .PARAMETER type
        The type of Agent.  Current supported types are ubuntu-2404 and ubuntu-2604

        .PARAMETER settingsFile
        The VM settings file to use.  Defaults to the settings file associated with -type.

        .PARAMETER packerErrorAction
        The ErrorAction to use for the Packer Command.  Valid values are "cleanup", "abort", "ask", and "run-cleanup-provisioner".
        See https://developer.hashicorp.com/packer/docs/commands/build for information on the -on-error option details.

        .PARAMETER useUnifi
        If true, the machine will be provisioned using the Unifi module to request VM Network information.

        .EXAMPLE
        PS> .\Create-NewPxBuildAgent.ps1 -type ubuntu-2604
    #>

param (
    [ValidateSet("ubuntu-2404", "ubuntu-2604")]
    [string] $type = "ubuntu-2404",
    [string] $settingsFile,
    [ValidateSet("cleanup", "abort", "ask", "run-cleanup-provisioner")]
    $packerErrorAction = "cleanup",
    [bool] $useUnifi = $true,
    [string] $secretVariableFile = ".\templates\buildagents\secrets.pkrvars.hcl",
    [string] $extraVariableFile = ".\templates\buildagents\buildagent.pkrvars.hcl"
)

$agentTypes = @{
    "ubuntu-2404" = @{ Template = "null.pkr.hcl"; Settings = "msBuildAgentVmSettings.json" }
    "ubuntu-2604" = @{ Template = "null-2604.pkr.hcl"; Settings = "msBuildAgentVmSettings-2604.json" }
}

if (-not $settingsFile) {
    $settingsFile = $agentTypes[$type].Settings
}

$templateFile = Join-Path -Path $PSScriptRoot -ChildPath ".\templates\buildagents\$($agentTypes[$type].Template)"
if (-not (Test-Path $settingsFile)) {
    Write-Error "Settings file not found: $settingsFile"
    return
}

if (-not (Test-Path $secretVariableFile)) {
    Write-Error "Secret variable file not found: $secretVariableFile"
    return
}

if (-not (Test-Path $extraVariableFile)) {
    Write-Error "Extra variable file not found: $extraVariableFile"
    return
}

Import-Module ./Proxmox-Provisioning.psm1 -Force

## Generate agent name
$agentDate = (Get-Date).ToString("yyMMdd")
$machineName = "agt-ubt-$agentDate"

$vmSettings = (Get-Content $settingsFile -Raw | ConvertFrom-Json -Depth 10)
if ($null -eq $vmSettings) {
    Write-Error "Failed to load VM settings from $settingsFile"
    return
}

$vmSettings.Name = $machineName
$vmSettings.Description = "$($vmSettings.Description) $agentDate"

Write-Host "Creating new agent: $($vmSettings.Name)"

## Create and Provision agent
Copy-PXUbuntuTemplateAndProvision $vmSettings $templateFile "$secretVariableFile" -ExtraVariableFile "$extraVariableFile" -packerErrorAction "$packerErrorAction" -unifiNetwork "Lab"

