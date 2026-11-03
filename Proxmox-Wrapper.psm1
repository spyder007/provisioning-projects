Function Invoke-ProxmoxLogin {
    <#
    .SYNOPSIS
    Login to Proxmox

    .DESCRIPTION
    Login to Proxmox and set the environment variables for the API token and host.

    .EXAMPLE
    PS> Login  
    #>

    $settings = Get-ProxmoxSettings

    return Connect-PveCluster -HostsAndPorts $settings.hostsAndPorts -SkipCertificateCheck -ApiToken $settings.apiToken

}


function Copy-PxVmTemplate {
    param (
        [Parameter(Mandatory = $true, Position = 1)]
        [string]
        $pxNode,
        [Parameter(Mandatory = $true, Position = 2)]
        [int]
        $vmId,
        [Parameter(Mandatory = $true, Position = 3)]
        [string]
        $name,
        [Parameter(Position = 4)]
        [string]
        $vmDescription = "",
        [Parameter(Position = 5)]
        [int]
        $newIdMin = 200,
        [int]
        $newIdMax = 299,
        [Parameter(Position = 6)]
        [string]
        $macAddress = $null,
        [Parameter(Position = 7)]
        [int]
        $cpuCores = 2,
        [Parameter(Position = 8)]
        [int]
        $memory = 2048,
        [int]
        $order = 999,
        [int]
        $upDelay = 0,
        [bool]
        $fullClone = $true,
        [string]
        $vmStorage = "vmthin",
        [bool]
        $startVm = $true,
        [int]
        $vlanId = 50,
        [int]
        $bwlimit = 20480
    )
    
    $ticket = Invoke-ProxmoxLogin

    $newId = $newIdMin

    $idCheck = Get-PveClusterNextid -PveTicket $ticket -VmId $newId
    while (-not $idCheck.IsSuccessStatusCode) {
        Write-Host "VM ID $newId is already in use, trying next ID..."
        $newId++
        if ($newId -gt $newIdMax) {
            Write-Host "No available VM IDs in the range $newIdMin to $newIdMax."
            return
        }
        $idCheck = Get-PveClusterNextid -PveTicket $ticket -VmId $newId
    }
    
    Write-Host "Copying Proxmox VM Template: $name"
    if ($bwlimit -gt 0) {
        Write-Host "  Applying bandwidth throttling: $bwlimit KiB/s"
        $createAction = New-PveNodesQemuClone -PveTicket $ticket -Description $vmDescription -Name $name -newid $newId -node $pxNode -VmId $vmId -Full $fullClone -Storage $vmStorage -Bwlimit $bwlimit
    }
    else {
        $createAction = New-PveNodesQemuClone -PveTicket $ticket -Description $vmDescription -Name $name -newid $newId -node $pxNode -VmId $vmId -Full $fullClone -Storage $vmStorage
    }

    $upId = $createAction.Response.data;

    if (-not $upId) {
        Write-Host "Failed to initiate VM creation. Please check the parameters and try again."
        Write-Host ($createAction | ConvertTo-Json -Depth 10)
        return $false
    }

    $sleepResult = Start-SleepOnPveTask -upid $upId -pxNode $pxNode -message "Waiting for VM creation..."

    if (-not $sleepResult) {
        Write-Host "Failed to wait for VM creation task to complete."
        return $false
    }

    if ($null -eq $macAddress) {
        Write-Host "No MAC address provided, generating a new one for VM ID: $newId"
        $macAddress = "02:00:" + (Get-Random -Minimum 0 -Maximum 255).ToString("X2") + ":" + (Get-Random -Minimum 0 -Maximum 255).ToString("X2") + ":" + (Get-Random -Minimum 0 -Maximum 255).ToString("X2")
    }

    $netConfigString = "virtio=$macAddress,bridge=vmbr0"
    if ($vlanId -gt 0) {
        $netConfigString += ",tag=$vlanId"
    }       

    $netConfig = @{ 0 = $netConfigString }
    $ipconfig = @{ 0 = "ip=dhcp,ip6=dhcp" }

    Write-Host "Setting Proxmox VM Config: $name"
    $startupString = "order=$order"
    if ($upDelay -gt 0) {
        $startupString += ",up=$upDelay"
    }
    $config = Set-PveNodesQemuConfig -PveTicket $ticket -Cores $cpuCores -Memory "$memory" -Node $pxNode -VmId $newId -IpconfigN $ipconfig -netn $netConfig -Onboot $true -Startup "$startupString"

    if (-not $config.IsSuccessStatusCode) {
        Write-Host "Failed to set VM configuration. Please check the parameters and try again."
        Write-Host ($config | ConvertTo-Json -Depth 10)
        return $false
    }

    if ($startVm) {
        Start-PxVm -name $name
    }
    return $true
}

Function Get-PxVmTagsById {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Retrieving tags for VM ID: $vmId on node: $pxNode"

    $response = Get-PveNodesQemuConfig -PveTicket $ticket -Node $pxNode -VmId $vmId

    if ($response.IsSuccessStatusCode) {
        $data = $response.Response.data
        if ($data -and $data.tags) {
            return $data.tags -split ","
        }
        else {
            Write-Host "No tags found for VM ID: $vmId on node: $pxNode"
            return @()
        }
    }
    else {
        Write-Host "Failed to retrieve VM configuration for VM ID: $vmId on node: $pxNode"
        return @()
    }
}

