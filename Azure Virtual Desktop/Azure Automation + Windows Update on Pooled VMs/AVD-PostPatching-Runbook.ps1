<#
.SYNOPSIS
    Azure Automation Runbook - AVD Post-Patching Restore

.DESCRIPTION
    This runbook restores the Azure Virtual Desktop (AVD) environment to its previous
    configuration after Intune patching is complete.

    It reads state from Automation Variables created by the Pre-Patching runbook
    and reverses the changes:
    1. Removes drain mode from all Session Hosts that were drained
    2. Re-enables Autoscale on all Scaling Plans that were disabled (Niels Kok method)
    3. Stops all VMs that were started by the pre-patching runbook
    4. Cleans up the Automation Variables used for state tracking

    Based on Timothy Ransom's approach (https://github.com/Xengrath/Scripts) and
    Niels Kok's autoscale management (https://www.nielskok.tech/).

    Designed to run in an Azure Automation Account using a System-Assigned Managed Identity.

.PARAMETER SubscriptionId
    Optional. Target a specific subscription. If omitted, uses the Managed Identity default.

.PARAMETER RunId
    Optional. The specific PrePatching run ID to restore (e.g. "PrePatching-20260216-220000").
    If omitted, the script will auto-detect the most recent PrePatching run.

.PARAMETER CleanupVariables
    Optional. If $true, removes the Automation Variables after successful restore.
    Default: $true

.NOTES
    Author  : Luca Torresi
    Date    : 2026-02-16
    Version : 3.0.0
    Requires: Az.Accounts, Az.Compute, Az.DesktopVirtualization, Az.Resources modules
#>

param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false)]
    [string]$RunId,

    [Parameter(Mandatory = $false)]
    [bool]$CleanupVariables = $true
)

# ============================================================
# REGION: Boilerplate Authentication
# ============================================================
# Ensures you do not inherit an AzContext in your runbook
Disable-AzContextAutosave -Scope Process

# Connect using a Managed Service Identity
try {
    $AzureContext = (Connect-AzAccount -Identity).Context
}
catch {
    Write-Output "There is no system-assigned managed identity. Aborting."
    throw $_
}

# Set and store context
if ($SubscriptionId) {
    $AzureContext = Set-AzContext -SubscriptionId $SubscriptionId -DefaultProfile $AzureContext
}
else {
    $AzureContext = Set-AzContext -SubscriptionId $AzureContext.Subscription.Id -DefaultProfile $AzureContext
}

# CRITICAL: Store the original subscription ID as a plain string.
# $AzureContext is a reference type that can be mutated by later Set-AzContext calls.
$OriginalSubId = $AzureContext.Subscription.Id

Write-Output "Operating on subscription: $($AzureContext.Subscription.Name) ($OriginalSubId)"

# ============================================================
# REGION: Discover Automation Account
# ============================================================
$AutomationResource = Get-AzResource -ResourceType Microsoft.Automation/AutomationAccounts -DefaultProfile $AzureContext

foreach ($Automation in $AutomationResource) {
    $Job = Get-AzAutomationJob -ResourceGroupName $Automation.ResourceGroupName `
        -AutomationAccountName $Automation.Name `
        -Id $PSPrivateMetadata.JobId.Guid `
        -ErrorAction SilentlyContinue `
        -DefaultProfile $AzureContext
    if (-not [string]::IsNullOrEmpty($Job)) {
        $ResourceGroup     = $Job.ResourceGroupName
        $AutomationAccount = $Job.AutomationAccountName
        break
    }
}

if (-not $AutomationAccount) {
    Write-Output "ERROR: Could not discover Automation Account. Aborting."
    throw "Automation Account discovery failed."
}

Write-Output "Automation Account: $AutomationAccount (RG: $ResourceGroup)"

