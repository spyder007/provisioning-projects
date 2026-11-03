# Applied to every node's config at provisioning time and removed once
# Invoke-PxVmHardwareCleanup's power cycle is done (see Complete-Rke2NodeProvisioning).
# Keeps DaemonSet pods from scheduling - and pulling images - onto a node that Proxmox may
# still hard-power-cycle for hardware cleanup.
$script:Rke2ProvisioningTaint = "gerega.net/provisioning=true:NoSchedule"

function Add-PxNodeToRke2Cluster {
    <#
    .SYNOPSIS
    Create a new Rke2 Cluster node.

    .DESCRIPTION
    Based on the cluster name and node type, generate a machine name and provision a new node.  If useUnifi is true, DNS entries
    will be made.

    .PARAMETER clusterName
    The name of the cluster where the node will be added

    .PARAMETER dnsDomain
    The dnsDomain of the cluster, used to build the cluster address

    .PARAMETER vmType
    The type of the vm.  Current valid value is ubuntu-2204

    .PARAMETER vmSize
    The size of the vm.  Corresponds to a variable file in ./templates/ubuntu/rke2/{vmSize}-worker.pkrvars.hcl 
    or ./templates/ubuntu/rke2/{vmSize}-server.pkrvars.hcl

    .PARAMETER nodeType
    The type of node to create.  Valid values are "first-server" (the first server in a cluster), "server", or "agent"

    .PARAMETER packerErrorAction
    The ErrorAction to use for the Packer Command.  Valid values are "cleanup", "abort", "ask", and "run-cleanup-provisioner".
    See https://developer.hashicorp.com/packer/docs/commands/build for information on the -on-error option details.

    .PARAMETER OutputFolder
    The base folder where the VM information will be stored.

    .PARAMETER useUnifi
    If true, use the Unifi.psm1 to manage DNS entries.

    .PARAMETER bwlimit
    Bandwidth limit in KiB/s for VM cloning operation (matches the underlying Proxmox API/New-PveNodesQemuClone -Bwlimit unit). Default is 20480 KiB/s (~20 MiB/s). Use 0 for no limit.

    .PARAMETER rke2Version
    Specific RKE2 version to install (e.g., "v1.28.5+rke2r1"). If specified, takes precedence over rke2Channel.

    .PARAMETER rke2Channel
    RKE2 channel to use (stable, latest, testing, or specific minor like v1.28). Defaults to "stable". Ignored if rke2Version is specified.

    .PARAMETER targetNode
    Optional. Pin provisioning to a specific participating Proxmox node (e.g. "pxhp" or "pmxdell"),
    bypassing capacity-based node balancing. The node must be a key in RKE2_PROVISION_HOST_TEMPLATES.

    .EXAMPLE
    PS> Add-NodeToRke2Cluster -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent"

    .EXAMPLE
    PS> Add-NodeToRke2Cluster -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent" -bwlimit 100

    .EXAMPLE
    PS> Add-NodeToRke2Cluster -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent" -rke2Version "v1.28.5+rke2r1"

    .EXAMPLE
    PS> Add-NodeToRke2Cluster -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent" -targetNode "pmxdell"
    #>
    param(
        $clusterName,
        $dnsDomain,
        $vmSize,
        [ValidateSet("server", "agent")]
        $nodeType,
        [ValidateSet("cleanup", "abort", "ask", "run-cleanup-provisioner")]
        $packerErrorAction = "cleanup",
        [bool] $useUnifi = $true,
        [string] $unifiNetwork = "Lab",
        [string] $vmNotes = "",
        [int] $bwlimit = 20480,
        [string] $rke2Version = "",
        [string] $rke2Channel = "stable",
        [string] $targetNode = ""
    )
    Test-Imports $useUnifi

    Import-Module powershell-yaml
    $rke2Settings = Get-PxRke2Settings
    if (-not (Test-Path "$($rke2Settings.clusterStorage)/$clusterName/node-token")) {
        Write-Error "Could not find server token."
        return -1;
    }

    $nodeDetail = New-PxRke2ClusterNode -clusterName $clusterName -dnsDomain $dnsDomain -vmSize $vmSize -nodeType $nodeType -packerErrorAction $packerErrorAction -useUnifi $useUnifi -unifiNetwork $unifiNetwork -bwlimit $bwlimit -rke2Version $rke2Version -rke2Channel $rke2Channel -targetNode $targetNode

    
    if ($nodeDetail.success) {
        if ($useUnifi) {
            $clusterDns = Get-ClusterDns -clusterName $clusterName -dnsZone $dnsDomain
            if ($null -eq $clusterDns -or $clusterDns -eq $false) {
                Write-Warning "Could not retrieve cluster DNS record for '$clusterName' — skipping DNS update."
            }
            else {
                # Servers get added to the cp-<cluster name>, while agents get added to tfx-<cluster name>
                if ($nodeType -eq "server" -or $nodeType -eq "first-server") {
                    $clusterDns.controlPlane += @{
                        hostName   = "cp-$($clusterName).$($dnsDomain)"
                        ipAddress  = "$($nodeDetail.ipAddress)"
                        recordType = "A"
                        macAddress = $null
                        deviceLock = $false
                    }
                }
                else {
                    $clusterDns.traffic += @{
                        hostName   = "tfx-$($clusterName).$($dnsDomain)"
                        ipAddress  = "$($nodeDetail.ipAddress)"
                        recordType = "A"
                        macAddress = $null
                        deviceLock = $false
                    }
                }
                $clusterDns = Update-ClusterDns $clusterDns
            }

            # A reused IP may still be in another cluster's pools if that cluster's node removal missed it.
            foreach ($knownCluster in Get-Rke2ClusterNames) {
                try {
                    $null = Sync-ClusterDns -clusterName $knownCluster
                }
                catch {
                    Write-Warning "Failed to sync cluster DNS records for '$knownCluster': $_"
                }
            }
        }
    }
    return $nodeDetail;
}

function New-PxRke2ClusterNode {
    <#
    .SYNOPSIS
    Create a new Rke2 Cluster node

    .DESCRIPTION
    Provision a new VM as a node in the given cluster.

    .PARAMETER machineName
    The machine name to create

    .PARAMETER clusterName
    The name of the cluster where the node will be added

    .PARAMETER dnsDomain
    The dnsDomain of the cluster, used to build the cluster address

    .PARAMETER vmType
    The type of the vm.  Current valid value is ubuntu-2204

    .PARAMETER vmSize
    The size of the vm.  Corresponds to a variable file in ./templates/ubuntu/rke2/{vmSize}-worker.pkrvars.hcl 
    or ./templates/ubuntu/rke2/{vmSize}-server.pkrvars.hcl

    .PARAMETER nodeType
    The type of node to create.  Valid values are "first-server" (the first server in a cluster), "server", or "agent"

    .PARAMETER packerErrorAction
    The ErrorAction to use for the Packer Command.  Valid values are "cleanup", "abort", "ask", and "run-cleanup-provisioner".
    See https://developer.hashicorp.com/packer/docs/commands/build for information on the -on-error option details.

    .PARAMETER OutputFolder
    The base folder where the VM information will be stored.

    .PARAMETER bwlimit
    Bandwidth limit in KiB/s for VM cloning operation (matches the underlying Proxmox API/New-PveNodesQemuClone -Bwlimit unit). Default is 20480 KiB/s (~20 MiB/s). Use 0 for no limit.

    .PARAMETER rke2Version
    Specific RKE2 version to install (e.g., "v1.28.5+rke2r1"). If specified, takes precedence over rke2Channel.

    .PARAMETER rke2Channel
    RKE2 channel to use (stable, latest, testing, or specific minor like v1.28). Defaults to "stable". Ignored if rke2Version is specified.

    .PARAMETER targetNode
    Optional. Pin provisioning to a specific participating Proxmox node (e.g. "pxhp" or "pmxdell"),
    bypassing capacity-based node balancing. Must be a key in RKE2_PROVISION_HOST_TEMPLATES.

    .EXAMPLE
    PS> New-Rke2ClusterNode -machineName "test-srv-001" -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent"

    .EXAMPLE
    PS> New-Rke2ClusterNode -machineName "test-srv-001" -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent" -bwlimit 100

    .EXAMPLE
    PS> New-Rke2ClusterNode -machineName "test-srv-001" -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent" -rke2Version "v1.28.5+rke2r1"

    .EXAMPLE
    PS> New-Rke2ClusterNode -machineName "test-srv-001" -clusterName "test" -dnsDomain "domain.local" -vmSize "med" -nodeType "agent" -targetNode "pmxdell"
    #>
    param (
        $clusterName,
        $dnsDomain,
        $vmSize,
        [ValidateSet("first-server", "server", "agent")]
        $nodeType,
        [ValidateSet("cleanup", "abort", "ask", "run-cleanup-provisioner")]
        $packerErrorAction = "cleanup",
        [bool] $useUnifi = $true,
        [string] $unifiNetwork = "Lab",
        [int] $bwlimit = 20480,
        [string] $rke2Version = "",
        [string] $rke2Channel = "stable",
        [string] $targetNode = ""
    )

    Test-Imports $useUnifi

    $rkeSettings = Get-PxRke2Settings

    $clusterInfo = Get-ClusterInfo $clusterName
    $nodeNumber = $clusterInfo.Stats.Maximum + 1
    if ($nodeNumber -gt [int]"0xfff") {
        $nodeNumber = 1
    }

    $machineName = Get-Rke2NodeMachineName -clusterName $clusterName -nodeType $nodeType -nodeNumber $nodeNumber

    $macAddress = $null;
    if ($useUnifi) {
        $macAddress = Invoke-ProvisionUnifiClient -name "$($machineName)" -hostname "$($machineName)" -network $unifiNetwork
        if ($null -eq $macAddress) {
            Write-Host "Using random mac address"
        }
        else {
            $macAddress | Format-Table | Out-Host
            Write-Host "Mac Address = $($macAddress.RawMacAddress)"
        }
    }

    if ([System.String]::IsNullOrWhiteSpace($macAddress.MacAddress)) {
        Write-Host "Invalid Mac Address.  Stopping"
        return;
    }

    $vmSettings = Get-PxVmSettings -vmSize $vmSize

    # Select the best host based on available capacity headroom.
    # hostTemplates just enumerates the participating Proxmox hosts here; rke-node builds
    # each VM from ISO directly, so there is no per-host template VM ID to resolve anymore.
    $hostTemplates = $rkeSettings.hostTemplates
    $participatingNodes = @($hostTemplates.Keys)

    if (-not [string]::IsNullOrWhiteSpace($targetNode)) {
        if ($participatingNodes -notcontains $targetNode) {
            Write-Error "Requested targetNode '$targetNode' is not a participating node. Set RKE2_PROVISION_HOST_TEMPLATES to include it (e.g. '{`"pxhp`":999,`"pmxdell`":998}')."
            if ($useUnifi -and $null -ne $macAddress) {
                Remove-UnifiClient -macAddress $macAddress.MacAddress
            }
            return;
        }
        $selectedNode = $targetNode
        Write-Host "Using requested node: $selectedNode"
    }
    elseif ($participatingNodes.Count -gt 1) {
        Write-Host "Selecting balanced Proxmox node for $machineName..."
        $selectedNode = $participatingNodes[0]
        $balancedNode = Get-BalancedProxmoxNode -ParticipatingNodes $participatingNodes
        if ($null -ne $balancedNode) {
            $selectedNode = $balancedNode
        }
        else {
            Write-Warning "Node balancing failed, using default node: $selectedNode"
        }
    }
    else {
        $selectedNode = $participatingNodes[0]
        Write-Host "Using configured node: $selectedNode (single node configuration)"
    }

    # Select the best storage pool on the selected node.
    # If this node has an explicit pool list configured (RKE2_PROVISION_HOST_STORAGE_POOLS),
    # use it as-is instead of auto-discovering — some nodes only have "local-lvm" as real VM
    # storage, which auto-discovery always excludes as reserved system storage.
    Write-Host "Selecting balanced storage pool on $selectedNode for $machineName..."
    $nodeStoragePools = $null
    if ($rkeSettings.hostStoragePools -and $rkeSettings.hostStoragePools.ContainsKey($selectedNode)) {
        $nodeStoragePools = @($rkeSettings.hostStoragePools[$selectedNode])
    }

    if ($nodeStoragePools -and $nodeStoragePools.Count -gt 0) {
        $selectedStorage = Get-BalancedStoragePool -ProxmoxNode $selectedNode -StoragePools $nodeStoragePools
    }
    else {
        $selectedStorage = Get-BalancedStoragePool -ProxmoxNode $selectedNode -ExcludeStoragePools @("local-lvm", "local")
    }
    if ($null -ne $selectedStorage) {
        Write-Host "Selected storage pool: $selectedStorage"
    }
    else {
        Write-Warning "Storage balancing failed, using default: $($rkeSettings.clusterNodeStorage)"
        $selectedStorage = $rkeSettings.clusterNodeStorage
    }

    $startupSchedule = Get-Rke2NodeStartupSchedule -clusterTier $clusterInfo.ClusterTier -nodeType $nodeType

    # Reserve a VM ID in the cluster's configured range (same allocation logic Copy-PxVmTemplate used).
    $ticket = Invoke-ProxmoxLogin
    $newVmId = [int]$clusterInfo.MinVmId
    $idCheck = Get-PveClusterNextid -PveTicket $ticket -VmId $newVmId
    while (-not $idCheck.IsSuccessStatusCode) {
        $newVmId++
        if ($newVmId -gt [int]$clusterInfo.MaxVmId) {
            Write-Error "No available VM IDs in the range $($clusterInfo.MinVmId) to $($clusterInfo.MaxVmId)."
            if ($useUnifi -and $null -ne $macAddress) {
                Remove-UnifiClient -macAddress $macAddress.MacAddress
            }
            return;
        }
        $idCheck = Get-PveClusterNextid -PveTicket $ticket -VmId $newVmId
    }

    $proxmoxSettings = Get-ProxmoxSettings
    $pxCredParts = $proxmoxSettings.apiToken -split "=", 2
    $pxUser = $pxCredParts[0]
    $pxToken = if ($pxCredParts.Count -gt 1) { $pxCredParts[1] } else { "" }
    $pxClusterAddress = ($proxmoxSettings.hostsAndPorts -split ",")[0] -replace ":\d+$", ""

    if ($nodeType -ne "first-server") {
        if (-not (Test-Path "$($rkeSettings.clusterStorage)/$clusterName/node-token")) {
            Write-Error "Could not find server token."
            if ($useUnifi -and $null -ne $macAddress) {
                Remove-UnifiClient -macAddress $macAddress.MacAddress
            }
            return;
        }
        $existingClusterToken = (Get-Content -Raw "$($rkeSettings.clusterStorage)/$clusterName/node-token")
    }
    $packerTemplate = ".\templates\proxmox\rke-node\rke-node.pkr.hcl"

    if ($nodeType -eq "server" -or $nodeType -eq "first-server") {
        New-Rke2ServerConfig -machineName $machineName -clusterName $clusterName -dnsDomain $dnsDomain -existingClusterToken $existingClusterToken
        $packerVariables = ".\templates\proxmox\rke-node\server.pkrvars.hcl"
    }
    else {
        New-Rke2AgentConfig -machineName $machineName -clusterName $clusterName -dnsDomain $dnsDomain -existingClusterToken $existingClusterToken
        $packerVariables = ".\templates\proxmox\rke-node\agent.pkrvars.hcl"
    }

    # Build the per-node autoinstall http folder. There's no later clone-time cloud-init pass
    # to set hostname/credentials anymore, so bake them into user-data for this build.
    $cryptedPass = (Write-Output "$($rkeSettings.baseVmPassword)" | openssl passwd -6 -salt "FFFDFSDFSDF" -stdin)
    $httpBuildFolder = "packerhttp"
    if (Test-Path $httpBuildFolder) {
        Remove-Item -Force -Recurse $httpBuildFolder
    }
    New-Item -ItemType Directory -Path $httpBuildFolder | Out-Null
    Copy-Item -Recurse ".\templates\proxmox\rke-node\http\*" $httpBuildFolder

    $userDataContent = Get-Content "$httpBuildFolder\user-data"
    $userDataContent = $userDataContent -replace "{{username}}", "$($rkeSettings.baseVmUsername)"
    $userDataContent = $userDataContent -replace "{{crypted_password}}", "$cryptedPass"
    $userDataContent = $userDataContent -replace "{{hostname}}", "$machineName"
    $userDataContent | Set-Content "$httpBuildFolder\user-data"

    # Build RKE2 version arguments
    $rke2VersionArg = ""
    $rke2ChannelArg = ""

    if (-not [string]::IsNullOrWhiteSpace($rke2Version)) {
        $rke2VersionArg = "-var `"rke2_version=$rke2Version`""
        Write-Host "Using RKE2 version: $rke2Version" -ForegroundColor Cyan
    }
    else {
        $rke2ChannelArg = "-var `"rke2_channel=$rke2Channel`""
        Write-Host "Using RKE2 channel: $rke2Channel" -ForegroundColor Cyan
    }

    $nodeArgs = "-var `"vm_id=$newVmId`" -var `"vm_name=$machineName`" -var `"mac_address=$($macAddress.MacAddress)`" " +
                "-var `"px_node=$selectedNode`" -var `"storage_pool=$selectedStorage`" -var `"cpus=$($vmSettings.cores)`" " +
                "-var `"memory=$($vmSettings.memory)`" -var `"px_user=$pxUser`" -var `"px_token=$pxToken`" " +
                "-var `"px_cluster_address=$pxClusterAddress`" -var `"username=$($rkeSettings.baseVmUsername)`" -var `"password=$($rkeSettings.baseVmPassword)`" " +
                "-var `"http=$httpBuildFolder`""

    $extraPackerArguments = "$rke2VersionArg $rke2ChannelArg $nodeArgs";

    Write-Host "Building $machineName"
    $onError = "-on-error=$packerErrorAction"

    if ([string]::IsNullOrWhiteSpace($packerVariables)) {
        $extraVarFileArgument = ""
    }
    else {
        $extraVarFileArgument = "-var-file `"$packerVariables`""
    }

    Write-Host "=== Starting Packer Build ===" -ForegroundColor Cyan
    Invoke-Expression "packer init `"$packerTemplate`"" | Out-Host

    # Stream Packer output live while also capturing it for error analysis below
    Invoke-Expression "packer build $onError $extraVarFileArgument $ExtraPackerArguments `"$packerTemplate`"" 2>&1 | Tee-Object -Variable packerOutput | Out-Host

    $success = ($global:LASTEXITCODE -eq 0)

    if (-not $success) {
        Write-Host "`n=== Packer Build Failed ===" -ForegroundColor Red
        Write-Host "Analyzing error output...`n" -ForegroundColor Yellow

        # Parse output for specific errors
        $outputString = $packerOutput | Out-String

        if ($outputString -match "status: error") {
            Write-Host "ERROR: cloud-init failed during VM initialization" -ForegroundColor Red
            Write-Host "This usually indicates:" -ForegroundColor Yellow
            Write-Host "  - VM is not fully booted yet" -ForegroundColor Yellow
            Write-Host "  - cloud-init configuration issues" -ForegroundColor Yellow
            Write-Host "  - Network connectivity problems" -ForegroundColor Yellow
        }

        if ($outputString -match "Waiting for SSH") {
            Write-Host "ERROR: SSH connection failed" -ForegroundColor Red
            Write-Host "This usually indicates:" -ForegroundColor Yellow
            Write-Host "  - VM is not reachable at IP: $($macAddress.IPAddress)" -ForegroundColor Yellow
            Write-Host "  - SSH service not started" -ForegroundColor Yellow
            Write-Host "  - Firewall blocking connection" -ForegroundColor Yellow
        }

        if ($outputString -match "Script exited with non-zero exit status") {
            Write-Host "ERROR: Provisioning script failed" -ForegroundColor Red
            Write-Host "Check the detailed output above for specific script errors" -ForegroundColor Yellow
        }

        Write-Host "`nFor detailed logs, check the Packer output above`n" -ForegroundColor Yellow
    }

    # The VM didn't exist before this build (rke-node creates it from ISO), so it can only be
    # looked up now.
    $newVm = Get-PxVmByName $machineName

    if ($success) {
        if ($null -ne $newVm) {
            $startupString = "order=$($startupSchedule.Order)"
            if ($startupSchedule.UpDelay -gt 0) {
                $startupString += ",up=$($startupSchedule.UpDelay)"
            }
            Set-PveNodesQemuConfig -PveTicket $ticket -Node $newVm.node -VmId $newVm.vmid -Onboot $true -Startup "$startupString" | Out-Null

            Invoke-PxVmHardwareCleanup -vmId $newVm.vmid -pxNode $newVm.node -vmName $machineName

            # Invoke-PxVmHardwareCleanup was the last Proxmox-driven power cycle in this flow, so
            # rke2 (and its image pulls) can start now. The first server already runs from the build.
            if ($nodeType -ne "first-server") {
                $rke2Started = Start-Rke2OnNode -vmId $newVm.vmid -pxNode $newVm.node -nodeType $nodeType
                if (-not $rke2Started) {
                    Write-Error "rke2 was not started on $machineName; start it manually (systemctl enable --now rke2-$(if ($nodeType -eq 'server') { 'server' } else { 'agent' }))."
                }
            }

            Complete-Rke2NodeProvisioning -MachineName $machineName -ClusterName $clusterName
        }

        return @{
            success     = $true
            machineName = "$machineName"
            macAddress  = "$($macAddress.MacAddress)"
            ipAddress   = "$($macAddress.IPAddress)"
        }
    }
    else {
        if ($null -ne $newVm) {
            Remove-PxVmById -vmId $newVm.vmid -pxNode $newVm.node
        }
        if ($useUnifi) {
            if ($null -ne $macAddress) {
                Remove-UnifiClient -macAddress $macAddress.MacAddress
            }
        }
        return @{
            success = $false
        }
    }
}