Function Set-PxVmTagsById {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [Parameter(Mandatory = $true)]
        [string[]]$tags
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Setting tags for VM ID: $vmId on node: $pxNode"

    $response = Set-PveNodesQemuConfig -PveTicket $ticket -Node $pxNode -VmId $vmId -Tags ($tags -join ",")

    if ($response.IsSuccessStatusCode) {
        Write-Host "Tags set successfully for VM ID: $vmId"
        return $true
    }
    else {
        Write-Host "Failed to set tags for VM ID: $vmId. Error: $($response | ConvertTo-Json -Depth 10)"
        return $false
    }
}

Function Start-PxVm {
    param(
        [Parameter(Mandatory = $true)]
        [string]$name
    )

    $ticket = Invoke-ProxmoxLogin

    $vm = Get-PxVmByName -vmName $name
    if (-not $vm) {
        Write-Host "VM with name $name not found."
        return $false
    }

    Write-Host "Starting Proxmox VM: $($vm.name)"
    $start = New-PveNodesQemuStatusStart -PveTicket $ticket -Node $vm.node -VmId $vm.vmid
    if (-not $start.IsSuccessStatusCode) {
        Write-Host "Failed to start VM. Please check the parameters and try again."
        Write-Host ($start | ConvertTo-Json -Depth 10)
        return $false
    }
}

Function Get-PxVms {
    <#
    .SYNOPSIS
    Get Proxmox VMs

    .DESCRIPTION
    Retrieve a list of Proxmox VMs.

    .EXAMPLE
    PS> Get-PxVms
    #>

    $ticket = Invoke-ProxmoxLogin

    $vms = @()

    foreach ($node in (Get-PveNodes -PveTicket $ticket).Response.data) {

        foreach ($vm in (Get-PveNodesQemu -PveTicket $ticket -Node $node.node).Response.data) {
            
            $vm | Add-Member -MemberType NoteProperty -Name "node" -Value $node.node -Force
            $vms += $vm
        }
    }

    return $vms 
}

Function Get-PxVmByName {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmName,
        [switch]$includeTags = $false
    )

    $ticket = Invoke-ProxmoxLogin
    $vms = Get-PxVms -PveTicket $ticket

    $vm = $vms | Where-Object { $_.name -like $vmName }

    if ($vm) {

        foreach ($v in $vm) {
            if ($includeTags) {
                $v | Add-Member -MemberType NoteProperty -Name "tags" -Value (Get-PxVmTagsById -vmId $v.vmid -pxNode $v.node) -Force
            }
        }

        return $vm
    }
    else {
        Write-Debug "No VM found with name: $vmName on node: $pxNode"
        return $null
    }
}

Function Get-PxVmMacAddress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode
    )

    $ticket = Invoke-ProxmoxLogin
    $response = Get-PveNodesQemuConfig -PveTicket $ticket -Node $pxNode -VmId $vmId

    if ($response.IsSuccessStatusCode) {
        $data = $response.Response.data
        if ($data -and $data.net0) {
            $macAddress = $data.net0 -replace 'virtio=', '' -replace ',bridge=.*', ''
            return $macAddress
        }
        else {
            Write-Host "No MAC address found for VM ID: $vmId on node: $pxNode"
            return $null
        }
    }
    else {
        Write-Host "Failed to retrieve VM configuration for VM ID: $vmId on node: $pxNode"
        return $null
    }
}

Function Get-PxVmIpAddress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        # Preferred: match the interface by MAC address, since guest interface names
        # (eth0, ens18, enp6s18, ...) vary by naming scheme and NIC driver.
        [string]$macAddress
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Debug "Retrieving IP address for VM ID $vmId on node $pxNode"

    $response = Get-PveNodesQemuAgentNetworkGetInterfaces -PveTicket $ticket -Node $pxNode -VmId $vmId

    if ($response.IsSuccessStatusCode) {
        $interfaces = $response.Response.data.result | Where-Object { $_.name -ne "lo" }
        if (-not [string]::IsNullOrWhiteSpace($macAddress)) {
            $interfaces = $interfaces | Where-Object { $_.'hardware-address' -eq $macAddress }
        }
        $ipaddress = $interfaces | ForEach-Object { $_.'ip-addresses' } | Where-Object { $_.'ip-address-type' -eq "ipv4" } | Select-Object -First 1 -ExpandProperty "ip-address"
        if ($null -eq $ipaddress) {
            Write-Host "No IPv4 address found for VM ID: $vmId on node: $pxNode"
            return $null
        }
        return $ipaddress
    }
    else {
        Write-Host "Failed to retrieve network interfaces for VM ID: $vmId on node: $pxNode"
        return $null
    }
}