# ============================================================
# REGION: Resolve RunId (auto-detect latest if not provided)
# ============================================================
if (-not $RunId) {
    Write-Output ""
    Write-Output "No RunId specified. Auto-detecting the most recent PrePatching run..."

    $allVariables = Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
        -AutomationAccountName $AutomationAccount `
        -DefaultProfile $AzureContext

    # Find all variables matching the PrePatching pattern and extract unique RunIds
    $prePatchingRunIds = $allVariables `
        | Where-Object { $_.Name -match "^PrePatching-\d{8}-\d{6}-" } `
        | ForEach-Object { $_.Name -replace "-(StartedVMs|DisabledAutoscale|DrainedVMs)$", "" } `
        | Select-Object -Unique `
        | Sort-Object -Descending

    if (-not $prePatchingRunIds -or $prePatchingRunIds.Count -eq 0) {
        Write-Output "ERROR: No PrePatching state variables found. Nothing to restore."
        throw "No PrePatching state variables found in Automation Account '$AutomationAccount'."
    }

    $RunId = $prePatchingRunIds | Select-Object -First 1
    Write-Output "Found $($prePatchingRunIds.Count) PrePatching run(s). Using most recent: $RunId"
}
else {
    Write-Output "Using specified RunId: $RunId"
}

# ============================================================
# REGION: Read State from Automation Variables
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "Reading state from Automation Variables..."
Write-Output "==========================================="

# Use explicit -DefaultProfile to ensure we read from the correct subscription
$startedVMsRaw = (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
    -AutomationAccountName $AutomationAccount `
    -Name "$RunId-StartedVMs" `
    -ErrorAction Stop `
    -DefaultProfile $AzureContext).Value

$disabledAutoscaleRaw = (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
    -AutomationAccountName $AutomationAccount `
    -Name "$RunId-DisabledAutoscale" `
    -ErrorAction Stop `
    -DefaultProfile $AzureContext).Value

$drainedVMsRaw = (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
    -AutomationAccountName $AutomationAccount `
    -Name "$RunId-DrainedVMs" `
    -ErrorAction Stop `
    -DefaultProfile $AzureContext).Value

# Debug: Show raw values
Write-Output "  RAW StartedVMs       : '$startedVMsRaw'"
Write-Output "  RAW DisabledAutoscale: '$disabledAutoscaleRaw'"
Write-Output "  RAW DrainedVMs       : '$drainedVMsRaw'"

# Parse comma-separated values into arrays (filter out empty strings)
$startedVMs        = if ($startedVMsRaw)        { $startedVMsRaw -split "," | Where-Object { $_ } } else { @() }
$disabledAutoscale = if ($disabledAutoscaleRaw) { $disabledAutoscaleRaw -split "," | Where-Object { $_ } } else { @() }
$drainedVMs        = if ($drainedVMsRaw)        { $drainedVMsRaw -split "," | Where-Object { $_ } } else { @() }

Write-Output ""
Write-Output "  VMs to stop              : $($startedVMs.Count)"
Write-Output "  Autoscale to re-enable   : $($disabledAutoscale.Count)"
Write-Output "  Session Hosts to undrain : $($drainedVMs.Count)"

# ============================================================
# REGION: Counters
# ============================================================
$stoppedCount   = 0
$undrainedCount = 0
$autoscaleCount = 0
$errorCount     = 0

# ============================================================
# STEP 1: Remove Drain Mode from Session Hosts
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 1 - Removing Drain Mode from Session Hosts..."
Write-Output "==========================================="