function Remove-EtcdMember {
    <#
    .SYNOPSIS
    Explicitly remove a server node's etcd member, verifying the removal actually took effect.

    .DESCRIPTION
    kubectl delete node does not reliably remove the corresponding etcd member - a node that
    disappears from Kubernetes can still leave a dead entry in etcd's own membership list,
    which silently degrades quorum math on every future election, since Test-EtcdClusterHealth
    only checks Kubernetes Node/Ready status and never queries etcd directly. This looks up the
    member by name (etcd names members "<node-name>-<suffix>"), calls member remove via etcdctl
    from a surviving etcd pod, and confirms the member count actually dropped afterward.

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER MachineName
    The node being removed. Must currently (or formerly) be a control-plane/etcd node.

    .EXAMPLE
    PS> Remove-EtcdMember -ClusterName "production" -MachineName "gk-production-srv-09b"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$MachineName
    )

    $rke2Settings = Get-PxRke2Settings
    $kubeconfig = "$($rke2Settings.clusterStorage)/$ClusterName/remote.yaml"
    $etcdTlsArgs = "--endpoints=https://127.0.0.1:2379 --cacert=/var/lib/rancher/rke2/server/tls/etcd/server-ca.crt --cert=/var/lib/rancher/rke2/server/tls/etcd/server-client.crt --key=/var/lib/rancher/rke2/server/tls/etcd/server-client.key"

    # Find a surviving etcd pod to run etcdctl from - can't use the one being removed.
    $etcdPods = (Invoke-K8CommandJson "get pods -n kube-system -l component=etcd" -clusterName $ClusterName).items |
        Where-Object { $_.metadata.name -ne "etcd-$MachineName" -and $_.status.phase -eq "Running" }

    if (-not $etcdPods -or $etcdPods.Count -eq 0) {
        Write-Error "No surviving etcd pod found to query membership from. Cannot verify etcd member removal for $MachineName."
        return $false
    }
    $etcdPod = $etcdPods[0].metadata.name

    # Use table output and parse it directly - etcd member IDs are 64-bit and can lose precision
    # if round-tripped through ConvertFrom-Json (large uint64s can land outside safe double range).
    function Get-EtcdMemberTable {
        $raw = Invoke-Expression "kubectl --kubeconfig `"$kubeconfig`" exec $etcdPod -n kube-system -c etcd -- etcdctl member list -w table $etcdTlsArgs" 2>&1
        $rows = $raw | Where-Object { $_ -match '^\|\s*([0-9a-f]+)\s*\|\s*\S+\s*\|\s*(\S+)\s*\|' }
        return $rows | ForEach-Object {
            if ($_ -match '^\|\s*([0-9a-f]+)\s*\|\s*(\S+)\s*\|\s*(\S+)\s*\|') {
                [PSCustomObject]@{ Id = $matches[1]; Status = $matches[2]; Name = $matches[3] }
            }
        }
    }

    Write-Host "Looking up etcd member for $MachineName via $etcdPod..."
    $beforeMembers = Get-EtcdMemberTable
    $member = $beforeMembers | Where-Object { $_.Name -like "$MachineName-*" -or $_.Name -eq $MachineName }

    if ($null -eq $member) {
        Write-Warning "No etcd member found matching $MachineName - it may have already been removed, or never joined etcd. Skipping removal."
        return $true
    }

    Write-Host "Found etcd member: $($member.Name) (ID: $($member.Id)). Removing..."
    Invoke-Expression "kubectl --kubeconfig `"$kubeconfig`" exec $etcdPod -n kube-system -c etcd -- etcdctl member remove $($member.Id) $etcdTlsArgs" | Out-Host

    Start-Sleep -Seconds 5
    $afterMembers = Get-EtcdMemberTable
    $stillPresent = $afterMembers | Where-Object { $_.Id -eq $member.Id }

    if ($null -ne $stillPresent) {
        Write-Error "Etcd member $($member.Name) (ID: $($member.Id)) still present after removal attempt!"
        return $false
    }

    Write-Host "Confirmed etcd member $($member.Name) removed. Members: $($beforeMembers.Count) -> $($afterMembers.Count)"
    return $true
}

function Remove-NodeFromPxRke2Cluster {
    <#
    .SYNOPSIS
    Remove the given machine from the cluster

    .DESCRIPTION
    Using the cluster name, retrieve the matching VMs and associated information.
    Supports optional drain with monitoring for improved observability.

    .PARAMETER machineName
    The VM Name to delete

    .PARAMETER clusterName
    Used to find cluster connection data to drain and delete node

    .PARAMETER useUnifi
    If true, use Unifi module to remove fixed IP records

    .PARAMETER SkipDrain
    If set, skips the drain step (assumes node was already drained separately)

    .PARAMETER MonitorDrain
    If set, enables detailed monitoring during drain with progress updates

    .PARAMETER DrainTimeoutMinutes
    Maximum time to wait for drain to complete (default: 15 minutes)

    .EXAMPLE
    PS> Remove-NodeFromRke2Cluster -machineName "test-srv-001" -clusterName "test"

    .EXAMPLE
    PS> Remove-NodeFromRke2Cluster -machineName "test-srv-001" -clusterName "test" -SkipDrain

    .EXAMPLE
    PS> Remove-NodeFromRke2Cluster -machineName "test-srv-001" -clusterName "test" -MonitorDrain -DrainTimeoutMinutes 30
    #>
    param (
        [Parameter(Mandatory = $true)]
        [string]$machineName,

        [Parameter(Mandatory = $true)]
        [string]$clusterName,

        [bool]$useUnifi = $true,

        [switch]$SkipDrain,

        [switch]$MonitorDrain,

        [int]$DrainTimeoutMinutes = 15
    )

    Test-Imports $useUnifi

    $rke2Settings = Get-PxRke2Settings
    if (-not (Test-Path "$($rke2Settings.clusterStorage)/$clusterName/remote.yaml")) {
        Write-Error "Could not find remote kube configuration: $($rke2Settings.clusterStorage)/$clusterName/remote.yaml"
        return;
    }

    # Determine server/agent role up front - labels are gone once the node is deleted below,
    # but we need this after the delete to know whether an etcd member removal is required.
    $existingNode = (Invoke-K8CommandJson "get nodes" -clusterName $clusterName).items |
        Where-Object { $_.metadata.name -eq $machineName }
    $isServer = $null -ne $existingNode -and (
        $existingNode.metadata.labels."node-role.kubernetes.io/control-plane" -eq "true" -or
        $existingNode.metadata.labels."node-role.kubernetes.io/master" -eq "true"
    )

    # Drain node if not skipped
    if (-not $SkipDrain) {
        Write-Host "Draining node: $machineName"

        # Cordon the node first
        try {
            Invoke-K8Command "cordon $machineName" -clusterName $clusterName | Out-Host
            Write-Host "Node cordoned successfully."
        }
        catch {
            Write-Warning "Failed to cordon node: $_"
        }

        # Perform drain with optional monitoring
        if ($MonitorDrain) {
            Write-Host "Starting monitored drain (timeout: $DrainTimeoutMinutes minutes)..."

            # Note: Start-NodeDrainWithMonitoring will be implemented in next task
            # For now, use basic drain with enhanced timeout
            $drainResult = Start-NodeDrainWithMonitoring `
                -ClusterName $clusterName `
                -NodeName $machineName `
                -TimeoutMinutes $DrainTimeoutMinutes `
                -GracePeriodSeconds 300 `
                -IgnoreDaemonSets $true `
                -DeleteEmptyDirData $true `
                -MonitoringIntervalSeconds 30

            if (-not $drainResult.Success) {
                Write-Warning "Drain did not complete successfully: $($drainResult.Error)"
                Write-Warning "Continuing with node deletion..."
            }
        }
        else {
            # Standard drain without monitoring
            try {
                $drainCommand = "drain --ignore-daemonsets --delete-emptydir-data --timeout=$($DrainTimeoutMinutes)m --grace-period=300 $machineName"
                Invoke-K8Command $drainCommand -clusterName $clusterName -ErrorAction SilentlyContinue | Out-Host
                Write-Host "Node drained successfully."
            }
            catch {
                Write-Warning "Exception during drain: $_"
                Write-Warning "Continuing with node deletion..."
            }
        }

        Write-Host "Waiting 60 seconds for workloads to stabilize..."
        Start-Sleep 60
    }
    else {
        Write-Host "Skipping drain (SkipDrain flag set)"
    }

    # Update DNS records if using Unifi
    if ($useUnifi) {
        Write-Host "Updating cluster DNS records..."
        try {
            $ipAddress = $existingNode.status.addresses | Where-Object { $_.type -eq "InternalIP" } | Select-Object -First 1

            if ($null -eq $ipAddress -or [string]::IsNullOrWhiteSpace($ipAddress.address)) {
                Write-Warning "Could not determine the IP of '$machineName'; stale DNS records will be removed by Sync-ClusterDns after the node is deleted."
            }
            else {
                $clusterDns = Get-ClusterDns -clusterName $clusterName
                if ($null -eq $clusterDns -or $clusterDns -eq $false) {
                    throw "Could not retrieve cluster DNS record for '$clusterName'"
                }

                # Remove the IP from the control plane and traffic pools
                $clusterDns.controlPlane = @($clusterDns.controlPlane | Where-Object { $_.ipAddress -ne $ipAddress.address })
                $clusterDns.traffic = @($clusterDns.traffic | Where-Object { $_.ipAddress -ne $ipAddress.address })

                $clusterDns = Update-ClusterDns $clusterDns
                Write-Host "Removed $($ipAddress.address) from cluster DNS records."
            }
        }
        catch {
            Write-Warning "Failed to update DNS records: $_"
            Write-Warning "Continuing with node deletion..."
        }
    }

    # Delete node from Kubernetes
    Write-Host "Deleting node from Kubernetes: $machineName"
    try {
        Invoke-K8Command "delete node/$($machineName)" -clusterName $clusterName | Out-Host
        Write-Host "Node deleted from Kubernetes."
    }
    catch {
        Write-Warning "Failed to delete node from Kubernetes: $_"
    }

    if ($useUnifi) {
        try {
            $null = Sync-ClusterDns -clusterName $clusterName
        }
        catch {
            Write-Warning "Failed to sync cluster DNS records for '$clusterName': $_"
        }
    }

    # For server nodes, explicitly remove the etcd member and verify it actually dropped.
    # kubectl delete node alone does not reliably clear etcd's own membership list - a stale
    # member left behind here silently degrades quorum math on every future election, and
    # once the VM is destroyed below there's no way back to clean it up from that peer.
    if ($isServer) {
        Write-Host "Node is a server - removing its etcd member before destroying the VM..."
        $etcdRemoved = Remove-EtcdMember -ClusterName $clusterName -MachineName $machineName
        if (-not $etcdRemoved) {
            Write-Error "Failed to verify etcd member removal for $machineName. Leaving the VM in place so this can be retried/investigated - it was NOT destroyed." -ErrorAction Continue
            return
        }
    }

    # Remove VM from Proxmox and Unifi
    Write-Host "Removing VM and cleaning up resources..."
    Remove-PxVm -machinename $machineName -useUnifi $useUnifi

    Write-Host "Node removal completed: $machineName"
}

function Get-Rke2ClusterNames {
    <#
    .SYNOPSIS
    List the clusters that have a kubeconfig in cluster storage.

    .EXAMPLE
    PS> Get-Rke2ClusterNames
    #>
    $rke2Settings = Get-PxRke2Settings
    return @(Get-ChildItem -Path $rke2Settings.clusterStorage -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName "remote.yaml") } |
        ForEach-Object { $_.Name })
}

function Sync-ClusterDns {
    <#
    .SYNOPSIS
    Remove stale IPs from a cluster's cp-/tfx- DNS pools.

    .DESCRIPTION
    Compares the cluster's control plane and traffic DNS records with the InternalIP of its current
    Kubernetes nodes. A control plane record is stale unless its IP belongs to a current server node;
    a traffic record is stale unless its IP belongs to a current agent node. Stale records are removed;
    records are never added. Nothing is changed if the node list cannot be retrieved, or if a removal
    would empty a pool.

    .PARAMETER clusterName
    The cluster whose DNS pools are checked

    .PARAMETER dnsZone
    Optional DNS zone of the cluster record

    .EXAMPLE
    PS> Sync-ClusterDns -clusterName "production" -WhatIf

    .EXAMPLE
    PS> Get-Rke2ClusterNames | ForEach-Object { Sync-ClusterDns -clusterName $_ }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$clusterName,

        [string]$dnsZone
    )

    $nodes = @((Invoke-K8CommandJson "get nodes" -clusterName $clusterName).items)
    if ($nodes.Count -eq 0 -or $null -eq $nodes[0]) {
        Write-Warning "Could not list nodes for '$clusterName'; skipping DNS sync."
        return $null
    }

    $serverIps = @()
    $agentIps = @()
    foreach ($node in $nodes) {
        $ip = ($node.status.addresses | Where-Object { $_.type -eq "InternalIP" } | Select-Object -First 1).address
        if ([string]::IsNullOrWhiteSpace($ip)) {
            continue
        }
        $labels = $node.metadata.labels
        if ($labels."node-role.kubernetes.io/control-plane" -eq "true" -or $labels."node-role.kubernetes.io/master" -eq "true") {
            $serverIps += $ip
        }
        else {
            $agentIps += $ip
        }
    }

    $clusterDns = Get-ClusterDns -clusterName $clusterName -dnsZone $dnsZone
    if ($null -eq $clusterDns -or $clusterDns -eq $false) {
        Write-Warning "Could not retrieve cluster DNS record for '$clusterName'; skipping DNS sync."
        return $null
    }

    $keepControlPlane = @($clusterDns.controlPlane | Where-Object { $serverIps -contains $_.ipAddress })
    $keepTraffic = @($clusterDns.traffic | Where-Object { $agentIps -contains $_.ipAddress })

    $result = [PSCustomObject]@{
        ClusterName       = $clusterName
        StaleControlPlane = @($clusterDns.controlPlane | Where-Object { $serverIps -notcontains $_.ipAddress } | ForEach-Object { $_.ipAddress })
        StaleTraffic      = @($clusterDns.traffic | Where-Object { $agentIps -notcontains $_.ipAddress } | ForEach-Object { $_.ipAddress })
        Updated           = $false
    }

    if ($result.StaleControlPlane.Count -gt 0 -and $keepControlPlane.Count -eq 0) {
        Write-Warning "Refusing to empty the control plane DNS pool for '$clusterName' (stale: $($result.StaleControlPlane -join ', '))."
        $keepControlPlane = @($clusterDns.controlPlane)
        $result.StaleControlPlane = @()
    }
    if ($result.StaleTraffic.Count -gt 0 -and $keepTraffic.Count -eq 0) {
        Write-Warning "Refusing to empty the traffic DNS pool for '$clusterName' (stale: $($result.StaleTraffic -join ', '))."
        $keepTraffic = @($clusterDns.traffic)
        $result.StaleTraffic = @()
    }

    if ($result.StaleControlPlane.Count -eq 0 -and $result.StaleTraffic.Count -eq 0) {
        return $result
    }

    $description = "Remove stale IPs (cp: $($result.StaleControlPlane -join ', '); tfx: $($result.StaleTraffic -join ', '))"
    Write-Warning "Stale DNS records for '$clusterName': $description"
    if ($PSCmdlet.ShouldProcess("cluster DNS '$clusterName'", $description)) {
        $clusterDns.controlPlane = $keepControlPlane
        $clusterDns.traffic = $keepTraffic
        $null = Update-ClusterDns $clusterDns
        $result.Updated = $true
    }
    return $result
}

function Get-PodsOnNode {
    <#
    .SYNOPSIS
    Get all pods running on a specific node

    .DESCRIPTION
    Query Kubernetes for all pods on a given node and return structured information

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER NodeName
    The node name to query pods for

    .EXAMPLE
    PS> Get-PodsOnNode -ClusterName "production" -NodeName "prod-agent-001"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$NodeName
    )

    try {
        $pods = Invoke-K8CommandJson "get pods --all-namespaces --field-selector spec.nodeName=$NodeName" -clusterName $ClusterName

        return $pods.items | Select-Object `
            @{N="Namespace";E={$_.metadata.namespace}},
            @{N="Name";E={$_.metadata.name}},
            @{N="Phase";E={$_.status.phase}},
            @{N="Reason";E={$_.status.reason}},
            @{N="OwnerKind";E={
                if ($_.metadata.ownerReferences -and $_.metadata.ownerReferences.Count -gt 0) {
                    $_.metadata.ownerReferences[0].kind
                } else {
                    $null
                }
            }},
            @{N="DeletionTimestamp";E={$_.metadata.deletionTimestamp}}
    }
    catch {
        Write-Warning "Failed to get pods on node ${NodeName}: $_"
        return @()
    }
}

function Get-PDBBlockers {
    <#
    .SYNOPSIS
    Find PodDisruptionBudgets that may block pod eviction

    .DESCRIPTION
    Check all PDBs in the cluster to identify which ones have 0 disruptions allowed
    and may block pod eviction from the specified node

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER NodeName
    The node name to check PDBs for

    .EXAMPLE
    PS> Get-PDBBlockers -ClusterName "production" -NodeName "prod-agent-001"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$NodeName
    )

    try {
        # Get all PDBs
        $pdbs = Invoke-K8CommandJson "get pdb --all-namespaces" -clusterName $ClusterName

        # Get pods on node
        $podsOnNode = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName

        $blockers = @()
        foreach ($pdb in $pdbs.items) {
            $currentHealthy = $pdb.status.currentHealthy
            $minAvailable = $pdb.spec.minAvailable
            $disruptionsAllowed = $pdb.status.disruptionsAllowed

            if ($disruptionsAllowed -eq 0) {
                # Check if any pods on this node match this PDB
                # Note: This is a simplified check - real implementation would need full label matching
                $matchingPods = $podsOnNode | Where-Object {
                    $_.Namespace -eq $pdb.metadata.namespace
                }

                if ($matchingPods.Count -gt 0) {
                    $blockers += @{
                        PDBName = "$($pdb.metadata.namespace)/$($pdb.metadata.name)"
                        DisruptionsAllowed = $disruptionsAllowed
                        CurrentHealthy = $currentHealthy
                        MinAvailable = $minAvailable
                        BlockedPods = $matchingPods
                    }
                }
            }
        }

        return $blockers
    }
    catch {
        Write-Warning "Failed to get PDB blockers: $_"
        return @()
    }
}