Function Resize-PxVmDisk {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [Parameter(Mandatory = $true)]
        [int]$diskSizeGB,
        [string]$diskName = "scsi0" # Default disk name, can be changed if needed
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Resizing disk for VM ID $vmId on node $pxNode to $diskSizeGB GB"

    $resizeAction = Set-PveNodesQemuResize -PveTicket $ticket -Node $pxNode -VmId $vmId -Disk $diskName -Size "$($diskSizeGB)G"

    Write-Debug "Resize action response: $($resizeAction | ConvertTo-Json -Depth 10)"

    if ($resizeAction.IsSuccessStatusCode) {
        $sleepResult = Start-SleepOnPveTask -upid $resizeAction.Response.data -pxNode $pxNode -message "Waiting for resize task..."
        
        if (-not $sleepResult) {
            Write-Host "Failed to wait for disk resize task to complete."
            return $false
        }
        return $true
    }
    else {
        Write-Host "Failed to resize disk. Error: $($resizeAction | ConvertTo-Json -Depth 10)"
        return $false
    }
}

Function Wait-QemuAgent {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [int]$timeoutSeconds = (60 * 10) # Default timeout of 10 minutes
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Waiting for QEMU agent to be ready for VM ID: $vmId on node: $pxNode.." -NoNewline

    $startTime = Get-Date
    while ((Get-Date) -lt $startTime.AddSeconds($timeoutSeconds)) {
        $response = Get-PveNodesQemuAgentInfo -PveTicket $ticket -Node $pxNode -VmId $vmId

        if ($response.IsSuccessStatusCode) {
            Write-Host "ready."
            return $true
        }

        Write-Host "." -NoNewline
        Start-Sleep -Seconds 15
    }

    Write-Host "Timeout reached, QEMU agent is still not ready."
    return $false
}

Function Invoke-PxVmGuestCommand {
    <#
    .SYNOPSIS
    Run a command inside a VM through the QEMU guest agent and wait for it to finish.

    .DESCRIPTION
    The agent runs commands as root. Returns an object with ExitCode, Stdout and Stderr,
    or $null if the command could not be started or did not finish within the timeout.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [Parameter(Mandatory = $true)]
        [string[]]$command,
        [int]$timeoutSeconds = 120
    )

    $ticket = Invoke-ProxmoxLogin

    $exec = New-PveNodesQemuAgentExec -PveTicket $ticket -Node $pxNode -Vmid $vmId -Command $command
    if (-not $exec.IsSuccessStatusCode) {
        Write-Error "Failed to start guest command on VM ${vmId}: $($exec | ConvertTo-Json -Depth 5)"
        return $null
    }

    $guestPid = $exec.Response.data.pid
    $deadline = (Get-Date).AddSeconds($timeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $status = Get-PveNodesQemuAgentExecStatus -PveTicket $ticket -Node $pxNode -Vmid $vmId -Pid_ $guestPid
        if ($status.IsSuccessStatusCode -and $status.Response.data.exited -eq 1) {
            return [pscustomobject]@{
                ExitCode = [int]$status.Response.data.exitcode
                Stdout   = $status.Response.data.'out-data'
                Stderr   = $status.Response.data.'err-data'
            }
        }
    }

    Write-Error "Guest command on VM $vmId did not finish within $timeoutSeconds seconds."
    return $null
}

Function Remove-PxVmById {
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode
    )

    $ticket = Invoke-ProxmoxLogin
    $stopRequest = Stop-PveVm -PveTicket $ticket -VmIdOrName $vmId

    if (-not $stopRequest.IsSuccessStatusCode) {
        Write-Host "Failed to stop VM $($vmId). Error: $($stopRequest | ConvertTo-Json -Depth 10)"
        return $false
    }

    $taskWait = Start-SleepOnPveTask -upid $stopRequest.Response.data -pxNode $pxNode -message "Stopping VM $($vmId)..."

    if (-not $taskWait) {
        Write-Host "Failed to wait for VM stop task to complete."
        return $false
    }
    
    Write-Host "Removing Proxmox VM with ID: $vmId on node: $pxNode"
    $response = Remove-PveNodesQemu -PveTicket $ticket -Node $pxNode -VmId $vmId

    if ($response.IsSuccessStatusCode) {
        Write-Host "VM with ID: $vmId removed successfully."
        return $true
    }
    else {
        Write-Host "Failed to remove VM with ID: $vmId. Error: $($response | ConvertTo-Json -Depth 10)"
        return $false
    }
}

Function Remove-PxVmAttachedMedia {
    <#
    .SYNOPSIS
    Detach all CD-ROM-style media (cloud-init drive, install ISO, empty CDROM) from a VM.

    .DESCRIPTION
    Iterates ide0-3 / sata0-5 slots and removes every entry with `media=cdrom`.
    Proxmox queues hardware changes until the QEMU process restarts, so callers
    must stop and start the VM (not just reboot) for the detachment to take effect.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Looking for attached CD-ROM media on VM $vmId on node $pxNode..."
    $response = Get-PveNodesQemuConfig -PveTicket $ticket -Node $pxNode -VmId $vmId

    if (-not $response.IsSuccessStatusCode) {
        Write-Error "Failed to get VM config for $vmId"
        return $false
    }

    $config = $response.Response.data

    $mediaSlots = @()
    foreach ($slot in @("ide0", "ide1", "ide2", "ide3", "sata0", "sata1", "sata2", "sata3", "sata4", "sata5")) {
        if ($config.$slot -and $config.$slot -match "media=cdrom") {
            Write-Host "  Found CD-ROM media at $slot : $($config.$slot)"
            $mediaSlots += $slot
        }
    }

    if ($mediaSlots.Count -eq 0) {
        Write-Host "No CD-ROM media found on VM $vmId"
        return $true
    }

    $deleteList = $mediaSlots -join ","
    Write-Host "Detaching CD-ROM media ($deleteList) from VM $vmId..."
    $deleteResponse = Set-PveNodesQemuConfig -PveTicket $ticket -Node $pxNode -VmId $vmId -Delete $deleteList

    if ($deleteResponse.IsSuccessStatusCode) {
        Write-Host "CD-ROM media detached successfully from VM $vmId (effective after stop/start)"
        return $true
    }
    else {
        Write-Error "Failed to detach CD-ROM media from VM ${vmId}: $($deleteResponse | ConvertTo-Json -Depth 5)"
        return $false
    }
}

