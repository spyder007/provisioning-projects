<#
        .SYNOPSIS
        Create a New Azure DevOps Build Agent (Ubuntu 26.04)

        .DESCRIPTION
        Create an Ubuntu 26.04 Azure DevOps build agent. This script utilizes provisioning from the
        GitHub Actions Runner Images repository (https://github.com/actions/runner-images). Make sure
        you initialize the submodules in this repository before running this script.

        The agent VM is built directly from ISO in a single Packer run (no template clone) via
        New-PXBuildAgentFromIso.

        .PARAMETER settingsFile
        The VM settings file to use. Defaults to msBuildAgentVmSettings-2604.json.

        .PARAMETER packerErrorAction
        The ErrorAction to use for the Packer Command.  Valid values are "cleanup", "abort", "ask", and "run-cleanup-provisioner".
        See https://developer.hashicorp.com/packer/docs/commands/build for information on the -on-error option details.

        .PARAMETER useUnifi
        If true, the machine will be provisioned using the Unifi module to request VM Network information.

        .EXAMPLE
        PS> .\Create-NewPxBuildAgent.ps1
    #>

param (
    [string] $settingsFile = "msBuildAgentVmSettings-2604.json",
    [ValidateSet("cleanup", "abort", "ask", "run-cleanup-provisioner")]
    $packerErrorAction = "cleanup",
    [bool] $useUnifi = $true,
    [string] $secretVariableFile = ".\templates\buildagents\secrets-2604.pkrvars.hcl",
    [string] $extraVariableFile = ".\templates\buildagents\buildagent.pkrvars.hcl"
)

$templateFile = Join-Path -Path $PSScriptRoot -ChildPath ".\templates\buildagents\buildagent-2604.pkr.hcl"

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
New-PXBuildAgentFromIso $vmSettings $templateFile "$secretVariableFile" -ExtraVariableFile "$extraVariableFile" -packerErrorAction "$packerErrorAction" -useUnifi $useUnifi -unifiNetwork "Lab"