function Start-NodeDrainWithMonitoring {
    <#
    .SYNOPSIS
    Drain a node with detailed progress monitoring

    .DESCRIPTION
    Initiates a node drain operation and monitors progress, reporting pod evacuation status,
    stuck pods, and PDB blockers. Provides detailed diagnostics for troubleshooting drain issues.

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER NodeName
    The node to drain

    .PARAMETER TimeoutMinutes
    Maximum time to wait for drain completion (default: 30 minutes)

    .PARAMETER MonitoringIntervalSeconds
    How often to check progress (default: 30 seconds)

    .PARAMETER GracePeriodSeconds
    Grace period for pod termination (default: 300 seconds)

    .PARAMETER IgnoreDaemonSets
    Whether to ignore DaemonSet pods (default: true)

    .PARAMETER DeleteEmptyDirData
    Whether to delete emptyDir data (default: true)

    .EXAMPLE
    PS> Start-NodeDrainWithMonitoring -ClusterName "production" -NodeName "prod-agent-001" -TimeoutMinutes 30
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$NodeName,

        [int]$TimeoutMinutes = 30,

        [int]$MonitoringIntervalSeconds = 30,

        [int]$GracePeriodSeconds = 300,

        [bool]$IgnoreDaemonSets = $true,

        [bool]$DeleteEmptyDirData = $true
    )

    $startTime = Get-Date
    $timeoutTime = $startTime.AddMinutes($TimeoutMinutes)

    # Get initial pod count
    $initialPods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName |
        Where-Object { $_.OwnerKind -ne "DaemonSet" }
    $initialCount = $initialPods.Count

    Write-Host "Starting drain of $NodeName ($initialCount pods to evacuate)"

    # Build drain command
    $drainCommand = "drain $NodeName --grace-period=$GracePeriodSeconds --timeout=$($TimeoutMinutes)m"
    if ($IgnoreDaemonSets) {
        $drainCommand += " --ignore-daemonsets"
    }
    if ($DeleteEmptyDirData) {
        $drainCommand += " --delete-emptydir-data"
    }
    $drainCommand += " --force"

    # Start drain in background job
    $drainJob = Start-Job -ScriptBlock {
        param($ClusterName, $DrainCommand, $ClusterStorage)

        $kubeconfig = "$ClusterStorage\$ClusterName\remote.yaml"

        $cmd = "kubectl --kubeconfig=`"$kubeconfig`" $DrainCommand"

        try {
            Invoke-Expression $cmd 2>&1
        }
        catch {
            return @{
                Success = $false
                Error = $_.Exception.Message
            }
        }
    } -ArgumentList $ClusterName, $drainCommand, (Get-PxRke2Settings).clusterStorage

    # Monitor progress
    while ((Get-Date) -lt $timeoutTime) {
        Start-Sleep -Seconds $MonitoringIntervalSeconds

        # Check if drain job completed
        $jobState = $drainJob.State
        if ($jobState -eq "Completed") {
            $jobOutput = $drainJob | Receive-Job
            Remove-Job $drainJob
            Write-Host "Drain completed successfully"
            return @{ Success = $true; Output = $jobOutput }
        }
        elseif ($jobState -eq "Failed") {
            $drainError = $drainJob | Receive-Job
            Remove-Job $drainJob
            Write-Error "Drain job failed: $drainError"
            return @{ Success = $false; Error = $drainError }
        }

        # Get current pod count
        $currentPods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName |
            Where-Object { $_.OwnerKind -ne "DaemonSet" }
        $currentCount = $currentPods.Count
        $evacuated = $initialCount - $currentCount
        $progress = if ($initialCount -gt 0) { [Math]::Round(($evacuated / $initialCount) * 100, 1) } else { 100 }

        Write-Host "Drain progress: $evacuated/$initialCount pods evacuated ($progress%)"

        # List remaining pods (if 10 or fewer)
        if ($currentPods.Count -gt 0 -and $currentPods.Count -le 10) {
            Write-Host "Remaining pods:"
            foreach ($pod in $currentPods) {
                $phase = $pod.Phase
                $reason = if ($pod.Reason) { $pod.Reason } else { "" }
                Write-Host "  - $($pod.Namespace)/$($pod.Name) [$phase] $reason"
            }
        }

        # Check for stuck pods in Terminating state
        $stuckPods = $currentPods | Where-Object {
            $_.Phase -eq "Terminating" -and
            $_.DeletionTimestamp -and
            ((Get-Date) - [DateTime]$_.DeletionTimestamp).TotalMinutes -gt 10
        }

        if ($stuckPods.Count -gt 0) {
            Write-Warning "Stuck pods detected (Terminating > 10 minutes):"
            foreach ($pod in $stuckPods) {
                Write-Warning "  - $($pod.Namespace)/$($pod.Name)"

                # Attempt to force delete
                Write-Host "Attempting force delete..."
                try {
                    Invoke-K8Command "delete pod $($pod.Name) -n $($pod.Namespace) --force --grace-period=0" `
                        -clusterName $ClusterName | Out-Null
                }
                catch {
                    Write-Warning "Force delete failed: $_"
                }
            }
        }

        # Check PodDisruptionBudgets blocking eviction
        $pdbBlockers = Get-PDBBlockers -ClusterName $ClusterName -NodeName $NodeName
        if ($pdbBlockers.Count -gt 0) {
            Write-Warning "PodDisruptionBudgets blocking eviction:"
            foreach ($blocker in $pdbBlockers) {
                Write-Warning "  - $($blocker.PDBName): $($blocker.BlockedPods.Count) pods blocked"
            }
        }
    }

    # Timeout reached
    Write-Error "Drain timeout reached after $TimeoutMinutes minutes"
    Stop-Job $drainJob
    Remove-Job $drainJob

    $remainingPods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName
    Write-Host "Remaining pods on node:"
    $remainingPods | Format-Table Namespace, Name, Phase, Reason

    return @{
        Success = $false
        Error = "Timeout after $TimeoutMinutes minutes"
        RemainingPods = $remainingPods
    }
}

function New-Rke2AgentConfig {
    <#
    .SYNOPSIS
    Generate a new agent-config.yaml file which will be used to configure an agent node.

    .DESCRIPTION
    Create a new agent-config.yaml file used for the install-agent.sh provisioning script

    .PARAMETER machineName
    Used to set the node-name for the RKE2 node

    .PARAMETER clusterName
    Used with dnsDomain to set the server url

    .PARAMETER dnsDomain
    Used to build alternative the server url

    .PARAMETER existingClusterToken
    Secret token for previously created server.  If null or empty an error will be printed.

    .EXAMPLE
    PS> New-Rke2AgentConfig -machineName "test-srv-001" -clusterName "test" -dnsDomain "domain.local" -existingClusterToken "secretTokenValue"
    #>
    param(
        [string] $machineName,
        [string] $clusterName,
        [string] $dnsDomain,
        [string] $existingClusterToken
    )
    if (-not ([string]::IsNullOrWhiteSpace($dnsDomain))) {
        $serverUrl = "cp-$($clusterName).$($dnsDomain)"
    }
    else {
        $serverUrl = "cp-$($clusterName)"
    }
    
    $agentConfig = convertfrom-yaml (get-content .\templates\proxmox\rke-node\configuration\agent-config.yaml -Raw)
    $agentConfig."node-name" = $machineName
    $agentConfig."server" = "https://$($serverUrl):9345"
    $agentConfig."token" = "$existingClusterToken"
    # Keeps the node unschedulable until Complete-Rke2NodeProvisioning removes it, so DaemonSet
    # pods can't start pulling images while Proxmox is still power-cycling this VM for hardware
    # cleanup (see Invoke-PxVmHardwareCleanup) - an interrupted pull mid-cycle can corrupt
    # containerd's local image/snapshot state on that node.
    $agentConfig."node-taint" = @("$Rke2ProvisioningTaint")

    (ConvertTo-Yaml $agentConfig) | Set-Content -Path .\templates\proxmox\rke-node\files\agent-config.yaml
}

function New-Rke2ServerConfig {
    <#
    .SYNOPSIS
    Generate a new server-config.yaml file which will be used to configure a server node.

    .DESCRIPTION
    Generate a server-config.yaml file for use in the install-server.sh provisioning script

    .PARAMETER machineName
    Used to set the node-name for the RKE2 node

    .PARAMETER clusterName
    Used with dnsDomain to set tls-san values

    .PARAMETER dnsDomain
    Used to build alternative tls-san values

    .PARAMETER existingClusterToken
    Secret token for previously created server.  If null or empty, this will be treated as the first server in the cluster.

    .EXAMPLE
    PS> New-Rke2ServerConfig -machineName "test-srv-001" -clusterName "test" -dnsDomain "domain.local" -existingClusterToken "secretTokenValue"
    #>
    param(
        [string] $machineName,
        [string] $clusterName,
        [string] $dnsDomain,
        [string] $existingClusterToken
    )
    if (-not ([string]::IsNullOrWhiteSpace($dnsDomain))) {
        $serverUrl = "cp-$($clusterName).$($dnsDomain)"
    }
    else {
        $serverUrl = "cp-$($clusterName)"
    }

    $serverConfig = convertfrom-yaml (get-content .\templates\proxmox\rke-node\configuration\server-config.yaml -Raw)
    $serverConfig."node-name" = $machineName
    $serverConfig."tls-san" = @()
    $serverConfig."tls-san" += "cp-$clusterName"
    if (-not ([string]::IsNullOrWhiteSpace($dnsDomain))) {
        $serverConfig."tls-san" += "cp-$($clusterName).$($dnsDomain)";
    }
    if (-not ([string]::IsNullOrWhiteSpace($existingClusterToken))) {
        $serverConfig."token" = $existingClusterToken;
        $serverConfig."server" = "https://$($serverUrl):9345"
    }
    # See $script:Rke2ProvisioningTaint definition for why this is added here too.
    $serverConfig."node-taint" = @("CriticalAddonsOnly=true:NoExecute", "$Rke2ProvisioningTaint")
    (ConvertTo-Yaml $serverConfig) | Set-Content -Path .\templates\proxmox\rke-node\files\server-config.yaml
}

function Get-ClusterInfo {
    <#
    .SYNOPSIS
    Get information on the VMs for the given cluster

    .DESCRIPTION
    Using the cluster name, retrieve the matching VMs and associated information

    .PARAMETER clusterName
    The name of the cluster, used to search VMs

    .EXAMPLE
    PS> Get-ClusterInfo -clusterName "test" -nodeType "server" 1
    #>
    param(
        [string] $clusterName
    )

    if (-not (Test-ClusterInfo -clusterName $clusterName)) {
        Write-Error "Cluster $clusterName does not exist or is not configured."
        return;
    }

    $rke2Settings = Get-PxRke2Settings

    $info = Get-Content -Raw -Path "$($rke2Settings.clusterStorage)/$clusterName/info.json" | ConvertFrom-Json

    if ($null -eq $info) {
        Write-Warning "Could not read cluster info for $clusterName, using global settings instead."
        $maxVmId = $rke2Settings.maxVmId
        $minVmId = $rke2Settings.minVmId
    }

    if ($null -eq $info.maxVmId) {
        $maxVmId = $rke2Settings.maxVmId
    }
    else {
        $maxVmId = $info.maxVmId
    }

    if ($null -eq $info.minVmId) {
        $minVmId = $rke2Settings.minVmId
    }
    else {
        $minVmId = $info.minVmId
    }

    if ([string]::IsNullOrWhiteSpace($info.tier)) {
        Write-Warning "Cluster $clusterName has no 'tier' set in info.json, defaulting to 'nonproduction' for startup ordering."
        $clusterTier = "nonproduction"
    }
    else {
        $clusterTier = $info.tier
    }

    $clusterNodes = Invoke-K8CommandJson "get nodes" -clusterName $clusterName

    $clusterVmPrefix = Get-ClusterVmPrefix($clusterName)
    $currentNodes = $clusterNodes.items | Where-Object { $_.metadata.name -like "$clusterVmPrefix-*" }

    $nodeStats = ($currentNodes | ForEach-Object { [int] ("0x{0}" -f $_.metadata.name.Substring($_.metadata.name.LastIndexOf("-") + 1)) } | Measure-Object -Max -Min)
    $currentNodeNames = $currentNodes | ForEach-Object { $_.metadata.name }

    return @{
        ClusterName         = $clusterName
        ClusterTier         = $clusterTier
        VirtualMachines     = $currentNodes
        Stats               = $nodeStats
        VirtualMachineNames = $currentNodeNames
        MaxVmId             = $maxVmId
        MinVmId             = $minVmId
    }
}

function Get-Rke2NodeStartupSchedule {
    <#
    .SYNOPSIS
    Compute the Proxmox startup order and boot delay for an RKE2 node.

    .DESCRIPTION
    On a Proxmox host reboot, VMs with a lower "order" value start first, and "up" is
    the number of seconds Proxmox waits after starting a VM before starting the next one.
    Clusters are booted tier-by-tier (internal, then production, then nonproduction), and
    within a cluster, servers boot before agents so etcd/the API server are up before
    workloads try to join.

    .PARAMETER clusterTier
    The cluster's tier, from info.json: "internal", "production", or "nonproduction".

    .PARAMETER nodeType
    The type of node being started: "first-server", "server", or "agent".

    .EXAMPLE
    PS> Get-Rke2NodeStartupSchedule -clusterTier "production" -nodeType "agent"
    #>
    param(
        [ValidateSet("internal", "production", "nonproduction")]
        [string] $clusterTier = "nonproduction",
        [ValidateSet("first-server", "server", "agent")]
        [string] $nodeType
    )

    $tierBaseOrder = @{
        internal      = 10
        production    = 20
        nonproduction = 30
    }

    $isServer = ($nodeType -eq "first-server" -or $nodeType -eq "server")
    $order = $tierBaseOrder[$clusterTier] + $(if ($isServer) { 0 } else { 5 })
    $upDelay = $(if ($isServer) { 30 } else { 60 })

    return @{
        Order   = $order
        UpDelay = $upDelay
    }
}

