<#
.SYNOPSIS
    Azure Automation Runbook - AVD Pre-Patching Preparation

.DESCRIPTION
    This runbook prepares Azure Virtual Desktop (AVD) environments for Intune patching.
    Based on Timothy Ransom's approach (https://github.com/Xengrath/Scripts) and
    Niels Kok's autoscale management (https://www.nielskok.tech/).

    The script performs the following actions:
    1. Retrieves all AVD Host Pools and their Session Hosts
    2. Retrieves all AVD Scaling Plans and checks if Autoscale is enabled
    3. Disables Autoscale on each Scaling Plan for every Host Pool (Niels Kok method)
    4. Enables drain mode on all Session Hosts
    5. Sends a warning message to active user sessions and disconnects them
    6. Starts all stopped/deallocated Session Host VMs

    State is stored in Azure Automation Variables so a post-script can reverse
    the changes (re-enable autoscale, disable drain mode, stop VMs).

    Designed to run in an Azure Automation Account using a System-Assigned Managed Identity.

.PARAMETER SubscriptionId
    Optional. Target a specific subscription. If omitted, uses the Managed Identity default.

.PARAMETER MessageTitle
    Optional. Title of the message sent to active AVD user sessions before disconnect.

.PARAMETER MessageBody
    Optional. Body of the message sent to active AVD user sessions before disconnect.

.PARAMETER DisconnectDelaySeconds
    Optional. Seconds to wait after sending a message before forcibly disconnecting active sessions.
    Default: 90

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
    [string]$MessageTitle = "Azure Virtual Desktop - Scheduled Maintenance",

    [Parameter(Mandatory = $false)]
    [string]$MessageBody = "Dear User`n`nThe server you are currently connected to is going into scheduled, unattended, automated maintenance.`n`nPlease save your work immediately, you will be disconnected shortly.",

    [Parameter(Mandatory = $false)]
    [int]$DisconnectDelaySeconds = 90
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
# A plain string is immune to mutation and guarantees we can always return to the
# correct subscription (where the Automation Account lives).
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
# REGION: Generate RunId and Create State Variables
# ============================================================
$runId = "PrePatching-" + (Get-Date -Format "yyyyMMdd-HHmmss")
Write-Output "Run ID: $runId"

