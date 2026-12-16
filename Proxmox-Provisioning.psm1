function Test-Imports {
    param (
        [bool] $useUnifi = $true
    )
    Import-Module ./Proxmox-Wrapper.psm1 -Force
    if ($useUnifi) {
        Import-Module ./Unifi.psm1 -Force
    }
}

function Build-PXUbuntuTemplate {
    <#
    .SYNOPSIS
        Copies a Proxmox Ubuntu template and provisions it with custom configuration.

    .DESCRIPTION
        This function creates a copy of an existing Ubuntu template in Proxmox VE and provisions it with specified settings such as network configuration, user accounts, and other customizations required for deployment.

    .PARAMETER TemplateName
        The name of the source Ubuntu template to copy from.

    .PARAMETER NewVMName
        The name for the new virtual machine that will be created from the template.

    .PARAMETER VMID
        The unique identifier for the new virtual machine in Proxmox.

    .PARAMETER TargetNode
        The Proxmox node where the new VM will be created.

    .PARAMETER Storage
        The storage location where the VM disk will be stored.

    .PARAMETER NetworkConfig
        Network configuration settings for the provisioned VM.

    .PARAMETER UserConfig
        User account configuration including username, password, and SSH keys.

    .EXAMPLE
        Build-PXUbuntuTemplate -TemplateFile ".\templates\proxmox\ubuntu-base\ubuntu-2604-base.pkr.hcl" -HostHttpFolder ".\templates\proxmox\ubuntu-base\http" -SecretVariableFile ".\templates\proxmox\ubuntu-base\secrets.pkrvars.hcl"

        Builds a new Ubuntu Proxmox template from ISO.

    .NOTES
        Requires Proxmox VE API access and appropriate permissions to create and modify virtual machines.
    #>
    param (
        [Parameter(Mandatory = $true, Position = 1)]
        $TemplateFile,
        [Parameter(Mandatory = $true, Position = 2)]
        $HostHttpFolder,
        [Parameter(Mandatory = $true, Position = 3)]
        $SecretVariableFile,
        [Parameter(Position = 4)]
        [ValidateSet("cleanup", "abort", "ask", "run-cleanup-provisioner")]
        $packerErrorAction = "cleanup",
        [Parameter(Position = 6)]
        [string]
        $ExtraVariableFile = ""
    )

    $vars = @{}
    ## Grab the variables file
    if (($null -ne $SecretVariableFile) -and (Test-Path $SecretVariableFile)) {
        $variableLines = Get-Content $SecretVariableFile
    
        foreach ($varLine in $variableLines) {
            if ($varLine -match "(?<var>[^=]*)=(?<value>.*)") {
                $vars[$matches.var.Trim().ToLower()] = $matches.value.Trim().Trim("`"")
            }
        }
    }
    else {
        Write-Error "Variable file is required";
        return -1;
    }

    ## crypt the password (unix style) so that it can go into the autoinstall folder
    $cryptedPass = (Write-Output "$($vars["password"])" | openssl passwd -6 -salt "FFFDFSDFSDF" -stdin)

    if (Test-Path $HostHttpFolder) {
        if (Test-Path "packerhttp") {
            Remove-Item -Force -Recurse "packerhttp"
        }

        # Copy the contents
        mkdir "packerhttp" | Out-Null
        Copy-Item -Recurse "$HostHttpFolder\*" "packerhttp"

        $user_data_content = Get-Content "packerhttp\user-data"
        $user_data_content = $user_data_content -replace "{{username}}", "$($vars["username"])"
        $user_data_content = $user_data_content -replace "{{crypted_password}}", "$cryptedPass"
        $user_data_content = $user_data_content -replace "{{hostname}}", "$($machineName)"
        $user_data_content | Set-Content "packerhttp\user-data"

        $httpArgument = "-var `"http=packerhttp`""
    }
    else {
        Write-Warning "Host HTTP Folder not found";
        $httpArgument = ""
    }

    $onError = "-on-error=$packerErrorAction"

    if ([string]::IsNullOrWhiteSpace($ExtraVariableFile)) {
        $extraVarFileArgument = ""
    }
    else {
        $extraVarFileArgument = "-var-file `"$ExtraVariableFile`""
    }

    #Invoke-Expression "packer build -var-file .\templates\proxmox\ubuntu-base\secrets.pkrvars.hcl $httpArgument .\templates\proxmox\ubuntu-base\ubuntu-2404-base.pkr.hcl"
    Invoke-Expression "packer init $TemplateFile"
    Invoke-Expression "packer build $onError -var-file $SecretVariableFile $extraVarFileArgument $httpArgument $TemplateFile"


    return @{
        success     = $success
    }  
}

function New-PXBuildAgentFromIso {

    <#
        .SYNOPSIS
        Create an Ubuntu Proxmox build agent VM directly from ISO, no template clone

        .DESCRIPTION
        Builds a new Ubuntu VM from ISO using Packer's proxmox-iso builder (which creates
        the VM itself) and runs the full build-agent provisioning against it in the same
        Packer run — no template clone or separate "provision over SSH" step.

        .PARAMETER vmSettings
        Settings for the VM to create.  This should be a hashtable/PSObject with the following keys:
            - Name: The name of the VM
            - Description: A description of the VM
            - Cores: The number of CPU cores to allocate
            - Memory: The amount of memory in MB to allocate
            - DiskSizeGb: The size of the disk in GB
            - ClusterNodeStorage: The default storage location for the VM
            - ClusterNode: The Proxmox node where the VM will be created
            - MinVmId: The minimum VM ID to use for this VM
            - MaxVmId: The maximum VM ID to use for this VM
            - HostStoragePools: Optional map of node name -> explicit storage pool list

        .PARAMETER TemplateFile
        The location of the Packer template file (*.pkr.hcl) with a proxmox-iso source

        .PARAMETER SecretVariableFile
        The location of the .pkrvars file for this run. Must define "username" and "password"
        for the account autoinstall will create and Packer will SSH in as.

        .PARAMETER ExtraVariableFile
        An optional file with extra variables to pass to Packer.  This should be a .pkvars file.

        .PARAMETER useUnifi
        If true, the machine will be provisioned using the Unifi module to request VM Network information.

        .PARAMETER packerErrorAction
        The ErrorAction to use for the Packer Command.  Valid values are "cleanup", "abort", "ask", and "run-cleanup-provisioner".
        See https://developer.hashicorp.com/packer/docs/commands/build for information on the -on-error option details.

    #>

    param (
        [Parameter(Mandatory = $true, Position = 1)]
        $vmSettings,
        [Parameter(Mandatory = $true, Position = 2)]
        $TemplateFile,
        [Parameter(Mandatory = $true, Position = 3)]
        $SecretVariableFile,
        [string]
        $ExtraVariableFile = "",
        [bool]
        $useUnifi = $true,
        [ValidateSet("cleanup", "abort", "ask", "run-cleanup-provisioner")]
        $packerErrorAction = "cleanup",
        [string]
        $unifiNetwork = "Lab"
    )

    Test-Imports $useUnifi

    $existingVm = Get-PxVmByName $vmSettings.Name
    if ($null -ne $existingVm) {
        Write-Error "A VM with the name $($vmSettings.Name) already exists.  Please choose a different name.";
        return @{
            success = $false
        }
    }

    ## Grab the ssh username/password Packer will autoinstall and connect with
    $vars = @{}
    if (($null -ne $SecretVariableFile) -and (Test-Path $SecretVariableFile)) {
        $variableLines = Get-Content $SecretVariableFile

        foreach ($varLine in $variableLines) {
            if ($varLine -match "(?<var>[^=]*)=(?<value>.*)") {
                $vars[$matches.var.Trim().ToLower()] = $matches.value.Trim().Trim("`"")
            }
        }
    }
    else {
        Write-Error "Variable file is required";
        return @{
            success = $false
        }
    }

    if ([string]::IsNullOrWhiteSpace($vars["username"]) -or [string]::IsNullOrWhiteSpace($vars["password"])) {
        Write-Error "SecretVariableFile must define both 'username' and 'password'";
        return @{
            success = $false
        }
    }

    if ($useUnifi) {
        $macAddress = Invoke-ProvisionUnifiClient -name "$($vmSettings.Name)" -hostname "$($vmSettings.Name)" -network $unifiNetwork
        if ($null -eq $macAddress) {
            Write-Host "Using random mac address"
        }
        else {
            $macAddress | Format-Table | Out-Host
            Write-Host "Mac Address = $($macAddress.RawMacAddress)"
        }
    }
    else {
        $macAddress = $null
    }

    if ($null -eq $macAddress -or [string]::IsNullOrWhiteSpace($macAddress.MacAddress)) {
        Write-Host "No Mac Address provided";
        return @{
            success = $false
        }
    }

    $vlan = 0

    if ($useUnifi) {
        $networkInfo = Get-UnifiNetworkInfo -networkName $unifiNetwork
        if ($null -eq $networkInfo) {
            Write-Error "Could not get Unifi Network Info for network $unifiNetwork.  Stopping";
            Remove-UnifiClient -macAddress $macAddress.MacAddress
            return @{
                success = $false
            }
        }

        if ($networkInfo.vlan -gt 0) {
            $vlan = $networkInfo.vlan
            Write-Host "Using VLAN $vlan"
        }
        else {
            Write-Host "Using default VLAN 0"
        }
    }
    else {
        Write-Host "Using default VLAN 0"
    }

    # Select the best storage pool on the selected node.
    # If this node has an explicit pool list configured (HostStoragePools), use it as-is
    # instead of auto-discovering — some nodes only have "local-lvm" as real VM storage,
    # which auto-discovery always excludes as reserved system storage.
    Write-Host "Selecting balanced storage pool on $($vmSettings.ClusterNode) for $($vmSettings.Name)..."
    $nodeStoragePools = $null
    if ($vmSettings.HostStoragePools) {
        $nodeProperty = $vmSettings.HostStoragePools.PSObject.Properties[$vmSettings.ClusterNode]
        if ($nodeProperty) {
            $nodeStoragePools = @($nodeProperty.Value)
        }
    }

    if ($nodeStoragePools -and $nodeStoragePools.Count -gt 0) {
        $selectedStorage = Get-BalancedStoragePool -ProxmoxNode $vmSettings.ClusterNode -StoragePools $nodeStoragePools
    }
    else {
        $selectedStorage = Get-BalancedStoragePool -ProxmoxNode $vmSettings.ClusterNode -ExcludeStoragePools @("local-lvm", "local")
    }
    if ($null -ne $selectedStorage) {
        Write-Host "Selected storage pool: $selectedStorage"
    }
    else {
        Write-Warning "Storage balancing failed, using default: $($vmSettings.ClusterNodeStorage)"
        $selectedStorage = $vmSettings.ClusterNodeStorage
    }

    # Reserve a VM ID in the configured range (Packer's proxmox-iso builder creates the VM
    # itself, so there is no template to clone and no id to inherit).
    $ticket = Invoke-ProxmoxLogin
    $newVmId = [int]$vmSettings.MinVmId
    $idCheck = Get-PveClusterNextid -PveTicket $ticket -VmId $newVmId
    while (-not $idCheck.IsSuccessStatusCode) {
        $newVmId++
        if ($newVmId -gt [int]$vmSettings.MaxVmId) {
            Write-Error "No available VM IDs in the range $($vmSettings.MinVmId) to $($vmSettings.MaxVmId).";
            if ($useUnifi) {
                Remove-UnifiClient -macAddress $macAddress.MacAddress
            }
            return @{
                success = $false
            }
        }
        $idCheck = Get-PveClusterNextid -PveTicket $ticket -VmId $newVmId
    }

    $proxmoxSettings = Get-ProxmoxSettings
    $pxCredParts = $proxmoxSettings.apiToken -split "=", 2
    $pxUser = $pxCredParts[0]
    $pxToken = if ($pxCredParts.Count -gt 1) { $pxCredParts[1] } else { "" }
    $pxClusterAddress = ($proxmoxSettings.hostsAndPorts -split ",")[0] -replace ":\d+$", ""

    # Build the per-VM autoinstall http folder. There's no later clone-time cloud-init pass
    # to set hostname/credentials, so bake them into user-data for this build.
    $cryptedPass = (Write-Output "$($vars["password"])" | openssl passwd -6 -salt "FFFDFSDFSDF" -stdin)
    $httpBuildFolder = "packerhttp"
    if (Test-Path $httpBuildFolder) {
        Remove-Item -Force -Recurse $httpBuildFolder
    }
    New-Item -ItemType Directory -Path $httpBuildFolder | Out-Null
    Copy-Item -Recurse "$(Split-Path $TemplateFile)\http\*" $httpBuildFolder

    $userDataContent = Get-Content "$httpBuildFolder\user-data"
    $userDataContent = $userDataContent -replace "{{username}}", "$($vars["username"])"
    $userDataContent = $userDataContent -replace "{{crypted_password}}", "$cryptedPass"
    $userDataContent = $userDataContent -replace "{{hostname}}", "$($vmSettings.Name)"
    $userDataContent | Set-Content "$httpBuildFolder\user-data"

    $diskSizeArg = "$($vmSettings.DiskSizeGb)G"

    $nodeArgs = "-var `"vm_id=$newVmId`" -var `"vm_name=$($vmSettings.Name)`" -var `"mac_address=$($macAddress.MacAddress)`" " +
                "-var `"px_node=$($vmSettings.ClusterNode)`" -var `"storage_pool=$selectedStorage`" -var `"cpus=$($vmSettings.Cores)`" " +
                "-var `"memory=$($vmSettings.Memory)`" -var `"disk_size=$diskSizeArg`" -var `"vlan_tag=$vlan`" " +
                "-var `"px_user=$pxUser`" -var `"px_token=$pxToken`" -var `"px_cluster_address=$pxClusterAddress`" " +
                "-var `"http=$httpBuildFolder`""

    if ([string]::IsNullOrWhiteSpace($ExtraVariableFile)) {
        $extraVarFileArgument = ""
    }
    else {
        $extraVarFileArgument = "-var-file `"$ExtraVariableFile`""
    }

    Write-Host "Building $($vmSettings.Name)"
    $onError = "-on-error=$packerErrorAction"

    $global:LASTEXITCODE = 0
    Invoke-Expression "packer init `"$TemplateFile`"" | Out-Host
    Invoke-Expression "packer build $onError -var-file `"$SecretVariableFile`" $extraVarFileArgument $nodeArgs `"$TemplateFile`"" | Out-Host

    $success = ($global:LASTEXITCODE -eq 0);

    $newVm = Get-PxVmByName $vmSettings.Name

    if (-not $success) {
        Write-Error "Packer build failed with exit code $($global:LASTEXITCODE).";
        if ($null -ne $newVm) {
            Remove-PxVmById -vmId $newVm.vmid -pxNode $newVm.node
        }
        if ($useUnifi) {
            Remove-UnifiClient -macAddress $macAddress.MacAddress
        }
        return @{
            success = $false
        }
    }

    if ($null -eq $newVm) {
        Write-Error "Packer reported success but the VM $($vmSettings.Name) could not be found.";
        return @{
            success = $false
        }
    }

    Invoke-PxVmHardwareCleanup -vmId $newVm.vmid -pxNode $newVm.node -vmName $newVm.name

    return @{
        success     = $success
        machineName = "$($vmSettings.Name)"
        macAddress  = "$($macAddress.MacAddress)"
    }
}