function Get-Rke2AgedNodes {
    <#
    .SYNOPSIS
    Get information on the VMs for the given cluster

    .DESCRIPTION
    Using the cluster name, retrieve the matching VMs and associated information

    .PARAMETER clusterName
    The name of the cluster, used to search VMs

    .EXAMPLE
    PS> Get-ClusterInfo -clusterName "test" -nodeType "server" 1
    #>
    param(
        [string] $clusterName,
        [int] $maxAgeDays = 25
    )

    $cutoffDate = [DateTime]::UtcNow.AddDays($maxAgeDays * -1)
    $nodeOutput = Invoke-K8CommandJson "get nodes" -clusterName $clusterName
    $oldNodes = $nodeOutput.Items | Where-Object { [DateTime]::Parse($_.metadata.creationTimeStamp) -lt $cutoffDate }
    return ($oldNodes | Foreach-Object { $_.metadata.name })
}

function Get-Rke2NodesToCycle {
    <#
    .SYNOPSIS
    Get the oldest N nodes that need cycling (controlled batch approach)

    .DESCRIPTION
    Returns the oldest nodes that exceed the age threshold, limited to MaxCount.
    This prevents cycling all nodes at once when the pipeline runs infrequently.

    .PARAMETER ClusterName
    The name of the cluster

    .PARAMETER NodeType
    Node type filter: "server", "agent", or "all"

    .PARAMETER MaxAgeDays
    Age threshold in days (nodes older than this are candidates)

    .PARAMETER MaxCount
    Maximum number of nodes to cycle per run (default: unlimited)

    .EXAMPLE
    # Get up to 2 oldest servers that are older than 14 days
    Get-Rke2NodesToCycle -ClusterName "nonprod" -NodeType "server" -MaxAgeDays 14 -MaxCount 2

    .EXAMPLE
    # Get up to 3 oldest agents
    Get-Rke2NodesToCycle -ClusterName "production" -NodeType "agent" -MaxAgeDays 14 -MaxCount 3
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [ValidateSet("server", "agent", "all")]
        [string]$NodeType,

        [int]$MaxAgeDays = 14,

        [int]$MaxCount = 0  # 0 = unlimited (cycle all aged nodes)
    )

    $cutoffDate = [DateTime]::UtcNow.AddDays($MaxAgeDays * -1)
    $nodeOutput = Invoke-K8CommandJson "get nodes -o json" -clusterName $ClusterName

    # Filter by age
    $agedNodes = $nodeOutput.items | Where-Object {
        [DateTime]::Parse($_.metadata.creationTimestamp) -lt $cutoffDate
    }

    # Filter by node type
    if ($NodeType -eq "server") {
        $agedNodes = $agedNodes | Where-Object {
            $_.metadata.labels."node-role.kubernetes.io/control-plane" -eq "true" -or
            $_.metadata.labels."node-role.kubernetes.io/master" -eq "true"
        }
    } elseif ($NodeType -eq "agent") {
        $agedNodes = $agedNodes | Where-Object {
            -not ($_.metadata.labels."node-role.kubernetes.io/control-plane" -eq "true" -or
                  $_.metadata.labels."node-role.kubernetes.io/master" -eq "true")
        }
    }

    # Sort by age (oldest first)
    $sortedNodes = $agedNodes | Sort-Object { [DateTime]::Parse($_.metadata.creationTimestamp) }

    # Limit to MaxCount if specified
    if ($MaxCount -gt 0) {
        $sortedNodes = $sortedNodes | Select-Object -First $MaxCount
    }

    # Return as custom objects with useful info
    $result = $sortedNodes | ForEach-Object {
        $creationTime = [DateTime]::Parse($_.metadata.creationTimestamp)
        $age = ([DateTime]::UtcNow - $creationTime).TotalDays

        [PSCustomObject]@{
            Name = $_.metadata.name
            Age = [Math]::Round($age, 1)
            CreationTime = $creationTime
            Status = $_.status.conditions | Where-Object { $_.type -eq "Ready" } | Select-Object -ExpandProperty status
            Roles = ($_.metadata.labels.Keys | Where-Object { $_ -like "node-role.kubernetes.io/*" } | ForEach-Object { $_.Split('/')[-1] }) -join ","
        }
    }

    return $result
}

function Get-Rke2NodeCurrentProxmoxHost {
    <#
    .SYNOPSIS
    Look up the Proxmox host a given RKE2 node VM currently lives on.

    .DESCRIPTION
    Used to pin a replacement node to the same Proxmox host as the node it is replacing,
    preserving distribution across hosts during cycling/replacement instead of letting
    capacity-based balancing place it elsewhere. Returns an empty string (rather than
    throwing) if the VM can't be found, so callers can fall back to normal balancing.

    .PARAMETER MachineName
    The RKE2 node / Proxmox VM name to look up.

    .EXAMPLE
    PS> Get-Rke2NodeCurrentProxmoxHost -MachineName "gk-test-srv-01a"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$MachineName
    )

    $vm = Get-PxVmByName -vmName $MachineName
    if ($null -eq $vm) {
        Write-Warning "Could not locate Proxmox VM for '$MachineName' - falling back to capacity-balanced placement for its replacement."
        return ""
    }
    return $vm.node
}

Function Get-Rke2NodeMachineName {
    <#
    .SYNOPSIS
    Create a Machine Name for the node

    .DESCRIPTION
    Create a Machine Name for the node        

    .PARAMETER clusterName
    The name of the cluster to be created.  This will be used in naming templates for VMs and DNS Entries (if using Unifi)

    .PARAMETER nodeType
    The Node type.  Allowed values are "agent", "server", or "first-server"

    .PARAMETER nodeNumber
    The number of the node to be using as hex in the machine name.

    .EXAMPLE
    PS> Get-Rke2NodeMachineName -clusterName "test" -nodeType "server" 1
    #>
    param (
        [string] $clusterName,
        [ValidateSet("first-server", "server", "agent")]
        [string] $nodeType,
        [int] $nodeNumber
    )
    
    $typeNotation = "srv";
    if ($nodeType -eq "agent") {
        $typeNotation = "agt"
    }
    $vmPrefix = Get-ClusterVmPrefix($clusterName)
    return [string]::Format("{0}-{1}-{2:x3}", $vmPrefix, $typeNotation, $nodeNumber)
}

function Get-ClusterVmPrefix {
    param (
        [string] $clusterName
    )
    $rke2Settings = Get-PxRke2Settings
    return "{0}-{1}" -f $rke2Settings.nodePrefix, $clusterName
}

function Get-PxVmSettings {
    <#
    .SYNOPSIS
    Get the VM Settings for the given vmSize

    .DESCRIPTION
    Get the VM Settings for the given vmSize.  This will return a hashtable with the settings for the given vmSize.

    .PARAMETER vmSize
    The size of the VM to get settings for.  Valid values are "small", "med", "large".

    .EXAMPLE
    PS> Get-PxVmSettings -vmSize "med"
    #>
    param (
        [string] $vmSize = "med"
    )

    $cores = 2
    $memory = 8192

    if ($vmSize -eq "small") {
        $cores = 2
        $memory = 3072
    }

    if ($vmSize -eq "large") {
        $cores = 4
        $memory = 8192
    }

    return @{
        cores  = $cores
        memory = $memory
    }
}

Function Test-ClusterConnectionInfo {
    param (
        [string] $clusterName
    )
    $rke2Settings = Get-PxRke2Settings
    return Test-Path "$($rke2Settings.clusterStorage)/$clusterName/remote.yaml"
}

Function Test-ClusterInfo {
    param (
        [string] $clusterName
    )
    $rke2Settings = Get-PxRke2Settings
    return Test-Path "$($rke2Settings.clusterStorage)/$clusterName/info.json"
}


Function Invoke-K8Command {
    [CmdletBinding()]
    param (
        [string] $command,
        [string] $clusterName
    )

    if (-not (Test-ClusterConnectionInfo -clusterName $clusterName)) {
        Write-Error "Cluster $clusterName does not exist or is not configured."
        return;
    }

    $rke2Settings = Get-PxRke2Settings
    return Invoke-Expression "kubectl --kubeconfig `"$($rke2Settings.clusterStorage)/$clusterName/remote.yaml`" $($command)"
}

Function Invoke-K8CommandJson {
    [CmdletBinding()]
    param (
        [string] $command,
        [string] $clusterName
    )

    if (-not (Test-ClusterConnectionInfo -clusterName $clusterName)) {
        Write-Error "Cluster $clusterName does not exist or is not configured."
        return;
    }

    $rke2Settings = Get-PxRke2Settings
    return Invoke-Expression "kubectl --kubeconfig `"$($rke2Settings.clusterStorage)/$clusterName/remote.yaml`" $($command) -o json | ConvertFrom-Json"
}

Function Get-PxRke2Settings {
    <#
    .SYNOPSIS
    Get settings used for Rke2 Provisioning Module

    .DESCRIPTION
    Retrieve settings used for Rke2 Provisioning Module.  If set, these settings are stored in your environment variables.

    .EXAMPLE
    PS> Get-PxRke2Settings
    #>
    param ()

    if ($null -ne $Script:px_rke2Settings) {
        return $Script:px_rke2Settings
    }

    $Script:px_rke2Settings = Get-PxRke2SettingsFromEnvironment

    return $Script:px_rke2Settings
}

Function Set-PxRke2Settings {
    param (
        $nodePrefix,
        $clusterStorage,
        $secretsVariableFile,
        $baseVmcxPath,
        $hostTemplates,
        $hostStoragePools,
        $baseVmUsername,
        $baseVmPassword,
        $minVmId,
        $maxVmId,
        $clusterNode,
        $clusterNodeStorage
    )

    if ($null -ne $clusterStorage -and -not (Test-Path $clusterStorage)) {
        Write-Error "Invalid Cluster Storage Path $clusterStorage. Skipping this setting; all other settings will still be applied."
        $clusterStorage = $null
    }

    if ($null -ne $secretsVariableFile -and -not (Test-Path $secretsVariableFile)) {
        Write-Error "Invalid Secrets Path $secretsVariableFile. Skipping this setting; all other settings will still be applied."
        $secretsVariableFile = $null
    }

    if ($null -ne $clusterStorage) {
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_CLUSTER_STORAGE', "$clusterStorage", [System.EnvironmentVariableTarget]::User)
        $env:RKE2_PROVISION_CLUSTER_STORAGE = "$clusterStorage"
    }

    if ($null -ne $secretsVariableFile) {
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_SECRETS_FILE', "$secretsVariableFile", [System.EnvironmentVariableTarget]::User)
        $env:RKE2_PROVISION_SECRETS_FILE = "$secretsVariableFile"
    }

    if ($null -ne $nodePrefix) {
        $env:RKE2_PROVISION_NODE_PREFIX = "$nodePrefix"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_NODE_PREFIX', "$nodePrefix", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $hostTemplates) {
        # Accept either a hashtable or a JSON string; persist as JSON.
        $hostTemplatesJson = if ($hostTemplates -is [string]) { $hostTemplates } else { $hostTemplates | ConvertTo-Json -Compress }
        $env:RKE2_PROVISION_HOST_TEMPLATES = "$hostTemplatesJson"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_HOST_TEMPLATES', "$hostTemplatesJson", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $hostStoragePools) {
        # Accept either a hashtable of node -> pool name list, or a JSON string; persist as JSON.
        $hostStoragePoolsJson = if ($hostStoragePools -is [string]) { $hostStoragePools } else { $hostStoragePools | ConvertTo-Json -Compress }
        $env:RKE2_PROVISION_HOST_STORAGE_POOLS = "$hostStoragePoolsJson"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_HOST_STORAGE_POOLS', "$hostStoragePoolsJson", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $baseVmUsername) {
        $env:RKE2_PROVISION_BASE_VM_USERNAME = "$baseVmUsername"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_BASE_VM_USERNAME', "$baseVmUsername", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $baseVmPassword) {
        $env:RKE2_PROVISION_BASE_VM_PASSWORD = "$baseVmPassword"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_BASE_VM_PASSWORD', "$baseVmPassword", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $minVmId) {
        $env:RKE2_PROVISION_MIN_VM_PX_ID = "$minVmId"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_MIN_VM_PX_ID', "$minVmId", [System.EnvironmentVariableTarget]::User)
    }
    
    if ($null -ne $maxVmId) {
        $env:RKE2_PROVISION_MAX_VM_PX_ID = "$maxVmId"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_MAX_VM_PX_ID', "$maxVmId", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $clusterNode) {
        $env:RKE2_PROVISION_CLUSTER_NODE = "$clusterNode"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_CLUSTER_NODE', "$clusterNode", [System.EnvironmentVariableTarget]::User)
    }

    if ($null -ne $clusterNodeStorage) {
        $env:RKE2_PROVISION_CLUSTER_NODE_STORAGE = "$clusterNodeStorage"
        [System.Environment]::SetEnvironmentVariable('RKE2_PROVISION_CLUSTER_NODE_STORAGE', "$clusterNodeStorage", [System.EnvironmentVariableTarget]::User)
    }

    $Script:px_rke2Settings = Get-PxRke2SettingsFromEnvironment
}

function Export-PxProvisioningSettings {
    <#
    .SYNOPSIS
    Save the current Proxmox connection and RKE2 provisioning settings to a JSON file.

    .DESCRIPTION
    Captures Get-ProxmoxSettings (Proxmox host/API token) and Get-PxRke2Settings
    (node prefix, cluster storage, host/template map, VM id range, etc.) into a single
    JSON file, so a whole cluster's configuration can be swapped in later with
    Import-PxProvisioningSettings instead of re-entering every value by hand.

    .PARAMETER Path
    File path to write the JSON settings to.

    .EXAMPLE
    PS> Export-PxProvisioningSettings -Path .\settings\gcluster.json

    .EXAMPLE
    PS> Export-PxProvisioningSettings -Path .\settings\pmxblue.json
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    Import-Module ./Proxmox-Wrapper.psm1 -Force

    $settings = @{
        proxmox = Get-ProxmoxSettings
        rke2    = Get-PxRke2Settings
    }

    $settings | ConvertTo-Json -Depth 5 | Set-Content -Path $Path
    Write-Host "Saved provisioning settings to $Path"
}