if ($drainedVMs.Count -eq 0) {
    Write-Output "  No Session Hosts to undrain."
}
else {
    foreach ($sessionHostId in $drainedVMs) {
        try {
            # Parse the session host resource ID
            # Format: /subscriptions/{sub}/resourceGroups/{rg}/providers/Microsoft.DesktopVirtualization/hostPools/{pool}/sessionHosts/{host}
            $split            = $sessionHostId -split "/"
            $shSubscription   = $split[2]
            $shRg             = $split[4]
            $hostPoolName     = $split[8]
            $sessionHostName  = $split[10]

            Write-Output "  Removing drain mode: $sessionHostName (Host Pool: $hostPoolName, Sub: $shSubscription)..."

            # Set the correct subscription context for this session host
            $shContext = Set-AzContext -SubscriptionId $shSubscription -DefaultProfile $AzureContext

            Update-AzWvdSessionHost `
                -HostPoolName $hostPoolName `
                -ResourceGroupName $shRg `
                -Name $sessionHostName `
                -AllowNewSession:$true `
                -DefaultProfile $shContext | Out-Null

            Write-Output "  Drain mode REMOVED on '$sessionHostName' - new sessions allowed"
            $undrainedCount++
        }
        catch {
            Write-Output "  ERROR: Failed to remove drain mode on '$sessionHostName': $_"
            $errorCount++
        }
    }
}

# ============================================================
# STEP 2: Re-enable Autoscale on Scaling Plans
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 2 - Re-enabling Autoscale on Scaling Plans..."
Write-Output "==========================================="

if ($disabledAutoscale.Count -eq 0) {
    Write-Output "  No Autoscale entries to re-enable."
}
else {
    # Group entries by Scaling Plan (multiple host pools may belong to the same plan)
    # Format of each entry: "ScalingPlanRG/ScalingPlanName/HostPoolArmPath"
    $scalingPlanGroups = @{}

    foreach ($entry in $disabledAutoscale) {
        # Split only the first two segments (RG and Name); the rest is the HostPoolArmPath
        $firstSlash  = $entry.IndexOf("/")
        $secondSlash = $entry.IndexOf("/", $firstSlash + 1)

        $spRg   = $entry.Substring(0, $firstSlash)
        $spName = $entry.Substring($firstSlash + 1, $secondSlash - $firstSlash - 1)
        $hpArm  = $entry.Substring($secondSlash + 1)

        $key = "$spRg/$spName"

        if (-not $scalingPlanGroups.ContainsKey($key)) {
            $scalingPlanGroups[$key] = @{
                ResourceGroupName = $spRg
                Name              = $spName
                HostPoolArmPaths  = @()
            }
        }
        $scalingPlanGroups[$key].HostPoolArmPaths += $hpArm
    }

    foreach ($key in $scalingPlanGroups.Keys) {
        $spInfo = $scalingPlanGroups[$key]

        try {
            Write-Output "  Scaling Plan '$($spInfo.Name)' (RG: $($spInfo.ResourceGroupName)):"

            # Extract the subscription from the first HostPoolArmPath
            $hpArmSplit     = $spInfo.HostPoolArmPaths[0] -split "/"
            $spSubscription = $hpArmSplit[2]

            # Set the correct subscription context for this scaling plan
            $spContext = Set-AzContext -SubscriptionId $spSubscription -DefaultProfile $AzureContext

            # Get the current scaling plan to preserve ALL host pool references
            $currentPlan = Get-AzWvdScalingPlan -ResourceGroupName $spInfo.ResourceGroupName `
                -Name $spInfo.Name -DefaultProfile $spContext

            # Build updated references: re-enable only the ones we disabled
            # Must pass ALL references because -HostPoolReference replaces the entire list
            $updatedRefs = @()
            foreach ($ref in $currentPlan.HostPoolReference) {
                if ($ref.HostPoolArmPath -in $spInfo.HostPoolArmPaths) {
                    Write-Output "    Re-enabling autoscale for Host Pool '$($ref.HostPoolArmPath.Split("/")[-1])'..."
                    $updatedRefs += @{
                        'HostPoolArmPath'    = $ref.HostPoolArmPath
                        'ScalingPlanEnabled' = $true
                    }
                    $autoscaleCount++
                }
                else {
                    # Keep existing state for host pools we didn't touch
                    $updatedRefs += @{
                        'HostPoolArmPath'    = $ref.HostPoolArmPath
                        'ScalingPlanEnabled' = $ref.ScalingPlanEnabled
                    }
                }
            }

            Update-AzWvdScalingPlan `
                -ResourceGroupName $spInfo.ResourceGroupName `
                -Name $spInfo.Name `
                -HostPoolReference $updatedRefs `
                -DefaultProfile $spContext | Out-Null

            Write-Output "    Scaling Plan '$($spInfo.Name)': Autoscale RE-ENABLED successfully."
        }
        catch {
            Write-Output "  ERROR: Failed to re-enable autoscale on '$($spInfo.Name)': $_"
            $errorCount++
        }
    }
}