# They will be UPDATED at the end of the script with Set-AzAutomationVariable.
try {
    New-AzAutomationVariable -ResourceGroupName $ResourceGroup `
        -AutomationAccountName $AutomationAccount `
        -Name "$runId-StartedVMs" -Value "" -Encrypted $false `
        -DefaultProfile $AzureContext | Out-Null

    New-AzAutomationVariable -ResourceGroupName $ResourceGroup `
        -AutomationAccountName $AutomationAccount `
        -Name "$runId-DisabledAutoscale" -Value "" -Encrypted $false `
        -DefaultProfile $AzureContext | Out-Null

    New-AzAutomationVariable -ResourceGroupName $ResourceGroup `
        -AutomationAccountName $AutomationAccount `
        -Name "$runId-DrainedVMs" -Value "" -Encrypted $false `
        -DefaultProfile $AzureContext | Out-Null

    Write-Output "State variables created (empty) for RunId: $runId"
}
catch {
    Write-Output "ERROR creating state variables: $_"
    throw $_
}

# ============================================================
# REGION: Initialize Collections
# ============================================================
$startedMachines      = @()
$disabledAutoscale    = @()   # Format: "ScalingPlanRG/ScalingPlanName/HostPoolArmPath"
$drainedMachines      = @()
$sessionsToDisconnect = @()
$startableStates      = "stopped", "stopping", "deallocated", "deallocating"

# ============================================================
# STEP 1: Get All AVD Host Pools
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 1 - Retrieving all AVD Host Pools..."
Write-Output "==========================================="

$AVDHostPools = Get-AzResource -ResourceType "Microsoft.DesktopVirtualization/hostpools" -DefaultProfile $AzureContext

if (-not $AVDHostPools -or $AVDHostPools.Count -eq 0) {
    Write-Output "No AVD Host Pools found in subscription '$OriginalSubId'. Exiting."
    return
}

Write-Output "Found $($AVDHostPools.Count) Host Pool(s):"
foreach ($hp in $AVDHostPools) {
    Write-Output "  - $($hp.Name) (RG: $($hp.ResourceGroupName))"
}

# ============================================================
# STEP 2: Get All AVD Scaling Plans
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 2 - Retrieving all AVD Scaling Plans..."
Write-Output "==========================================="

# Get-AzWvdScalingPlan lists all scaling plans in the current subscription context
$AVDScalingPlans = Get-AzWvdScalingPlan -DefaultProfile $AzureContext

if ($AVDScalingPlans -and $AVDScalingPlans.Count -gt 0) {
    Write-Output "Found $($AVDScalingPlans.Count) Scaling Plan(s):"
    foreach ($sp in $AVDScalingPlans) {
        foreach ($ref in $sp.HostPoolReference) {
            $hpName = $ref.HostPoolArmPath.Split("/")[-1]
            Write-Output "  - $($sp.Name) | Host Pool: $hpName | Autoscale Enabled: $($ref.ScalingPlanEnabled)"
        }
    }
}
else {
    Write-Output "No Scaling Plans found."
    $AVDScalingPlans = @()
}

# ============================================================
# STEP 3: Disable Autoscale (Niels Kok Method)
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEP 3 - Disabling Autoscale on Host Pools..."
Write-Output "==========================================="

# We must pass ALL host pool references (not just the modified ones) because the
# -HostPoolReference parameter REPLACES the entire list.

foreach ($AVDScalingPlan in $AVDScalingPlans) {
    $scalingPlanRg   = $AVDScalingPlan.Id.Split("/")[4]
    $scalingPlanName = $AVDScalingPlan.Name

    # Build updated host pool references with autoscale disabled
    $updatedRefs = @()
    $hasChanges  = $false

    foreach ($ref in $AVDScalingPlan.HostPoolReference) {
        if ($ref.ScalingPlanEnabled -eq $true) {
            Write-Output "  Scaling Plan '$scalingPlanName': Disabling autoscale for Host Pool '$($ref.HostPoolArmPath.Split("/")[-1])'..."

            $updatedRefs += @{
                'HostPoolArmPath'    = $ref.HostPoolArmPath
                'ScalingPlanEnabled' = $false
            }

            # Track for post-script: "ScalingPlanRG/ScalingPlanName/HostPoolArmPath"
            $disabledAutoscale += "$scalingPlanRg/$scalingPlanName/$($ref.HostPoolArmPath)"
            $hasChanges = $true
        }
        else {
            Write-Output "  Scaling Plan '$scalingPlanName': Autoscale already disabled for Host Pool '$($ref.HostPoolArmPath.Split("/")[-1])'"
            $updatedRefs += @{
                'HostPoolArmPath'    = $ref.HostPoolArmPath
                'ScalingPlanEnabled' = $false
            }
        }
    }

    if ($hasChanges) {
        try {
            Update-AzWvdScalingPlan `
                -ResourceGroupName $scalingPlanRg `
                -Name $scalingPlanName `
                -HostPoolReference $updatedRefs `
                -DefaultProfile $AzureContext | Out-Null

            Write-Output "  Scaling Plan '$scalingPlanName': Autoscale DISABLED successfully."
        }
        catch {
            Write-Output "  ERROR disabling autoscale on '$scalingPlanName': $_"
        }
    }
}

Write-Output "  Autoscale entries to track: $($disabledAutoscale.Count)"
foreach ($entry in $disabledAutoscale) {
    Write-Output "    -> $entry"
}

# ============================================================
# STEPS 4-6: Process Each Host Pool and Its Session Hosts
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "STEPS 4-6 - Processing Session Hosts..."
Write-Output "==========================================="

foreach ($AVDHostPool in $AVDHostPools) {
    Write-Output ""
    Write-Output "--- Host Pool: $($AVDHostPool.Name) (RG: $($AVDHostPool.ResourceGroupName)) ---"

    # Get all session hosts in this host pool
    $AVDSessionHosts = Get-AzWvdSessionHost -HostPoolName $AVDHostPool.Name `
        -ResourceGroupName $AVDHostPool.ResourceGroupName `
        -DefaultProfile $AzureContext

    if (-not $AVDSessionHosts -or $AVDSessionHosts.Count -eq 0) {
        Write-Output "  No Session Hosts found in Host Pool '$($AVDHostPool.Name)'. Skipping."
        continue
    }

    Write-Output "  Found $($AVDSessionHosts.Count) Session Host(s)"

    foreach ($AVDSessionHost in $AVDSessionHosts) {
        $vmId = $AVDSessionHost.ResourceId
        $sessionHostShortName = $AVDSessionHost.Name.Split("/")[1]

        if (-not $vmId) {
            Write-Output "  Session Host '$sessionHostShortName' has no VM ResourceId. Skipping."
            continue
        }

        $split          = $vmId -split "/"
        $vmSubscription = $split[2]
        $vmRg           = $split[4]
        $vmName         = $split[8]

        Write-Output ""
        Write-Output "  Processing VM: $vmName (Session Host: $sessionHostShortName)"

        # Get a subscription context for the VM (may be in a different subscription)
        $vmContext = Set-AzContext -SubscriptionId $vmSubscription -DefaultProfile $AzureContext

        # ---- STEP 4: Enable Drain Mode ----
        if ($AVDSessionHost.AllowNewSession -eq $true) {
            Write-Output "    [STEP 4] Enabling drain mode on '$sessionHostShortName'..."

            try {
                Update-AzWvdSessionHost `
                    -HostPoolName $AVDHostPool.Name `
                    -ResourceGroupName $AVDHostPool.ResourceGroupName `
                    -Name $sessionHostShortName `
                    -AllowNewSession:$false `
                    -DefaultProfile $AzureContext | Out-Null

                Write-Output "    Drain mode ENABLED on '$sessionHostShortName'"

                # Track the session host ARM ID for post-script
                $drainedMachines += $AVDSessionHost.Id
            }
            catch {
                Write-Output "    ERROR enabling drain mode on '$sessionHostShortName': $_"
            }
        }
        else {
            Write-Output "    [STEP 4] Drain mode already enabled on '$sessionHostShortName'"
        }

        # ---- STEP 5: Handle Active User Sessions ----
        if ($AVDSessionHost.Session -gt 0) {
            Write-Output "    [STEP 5] Session Host has $($AVDSessionHost.Session) active session(s)"

            $ConnectedSessions = Get-AzWvdUserSession `
                -HostPoolName $AVDHostPool.Name `
                -ResourceGroupName $AVDHostPool.ResourceGroupName `
                -SessionHostName $sessionHostShortName `
                -DefaultProfile $AzureContext

            foreach ($ConnectedSession in $ConnectedSessions) {
                $SessionId = $ConnectedSession.Name.Split("/")[2]

                if ($ConnectedSession.SessionState -eq "Active") {
                    Write-Output "    Sending warning message to active session $SessionId..."

                    try {
                        Send-AzWvdUserSessionMessage `
                            -ResourceGroupName $AVDHostPool.ResourceGroupName `
                            -HostPoolName $AVDHostPool.Name `
                            -SessionHostName $sessionHostShortName `
                            -UserSessionId $SessionId `
                            -MessageTitle $MessageTitle `
                            -MessageBody $MessageBody `
                            -DefaultProfile $AzureContext
                    }
                    catch {
                        Write-Output "    WARNING: Failed to send message to session $SessionId : $_"
                    }

                    # Queue for batch disconnect after delay
                    $sessionsToDisconnect += [PSCustomObject]@{
                        ResourceGroupName = $AVDHostPool.ResourceGroupName
                        HostPoolName      = $AVDHostPool.Name
                        SessionHostName   = $sessionHostShortName
                        SessionId         = $SessionId
                    }
                    Write-Output "    Session $SessionId queued for disconnect after ${DisconnectDelaySeconds}s delay"
                }
                else {
                    # Disconnected/idle sessions - remove immediately
                    Write-Output "    Removing non-active session $SessionId (state: $($ConnectedSession.SessionState))..."
                    try {
                        Remove-AzWvdUserSession `
                            -ResourceGroupName $AVDHostPool.ResourceGroupName `
                            -HostPoolName $AVDHostPool.Name `
                            -SessionHostName $sessionHostShortName `
                            -Id $SessionId `
                            -Force `
                            -DefaultProfile $AzureContext
                    }
                    catch {
                        Write-Output "    WARNING: Failed to remove session $SessionId : $_"
                    }
                }
            }
        }
        else {
            Write-Output "    [STEP 5] No active sessions on '$sessionHostShortName'"
        }

        # ---- STEP 6: Start VM if stopped/deallocated ----
        $vm = Get-AzVM -ResourceGroupName $vmRg -Name $vmName -Status -DefaultProfile $vmContext
        $powerStateCode = ($vm.Statuses | Where-Object { $_.Code -like "PowerState/*" }).Code
        $state = if ($powerStateCode) { $powerStateCode -replace "PowerState/", "" } else { "unknown" }

        if ($state -in $startableStates) {
            Write-Output "    [STEP 6] VM '$vmName' state: $state -> Starting..."

            $startedMachines += $vmId

            # -NoWait tells Azure to start the VM server-side asynchronously.
            # No ThreadJob needed — avoids the Az context inheritance issue in Automation sandbox.
            Start-AzVM -ResourceGroupName $vmRg -Name $vmName -NoWait -DefaultProfile $vmContext

            Write-Output "    Start command sent for VM '$vmName' (async)"
        }
        else {
            Write-Output "    [STEP 6] VM '$vmName' state: $state -> No action needed"
        }
    }
}

# ============================================================
# REGION: Disconnect Active Sessions After Delay
# ============================================================
if ($sessionsToDisconnect.Count -gt 0) {
    Write-Output ""
    Write-Output "==========================================="
    Write-Output "Waiting $DisconnectDelaySeconds seconds before disconnecting $($sessionsToDisconnect.Count) session(s)..."
    Write-Output "==========================================="

    Start-Sleep -Seconds $DisconnectDelaySeconds

    # Reset context for WVD operations
    $wvdContext = Set-AzContext -SubscriptionId $OriginalSubId

    foreach ($session in $sessionsToDisconnect) {
        try {
            Write-Output "  Disconnecting session $($session.SessionId) on $($session.SessionHostName)..."
            Remove-AzWvdUserSession `
                -ResourceGroupName $session.ResourceGroupName `
                -HostPoolName $session.HostPoolName `
                -SessionHostName $session.SessionHostName `
                -Id $session.SessionId `
                -Force `
                -DefaultProfile $wvdContext
            Write-Output "  Session $($session.SessionId) disconnected successfully"
        }
        catch {
            Write-Output "  WARNING: Failed to disconnect session $($session.SessionId): $_"
        }
    }
}
else {
    Write-Output ""
    Write-Output "No active sessions to disconnect."
}

# ============================================================
# REGION: Store State in Automation Variables
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "Storing state for post-script cleanup..."
Write-Output "==========================================="

# CRITICAL: Reset context to the ORIGINAL subscription where the Automation Account lives.
# Use the plain string $OriginalSubId (not $AzureContext.Subscription.Id which may have been mutated).
Write-Output "  Resetting context to Automation Account subscription: $OriginalSubId"
$autoContext = Set-AzContext -SubscriptionId $OriginalSubId
Write-Output "  Context now on subscription: $($autoContext.Subscription.Id)"

$startedCSV    = $startedMachines -join ","
$autoscaleCSV  = $disabledAutoscale -join ","
$drainedCSV    = $drainedMachines -join ","

Write-Output ""
Write-Output "  Data to store:"
Write-Output "    StartedVMs ($($startedMachines.Count)): $startedCSV"
Write-Output "    DisabledAutoscale ($($disabledAutoscale.Count)): $autoscaleCSV"
Write-Output "    DrainedVMs ($($drainedMachines.Count)): $drainedCSV"

# Update the state variables that were created at the beginning of the script.
# Using Set-AzAutomationVariable with explicit -DefaultProfile to ensure correct subscription.
# If Set fails, fallback to Remove + New.

$variableUpdates = @(
    @{ Name = "$runId-StartedVMs";        Value = $startedCSV },
    @{ Name = "$runId-DisabledAutoscale"; Value = $autoscaleCSV },
    @{ Name = "$runId-DrainedVMs";        Value = $drainedCSV }
)

foreach ($var in $variableUpdates) {
    $varName  = $var.Name
    $varValue = $var.Value

    try {
        Set-AzAutomationVariable -ResourceGroupName $ResourceGroup `
            -AutomationAccountName $AutomationAccount `
            -Name $varName `
            -Value $varValue `
            -Encrypted $false `
            -DefaultProfile $autoContext
        Write-Output "    SET OK: $varName"
    }
    catch {
        Write-Output "    SET FAILED for '$varName': $_ -> Trying Remove + New..."
        try {
            Remove-AzAutomationVariable -ResourceGroupName $ResourceGroup `
                -AutomationAccountName $AutomationAccount `
                -Name $varName `
                -DefaultProfile $autoContext `
                -ErrorAction SilentlyContinue

            New-AzAutomationVariable -ResourceGroupName $ResourceGroup `
                -AutomationAccountName $AutomationAccount `
                -Name $varName `
                -Value $varValue `
                -Encrypted $false `
                -DefaultProfile $autoContext | Out-Null
            Write-Output "    RECREATED OK: $varName"
        }
        catch {
            Write-Output "    CRITICAL: Failed to store '$varName': $_"
        }
    }
}

# ============================================================
# REGION: Verify Stored Variables
# ============================================================
Write-Output ""
Write-Output "  --- VERIFICATION (reading back stored values) ---"

$verify1 = (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
    -AutomationAccountName $AutomationAccount `
    -Name "$runId-StartedVMs" `
    -DefaultProfile $autoContext).Value

$verify2 = (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
    -AutomationAccountName $AutomationAccount `
    -Name "$runId-DisabledAutoscale" `
    -DefaultProfile $autoContext).Value

$verify3 = (Get-AzAutomationVariable -ResourceGroupName $ResourceGroup `
    -AutomationAccountName $AutomationAccount `
    -Name "$runId-DrainedVMs" `
    -DefaultProfile $autoContext).Value

Write-Output "    StartedVMs value       : '$verify1'"
Write-Output "    DisabledAutoscale value: '$verify2'"
Write-Output "    DrainedVMs value       : '$verify3'"

# Check if verification matches what we intended to store
$allMatch = $true
if ($verify1 -ne $startedCSV) {
    Write-Output "    WARNING: StartedVMs mismatch! Expected '$startedCSV' but got '$verify1'"
    $allMatch = $false
}
if ($verify2 -ne $autoscaleCSV) {
    Write-Output "    WARNING: DisabledAutoscale mismatch! Expected '$autoscaleCSV' but got '$verify2'"
    $allMatch = $false
}
if ($verify3 -ne $drainedCSV) {
    Write-Output "    WARNING: DrainedVMs mismatch! Expected '$drainedCSV' but got '$verify3'"
    $allMatch = $false
}

if ($allMatch) {
    Write-Output "    All variables verified OK."
}

# ============================================================
# REGION: Summary
# ============================================================
Write-Output ""
Write-Output "==========================================="
Write-Output "PRE-PATCHING COMPLETED - $runId"
Write-Output "==========================================="
Write-Output "Host Pools processed       : $($AVDHostPools.Count)"
Write-Output "VMs started                : $($startedMachines.Count)"
Write-Output "Autoscale entries disabled : $($disabledAutoscale.Count)"
Write-Output "Session Hosts drained      : $($drainedMachines.Count)"
Write-Output "Sessions disconnected      : $($sessionsToDisconnect.Count)"
Write-Output ""
Write-Output "State stored with prefix '$runId' for post-script cleanup."
Write-Output "==========================================="