function Import-PxProvisioningSettings {
    <#
    .SYNOPSIS
    Load Proxmox connection and RKE2 provisioning settings from a JSON file.

    .DESCRIPTION
    Reads a JSON file previously written by Export-PxProvisioningSettings and applies it
    via Set-ProxmoxSettings and Set-PxRke2Settings, updating both the current session and
    the persisted user environment variables. Use this to flip between cluster
    configurations (e.g. the existing cluster vs. gcluster).

    .PARAMETER Path
    File path to read the JSON settings from.

    .EXAMPLE
    PS> Import-PxProvisioningSettings -Path .\settings\gcluster.json
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    if (-not (Test-Path $Path)) {
        Write-Error "Settings file not found: $Path"
        return
    }

    Import-Module ./Proxmox-Wrapper.psm1 -Force

    $settings = Get-Content -Raw -Path $Path | ConvertFrom-Json

    Set-ProxmoxSettings -hostsAndPorts $settings.proxmox.hostsAndPorts -apiToken $settings.proxmox.apiToken

    Set-PxRke2Settings `
        -nodePrefix $settings.rke2.nodePrefix `
        -clusterStorage $settings.rke2.clusterStorage `
        -secretsVariableFile $settings.rke2.secretsVariableFile `
        -hostTemplates ($settings.rke2.hostTemplates | ConvertTo-Json -Compress) `
        -hostStoragePools ($settings.rke2.hostStoragePools | ConvertTo-Json -Compress) `
        -baseVmUsername $settings.rke2.baseVmUsername `
        -baseVmPassword $settings.rke2.baseVmPassword `
        -minVmId $settings.rke2.minVmId `
        -maxVmId $settings.rke2.maxVmId `
        -clusterNode $settings.rke2.clusterNode `
        -clusterNodeStorage $settings.rke2.clusterNodeStorage

    # Discard the cached settings so the next Get-PxRke2Settings call re-reads the
    # environment variables Set-PxRke2Settings just wrote, rather than a stale copy.
    $Script:px_rke2Settings = $null

    Write-Host "Loaded provisioning settings from $Path and applied them to the current session."
}

function Get-PxRke2SettingsFromEnvironment {

    $nodePrefix = $env:RKE2_PROVISION_NODE_PREFIX
    if ([string]::IsNullOrWhiteSpace($nodePrefix)) {
        $nodePrefix = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_NODE_PREFIX', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($nodePrefix)) {
        $nodePrefix = "rke"
    }

    $clusterStorage = $env:RKE2_PROVISION_CLUSTER_STORAGE
    if ([string]::IsNullOrWhiteSpace($clusterStorage)) {
        $clusterStorage = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_CLUSTER_STORAGE', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($clusterStorage)) {
        $clusterStorage = Resolve-Path "./rke2-servers"
    }

    $secretsVariableFile = $env:RKE2_PROVISION_SECRETS_FILE
    if ([string]::IsNullOrWhiteSpace($secretsVariableFile)) {
        $secretsVariableFile = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_SECRETS_FILE', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($secretsVariableFile)) {
        $secretsVariableFile = Resolve-Path "./rke2-servers/secrets.pkrvars.hcl"
    }

    $baseVmUserName = $env:RKE2_PROVISION_BASE_VM_USERNAME
    if ([string]::IsNullOrWhiteSpace($baseVmUserName)) {
        $baseVmUserName = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_BASE_VM_USERNAME', [System.EnvironmentVariableTarget]::User)
    }

    $baseVmPassword = $env:RKE2_PROVISION_BASE_VM_PASSWORD
    if ([string]::IsNullOrWhiteSpace($baseVmPassword)) {
        $baseVmPassword = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_BASE_VM_PASSWORD', [System.EnvironmentVariableTarget]::User)
    }

    $minVmId = $env:RKE2_PROVISION_MIN_VM_PX_ID
    if ([string]::IsNullOrWhiteSpace($minVmId)) {
        $minVmId = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_MIN_VM_PX_ID', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($minVmId)) {
        $minVmId = "200"
    }

    $maxVmId = $env:RKE2_PROVISION_MAX_VM_PX_ID
    if ([string]::IsNullOrWhiteSpace($maxVmId)) {
        $maxVmId = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_MAX_VM_PX_ID', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($maxVmId)) {
        $maxVmId = "299"
    }

    $clusterNode = $env:RKE2_PROVISION_CLUSTER_NODE
    if ([string]::IsNullOrWhiteSpace($clusterNode)) {
        $clusterNode = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_CLUSTER_NODE', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($clusterNode)) {
        $clusterNode = "pxhp"
    }

    $clusterNodeStorage = $env:RKE2_PROVISION_CLUSTER_NODE_STORAGE
    if ([string]::IsNullOrWhiteSpace($clusterNodeStorage)) {
        $clusterNodeStorage = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_CLUSTER_NODE_STORAGE', [System.EnvironmentVariableTarget]::User)
    }
    if ([string]::IsNullOrWhiteSpace($clusterNodeStorage)) {
        $clusterNodeStorage = "vmthin"
    }

    # Parse per-host templates from JSON environment variable.
    # Maps each participating Proxmox host to its own template VM ID. The keys define which
    # hosts participate in capacity-based balancing; the values are the template to clone on
    # that host (templates cannot be cloned across hosts on local storage, and VM IDs are
    # unique cluster-wide, so each host needs its own template VM ID).
    # Example: {"pxhp": 999, "pmxdell": 998}
    $hostTemplatesJson = $env:RKE2_PROVISION_HOST_TEMPLATES
    if ([string]::IsNullOrWhiteSpace($hostTemplatesJson)) {
        $hostTemplatesJson = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_HOST_TEMPLATES', [System.EnvironmentVariableTarget]::User)
    }

    $hostTemplates = $null
    if (-not [string]::IsNullOrWhiteSpace($hostTemplatesJson)) {
        try {
            $hostTemplates = $hostTemplatesJson | ConvertFrom-Json -AsHashtable
        }
        catch {
            Write-Warning "Failed to parse RKE2_PROVISION_HOST_TEMPLATES: $_. Falling back to single configured host."
            $hostTemplates = $null
        }
    }

    # If no host-template map specified, default to a single host with no template configured.
    # New-PxRke2ClusterNode will hard-fail with guidance if the template ID is missing.
    if ($null -eq $hostTemplates -or $hostTemplates.Count -eq 0) {
        $hostTemplates = @{ "$clusterNode" = 0 }
    }

    # Parse per-host storage pool lists from JSON environment variable.
    # Maps each participating Proxmox host to the list of storage pools eligible for balancing
    # on that host. Needed because pool layout varies per node/cluster (e.g. some nodes only
    # have "local-lvm" as real VM storage, while Get-BalancedStoragePool's auto-discovery
    # unconditionally excludes "local-lvm" as reserved system storage).
    # Example: {"pmxblack": ["local-lvm"], "pmxblue": ["local-lvm"]}
    $hostStoragePoolsJson = $env:RKE2_PROVISION_HOST_STORAGE_POOLS
    if ([string]::IsNullOrWhiteSpace($hostStoragePoolsJson)) {
        $hostStoragePoolsJson = [System.Environment]::GetEnvironmentVariable('RKE2_PROVISION_HOST_STORAGE_POOLS', [System.EnvironmentVariableTarget]::User)
    }

    $hostStoragePools = $null
    if (-not [string]::IsNullOrWhiteSpace($hostStoragePoolsJson)) {
        try {
            $hostStoragePools = $hostStoragePoolsJson | ConvertFrom-Json -AsHashtable
        }
        catch {
            Write-Warning "Failed to parse RKE2_PROVISION_HOST_STORAGE_POOLS: $_. Falling back to auto-discovery."
            $hostStoragePools = $null
        }
    }

    if ($null -eq $hostStoragePools) {
        $hostStoragePools = @{}
    }

    return @{
        nodePrefix          = "$nodePrefix"
        clusterStorage      = "$clusterStorage"
        secretsVariableFile = "$secretsVariableFile"
        baseVmUsername      = "$baseVmUsername"
        baseVmPassword      = "$baseVmPassword"
        minVmId             = "$minVmId"
        maxVmId             = "$maxVmId"
        clusterNode         = "$clusterNode"
        clusterNodeStorage  = "$clusterNodeStorage"
        hostTemplates       = $hostTemplates
        hostStoragePools    = $hostStoragePools
    }
}

function Wait-K8NodeReady {
    <#
    .SYNOPSIS
    Wait for a Kubernetes node to reach Ready status

    .DESCRIPTION
    Polls the Kubernetes API until the specified node reaches Ready status,
    or until the timeout is reached

    .PARAMETER NodeName
    The name of the node to wait for

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER TimeoutSeconds
    Maximum time to wait for node to be ready (default: 600 seconds / 10 minutes)

    .PARAMETER PollIntervalSeconds
    How often to check node status (default: 15 seconds)

    .EXAMPLE
    PS> Wait-K8NodeReady -NodeName "test-agent-001" -ClusterName "test" -TimeoutSeconds 600
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$NodeName,

        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [int]$TimeoutSeconds = 600,

        [int]$PollIntervalSeconds = 15
    )

    $startTime = Get-Date
    $timeoutTime = $startTime.AddSeconds($TimeoutSeconds)

    Write-Host "Waiting for node $NodeName to be ready..." -NoNewline

    while ((Get-Date) -lt $timeoutTime) {
        try {
            $node = Invoke-K8CommandJson "get node $NodeName" -clusterName $ClusterName

            $conditions = $node.status.conditions
            $readyCondition = $conditions | Where-Object { $_.type -eq "Ready" }

            if ($readyCondition.status -eq "True") {
                $elapsed = [Math]::Round(((Get-Date) - $startTime).TotalSeconds, 1)
                Write-Host "ready ($elapsed seconds)"
                return $true
            }

            Write-Host "." -NoNewline
        }
        catch {
            Write-Verbose "Node not found yet: $_"
            Write-Host "." -NoNewline
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }

    Write-Host "timeout"
    Write-Error "Node $NodeName did not become ready within $TimeoutSeconds seconds"
    return $false
}

function Start-Rke2OnNode {
    <#
    .SYNOPSIS
    Enable and start rke2 on a freshly built node through the QEMU guest agent.

    .DESCRIPTION
    The install scripts leave rke2-agent (and rke2-server on joining servers) disabled so nothing
    pulls images during the build's forced power cycles. Call this once after
    Invoke-PxVmHardwareCleanup. Returns $true when the service was enabled and started.

    .PARAMETER nodeType
    "agent" or "server" (a joining server). Not used for the first server.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$vmId,
        [Parameter(Mandatory = $true)]
        [string]$pxNode,
        [Parameter(Mandatory = $true)]
        [ValidateSet("agent", "server")]
        [string]$nodeType
    )

    $service = "rke2-$nodeType.service"

    if (-not (Wait-QemuAgent -vmId $vmId -pxNode $pxNode)) {
        return $false
    }

    Write-Host "Enabling and starting $service on VM $vmId..."
    $result = Invoke-PxVmGuestCommand -vmId $vmId -pxNode $pxNode -command @("systemctl", "enable", "--now", $service) -timeoutSeconds 600
    if ($null -eq $result -or $result.ExitCode -ne 0) {
        Write-Error "Failed to start ${service}: $($result.Stderr)"
        return $false
    }
    return $true
}

function Complete-Rke2NodeProvisioning {
    <#
    .SYNOPSIS
    Remove the provisioning-time scheduling taint from a freshly built node.

    .DESCRIPTION
    New-Rke2AgentConfig/New-Rke2ServerConfig apply $script:Rke2ProvisioningTaint so the node
    joins the cluster unschedulable, keeping DaemonSet pods (and their image pulls) off it while
    Invoke-PxVmHardwareCleanup is still power-cycling the VM to detach install media. Once that
    cleanup is done, this is the signal that it's safe to let real workloads land - call it
    exactly once, right after Invoke-PxVmHardwareCleanup returns.

    Waits for the node to be Ready before untainting, since kubectl taint fails if the node
    hasn't registered with the API server yet after the hardware-cleanup reboot.

    .PARAMETER MachineName
    The node name to untaint (matches the k8s Node object name).

    .PARAMETER ClusterName
    The cluster the node belongs to.

    .EXAMPLE
    PS> Complete-Rke2NodeProvisioning -MachineName "gk-internal-agt-0d9" -ClusterName "internal"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$MachineName,

        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    if (-not (Wait-K8NodeReady -NodeName $MachineName -ClusterName $ClusterName)) {
        Write-Error "Node $MachineName never became Ready; leaving provisioning taint in place. Remove it manually once the node is healthy: kubectl taint node $MachineName $($script:Rke2ProvisioningTaint)-"
        return $false
    }

    Write-Host "Removing provisioning taint from $MachineName..."
    Invoke-K8Command "taint node $MachineName $($script:Rke2ProvisioningTaint)-" -clusterName $ClusterName | Out-Host
    return $true
}

function Wait-AllAgentsReady {
    <#
    .SYNOPSIS
    Wait for all agent nodes in a cluster to be ready

    .DESCRIPTION
    Checks all agent nodes in the cluster and waits for them to reach Ready status

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER TimeoutMinutes
    Maximum time to wait in minutes (default: 5 minutes)

    .EXAMPLE
    PS> Wait-AllAgentsReady -ClusterName "production" -TimeoutMinutes 10
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [int]$TimeoutMinutes = 5
    )

    $startTime = Get-Date
    $timeoutTime = $startTime.AddMinutes($TimeoutMinutes)

    Write-Host "Waiting for all agents to be ready..."

    while ((Get-Date) -lt $timeoutTime) {
        try {
            $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

            $agentNodes = $nodes.items | Where-Object {
                $roles = $_.metadata.labels.'kubernetes.io/role'
                $roles -eq "agent" -or $roles -eq "worker" -or $null -eq $roles
            }

            $notReadyAgents = $agentNodes | Where-Object {
                $conditions = $_.status.conditions
                $readyCondition = $conditions | Where-Object { $_.type -eq "Ready" }
                $readyCondition.status -ne "True"
            }

            if ($notReadyAgents.Count -eq 0) {
                $elapsed = [Math]::Round(((Get-Date) - $startTime).TotalSeconds, 1)
                Write-Host "All agents ready ($elapsed seconds)"
                return $true
            }

            Write-Host "Waiting for $($notReadyAgents.Count) agents to be ready..."
            Start-Sleep -Seconds 15
        }
        catch {
            Write-Warning "Error checking agent status: $_"
            Start-Sleep -Seconds 15
        }
    }

    Write-Error "Not all agents became ready within $TimeoutMinutes minutes"
    return $false
}

function Get-UnhealthyPods {
    <#
    .SYNOPSIS
    Get all pods that are not in Running or Succeeded state

    .DESCRIPTION
    Queries all pods in the cluster and returns those that are unhealthy
    (not Running or Succeeded)

    .PARAMETER ClusterName
    The cluster name

    .EXAMPLE
    PS> Get-UnhealthyPods -ClusterName "production"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    try {
        $pods = Invoke-K8CommandJson "get pods --all-namespaces" -clusterName $ClusterName

        $unhealthyPods = $pods.items | Where-Object {
            $phase = $_.status.phase
            $phase -ne "Running" -and $phase -ne "Succeeded"
        }

        return $unhealthyPods | Select-Object `
            @{N="Namespace";E={$_.metadata.namespace}},
            @{N="Name";E={$_.metadata.name}},
            @{N="Phase";E={$_.status.phase}},
            @{N="Reason";E={$_.status.reason}},
            @{N="Message";E={$_.status.message}}
    }
    catch {
        Write-Warning "Failed to get unhealthy pods: $_"
        return @()
    }
}

function Test-ClusterHealth {
    <#
    .SYNOPSIS
    Perform basic health check on the cluster

    .DESCRIPTION
    Checks cluster connectivity, node health, and pod health

    .PARAMETER ClusterName
    The cluster name

    .EXAMPLE
    PS> Test-ClusterHealth -ClusterName "production"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    Write-Host "Performing cluster health check for: $ClusterName"

    # Check cluster connectivity
    try {
        Invoke-K8Command "cluster-info" -clusterName $ClusterName | Out-Null
        Write-Host "  Cluster connectivity: OK"
    }
    catch {
        Write-Error "  Cluster connectivity: FAILED - $_"
        return $false
    }

    # Check node status
    try {
        $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

        $notReadyNodes = $nodes.items | Where-Object {
            $conditions = $_.status.conditions
            $readyCondition = $conditions | Where-Object { $_.type -eq "Ready" }
            $readyCondition.status -ne "True"
        }

        if ($notReadyNodes.Count -gt 0) {
            Write-Warning "  Nodes not ready: $($notReadyNodes.Count)"
            foreach ($node in $notReadyNodes) {
                Write-Warning "    - $($node.metadata.name)"
            }
        }
        else {
            Write-Host "  All nodes ready: $($nodes.items.Count) nodes"
        }
    }
    catch {
        Write-Error "  Node status check: FAILED - $_"
        return $false
    }

    # Check for unhealthy pods
    $unhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName

    if ($unhealthyPods.Count -gt 0) {
        Write-Warning "  Unhealthy pods found: $($unhealthyPods.Count)"
        if ($unhealthyPods.Count -le 10) {
            foreach ($pod in $unhealthyPods) {
                Write-Warning "    - $($pod.Namespace)/$($pod.Name): $($pod.Phase)"
            }
        }
    }
    else {
        Write-Host "  Pod health: OK"
    }

    Write-Host "Cluster health check completed"
    return $true
}

function Test-EtcdClusterHealth {
    <#
    .SYNOPSIS
    Check etcd cluster health for RKE2 server nodes

    .DESCRIPTION
    Verifies that the etcd cluster is healthy and has proper quorum

    .PARAMETER ClusterName
    The cluster name

    .EXAMPLE
    PS> Test-EtcdClusterHealth -ClusterName "production"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    Write-Host "Checking etcd cluster health..."

    try {
        # Get server nodes
        $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

        $serverNodes = $nodes.items | Where-Object {
            $labels = $_.metadata.labels
            $labels.'node-role.kubernetes.io/control-plane' -eq "true" -or
            $labels.'node-role.kubernetes.io/master' -eq "true" -or
            $labels.'kubernetes.io/role' -eq "server"
        }

        $serverCount = $serverNodes.Count
        Write-Host "  Server nodes found: $serverCount"

        if ($serverCount -lt 1) {
            Write-Error "  No server nodes found"
            return $false
        }

        if ($serverCount -lt 3) {
            Write-Warning "  Less than 3 server nodes - cluster does not have high availability"
        }

        # Check if all server nodes are ready
        $notReadyServers = $serverNodes | Where-Object {
            $conditions = $_.status.conditions
            $readyCondition = $conditions | Where-Object { $_.type -eq "Ready" }
            $readyCondition.status -ne "True"
        }

        if ($notReadyServers.Count -gt 0) {
            Write-Error "  Server nodes not ready: $($notReadyServers.Count)"
            foreach ($server in $notReadyServers) {
                Write-Error "    - $($server.metadata.name)"
            }
            return $false
        }

        Write-Host "  All server nodes are ready"
        Write-Host "  Etcd cluster health: OK"
        return $true
    }
    catch {
        Write-Error "  Etcd health check failed: $_"
        return $false
    }
}

function Get-ProxmoxStorageCapacity {
    <#
    .SYNOPSIS
    Get storage capacity information from Proxmox

    .DESCRIPTION
    Queries Proxmox for storage capacity metrics including total, used, and available space

    .PARAMETER ProxmoxNode
    The Proxmox node name

    .PARAMETER StorageName
    The storage pool name

    .EXAMPLE
    PS> Get-ProxmoxStorageCapacity -ProxmoxNode "pxhp" -StorageName "vmthin"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProxmoxNode,

        [Parameter(Mandatory = $true)]
        [string]$StorageName
    )

    try {
        $ticket = Invoke-ProxmoxLogin

        # First, check if storage is active on this node
        $allStorage = Get-PveNodesStorage -PveTicket $ticket -Node $ProxmoxNode

        if ($allStorage.IsSuccessStatusCode -and $allStorage.Response.data) {
            $storageInfo = $allStorage.Response.data | Where-Object { $_.storage -eq $StorageName }

            if ($null -eq $storageInfo) {
                Write-Warning "Storage '$StorageName' not found on node '$ProxmoxNode'"
                return @{ Success = $false; Error = "Storage not found on node" }
            }

            # Check if storage is active/enabled
            if ($storageInfo.active -eq 0 -and $storageInfo.enabled -eq 0) {
                Write-Warning "Storage '$StorageName' is not active on node '$ProxmoxNode' (active: $($storageInfo.active), enabled: $($storageInfo.enabled))"
                return @{ Success = $false; Error = "Storage is not active or enabled on this node" }
            }
        }

        # Now get detailed storage status
        $storageStatus = Get-PveNodesStorageStatus -PveTicket $ticket -Node $ProxmoxNode -Storage $StorageName

        Write-Verbose "API Response Status: $($storageStatus.IsSuccessStatusCode)"

        if ($storageStatus.IsSuccessStatusCode) {
            $data = $storageStatus.Response.data

            Write-Verbose "Response data: $($data | ConvertTo-Json -Depth 3 -Compress)"

            $total = $data.total
            $used = $data.used
            $available = $data.avail

            Write-Verbose "Extracted values - Total: $total, Used: $used, Available: $available"

            # Check if storage is reporting zero capacity (inactive or unmounted)
            if ($total -eq 0 -and $used -eq 0 -and $available -eq 0) {
                Write-Warning "Storage '$StorageName' is reporting zero capacity (may be inactive or unmounted)"
                Write-Verbose "Storage type: $($data.type), Active: $($data.active), Enabled: $($data.enabled)"
                return @{ Success = $false; Error = "Storage is reporting zero capacity (inactive or unmounted)" }
            }

            # Check if values are null
            if ($null -eq $total -or $null -eq $used -or $null -eq $available) {
                Write-Warning "One or more storage values are null. Total: $total, Used: $used, Available: $available"
                return @{ Success = $false; Error = "Storage values are null or missing" }
            }

            if ($total -gt 0) {
                $usedPercent = ($used / $total) * 100
                $freePercent = 100 - $usedPercent

                return @{
                    StorageName = $StorageName
                    Node = $ProxmoxNode
                    TotalBytes = $total
                    UsedBytes = $used
                    AvailableBytes = $available
                    TotalGB = [Math]::Round($total / 1GB, 2)
                    UsedGB = [Math]::Round($used / 1GB, 2)
                    AvailableGB = [Math]::Round($available / 1GB, 2)
                    UsedPercent = [Math]::Round($usedPercent, 2)
                    FreePercent = [Math]::Round($freePercent, 2)
                    Success = $true
                }
            }
            else {
                Write-Warning "Storage total is 0 or invalid. Total: $total"
                return @{ Success = $false; Error = "Invalid storage capacity data - total is 0" }
            }
        }
        else {
            Write-Warning "Failed to retrieve storage status from Proxmox"
            Write-Warning "Status Code: $($storageStatus.StatusCode)"
            return @{ Success = $false; Error = "Proxmox API call failed: $($storageStatus.ReasonPhrase)" }
        }
    }
    catch {
        Write-Warning "Error getting storage capacity: $_"
        return @{ Success = $false; Error = $_.Exception.Message }
    }
}