# ============================================================
# STEP 3: Stop VMs That Were Started by Pre-Patching
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 3 - Stopping VMs previously started..."
Write-Output "==========================================="

if ($startedVMs.Count -eq 0) {
    Write-Output "  No VMs to stop."
}
else {
    foreach ($vmId in $startedVMs) {
        try {
            # Parse the VM resource ID
            $split          = $vmId -split "/"
            $vmSubscription = $split[2]
            $vmRg           = $split[4]
            $vmName         = $split[8]

            Write-Output "  Stopping VM: $vmName (RG: $vmRg, Sub: $vmSubscription)..."

            # Set the correct subscription context for the VM
            $vmContext = Set-AzContext -SubscriptionId $vmSubscription -DefaultProfile $AzureContext

            # Check current power state before stopping
            $vm = Get-AzVM -ResourceGroupName $vmRg -Name $vmName -Status -DefaultProfile $vmContext
            $powerStateCode = ($vm.Statuses | Where-Object { $_.Code -like "PowerState/*" }).Code
            $state = if ($powerStateCode) { $powerStateCode -replace "PowerState/", "" } else { "unknown" }

            if ($state -eq "running") {
                Stop-AzVM -ResourceGroupName $vmRg -Name $vmName -Force -NoWait -DefaultProfile $vmContext
                Write-Output "  Stop command sent for VM '$vmName' (async)"
                $stoppedCount++
            }
            elseif ($state -in @("deallocated", "stopped", "deallocating", "stopping")) {
                Write-Output "  VM '$vmName' is already $state. Skipping."
            }
            else {
                Write-Output "  WARNING: VM '$vmName' is in state '$state'. Attempting stop anyway..."
                Stop-AzVM -ResourceGroupName $vmRg -Name $vmName -Force -NoWait -DefaultProfile $vmContext
                $stoppedCount++
            }
        }
        catch {
            Write-Output "  ERROR: Failed to stop VM '$vmName': $_"
            $errorCount++
        }
    }
}

# ============================================================
# STEP 4: Cleanup Automation Variables
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 4 - Cleaning up Automation Variables..."
Write-Output "==========================================="

# Reset context to the Automation Account subscription using the plain string
Write-Output "  Resetting context to Automation Account subscription: $OriginalSubId"
$autoContext = Set-AzContext -SubscriptionId $OriginalSubId
Write-Output "  Context now on subscription: $($autoContext.Subscription.Id)"

if ($CleanupVariables) {
    $variableNames = @(
        "$RunId-StartedVMs",
        "$RunId-DisabledAutoscale",
        "$RunId-DrainedVMs"
    )

    foreach ($varName in $variableNames) {
        try {
            Remove-AzAutomationVariable -ResourceGroupName $ResourceGroup `
                -AutomationAccountName $AutomationAccount `
                -Name $varName `
                -DefaultProfile $autoContext
            Write-Output "  Removed variable: $varName"
        }
        catch {
            Write-Output "  WARNING: Could not remove variable '$varName': $_"
        }
    }
}
else {
    Write-Output "  Cleanup skipped (CleanupVariables = `$false). Variables retained for reference."
}

# ============================================================
# REGION: Summary
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "POST-PATCHING RESTORE COMPLETED - $RunId"
Write-Output "==========================================="
Write-Output "Session Hosts undrained     : $undrainedCount / $($drainedVMs.Count)"
Write-Output "Autoscale entries re-enabled: $autoscaleCount / $($disabledAutoscale.Count)"
Write-Output "VMs stopped (deallocating)  : $stoppedCount / $($startedVMs.Count)"
Write-Output "Errors encountered          : $errorCount"
Write-Output ""
if ($errorCount -gt 0) {
    Write-Output "WARNING: $errorCount error(s) occurred. Review the log above for details."
}
else {
    Write-Output "All operations completed successfully. AVD environment restored."
}
Write-Output "==========================================="