Set-Alias -Name Remove-PxVmCloudInitDrive -Value Remove-PxVmAttachedMedia

Function Stop-PxVmGracefully {
    <#
    .SYNOPSIS
    Issue a graceful (ACPI/guest-agent) shutdown to a VM and wait for it to stop.

    .DESCRIPTION
    Required after detaching virtual hardware: Proxmox only commits pending hardware
    changes when the QEMU process exits and is relaunched. A guest-level `reboot`
    keeps the same QEMU process running and does not commit pending changes.

    Falls back to a force stop if the graceful shutdown call fails outright. The
    Proxmox API itself will force-stop after the timeout if the guest does not
    respond, when -Forcestop is set.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [int]$timeoutSeconds = 180
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Shutting down VM $vmId on $pxNode gracefully (timeout: ${timeoutSeconds}s)..."
    $shutdownResponse = New-PveNodesQemuStatusShutdown -PveTicket $ticket -Node $pxNode -VmId $vmId -Timeout $timeoutSeconds -Forcestop $true

    if (-not $shutdownResponse.IsSuccessStatusCode) {
        Write-Warning "Graceful shutdown call failed for VM $vmId; attempting force stop..."
        $shutdownResponse = Stop-PveVm -PveTicket $ticket -VmIdOrName $vmId
        if (-not $shutdownResponse.IsSuccessStatusCode) {
            Write-Error "Failed to stop VM ${vmId}: $($shutdownResponse | ConvertTo-Json -Depth 5)"
            return $false
        }
    }

    $taskWait = Start-SleepOnPveTask -upid $shutdownResponse.Response.data -pxNode $pxNode -message "Waiting for VM $vmId to stop..." -interval 10
    if (-not $taskWait) {
        Write-Error "VM $vmId did not stop within the expected window."
        return $false
    }

    return $true
}

Function Invoke-PxVmHardwareCleanup {
    <#
    .SYNOPSIS
    Stop a VM, detach build-time media (cloud-init drive + install ISO), and start it back up.

    .DESCRIPTION
    The full post-build hardware cleanup sequence. Proxmox stages hardware removals
    as pending until the QEMU process exits, so a stop/start cycle is required for
    the changes to take effect. Returns $true on success.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [string]$vmName = $null,
        [int]$shutdownTimeoutSeconds = 180
    )

    if (-not (Stop-PxVmGracefully -vmId $vmId -pxNode $pxNode -timeoutSeconds $shutdownTimeoutSeconds)) {
        Write-Error "Skipping hardware cleanup: VM $vmId did not stop."
        return $false
    }

    $mediaRemoved = Remove-PxVmAttachedMedia -vmId $vmId -pxNode $pxNode

    Write-Host "Starting VM $vmId back up..."
    $ticket = Invoke-ProxmoxLogin
    $startResponse = New-PveNodesQemuStatusStart -PveTicket $ticket -Node $pxNode -VmId $vmId
    if (-not $startResponse.IsSuccessStatusCode) {
        Write-Error "Failed to start VM ${vmId} after hardware cleanup: $($startResponse | ConvertTo-Json -Depth 5)"
        return $false
    }

    return $mediaRemoved
}