function Test-ClusterReadyForCycling {
    <#
    .SYNOPSIS
    Pre-flight validation before starting cluster cycling

    .DESCRIPTION
    Performs comprehensive checks to ensure the cluster is healthy and ready
    for node cycling operations. This includes node counts, cluster health,
    storage capacity, and dependency availability.

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER MinServerCount
    Minimum number of server nodes required (default: 3)

    .PARAMETER MinAgentCount
    Minimum number of agent nodes required (default: 3)

    .PARAMETER MinStoragePercentFree
    Minimum free storage percentage on Proxmox (default: 25%)

    .PARAMETER CheckUnifiApi
    Whether to check Unifi API availability (default: true)

    .EXAMPLE
    PS> Test-ClusterReadyForCycling -ClusterName "production" -MinServerCount 3 -MinAgentCount 3
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [int]$MinServerCount = 3,

        [int]$MinAgentCount = 3,

        [int]$MinStoragePercentFree = 25,

        [bool]$CheckUnifiApi = $true
    )

    Write-Host "=== Pre-Flight Validation for Cluster Cycling: $ClusterName ==="
    $allChecksPassed = $true

    # 1. Verify cluster connectivity
    Write-Host "`n1. Checking cluster connectivity..."
    try {
        Invoke-K8Command "cluster-info" -clusterName $ClusterName | Out-Null
        Write-Host "   PASS: Cluster is accessible"
    }
    catch {
        Write-Error "   FAIL: Cannot connect to cluster - $_"
        $allChecksPassed = $false
    }

    # 2. Check cluster node count meets minimum
    Write-Host "`n2. Checking node counts..."
    try {
        $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

        $serverNodes = $nodes.items | Where-Object {
            $labels = $_.metadata.labels
            $labels.'node-role.kubernetes.io/control-plane' -eq "true" -or
            $labels.'node-role.kubernetes.io/master' -eq "true" -or
            $labels.'kubernetes.io/role' -eq "server"
        }

        $agentNodes = $nodes.items | Where-Object {
            $labels = $_.metadata.labels
            $roles = $labels.'kubernetes.io/role'
            $roles -eq "agent" -or $roles -eq "worker" -or $null -eq $roles
        }

        $serverCount = $serverNodes.Count
        $agentCount = $agentNodes.Count

        Write-Host "   Server nodes: $serverCount (minimum: $MinServerCount)"
        Write-Host "   Agent nodes: $agentCount (minimum: $MinAgentCount)"

        if ($serverCount -lt $MinServerCount) {
            Write-Error "   FAIL: Not enough server nodes"
            $allChecksPassed = $false
        }
        else {
            Write-Host "   PASS: Sufficient server nodes"
        }

        if ($agentCount -lt $MinAgentCount) {
            Write-Error "   FAIL: Not enough agent nodes"
            $allChecksPassed = $false
        }
        else {
            Write-Host "   PASS: Sufficient agent nodes"
        }
    }
    catch {
        Write-Error "   FAIL: Could not check node counts - $_"
        $allChecksPassed = $false
    }

    # 3. Validate no pending node drains
    Write-Host "`n3. Checking for cordoned nodes..."
    try {
        $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

        $cordonedNodes = $nodes.items | Where-Object {
            $_.spec.unschedulable -eq $true
        }

        if ($cordonedNodes.Count -gt 0) {
            Write-Warning "   WARNING: $($cordonedNodes.Count) cordoned nodes found:"
            foreach ($node in $cordonedNodes) {
                Write-Warning "     - $($node.metadata.name)"
            }
            Write-Warning "   These nodes may be in the middle of draining"
        }
        else {
            Write-Host "   PASS: No cordoned nodes"
        }
    }
    catch {
        Write-Warning "   Could not check for cordoned nodes: $_"
    }

    # 4. Check Proxmox storage capacity across all cluster nodes
    Write-Host "`n4. Checking Proxmox storage capacity across cluster nodes..."
    try {
        $rke2Settings = Get-PxRke2Settings
        $ticket = Invoke-ProxmoxLogin

        # Get all participating hosts from the host-template configuration
        $nodesToCheck = $rke2Settings.hostTemplates.Keys
        Write-Host "   Checking $($nodesToCheck.Count) Proxmox node(s): $($nodesToCheck -join ', ')"

        $clusterWideAllStorageLowOnSpace = $true
        $clusterWideTotalCapacity = 0
        $clusterWideTotalUsed = 0
        $clusterWideTotalAvailable = 0

        foreach ($pxNode in $nodesToCheck) {
            Write-Host "`n   === Node: $pxNode ==="

            # Get all available lvmthin storage pools on this node
            $allStorage = Get-PveNodesStorage -PveTicket $ticket -Node $pxNode

            if ($allStorage.IsSuccessStatusCode -and $allStorage.Response.data) {
                # Filter for lvmthin storage that supports images and is active
                # Exclude 'local-lvm' as it's reserved for Proxmox system data
                $lvmthinPools = $allStorage.Response.data | Where-Object {
                    $_.type -eq 'lvmthin' -and
                    $_.storage -ne 'local-lvm' -and
                    ($_.content -split ',' -contains 'images') -and
                    ($_.active -eq 1 -or $_.enabled -eq 1)
                }

                if ($lvmthinPools.Count -eq 0) {
                    Write-Warning "   WARNING: No active lvmthin storage pools found on $pxNode"
                }
                else {
                    Write-Host "   Found $($lvmthinPools.Count) active lvmthin storage pool(s)"

                    $nodeHasSufficientStorage = $false
                    $nodeTotalCapacity = 0
                    $nodeTotalUsed = 0
                    $nodeTotalAvailable = 0

                    foreach ($pool in $lvmthinPools) {
                        $storageInfo = Get-ProxmoxStorageCapacity -ProxmoxNode $pxNode -StorageName $pool.storage

                        if ($storageInfo.Success) {
                            Write-Host "`n   Storage: $($pool.storage) on $pxNode"
                            Write-Host "     Total: $($storageInfo.TotalGB) GB"
                            Write-Host "     Used: $($storageInfo.UsedGB) GB ($($storageInfo.UsedPercent)%)"
                            Write-Host "     Available: $($storageInfo.AvailableGB) GB ($($storageInfo.FreePercent)% free)"

                            $nodeTotalCapacity += $storageInfo.TotalBytes
                            $nodeTotalUsed += $storageInfo.UsedBytes
                            $nodeTotalAvailable += $storageInfo.AvailableBytes

                            $clusterWideTotalCapacity += $storageInfo.TotalBytes
                            $clusterWideTotalUsed += $storageInfo.UsedBytes
                            $clusterWideTotalAvailable += $storageInfo.AvailableBytes

                            if ($storageInfo.FreePercent -ge $MinStoragePercentFree) {
                                $nodeHasSufficientStorage = $true
                                $clusterWideAllStorageLowOnSpace = $false
                                Write-Host "     PASS: Sufficient space available"
                            }
                            else {
                                Write-Warning "     WARNING: Storage free ($($storageInfo.FreePercent)%) below minimum ($MinStoragePercentFree%)"
                            }
                        }
                        else {
                            Write-Warning "   Could not get capacity for $($pool.storage) on $pxNode : $($storageInfo.Error)"
                        }
                    }

                    # Show node aggregate capacity
                    if ($nodeTotalCapacity -gt 0) {
                        $nodeUsedPercent = [Math]::Round(($nodeTotalUsed / $nodeTotalCapacity) * 100, 2)
                        $nodeFreePercent = [Math]::Round(100 - $nodeUsedPercent, 2)

                        Write-Host "`n   Node $pxNode Aggregate:"
                        Write-Host "     Total: $([Math]::Round($nodeTotalCapacity / 1GB, 2)) GB"
                        Write-Host "     Used: $([Math]::Round($nodeTotalUsed / 1GB, 2)) GB ($nodeUsedPercent%)"
                        Write-Host "     Available: $([Math]::Round($nodeTotalAvailable / 1GB, 2)) GB ($nodeFreePercent% free)"

                        if ($nodeHasSufficientStorage) {
                            Write-Host "     Status: At least one storage pool has sufficient space"
                        }
                        else {
                            Write-Warning "     Status: All storage pools below minimum threshold"
                        }
                    }
                }
            }
            else {
                Write-Warning "   WARNING: Could not retrieve storage list from Proxmox for node $pxNode"
            }
        }

        # Show cluster-wide aggregate capacity
        if ($clusterWideTotalCapacity -gt 0) {
            $clusterUsedPercent = [Math]::Round(($clusterWideTotalUsed / $clusterWideTotalCapacity) * 100, 2)
            $clusterFreePercent = [Math]::Round(100 - $clusterUsedPercent, 2)

            Write-Host "`n   === Cluster-Wide Storage Summary ==="
            Write-Host "     Total: $([Math]::Round($clusterWideTotalCapacity / 1GB, 2)) GB"
            Write-Host "     Used: $([Math]::Round($clusterWideTotalUsed / 1GB, 2)) GB ($clusterUsedPercent%)"
            Write-Host "     Available: $([Math]::Round($clusterWideTotalAvailable / 1GB, 2)) GB ($clusterFreePercent% free)"
        }

        # Only fail if ALL storage pools across ALL nodes are low on space
        if ($clusterWideAllStorageLowOnSpace) {
            Write-Error "   FAIL: All storage pools across all nodes are below minimum threshold ($MinStoragePercentFree%)"
            $allChecksPassed = $false
        }
        else {
            Write-Host "`n   PASS: At least one storage pool has sufficient space across the cluster"
        }
    }
    catch {
        Write-Warning "   Could not check Proxmox storage: $_"
    }

    # 5. Verify Unifi API availability
    if ($CheckUnifiApi) {
        Write-Host "`n5. Checking Unifi API availability..."
        try {
            $unifiAvailable = Test-UnifiApiAvailable
            if ($unifiAvailable) {
                Write-Host "   PASS: Unifi API is available"
            }
            else {
                Write-Warning "   WARNING: Unifi API is not available"
                Write-Warning "   This may cause provisioning failures"
            }
        }
        catch {
            Write-Warning "   Could not check Unifi API: $_"
        }
    }

    # 6. Check for failed pods or unschedulable workloads
    Write-Host "`n6. Checking for unhealthy pods..."
    $unhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName

    if ($unhealthyPods.Count -gt 0) {
        Write-Warning "   WARNING: $($unhealthyPods.Count) unhealthy pods found"
        if ($unhealthyPods.Count -le 5) {
            foreach ($pod in $unhealthyPods) {
                Write-Warning "     - $($pod.Namespace)/$($pod.Name): $($pod.Phase)"
            }
        }
        Write-Warning "   Consider fixing these before cycling"
    }
    else {
        Write-Host "   PASS: All pods are healthy"
    }

    # 7. Validate etcd cluster health
    Write-Host "`n7. Checking etcd cluster health..."
    $etcdHealthy = Test-EtcdClusterHealth -ClusterName $ClusterName
    if ($etcdHealthy) {
        Write-Host "   PASS: Etcd cluster is healthy"
    }
    else {
        Write-Error "   FAIL: Etcd cluster is not healthy"
        $allChecksPassed = $false
    }

    # Summary
    Write-Host "`n=== Pre-Flight Validation Summary ==="
    if ($allChecksPassed) {
        Write-Host "PASS: Cluster is ready for cycling" -ForegroundColor Green
        return $true
    }
    else {
        Write-Error "FAIL: Cluster is NOT ready for cycling. Please address the failures above."
        return $false
    }
}