Function Set-PxVmTags {
    param (
        [Parameter(Mandatory = $true)]
        $machineName,
        [Parameter(Mandatory = $true)]
        [string[]] $tags
    )
    Test-Imports $false
    
    $vm = Get-PxVmByName $machineName

    if ($null -eq $vm -or $vm.name -ne $machineName) {
        Write-Error "$machineName not found"
        return -1
    }

    Set-PxVmTagsById -vmId $vm.vmid -pxNode $vm.node -tags $tags
}

function Remove-PxVm {
    param (
        [Parameter(Mandatory = $true)]
        $machineName,
        [bool] $useUnifi = $true
    )
    Test-Imports $useUnifi
    
    $vm = Get-PxVmByName $machineName

    if ($null -eq $vm -or $vm.name -ne $machineName) {
        Write-Error "$machineName not found"
        return -1
    }
    
    if ($useUnifi) {

        $macAddress = Get-PxVmMacAddress -vmId $vm.vmid -pxNode $vm.node
        if ($null -ne $macAddress) {           
            Write-Host "Deleting Mac Address $macAddress from Unifi Controller"
        
            $deleteResult = Remove-UnifiClient $macAddress
                
            if ($deleteResult -eq $false) {
                Write-Error "Could not delete IP.  Stopping";
                return -1
            }
        }
        else {
            Write-Error "Could not find VM Mac Address.  Stopping";
            return -1
        }
    }
    
    Remove-PxVmById -vmId $vm.vmid -pxNode $vm.node
}