Function Start-SleepOnPveTask {
    param (
        [Parameter(Mandatory = $true)]
        [string]$upid,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [string]$message = "Waiting for task to complete...",
        [int]$interval = 15
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Debug "Checking status of task with UPID: $upid"
    Write-Host $message -NoNewline
    while ($true) {
        Start-Sleep -Seconds $interval
        $status = Get-PveNodesTasksStatus -PveTicket $ticket -node $pxNode -upid $upid
        if ($status.Response.data.status -eq "stopped") {
            Write-Host "completed."
            return $true
        }
        elseif ($status.Response.data.status -eq "running") {
            Write-Host "." -NoNewline
        }
        else {
            Write-Host "failed."
            Write-Host "Task failed with status: $($status | ConvertTo-Json -Depth 10)"
            return $false
        }
    }

    return $true
}

Function Get-ProxmoxSettings {
    <#
    .SYNOPSIS
    Get settings used for Rke2 Provisioning Module

    .DESCRIPTION
    Retrieve settings used for Rke2 Provisioning Module.  If set, these settings are stored in your environment variables.

    .EXAMPLE
    PS> Get-Rke2Settings
    #>
    param ()

    $hostsAndPorts = $env:PX_HOSTS_AND_PORTS
    if ([string]::IsNullOrWhiteSpace($hostsAndPorts)) {
        $hostsAndPorts = [System.Environment]::GetEnvironmentVariable('PX_HOSTS_AND_PORTS', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($hostsAndPorts)) {
        $hostsAndPorts = "192.168.1.1:8006"
    }

    $apiToken = $env:PX_API_TOKEN
    if ([string]::IsNullOrWhiteSpace($apiToken)) {
        $apiToken = [System.Environment]::GetEnvironmentVariable('PX_API_TOKEN', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($apiToken)) {
        $apiToken = ""
    }

    return @{
        hostsAndPorts = "$hostsAndPorts"
        apiToken      = "$apiToken"
    }
}

Function Set-ProxmoxSettings {
    param (
        $hostsAndPorts,
        $apiToken
    )


    $env:PX_HOSTS_AND_PORTS = "$hostsAndPorts"
    $env:PX_API_TOKEN = "$apiToken"

    [System.Environment]::SetEnvironmentVariable('PX_HOSTS_AND_PORTS', "$hostsAndPorts", [System.EnvironmentVariableTarget]::User)
    [System.Environment]::SetEnvironmentVariable('PX_API_TOKEN', "$apiToken", [System.EnvironmentVariableTarget]::User)
}

Function Get-BalancedStoragePool {
    <#
    .SYNOPSIS
    Select the most balanced storage pool for VM provisioning

    .DESCRIPTION
    Analyzes VM distribution and storage usage across multiple storage pools
    and returns the most balanced one based on usage percentage and VM count.
    Automatically discovers available storage pools from Proxmox if not specified.

    .PARAMETER ProxmoxNode
    The Proxmox node name (default: pxhp)

    .PARAMETER StoragePools
    Optional array of storage pool names to analyze. If not specified, will auto-discover
    all available storage pools that support VM images (lvmthin, dir, nfs, etc.)

    .PARAMETER StorageType
    Filter storage by type (e.g., 'lvmthin', 'dir', 'nfs'). If not specified, includes all VM-capable storage.

    .PARAMETER ExcludeStoragePools
    Array of storage pool names to exclude from auto-discovery. Useful for excluding backup storage,
    ISO storage, or other pools that shouldn't be used for VM provisioning.

    .PARAMETER PendingRemovalVMs
    Array of VM IDs or names that will be removed during node cycling. The function will adjust
    the balance calculation to account for these pending removals, ensuring the final state
    (after cycling) is balanced rather than just the current state.

    .EXAMPLE
    PS> Get-BalancedStoragePool -ProxmoxNode "pxhp"

    .EXAMPLE
    PS> Get-BalancedStoragePool -ProxmoxNode "pxhp" -StorageType "lvmthin"

    .EXAMPLE
    PS> Get-BalancedStoragePool -ProxmoxNode "pxhp" -StoragePools @("vmthin", "vmthin2")

    .EXAMPLE
    PS> Get-BalancedStoragePool -ProxmoxNode "pxhp" -ExcludeStoragePools @("backup-storage", "iso-storage")

    .EXAMPLE
    PS> Get-BalancedStoragePool -ProxmoxNode "pxhp" -PendingRemovalVMs @("prod-agt-001", "prod-agt-002")
    #>
    param(
        [string]$ProxmoxNode = "pxhp",
        [string[]]$StoragePools = $null,
        [string]$StorageType = $null,
        [string[]]$ExcludeStoragePools = @(),
        [string[]]$PendingRemovalVMs = @()
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Analyzing storage pool balance on $ProxmoxNode..."

    # Auto-discover storage pools if not specified
    if ($null -eq $StoragePools -or $StoragePools.Count -eq 0) {
        Write-Host "Auto-discovering storage pools on $ProxmoxNode..."
        if ($ExcludeStoragePools.Count -gt 0) {
            Write-Host "Excluding storage pools: $($ExcludeStoragePools -join ', ')"
        }

        try {
            # Get all storage on the node
            $allStorage = Get-PveNodesStorage -PveTicket $ticket -Node $ProxmoxNode

            if ($allStorage.IsSuccessStatusCode -and $allStorage.Response.data) {
                $StoragePools = @()

                foreach ($storage in $allStorage.Response.data) {
                    # Only include storage that supports VM images (content includes 'images')
                    $contentTypes = $storage.content -split ','
                    $supportsImages = $contentTypes -contains 'images'

                    if (-not $supportsImages) {
                        Write-Verbose "Skipping $($storage.storage): does not support images"
                        continue
                    }

                    # Always exclude 'local-lvm' as it's reserved for Proxmox system data
                    if ($storage.storage -eq 'local-lvm') {
                        Write-Verbose "Skipping $($storage.storage): reserved for Proxmox system data"
                        continue
                    }

                    # Filter by storage type if specified
                    if ($StorageType -and $storage.type -ne $StorageType) {
                        Write-Verbose "Skipping $($storage.storage): type $($storage.type) does not match filter $StorageType"
                        continue
                    }

                    # Exclude storage pools in the exclusion list
                    if ($ExcludeStoragePools -contains $storage.storage) {
                        Write-Verbose "Skipping $($storage.storage): in exclusion list"
                        continue
                    }

                    # Only include enabled/active storage
                    if ($storage.enabled -eq 1 -or $storage.active -eq 1 -or (-not $storage.PSObject.Properties['enabled'])) {
                        $StoragePools += $storage.storage
                        Write-Verbose "Added storage pool: $($storage.storage) (type: $($storage.type))"
                    }
                    else {
                        Write-Verbose "Skipping $($storage.storage): not enabled"
                    }
                }

                if ($StoragePools.Count -eq 0) {
                    Write-Warning "No suitable storage pools found on $ProxmoxNode"
                    Write-Host "Falling back to default storage pools: vmthin, vmthin2, vmthin3"
                    $StoragePools = @("vmthin", "vmthin2", "vmthin3")
                }
                else {
                    Write-Host "Discovered $($StoragePools.Count) storage pool(s): $($StoragePools -join ', ')"
                }
            }
            else {
                Write-Warning "Failed to retrieve storage list from Proxmox"
                Write-Host "Falling back to default storage pools: vmthin, vmthin2, vmthin3"
                $StoragePools = @("vmthin", "vmthin2", "vmthin3")
            }
        }
        catch {
            Write-Warning "Error discovering storage pools: $_"
            Write-Host "Falling back to default storage pools: vmthin, vmthin2, vmthin3"
            $StoragePools = @("vmthin", "vmthin2", "vmthin3")
        }
    }
    else {
        Write-Host "Using specified storage pools: $($StoragePools -join ', ')"

        # Apply exclusions to manually specified pools as well
        if ($ExcludeStoragePools.Count -gt 0) {
            $originalCount = $StoragePools.Count
            $StoragePools = @($StoragePools | Where-Object { $ExcludeStoragePools -notcontains $_ })

            $excludedCount = $originalCount - $StoragePools.Count
            if ($excludedCount -gt 0) {
                Write-Host "Applied exclusions: removed $excludedCount pool(s)"
                Write-Host "Final storage pools: $($StoragePools -join ', ')"
            }
        }
    }

    # Validate we have at least one storage pool
    if ($StoragePools.Count -eq 0) {
        Write-Error "No storage pools available after applying filters and exclusions"
        return $null
    }

    # Get current VM distribution across storage pools
    $vms = Get-PveNodesQemu -PveTicket $ticket -Node $ProxmoxNode

    $distribution = @{}
    $vmToStorageMap = @{}  # Track which storage each VM is on
    foreach ($pool in $StoragePools) {
        $distribution[$pool] = 0
    }

    # Count VMs per storage pool
    foreach ($vm in $vms.Response.data) {
        try {
            $vmConfig = Get-PveNodesQemuConfig -PveTicket $ticket -Node $ProxmoxNode -VmId $vm.vmid

            # Parse storage from disk configurations (scsi0, virtio0, etc.)
            $configData = $vmConfig.Response.data
            $diskConfigs = @($configData.scsi0, $configData.virtio0, $configData.ide0)

            foreach ($diskConfig in $diskConfigs) {
                if ($diskConfig -and $diskConfig -match "^([^:]+):") {
                    $storage = $Matches[1]
                    if ($distribution.ContainsKey($storage)) {
                        $distribution[$storage]++
                        $vmToStorageMap[$vm.name] = $storage
                        $vmToStorageMap["$($vm.vmid)"] = $storage  # Store by ID too
                        break  # Count each VM only once
                    }
                }
            }
        }
        catch {
            Write-Verbose "Could not get config for VM $($vm.vmid): $_"
        }
    }

    # Adjust distribution to account for pending removals (for node cycling)
    if ($PendingRemovalVMs.Count -gt 0) {
        Write-Host "Adjusting balance calculation for $($PendingRemovalVMs.Count) VM(s) pending removal..."
        foreach ($vmIdentifier in $PendingRemovalVMs) {
            if ($vmToStorageMap.ContainsKey($vmIdentifier)) {
                $storagePool = $vmToStorageMap[$vmIdentifier]
                $distribution[$storagePool]--
                Write-Verbose "  Adjusted: $vmIdentifier will be removed from $storagePool"
            }
            else {
                Write-Verbose "  Warning: Could not find storage for pending removal VM: $vmIdentifier"
            }
        }
        Write-Host "Calculating balance based on post-cycling state..."
    }

    # Get storage capacity for each pool
    $storageInfo = @{}
    foreach ($pool in $StoragePools) {
        try {
            $status = Get-PveNodesStorageStatus -PveTicket $ticket -Node $ProxmoxNode -Storage $pool

            if ($status.IsSuccessStatusCode) {
                $data = $status.Response.data
                $total = $data.total
                $used = $data.used
                $available = $data.avail

                $storageInfo[$pool] = @{
                    Total = $total
                    Used = $used
                    Available = $available
                    UsedPercent = if ($total -gt 0) { ($used / $total) * 100 } else { 0 }
                    VMCount = $distribution[$pool]
                }
            }
            else {
                Write-Warning "Could not get status for storage pool $pool"
                $storageInfo[$pool] = @{
                    Total = 0
                    Used = 0
                    Available = 0
                    UsedPercent = 100
                    VMCount = $distribution[$pool]
                }
            }
        }
        catch {
            Write-Warning "Error getting storage info for $($pool): $_"
            $storageInfo[$pool] = @{
                Total = 0
                Used = 0
                Available = 0
                UsedPercent = 100
                VMCount = $distribution[$pool]
            }
        }
    }

    # Calculate score for each pool (lower is better)
    $scores = @{}
    $avgVMCount = ($distribution.Values | Measure-Object -Average).Average
    if ($avgVMCount -eq 0) { $avgVMCount = 1 }

    foreach ($pool in $StoragePools) {
        $info = $storageInfo[$pool]

        # Score based on:
        # - Used percentage (weight: 0.6)
        # - VM count relative to average (weight: 0.4)
        $vmCountScore = ($info.VMCount / $avgVMCount) * 100

        $scores[$pool] = ($info.UsedPercent * 0.6) + ($vmCountScore * 0.4)
    }

    # Display distribution
    Write-Host "`nStorage Pool Distribution:"
    foreach ($pool in $StoragePools) {
        $info = $storageInfo[$pool]
        Write-Host "  $($pool):"
        Write-Host "    VMs: $($info.VMCount)"
        Write-Host "    Used: $([Math]::Round($info.UsedPercent, 1))%"
        Write-Host "    Score: $([Math]::Round($scores[$pool], 2))"
    }

    # Select pool with lowest score
    $selectedPool = ($scores.GetEnumerator() | Sort-Object Value | Select-Object -First 1).Name

    Write-Host "`nSelected storage pool: $selectedPool (best balance)"

    return $selectedPool
}

Function Get-BalancedProxmoxNode {
    <#
    .SYNOPSIS
    Select the Proxmox node with the most capacity headroom for VM provisioning

    .DESCRIPTION
    Analyzes resource allocation across the participating Proxmox cluster nodes and returns the
    node with the lowest utilization relative to its own physical capacity (maxcpu / maxmem).
    Because selection is based on each host's real capacity rather than a hand-tuned weight,
    larger hosts naturally absorb proportionally more VMs, and unequally sized VMs are handled
    correctly (allocation is summed per VM).

    Utilization score = 0.5 * (allocated vCPU / host maxcpu) + 0.5 * (allocated RAM / host maxmem).
    The node with the lowest score (most headroom) is selected.

    .PARAMETER ParticipatingNodes
    Array of Proxmox node names eligible for selection (e.g. the keys of the host-template map).

    .PARAMETER ExcludeNodes
    Array of node names to exclude from selection (e.g., nodes under maintenance)

    .PARAMETER PendingRemovalVMs
    Array of VM IDs or names that will be removed during node cycling. The function will adjust
    the balance calculation to account for these pending removals, ensuring the final state
    (after cycling) is balanced rather than just the current state.

    .EXAMPLE
    PS> Get-BalancedProxmoxNode -ParticipatingNodes @("pxhp", "pmxdell")
    Returns the host with the most CPU + memory headroom

    .EXAMPLE
    PS> Get-BalancedProxmoxNode -ParticipatingNodes @("pxhp", "pmxdell") -PendingRemovalVMs @("prod-agt-001", "prod-agt-002")
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ParticipatingNodes,

        [string[]]$ExcludeNodes = @(),

        [string[]]$PendingRemovalVMs = @()
    )

    $ticket = Invoke-ProxmoxLogin

    Write-Host "Analyzing Proxmox cluster node distribution..."

    # Get all nodes in the cluster
    try {
        $clusterNodes = Get-PveNodes -PveTicket $ticket

        if (-not $clusterNodes.IsSuccessStatusCode) {
            Write-Error "Failed to retrieve cluster nodes from Proxmox"
            return $null
        }

        $availableNodes = $clusterNodes.Response.data | Where-Object {
            $ParticipatingNodes -contains $_.node -and
            $ExcludeNodes -notcontains $_.node -and
            $_.status -eq 'online'
        }

        if ($availableNodes.Count -eq 0) {
            Write-Error "No available nodes found matching the participating node list"
            return $null
        }

        Write-Host "Found $($availableNodes.Count) online node(s) in cluster:"
        foreach ($node in $availableNodes) {
            Write-Host "  - $($node.node) (capacity: $($node.maxcpu) cores, $([Math]::Round($node.maxmem / 1GB, 0)) GB)"
        }
    }
    catch {
        Write-Error "Error querying cluster nodes: $_"
        return $null
    }

    # Analyze allocated resources per node (sum of each VM's configured CPU / memory),
    # alongside each host's physical capacity (maxcpu / maxmem) for utilization scoring.
    $nodeResources = @{}
    $vmToNodeMap = @{}  # Track which node each VM is on
    $vmResourceMap = @{}  # Track CPU and memory for each VM

    foreach ($node in $availableNodes) {
        $nodeName = $node.node
        $maxMemMB = [Math]::Round($node.maxmem / 1MB, 0)

        try {
            $vms = Get-PveNodesQemu -PveTicket $ticket -Node $nodeName

            $cpuCores = 0
            $memoryMB = 0

            if ($vms.IsSuccessStatusCode) {
                # Sum up CPU and memory allocations for all VMs
                foreach ($vm in $vms.Response.data) {
                    $cpuCores += $vm.cpus
                    $memoryMB += $vm.maxmem / 1MB

                    # Track VM to node mapping for pending removal adjustments
                    $vmToNodeMap[$vm.name] = $nodeName
                    $vmToNodeMap["$($vm.vmid)"] = $nodeName
                    $vmResourceMap[$vm.name] = @{
                        CPUCores = $vm.cpus
                        MemoryMB = $vm.maxmem / 1MB
                    }
                    $vmResourceMap["$($vm.vmid)"] = @{
                        CPUCores = $vm.cpus
                        MemoryMB = $vm.maxmem / 1MB
                    }
                }
            }
            else {
                Write-Warning "Could not get VM data for node $nodeName"
            }

            $nodeResources[$nodeName] = @{
                CPUCores = $cpuCores
                MemoryMB = [Math]::Round($memoryMB, 0)
                MaxCPU   = $node.maxcpu
                MaxMemMB = $maxMemMB
            }
        }
        catch {
            Write-Warning "Error querying resources on node ${nodeName}: $_"
            $nodeResources[$nodeName] = @{
                CPUCores = 0
                MemoryMB = 0
                MaxCPU   = $node.maxcpu
                MaxMemMB = $maxMemMB
            }
        }
    }

    # Adjust resources to account for pending removals (for node cycling)
    if ($PendingRemovalVMs.Count -gt 0) {
        Write-Host "`nAdjusting balance calculation for $($PendingRemovalVMs.Count) VM(s) pending removal..."
        foreach ($vmIdentifier in $PendingRemovalVMs) {
            if ($vmToNodeMap.ContainsKey($vmIdentifier) -and $vmResourceMap.ContainsKey($vmIdentifier)) {
                $nodeName = $vmToNodeMap[$vmIdentifier]
                $vmResources = $vmResourceMap[$vmIdentifier]

                $nodeResources[$nodeName].CPUCores -= $vmResources.CPUCores
                $nodeResources[$nodeName].MemoryMB -= $vmResources.MemoryMB

                Write-Verbose "  Adjusted: $vmIdentifier will be removed from $nodeName ($($vmResources.CPUCores) cores, $([Math]::Round($vmResources.MemoryMB / 1024, 1)) GB)"
            }
            else {
                Write-Verbose "  Warning: Could not find node for pending removal VM: $vmIdentifier"
            }
        }
        Write-Host "Calculating balance based on post-cycling state..."
    }

    Write-Host "`nCluster Utilization $(if ($PendingRemovalVMs.Count -gt 0) { '(after pending removals)' } else { '(current state)' }):"

    # Score each node by utilization relative to its own physical capacity.
    # Score = 50% CPU utilization + 50% memory utilization; lowest score = most headroom.
    $scores = @{}

    foreach ($node in $availableNodes) {
        $nodeName = $node.node
        $resources = $nodeResources[$nodeName]

        $cpuUtil = if ($resources.MaxCPU -gt 0) {
            ($resources.CPUCores / $resources.MaxCPU) * 100
        } else { 100 }

        $memUtil = if ($resources.MaxMemMB -gt 0) {
            ($resources.MemoryMB / $resources.MaxMemMB) * 100
        } else { 100 }

        # Equal CPU / memory weighting
        $score = ($cpuUtil * 0.5) + ($memUtil * 0.5)
        $scores[$nodeName] = $score

        Write-Host "`n  ${nodeName}:"
        Write-Host "    CPU: $($resources.CPUCores) / $($resources.MaxCPU) cores ($([Math]::Round($cpuUtil, 1))%)"
        Write-Host "    Memory: $([Math]::Round($resources.MemoryMB / 1024, 1)) / $([Math]::Round($resources.MaxMemMB / 1024, 1)) GB ($([Math]::Round($memUtil, 1))%)"
        Write-Host "    Utilization score: $([Math]::Round($score, 1))%"
    }

    # Select node with the lowest utilization (most capacity headroom)
    $selectedNode = ($scores.GetEnumerator() | Sort-Object Value | Select-Object -First 1).Name

    Write-Host "`nSelected node: $selectedNode (most capacity headroom)"

    return $selectedNode
}

Function Test-PxVmTemplateOnNode {
    <#
    .SYNOPSIS
    Verify that a VM template with the given ID exists on the specified Proxmox node.

    .DESCRIPTION
    Proxmox cannot clone a template across hosts on local storage, so each participating host
    must hold its own template (with a cluster-unique VM ID). This checks that the expected
    template VM ID is present on the target node and is flagged as a template.

    .PARAMETER PxNode
    The Proxmox node to check.

    .PARAMETER TemplateVmId
    The VM ID of the template expected to exist on that node.

    .EXAMPLE
    PS> Test-PxVmTemplateOnNode -PxNode "pmxdell" -TemplateVmId 998
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$PxNode,

        [Parameter(Mandatory = $true)]
        [int]$TemplateVmId
    )

    $ticket = Invoke-ProxmoxLogin
    $vms = Get-PveNodesQemu -PveTicket $ticket -Node $PxNode

    if (-not $vms.IsSuccessStatusCode) {
        Write-Warning "Could not query VMs on node $PxNode to validate template $TemplateVmId"
        return $false
    }

    $match = $vms.Response.data | Where-Object { [int]$_.vmid -eq $TemplateVmId }
    if ($null -eq $match) {
        return $false
    }

    # 'template' is 1 for templates; tolerate it being absent on some PVE versions
    if ($null -ne $match.template -and $match.template -ne 1) {
        Write-Warning "VM $TemplateVmId on $PxNode exists but is not marked as a template"
        return $false
    }

    return $true
}