function Get-ClusterCyclingStatus {
    <#
    .SYNOPSIS
    Get comprehensive status of a cluster during cycling operations

    .DESCRIPTION
    Provides a detailed overview of cluster health, node status, pod health,
    and capacity metrics useful during cycling operations

    .PARAMETER ClusterName
    The cluster name

    .EXAMPLE
    PS> Get-ClusterCyclingStatus -ClusterName "production"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    Write-Host "=== Cluster Cycling Status: $ClusterName ==="

    # Node status
    Write-Host "`n--- Node Status ---"
    try {
        $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

        $nodeList = $nodes.items | Select-Object `
            @{N="Name";E={$_.metadata.name}},
            @{N="Status";E={
                $conditions = $_.status.conditions
                $readyCondition = $conditions | Where-Object { $_.type -eq "Ready" }
                if ($readyCondition.status -eq "True") { "Ready" } else { "NotReady" }
            }},
            @{N="Age";E={
                $created = [DateTime]::Parse($_.metadata.creationTimestamp)
                $age = (Get-Date) - $created
                "$([Math]::Floor($age.TotalDays))d"
            }},
            @{N="Roles";E={
                $labels = $_.metadata.labels
                if ($labels.'node-role.kubernetes.io/control-plane' -eq "true" -or
                    $labels.'node-role.kubernetes.io/master' -eq "true" -or
                    $labels.'kubernetes.io/role' -eq "server") {
                    "server"
                } else {
                    "agent"
                }
            }},
            @{N="Cordoned";E={ $_.spec.unschedulable -eq $true }}

        $nodeList | Format-Table -AutoSize
    }
    catch {
        Write-Error "Failed to get node status: $_"
    }

    # Pod health
    Write-Host "`n--- Pod Health ---"
    $unhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName

    Write-Host "Unhealthy Pods: $($unhealthyPods.Count)"
    if ($unhealthyPods.Count -gt 0 -and $unhealthyPods.Count -le 20) {
        $unhealthyPods | Format-Table Namespace, Name, Phase, Reason -AutoSize
    }

    # PodDisruptionBudgets
    Write-Host "`n--- PodDisruptionBudgets ---"
    try {
        $pdbs = Invoke-K8CommandJson "get pdb --all-namespaces" -clusterName $ClusterName

        $blockedPdbs = $pdbs.items | Where-Object { $_.status.disruptionsAllowed -eq 0 }
        Write-Host "PDBs with 0 disruptions allowed: $($blockedPdbs.Count)"

        if ($blockedPdbs.Count -gt 0 -and $blockedPdbs.Count -le 10) {
            $blockedPdbs | Select-Object `
                @{N="Namespace";E={$_.metadata.namespace}},
                @{N="Name";E={$_.metadata.name}},
                @{N="CurrentHealthy";E={$_.status.currentHealthy}},
                @{N="MinAvailable";E={$_.spec.minAvailable}},
                @{N="DisruptionsAllowed";E={$_.status.disruptionsAllowed}} |
                Format-Table -AutoSize
        }
    }
    catch {
        Write-Warning "Failed to get PDB status: $_"
    }

    # Cluster capacity
    Write-Host "`n--- Cluster Capacity ---"
    try {
        $nodes = Invoke-K8CommandJson "get nodes" -clusterName $ClusterName

        $totalCPU = 0
        $totalMemory = 0

        foreach ($node in $nodes.items) {
            $cpu = $node.status.allocatable.cpu -replace '[^0-9]', ''
            $memory = $node.status.allocatable.memory -replace '[^0-9]', ''

            if ($cpu) { $totalCPU += [int]$cpu }
            if ($memory) { $totalMemory += [long]$memory }
        }

        Write-Host "Total Allocatable CPU: $totalCPU cores"
        Write-Host "Total Allocatable Memory: $([Math]::Round($totalMemory / 1GB, 1)) GB"
    }
    catch {
        Write-Warning "Failed to calculate cluster capacity: $_"
    }

    # Recent events
    Write-Host "`n--- Recent Cluster Events (Last 10) ---"
    try {
        $events = Invoke-K8Command "get events --all-namespaces --sort-by=.lastTimestamp" -clusterName $ClusterName
        Write-Host $events
    }
    catch {
        Write-Warning "Failed to get recent events: $_"
    }

    Write-Host "`n=== End of Status Report ==="
}

function Get-DrainBlockersDiagnostics {
    <#
    .SYNOPSIS
    Diagnose why a node drain is stuck or failing

    .DESCRIPTION
    Provides detailed diagnostics for a node that is stuck draining, including
    pod status, PDB blockers, finalizers, and remediation suggestions

    .PARAMETER ClusterName
    The cluster name

    .PARAMETER NodeName
    The node name that is stuck draining

    .EXAMPLE
    PS> Get-DrainBlockersDiagnostics -ClusterName "production" -NodeName "prod-agent-001"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$NodeName
    )

    Write-Host "=== Drain Blockers Diagnostics: $NodeName ==="

    # Pods still on node
    Write-Host "`n--- Pods Remaining on Node ---"
    $pods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName
    Write-Host "Total pods remaining: $($pods.Count)"

    # Categorize by phase
    $podsByPhase = $pods | Group-Object Phase
    foreach ($group in $podsByPhase) {
        Write-Host "  $($group.Name): $($group.Count) pods"
    }

    # Check for pods in Terminating state
    $terminatingPods = $pods | Where-Object { $_.Phase -eq "Terminating" }
    if ($terminatingPods.Count -gt 0) {
        Write-Host "`n--- Terminating Pods (May Be Stuck) ---"
        foreach ($pod in $terminatingPods) {
            try {
                $podDetail = Invoke-K8CommandJson "get pod $($pod.Name) -n $($pod.Namespace)" -clusterName $ClusterName

                Write-Host "  Pod: $($pod.Namespace)/$($pod.Name)"
                Write-Host "    Deletion Timestamp: $($podDetail.metadata.deletionTimestamp)"
                Write-Host "    Grace Period: $($podDetail.metadata.deletionGracePeriodSeconds)s"

                if ($podDetail.metadata.finalizers -and $podDetail.metadata.finalizers.Count -gt 0) {
                    Write-Warning "    Finalizers: $($podDetail.metadata.finalizers -join ', ')"
                    Write-Warning "    Pod has finalizers that may be preventing deletion"
                }
            }
            catch {
                Write-Warning "  Could not get details for pod: $_"
            }
        }
    }

    # Check PodDisruptionBudgets
    Write-Host "`n--- PodDisruptionBudgets Blocking Eviction ---"
    $pdbBlockers = Get-PDBBlockers -ClusterName $ClusterName -NodeName $NodeName

    if ($pdbBlockers.Count -gt 0) {
        foreach ($blocker in $pdbBlockers) {
            Write-Host "  PDB: $($blocker.PDBName)"
            Write-Host "    Disruptions Allowed: $($blocker.DisruptionsAllowed)"
            Write-Host "    Current Healthy: $($blocker.CurrentHealthy)"
            Write-Host "    Min Available: $($blocker.MinAvailable)"
            Write-Host "    Affected Pods: $($blocker.BlockedPods.Count)"
        }
    }
    else {
        Write-Host "  No PDB blockers found"
    }

    # Check for local storage
    Write-Host "`n--- Pods with Local Storage ---"
    $podsWithLocalStorage = @()
    foreach ($pod in $pods) {
        try {
            $podDetail = Invoke-K8CommandJson "get pod $($pod.Name) -n $($pod.Namespace)" -clusterName $ClusterName

            $hasEmptyDir = $podDetail.spec.volumes | Where-Object { $null -ne $_.emptyDir }
            $hasHostPath = $podDetail.spec.volumes | Where-Object { $null -ne $_.hostPath }

            if ($hasEmptyDir -or $hasHostPath) {
                $podsWithLocalStorage += $pod
            }
        }
        catch {
            Write-Verbose "Could not check storage for pod $($pod.Name): $_"
        }
    }

    if ($podsWithLocalStorage.Count -gt 0) {
        foreach ($pod in $podsWithLocalStorage) {
            Write-Host "  - $($pod.Namespace)/$($pod.Name)"
        }
        Write-Host "  Note: These pods may require --delete-emptydir-data flag"
    }
    else {
        Write-Host "  No pods with local storage found"
    }

    # Suggest remediation
    Write-Host "`n=== Suggested Remediation ==="

    if ($terminatingPods.Count -gt 0) {
        Write-Host "`n1. Force delete stuck terminating pods:"
        foreach ($pod in $terminatingPods) {
            Write-Host "   kubectl --kubeconfig <config> delete pod $($pod.Name) -n $($pod.Namespace) --force --grace-period=0"
        }
    }

    if ($pdbBlockers.Count -gt 0) {
        Write-Host "`n2. Temporarily adjust PodDisruptionBudgets:"
        foreach ($blocker in $pdbBlockers) {
            $pdbName = $blocker.PDBName -replace '^[^/]+/', ''
            $pdbNamespace = $blocker.PDBName -replace '/.*$', ''
            Write-Host "   kubectl --kubeconfig <config> patch pdb $pdbName -n $pdbNamespace -p '{""spec"":{""minAvailable"":0}}'"
        }
    }

    if ($podsWithLocalStorage.Count -gt 0) {
        Write-Host "`n3. Ensure drain command includes --delete-emptydir-data flag"
    }

    if ($terminatingPods.Count -eq 0 -and $pdbBlockers.Count -eq 0 -and $podsWithLocalStorage.Count -eq 0) {
        Write-Host "No obvious blockers found. Check pod logs and events for more details."
    }

    Write-Host "`n=== End of Diagnostics ==="
}

function Test-ProxmoxStorageCapacity {
    <#
    .SYNOPSIS
    Tests if Proxmox storage has sufficient capacity for cluster cycling

    .PARAMETER Node
    Proxmox node name

    .PARAMETER MinFreePercent
    Minimum required free space percentage (default: 25)

    .PARAMETER Storage
    Storage pool name (optional, checks all if not specified)
    #>
    param(
        [string]$Node = "pxhp",
        [double]$MinFreePercent = 25,
        [string]$Storage = $null
    )

    $storageInfo = Get-ProxmoxStorageCapacity -Node $Node

    if ($Storage) {
        $storageInfo = $storageInfo | Where-Object { $_.Storage -eq $Storage }
    }

    $insufficientStorage = $storageInfo | Where-Object { $_.FreePercent -lt $MinFreePercent }

    $result = @{
        HasSufficientSpace = ($insufficientStorage.Count -eq 0)
        StorageDetails = $storageInfo
        InsufficientStorage = $insufficientStorage
        MinFreePercent = $MinFreePercent
        FreePercent = if ($Storage) { ($storageInfo | Select-Object -First 1).FreePercent } else { ($storageInfo | Measure-Object -Property FreePercent -Average).Average }
    }

    return $result
}

function Get-ClusterNodeInfo {
    <#
    .SYNOPSIS
    Get detailed information about cluster nodes (alias for Get-ClusterInfo)

    .PARAMETER ClusterName
    Name of the RKE2 cluster
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    return Get-ClusterInfo -ClusterName $ClusterName
}

function Get-ClusterCapacity {
    <#
    .SYNOPSIS
    Get cluster CPU and memory capacity and utilization

    .PARAMETER ClusterName
    Name of the RKE2 cluster
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName
    )

    $settings = Get-PxRke2SettingsFromEnvironment
    $kubeconfigPath = Join-Path $settings.clusterStorage "$ClusterName\remote.yaml"

    if (-not (Test-Path $kubeconfigPath)) {
        throw "Kubeconfig not found: $kubeconfigPath"
    }

    # Get node metrics
    $nodesJson = kubectl --kubeconfig="$kubeconfigPath" get nodes -o json | ConvertFrom-Json

    $totalCPU = 0
    $allocatableCPU = 0
    $totalMemory = 0
    $allocatableMemory = 0

    foreach ($node in $nodesJson.items) {
        # Total capacity
        $nodeCPU = $node.status.capacity.cpu
        $nodeMemory = $node.status.capacity.memory

        # Allocatable (what's available for pods)
        $nodeAllocCPU = $node.status.allocatable.cpu
        $nodeAllocMemory = $node.status.allocatable.memory

        # Convert to numeric values
        $totalCPU += [int]$nodeCPU
        $allocatableCPU += [int]$nodeAllocCPU

        # Convert memory from Ki to bytes
        if ($nodeMemory -match '(\d+)Ki') {
            $totalMemory += [long]$Matches[1] * 1024
        }
        if ($nodeAllocMemory -match '(\d+)Ki') {
            $allocatableMemory += [long]$Matches[1] * 1024
        }
    }

    # Get current resource requests
    $podsJson = kubectl --kubeconfig="$kubeconfigPath" get pods --all-namespaces -o json | ConvertFrom-Json

    $requestedCPU = 0
    $requestedMemory = 0

    foreach ($pod in $podsJson.items) {
        if ($pod.status.phase -eq "Running") {
            foreach ($container in $pod.spec.containers) {
                if ($container.resources.requests) {
                    # CPU requests (can be in cores or millicores)
                    if ($container.resources.requests.cpu) {
                        $cpuRequest = $container.resources.requests.cpu
                        if ($cpuRequest -match '(\d+)m') {
                            $requestedCPU += [double]$Matches[1] / 1000
                        } else {
                            $requestedCPU += [double]$cpuRequest
                        }
                    }

                    # Memory requests
                    if ($container.resources.requests.memory) {
                        $memRequest = $container.resources.requests.memory
                        if ($memRequest -match '(\d+)Ki') {
                            $requestedMemory += [long]$Matches[1] * 1024
                        } elseif ($memRequest -match '(\d+)Mi') {
                            $requestedMemory += [long]$Matches[1] * 1024 * 1024
                        } elseif ($memRequest -match '(\d+)Gi') {
                            $requestedMemory += [long]$Matches[1] * 1024 * 1024 * 1024
                        }
                    }
                }
            }
        }
    }

    $cpuUtilization = if ($allocatableCPU -gt 0) { $requestedCPU / $allocatableCPU } else { 0 }
    $memoryUtilization = if ($allocatableMemory -gt 0) { $requestedMemory / $allocatableMemory } else { 0 }

    return @{
        TotalCPU = $totalCPU
        AllocatableCPU = $allocatableCPU
        RequestedCPU = $requestedCPU
        CPUUtilization = $cpuUtilization
        TotalMemory = $totalMemory
        AllocatableMemory = $allocatableMemory
        RequestedMemory = $requestedMemory
        MemoryUtilization = $memoryUtilization
    }
}

function Test-ProductionServicesAvailable {
    <#
    .SYNOPSIS
    Test availability of production service dependencies (Unifi API, Identity Server)
    #>
    param()

    $results = @{}

    # Test Unifi API Manager
    try {
        $unifiAvailable = Test-UnifiApiAvailable -TimeoutSeconds 10
        $results["UnifiApiManager"] = @{
            Available = $unifiAvailable
        }
    } catch {
        $results["UnifiApiManager"] = @{
            Available = $false
            Error = $_.Exception.Message
        }
    }

    # Test Identity Server (if configured)
    $identityServerUrl = $env:IDENTITY_SERVER_URL
    if ($identityServerUrl) {
        try {
            $response = Invoke-RestMethod -Uri "$identityServerUrl/.well-known/openid-configuration" -TimeoutSec 10 -ErrorAction Stop
            $results["IdentityServer"] = @{
                Available = $true
                Issuer = $response.issuer
            }
        } catch {
            $results["IdentityServer"] = @{
                Available = $false
                Error = $_.Exception.Message
            }
        }
    } else {
        $results["IdentityServer"] = @{
            Available = $true
            Skipped = "Not configured"
        }
    }

    # Check if all required services are available
    $allAvailable = ($results.Values | Where-Object { $_.Available -eq $false }).Count -eq 0

    return @{
        AllAvailable = $allAvailable
        Services = $results
    }
}

function Invoke-Rke2ServerCycling {
    <#
    .SYNOPSIS
    Orchestrate server node cycling with zero downtime

    .PARAMETER ClusterName
    Name of the RKE2 cluster

    .PARAMETER DnsDomain
    DNS domain for nodes

    .PARAMETER VmSize
    VM size for servers

    .PARAMETER MaxAgeDays
    Age threshold for cycling nodes

    .PARAMETER MaxServersPerRun
    Maximum number of servers to cycle per pipeline run (0 = unlimited)
    Prevents cycling all servers at once when pipeline runs infrequently

    .PARAMETER MaxConcurrentProvision
    Maximum concurrent VM provisions (for I/O throttling)

    .PARAMETER Rke2Version
    Specific RKE2 version to install (e.g., "v1.28.5+rke2r1"). If specified, takes precedence over Rke2Channel.

    .PARAMETER Rke2Channel
    RKE2 channel to use (stable, latest, testing, or specific minor like v1.28). Defaults to "stable".
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$DnsDomain,

        [string]$VmSize = "med",

        [int]$MaxAgeDays = 14,

        [int]$MaxServersPerRun = 0,  # 0 = unlimited (cycle all aged servers)

        [int]$MaxConcurrentProvision = 1,

        [string]$Rke2Version = "",

        [string]$Rke2Channel = "stable"
    )

    $ErrorActionPreference = "Stop"

    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Server Node Cycling: $ClusterName" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan

    $serversAdded = 0
    $serversRemoved = 0

    try {
        # Get old servers that need cycling (limited to MaxServersPerRun if specified)
        $oldServers = Get-Rke2NodesToCycle `
            -ClusterName $ClusterName `
            -NodeType "server" `
            -MaxAgeDays $MaxAgeDays `
            -MaxCount $MaxServersPerRun

        if ($oldServers.Count -eq 0) {
            Write-Host "No servers need cycling (all are less than $MaxAgeDays days old)" -ForegroundColor Green
            return @{
                Success = $true
                ServersAdded = 0
                ServersRemoved = 0
                Message = "No servers need cycling"
            }
        }

        Write-Host "`nFound $($oldServers.Count) servers to cycle:" -ForegroundColor Yellow
        if ($MaxServersPerRun -gt 0) {
            Write-Host "(Limited to $MaxServersPerRun oldest servers per run)" -ForegroundColor Cyan
        }
        $oldServers | Format-Table Name, Age, Status, CreationTime | Out-String | Write-Host

        # Step 1: Provision new servers (one at a time with delay)
        Write-Host "`n=== Step 1: Provisioning New Servers ===" -ForegroundColor Green

        for ($i = 0; $i -lt $oldServers.Count; $i++) {
            Write-Host "`nProvisioning server $($i + 1) of $($oldServers.Count)..." -ForegroundColor Cyan

            # Preserve Proxmox host distribution: pin the replacement to whatever host the
            # outgoing server currently lives on, instead of letting capacity balancing pick freely.
            $targetNode = Get-Rke2NodeCurrentProxmoxHost -MachineName $oldServers[$i].Name

            Add-PxNodeToRke2Cluster `
                -ClusterName $ClusterName `
                -DnsDomain $DnsDomain `
                -VmSize $VmSize `
                -NodeType "server" `
                -rke2Version $Rke2Version `
                -rke2Channel $Rke2Channel `
                -targetNode $targetNode

            $serversAdded++

            # Get the newly added server
            $currentServers = Get-ClusterInfo -ClusterName $ClusterName | Where-Object { $_.Roles -contains "control-plane" }
            $newServer = $currentServers | Sort-Object Age | Select-Object -First 1

            Write-Host "New server: $($newServer.Name)" -ForegroundColor Green

            # Wait for node to be ready
            Write-Host "Waiting for node to be ready..." -ForegroundColor Cyan
            Wait-K8NodeReady -NodeName $newServer.Name -ClusterName $ClusterName -TimeoutSeconds 1200

            # Validate etcd cluster health
            Write-Host "Validating etcd cluster health..." -ForegroundColor Cyan
            $etcdHealthy = Test-EtcdClusterHealth -ClusterName $ClusterName
            if (-not $etcdHealthy) {
                throw "Etcd cluster unhealthy after adding server $($newServer.Name)"
            }

            # Delay before next provision (I/O throttling)
            if ($i -lt $oldServers.Count - 1) {
                Write-Host "Waiting 5 minutes before next provision (I/O throttling)..." -ForegroundColor Yellow
                Start-Sleep -Seconds 300
            }
        }

        # Step 2: Remove old servers (one at a time)
        Write-Host "`n=== Step 2: Removing Old Servers ===" -ForegroundColor Green

        foreach ($server in $oldServers) {
            Write-Host "`nRemoving server: $($server.Name)" -ForegroundColor Cyan

            # Pre-removal validation - ensure we maintain quorum
            $currentServerCount = (Get-ClusterInfo -ClusterName $ClusterName | Where-Object { $_.Roles -contains "control-plane" }).Count
            if ($currentServerCount -le 3) {
                Write-Warning "Cannot remove server: Would violate minimum quorum (need at least 3 servers)"
                continue
            }

            # Remove with monitoring
            Remove-NodeFromPxRke2Cluster `
                -MachineName $server.Name `
                -ClusterName $ClusterName `
                -MonitorDrain $true `
                -DrainTimeoutMinutes 15

            $serversRemoved++

            # Validate cluster after removal
            Write-Host "Validating etcd cluster health after removal..." -ForegroundColor Cyan
            $etcdHealthy = Test-EtcdClusterHealth -ClusterName $ClusterName
            if (-not $etcdHealthy) {
                throw "Etcd cluster unhealthy after removing server $($server.Name)"
            }

            # Delay before next removal
            Write-Host "Waiting 5 minutes before next removal..." -ForegroundColor Yellow
            Start-Sleep -Seconds 300
        }

        Write-Host "`n========================================" -ForegroundColor Green
        Write-Host "Server Cycling Complete!" -ForegroundColor Green
        Write-Host "  Servers Added: $serversAdded" -ForegroundColor Cyan
        Write-Host "  Servers Removed: $serversRemoved" -ForegroundColor Cyan
        Write-Host "========================================" -ForegroundColor Green

        return @{
            Success = $true
            ServersAdded = $serversAdded
            ServersRemoved = $serversRemoved
        }

    } catch {
        Write-Error "Server cycling failed: $_"
        Write-Host $_.ScriptStackTrace

        return @{
            Success = $false
            ServersAdded = $serversAdded
            ServersRemoved = $serversRemoved
            Error = $_.Exception.Message
        }
    }
}

function Invoke-Rke2AgentCycling {
    <#
    .SYNOPSIS
    Orchestrate agent node cycling with zero downtime

    .PARAMETER ClusterName
    Name of the RKE2 cluster

    .PARAMETER DnsDomain
    DNS domain for nodes

    .PARAMETER VmSize
    VM size for agents

    .PARAMETER MaxAgeDays
    Age threshold for cycling nodes

    .PARAMETER MaxAgentsPerRun
    Maximum number of agents to cycle per pipeline run (0 = unlimited)
    Prevents cycling all agents at once when pipeline runs infrequently

    .PARAMETER MaxConcurrentProvision
    Maximum concurrent VM provisions (for I/O throttling)

    .PARAMETER Rke2Version
    Specific RKE2 version to install (e.g., "v1.28.5+rke2r1"). If specified, takes precedence over Rke2Channel.

    .PARAMETER Rke2Channel
    RKE2 channel to use (stable, latest, testing, or specific minor like v1.28). Defaults to "stable".
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$DnsDomain,

        [string]$VmSize = "large",

        [int]$MaxAgeDays = 14,

        [int]$MaxAgentsPerRun = 0,  # 0 = unlimited (cycle all aged agents)

        [int]$MaxConcurrentProvision = 1,

        [string]$Rke2Version = "",

        [string]$Rke2Channel = "stable"
    )

    $ErrorActionPreference = "Stop"

    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Agent Node Cycling: $ClusterName" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan

    $agentsAdded = 0
    $agentsRemoved = 0

    try {
        # Get old agents that need cycling (limited to MaxAgentsPerRun if specified)
        $oldAgents = Get-Rke2NodesToCycle `
            -ClusterName $ClusterName `
            -NodeType "agent" `
            -MaxAgeDays $MaxAgeDays `
            -MaxCount $MaxAgentsPerRun

        if ($oldAgents.Count -eq 0) {
            Write-Host "No agents need cycling (all are less than $MaxAgeDays days old)" -ForegroundColor Green
            return @{
                Success = $true
                AgentsAdded = 0
                AgentsRemoved = 0
                Message = "No agents need cycling"
            }
        }

        Write-Host "`nFound $($oldAgents.Count) agents to cycle:" -ForegroundColor Yellow
        if ($MaxAgentsPerRun -gt 0) {
            Write-Host "(Limited to $MaxAgentsPerRun oldest agents per run)" -ForegroundColor Cyan
        }
        $oldAgents | Format-Table Name, Age, Status, CreationTime | Out-String | Write-Host

        # Step 1: Provision new agents (sequential for I/O throttling)
        Write-Host "`n=== Step 1: Provisioning New Agents ===" -ForegroundColor Green

        for ($i = 0; $i -lt $oldAgents.Count; $i++) {
            Write-Host "`nProvisioning agent $($i + 1) of $($oldAgents.Count)..." -ForegroundColor Cyan

            # Preserve Proxmox host distribution: pin the replacement to whatever host the
            # outgoing agent currently lives on, instead of letting capacity balancing pick freely.
            $targetNode = Get-Rke2NodeCurrentProxmoxHost -MachineName $oldAgents[$i].Name

            Add-PxNodeToRke2Cluster `
                -ClusterName $ClusterName `
                -DnsDomain $DnsDomain `
                -VmSize $VmSize `
                -NodeType "agent" `
                -rke2Version $Rke2Version `
                -rke2Channel $Rke2Channel `
                -targetNode $targetNode

            $agentsAdded++

            # Get the newly added agent
            $currentAgents = Get-ClusterInfo -ClusterName $ClusterName | Where-Object { $_.Roles -notcontains "control-plane" }
            $newAgent = $currentAgents | Sort-Object Age | Select-Object -First 1

            Write-Host "New agent: $($newAgent.Name)" -ForegroundColor Green

            # Wait for node to be ready
            Write-Host "Waiting for node to be ready..." -ForegroundColor Cyan
            Wait-K8NodeReady -NodeName $newAgent.Name -ClusterName $ClusterName -TimeoutSeconds 600

            # Short delay before next provision (I/O throttling)
            if ($i -lt $oldAgents.Count - 1) {
                Write-Host "Waiting 1 minute before next provision (I/O throttling)..." -ForegroundColor Yellow
                Start-Sleep -Seconds 60
            }
        }

        # Wait for all agents to be ready
        Write-Host "`nValidating all agents are ready..." -ForegroundColor Cyan
        Wait-AllAgentsReady -ClusterName $ClusterName -TimeoutMinutes 5

        # Step 2: Cordon all old agents
        Write-Host "`n=== Step 2: Cordoning Old Agents ===" -ForegroundColor Green

        $settings = Get-PxRke2SettingsFromEnvironment
        $kubeconfigPath = Join-Path $settings.clusterStorage "$ClusterName\remote.yaml"

        foreach ($agent in $oldAgents) {
            Write-Host "Cordoning: $($agent.Name)" -ForegroundColor Cyan
            kubectl --kubeconfig="$kubeconfigPath" cordon $agent.Name
        }

        # Wait a bit for scheduling to stabilize
        Write-Host "Waiting 60 seconds for pod scheduling to stabilize..." -ForegroundColor Yellow
        Start-Sleep -Seconds 60

        # Step 3: Drain and remove old agents (one at a time)
        Write-Host "`n=== Step 3: Draining and Removing Old Agents ===" -ForegroundColor Green

        foreach ($agent in $oldAgents) {
            Write-Host "`n==== Draining Agent: $($agent.Name) ====" -ForegroundColor Cyan

            # Get pod count before drain
            $podsOnNode = Get-PodsOnNode -ClusterName $ClusterName -NodeName $agent.Name |
                Where-Object { $_.OwnerKind -ne "DaemonSet" }
            Write-Host "Pods to evacuate: $($podsOnNode.Count)" -ForegroundColor Yellow

            # Categorize pods
            $daemonSets = $podsOnNode | Where-Object { $_.OwnerKind -eq "DaemonSet" }
            $statefulSets = $podsOnNode | Where-Object { $_.OwnerKind -eq "StatefulSet" }
            $deployments = $podsOnNode | Where-Object { $_.OwnerKind -eq "Deployment" }
            $standalone = $podsOnNode | Where-Object { $null -eq $_.OwnerKind }

            Write-Host "  - DaemonSets: $($daemonSets.Count)" -ForegroundColor Gray
            Write-Host "  - StatefulSets: $($statefulSets.Count)" -ForegroundColor Gray
            Write-Host "  - Deployments: $($deployments.Count)" -ForegroundColor Gray
            Write-Host "  - Standalone: $($standalone.Count)" -ForegroundColor Gray

            # Check PodDisruptionBudgets
            $pdbViolations = Get-PDBBlockers -ClusterName $ClusterName -NodeName $agent.Name
            if ($pdbViolations.Count -gt 0) {
                Write-Warning "PodDisruptionBudgets may block some evictions:"
                $pdbViolations | ForEach-Object {
                    Write-Warning "  - $($_.PDBName): $($_.DisruptionsAllowed) disruptions allowed"
                }
            }

            # Initiate drain with monitoring
            $drainResult = Start-NodeDrainWithMonitoring `
                -ClusterName $ClusterName `
                -NodeName $agent.Name `
                -TimeoutMinutes 30 `
                -GracePeriodSeconds 300 `
                -IgnoreDaemonSets $true `
                -DeleteEmptyDirData $true `
                -MonitoringIntervalSeconds 30

            if (-not $drainResult.Success) {
                Write-Warning "Drain had issues for $($agent.Name): $($drainResult.Error)"

                # Show remaining pods
                Write-Host "Remaining pods:" -ForegroundColor Yellow
                Get-PodsOnNode -ClusterName $ClusterName -NodeName $agent.Name | Format-Table Namespace, Name, Phase, Reason

                Write-Warning "Continuing with removal despite drain issues..."
            }

            # Validate cluster health before removal
            Start-Sleep -Seconds 30
            $unhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName
            if ($unhealthyPods.Count -gt 0) {
                Write-Warning "Found $($unhealthyPods.Count) unhealthy pods after drain"
                $unhealthyPods | Select-Object -First 10 | Format-Table Namespace, Name, Phase, Reason
            }

            # Remove node (skip drain since we just did it)
            Write-Host "Removing node from cluster..." -ForegroundColor Cyan
            Remove-NodeFromPxRke2Cluster `
                -MachineName $agent.Name `
                -ClusterName $ClusterName `
                -SkipDrain $true

            $agentsRemoved++

            # Post-removal validation
            Write-Host "Validating cluster health..." -ForegroundColor Cyan
            $clusterHealthy = Test-ClusterHealth -ClusterName $ClusterName
            if (-not $clusterHealthy) {
                Write-Warning "Cluster health check has warnings after removing $($agent.Name)"
            }

            # Delay before next agent
            Write-Host "Waiting 3 minutes before next agent..." -ForegroundColor Yellow
            Start-Sleep -Seconds 180
        }

        Write-Host "`n========================================" -ForegroundColor Green
        Write-Host "Agent Cycling Complete!" -ForegroundColor Green
        Write-Host "  Agents Added: $agentsAdded" -ForegroundColor Cyan
        Write-Host "  Agents Removed: $agentsRemoved" -ForegroundColor Cyan
        Write-Host "========================================" -ForegroundColor Green

        return @{
            Success = $true
            AgentsAdded = $agentsAdded
            AgentsRemoved = $agentsRemoved
        }

    } catch {
        Write-Error "Agent cycling failed: $_"
        Write-Host $_.ScriptStackTrace

        return @{
            Success = $false
            AgentsAdded = $agentsAdded
            AgentsRemoved = $agentsRemoved
            Error = $_.Exception.Message
        }
    }
}

function Invoke-Rke2NodeReplacement {
    <#
    .SYNOPSIS
    Replace a single named RKE2 node on demand, preserving its Proxmox host placement.

    .DESCRIPTION
    Mirrors the manual add -> verify -> cordon/drain/remove workflow: looks up the outgoing
    node's role and current Proxmox host, provisions a replacement pinned to that same host,
    and validates the replacement is Ready in Kubernetes with the expected IP address (and,
    for servers, that etcd is healthy and quorum is intact) BEFORE touching the old node.
    The old node is only cordoned/drained/removed after those checks pass.

    Unlike Invoke-Rke2ServerCycling / Invoke-Rke2AgentCycling (which cycle every node past an
    age threshold in one run), this replaces exactly one named node - useful for an ad hoc
    swap (bad hardware host, one-off rebuild) rather than routine aged-node cycling.

    .PARAMETER ClusterName
    Name of the RKE2 cluster

    .PARAMETER DnsDomain
    DNS domain for nodes

    .PARAMETER MachineName
    The existing node to replace. Must currently be a member of the cluster.

    .PARAMETER VmSize
    VM size for the replacement. Defaults to "med" for servers / "large" for agents
    (matching Invoke-Rke2ServerCycling / Invoke-Rke2AgentCycling defaults).

    .PARAMETER Rke2Version
    Specific RKE2 version to install (e.g., "v1.28.5+rke2r1"). If specified, takes precedence over Rke2Channel.

    .PARAMETER Rke2Channel
    RKE2 channel to use (stable, latest, testing, or specific minor like v1.28). Defaults to "stable".

    .PARAMETER PreserveHost
    Default $true. Pin the replacement to the Proxmox host MachineName currently resides on
    (via Get-Rke2NodeCurrentProxmoxHost), instead of letting capacity-based balancing pick freely.

    .PARAMETER ReadyTimeoutSeconds
    Max time to wait for the replacement to reach Ready. Defaults to 1200s for servers / 600s for agents.

    .PARAMETER DrainTimeoutMinutes
    Max time to wait for the old node to drain. Defaults to 15 minutes for servers / 30 for agents.

    .EXAMPLE
    PS> Invoke-Rke2NodeReplacement -ClusterName "prod" -DnsDomain "domain.local" -MachineName "prod-agt-003"

    .EXAMPLE
    PS> Invoke-Rke2NodeReplacement -ClusterName "prod" -DnsDomain "domain.local" -MachineName "prod-srv-001" -PreserveHost $false
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ClusterName,

        [Parameter(Mandatory = $true)]
        [string]$DnsDomain,

        [Parameter(Mandatory = $true)]
        [string]$MachineName,

        [string]$VmSize = "",

        [string]$Rke2Version = "",

        [string]$Rke2Channel = "stable",

        [bool]$PreserveHost = $true,

        [int]$ReadyTimeoutSeconds = 0,

        [int]$DrainTimeoutMinutes = 0
    )

    $ErrorActionPreference = "Stop"

    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Node Replacement: $MachineName" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan

    try {
        $existingNode = (Invoke-K8CommandJson "get nodes" -clusterName $ClusterName).items |
            Where-Object { $_.metadata.name -eq $MachineName }

        if ($null -eq $existingNode) {
            Write-Error "Node '$MachineName' not found in cluster '$ClusterName'." -ErrorAction Continue
            return @{ Success = $false; Error = "Node not found" }
        }

        $isServer = ($existingNode.metadata.labels."node-role.kubernetes.io/control-plane" -eq "true" -or
                     $existingNode.metadata.labels."node-role.kubernetes.io/master" -eq "true")
        $nodeType = if ($isServer) { "server" } else { "agent" }

        if ([string]::IsNullOrWhiteSpace($VmSize)) {
            $VmSize = if ($isServer) { "med" } else { "large" }
        }
        if ($ReadyTimeoutSeconds -le 0) {
            $ReadyTimeoutSeconds = if ($isServer) { 1200 } else { 600 }
        }
        if ($DrainTimeoutMinutes -le 0) {
            $DrainTimeoutMinutes = if ($isServer) { 15 } else { 30 }
        }

        Write-Host "Outgoing node is a $nodeType" -ForegroundColor Yellow

        $targetNode = ""
        if ($PreserveHost) {
            $targetNode = Get-Rke2NodeCurrentProxmoxHost -MachineName $MachineName
            if (-not [string]::IsNullOrWhiteSpace($targetNode)) {
                Write-Host "Preserving host placement: replacement will be provisioned on '$targetNode' (same as $MachineName)" -ForegroundColor Yellow
            }
        }

        # Quorum guard: adding a server always keeps or grows the count, but confirm up front
        # that removal will still be possible afterward.
        if ($isServer) {
            $serverCount = ((Invoke-K8CommandJson "get nodes" -clusterName $ClusterName).items | Where-Object {
                $_.metadata.labels."node-role.kubernetes.io/control-plane" -eq "true" -or
                $_.metadata.labels."node-role.kubernetes.io/master" -eq "true"
            }).Count
            if ($serverCount -le 3) {
                Write-Warning "Only $serverCount server(s) currently present. The replacement will be added, but $MachineName will be left in place if removing it would drop below the 3-server quorum minimum."
            }
        }

        # Step 1: Provision the replacement
        Write-Host "`n=== Provisioning replacement for $MachineName ===" -ForegroundColor Green
        $nodeDetail = Add-PxNodeToRke2Cluster `
            -ClusterName $ClusterName `
            -DnsDomain $DnsDomain `
            -VmSize $VmSize `
            -NodeType $nodeType `
            -rke2Version $Rke2Version `
            -rke2Channel $Rke2Channel `
            -targetNode $targetNode

        if ($null -eq $nodeDetail -or -not $nodeDetail.success) {
            return @{ Success = $false; Error = "Failed to provision replacement node"; OldMachineName = $MachineName }
        }

        $newMachineName = $nodeDetail.machineName
        Write-Host "New node: $newMachineName (expected IP $($nodeDetail.ipAddress))" -ForegroundColor Green

        # Step 2: Validate the replacement is actually up before touching the old node
        Write-Host "`n=== Validating replacement before removing $MachineName ===" -ForegroundColor Green
        Write-Host "Waiting for $newMachineName to be Ready..." -ForegroundColor Cyan
        $becameReady = Wait-K8NodeReady -NodeName $newMachineName -ClusterName $ClusterName -TimeoutSeconds $ReadyTimeoutSeconds
        if (-not $becameReady) {
            Write-Error "$newMachineName did not become Ready. Leaving $MachineName in place - it was NOT removed." -ErrorAction Continue
            return @{ Success = $false; Error = "Replacement not ready"; NewMachineName = $newMachineName; OldMachineName = $MachineName }
        }

        $newNode = (Invoke-K8CommandJson "get nodes" -clusterName $ClusterName).items |
            Where-Object { $_.metadata.name -eq $newMachineName }
        $actualIp = ($newNode.status.addresses | Where-Object { $_.type -eq "InternalIP" } | Select-Object -First 1).address

        if ([string]::IsNullOrWhiteSpace($actualIp) -or $actualIp -ne $nodeDetail.ipAddress) {
            Write-Error "IP mismatch for $newMachineName - expected $($nodeDetail.ipAddress), Kubernetes reports '$actualIp'. Leaving $MachineName in place - it was NOT removed." -ErrorAction Continue
            return @{ Success = $false; Error = "IP mismatch"; NewMachineName = $newMachineName; OldMachineName = $MachineName }
        }
        Write-Host "Confirmed $newMachineName is Ready with expected IP $actualIp" -ForegroundColor Green

        if ($isServer) {
            $etcdHealthy = Test-EtcdClusterHealth -ClusterName $ClusterName
            if (-not $etcdHealthy) {
                Write-Error "Etcd cluster unhealthy after adding $newMachineName. Leaving $MachineName in place - it was NOT removed." -ErrorAction Continue
                return @{ Success = $false; Error = "Etcd unhealthy after add"; NewMachineName = $newMachineName; OldMachineName = $MachineName }
            }
        }
        else {
            $clusterHealthy = Test-ClusterHealth -ClusterName $ClusterName
            if (-not $clusterHealthy) {
                Write-Warning "Cluster health check has warnings after adding $newMachineName - continuing, but review before relying on the replacement."
            }
        }

        # Re-check quorum immediately before removing a server (state may have changed since the earlier check)
        if ($isServer) {
            $serverCount = ((Invoke-K8CommandJson "get nodes" -clusterName $ClusterName).items | Where-Object {
                $_.metadata.labels."node-role.kubernetes.io/control-plane" -eq "true" -or
                $_.metadata.labels."node-role.kubernetes.io/master" -eq "true"
            }).Count
            if ($serverCount -le 3) {
                Write-Warning "Cannot remove ${MachineName}: doing so would leave only $($serverCount - 1) server(s) (need at least 3 for quorum). Replacement $newMachineName has been added but $MachineName was left in place - remove it manually once quorum allows."
                return @{
                    Success        = $true
                    Replaced       = $false
                    NewMachineName = $newMachineName
                    OldMachineName = $MachineName
                    ProxmoxHost    = $targetNode
                    Message        = "Added replacement but skipped removal to protect quorum"
                }
            }
        }

        # Step 3: Remove the old node
        Write-Host "`n=== Removing old node $MachineName ===" -ForegroundColor Green
        Remove-NodeFromPxRke2Cluster `
            -MachineName $MachineName `
            -ClusterName $ClusterName `
            -MonitorDrain $true `
            -DrainTimeoutMinutes $DrainTimeoutMinutes

        $finalHealthy = if ($isServer) { Test-EtcdClusterHealth -ClusterName $ClusterName } else { Test-ClusterHealth -ClusterName $ClusterName }
        if (-not $finalHealthy) {
            Write-Warning "Cluster health check has warnings after removing $MachineName."
        }

        Write-Host "`n========================================" -ForegroundColor Green
        Write-Host "Replacement Complete: $MachineName -> $newMachineName" -ForegroundColor Green
        Write-Host "========================================" -ForegroundColor Green

        return @{
            Success        = $true
            Replaced       = $true
            NewMachineName = $newMachineName
            OldMachineName = $MachineName
            ProxmoxHost    = $targetNode
        }
    }
    catch {
        Write-Error "Node replacement failed: $_" -ErrorAction Continue
        Write-Host $_.ScriptStackTrace

        return @{
            Success = $false
            Error   = $_.Exception.Message
        }
    }
}

function Test-Imports {
    param (
        [bool] $useUnifi = $true
    )
    Import-Module ./Proxmox-Provisioning.psm1 -Force
    Import-Module ./Proxmox-Wrapper.psm1 -Force
    if ($useUnifi) {
        Import-Module ./Unifi.psm1 -Force
    }
}