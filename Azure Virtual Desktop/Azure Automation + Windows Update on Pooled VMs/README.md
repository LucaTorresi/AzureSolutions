# AVD Intune Patching - Azure Automation Runbooks

Automated pre-patching and post-patching solution for Azure Virtual Desktop (AVD) session hosts managed by Microsoft Intune. Uses Azure Automation runbooks to safely prepare AVD environments before patching and restore them afterward.

Based on [Timothy Ransom's approach](https://medium.com/@xengrath/patch-avd-session-hosts-using-azure-automation-update-management-885e130054e6) and [Niels Kok's autoscale management](https://www.nielskok.tech/azure-virtual-desktop/enable-or-disable-autoscaling-on-avd-hostpool-with-powershell/).

---

## Architecture Overview

```
┌──────────────────────────────────────────────────────────────────────────┐
│                        Azure Automation Account                          │
│                   (System-Assigned Managed Identity)                     │
│                                                                          │
│  ┌─────────────────────────┐       ┌──────────────────────────┐          │
│  │  AVD-PrePatching        │       │  AVD-PostPatching        │          │
│  │  Runbook                │       │  Runbook                 │          │
│  │                         │       │                          │          │
│  │  1. Get Host Pools      │       │  1. Read State Variables │          │
│  │  2. Get Scaling Plans   │       │  2. Remove Drain Mode    │          │
│  │  3. Disable Autoscale   │──┐    │  3. Re-enable Autoscale  │          │
│  │  4. Enable Drain Mode   │  │    │  4. Stop VMs             │          │
│  │  5. Disconnect Users    │  │    │  5. Cleanup Variables    │          │
│  │  6. Start VMs           │  │    │                          │          │
│  └─────────────────────────┘  │    └──────────┬───────────────┘          │
│                               │               │                          │
│  ┌────────────────────────────▼───────────────┴─────────────────┐        │
│  │              Automation Variables (State Store)              │        │
│  │                                                              │        │
│  │  PrePatching-YYYYMMDD-HHmmss-StartedVMs        (CSV of IDs)  │        │
│  │  PrePatching-YYYYMMDD-HHmmss-DisabledAutoscale (CSV of IDs)  │        │
│  │  PrePatching-YYYYMMDD-HHmmss-DrainedVMs        (CSV of IDs)  │        │
│  └──────────────────────────────────────────────────────────────┘        │
└──────────────────────────────────────────────────────────────────────────┘
         │                          │                        │
         ▼                          ▼                        ▼
┌─────────────────┐   ┌──────────────────────┐   ┌──────────────────┐
│  AVD Host Pools  │   │  AVD Scaling Plans   │   │  Session Host    │
│                  │   │                      │   │  VMs             │
│  - HostPool-01   │   │  - ScalingPlan-01    │   │                  │
│  - HostPool-02   │   │    (Autoscale On/Off)│   │  - VM-SH-01      │
│                  │   │                      │   │  - VM-SH-02      │
│  Session Hosts:  │   │  Uses Niels Kok's    │   │  - VM-SH-03      │
│  - Drain Mode    │   │  Update-AzWvd...     │   │                  │
│  - User Sessions │   │  ScalingPlan method  │   │  Start/Stop via  │
│                  │   │                      │   │  Start-AzVM      │
└─────────────────┘   └──────────────────────┘   │  -NoWait          │
                                                  └──────────────────┘
         │
         ▼
┌──────────────────┐
│  Intune Patching │
│                  │
│  Updates are     │
│  deployed to     │
│  running VMs     │
│  while drain     │
│  mode prevents   │
│  new sessions    │
└──────────────────┘
```

### Workflow Sequence

```
 PATCHING CYCLE
 ══════════════

 ┌──────────┐     ┌──────────────────┐     ┌──────────────────┐     ┌──────────┐
 │  Normal  │────▶│  Pre-Patching    │────▶│  Intune Patching │────▶│  Post-   │
 │  State   │     │  Runbook         │     │  Window          │     │  Patching │
 │          │     │                  │     │                  │     │  Runbook  │
 │ Autoscale│     │ Autoscale OFF    │     │ Updates install  │     │          │
 │ ON       │     │ Drain Mode ON    │     │ on running VMs   │     │ Restore  │
 │ VMs may  │     │ Users warned &   │     │ No new users     │     │ all to   │
 │ be off   │     │   disconnected   │     │ can connect      │     │ normal   │
 │          │     │ All VMs started  │     │                  │     │          │
 └──────────┘     │ State saved      │     └──────────────────┘     └──────────┘
                  └──────────────────┘                                    │
                                                                          │
                  ┌───────────────────────────────────────────────────────┘
                  ▼
             ┌──────────┐
             │  Normal  │
             │  State   │
             │ Restored │
             └──────────┘
```

---

## Prerequisites

### Required Az PowerShell Modules

The following modules must be imported into the Azure Automation Account:

| Module | Purpose |
|--------|---------|
| `Az.Accounts` | Authentication, context management (`Connect-AzAccount`, `Set-AzContext`) |
| `Az.Compute` | VM operations (`Get-AzVM`, `Start-AzVM`, `Stop-AzVM`) |
| `Az.DesktopVirtualization` | AVD operations (`Get-AzWvdSessionHost`, `Update-AzWvdScalingPlan`, etc.) |
| `Az.Resources` | Resource discovery (`Get-AzResource`, `Get-AzAutomationJob`, `*-AzAutomationVariable`) |

### Azure Automation Account

- **Runtime**: PowerShell 5.1 or 7.2+
- **Identity**: System-Assigned Managed Identity must be **enabled**

---

## Step-by-Step Implementation Guide

### Step 1: Create an Azure Automation Account

1. Navigate to **Azure Portal** > **Automation Accounts** > **+ Create**
2. Fill in:
   - **Name**: e.g. `aa-avd-patching-prod-01`
   - **Resource Group**: e.g. `RG-AVD-Automation`
   - **Region**: Same region as your AVD resources
3. Under **Identity**, ensure **System assigned** is set to **On**
4. Click **Review + Create** > **Create**

### Step 2: Import Required PowerShell Modules

1. In the Automation Account, go to **Shared Resources** > **Modules**
2. Click **+ Add a module** > **Browse from gallery**
3. Import the following modules **in order** (dependencies first):

   | Order | Module | Notes |
   |-------|--------|-------|
   | 1 | `Az.Accounts` | Must be imported first (dependency for all others) |
   | 2 | `Az.Resources` | Depends on Az.Accounts |
   | 3 | `Az.Compute` | Depends on Az.Accounts |
   | 4 | `Az.DesktopVirtualization` | Depends on Az.Accounts |

4. Wait for each module to reach **Available** status before importing the next

### Step 3: Assign RBAC Roles to the Managed Identity

The System-Assigned Managed Identity needs specific permissions. Assign the following roles at the appropriate scope (subscription or resource group level).

#### Required RBAC Role Assignments

| # | Role | Scope | Purpose |
|---|------|-------|---------|
| 1 | **Desktop Virtualization Contributor** | Subscription or AVD Resource Group | Manage Host Pools, Session Hosts, Scaling Plans, User Sessions (drain mode, disconnect users, enable/disable autoscale) |
| 2 | **Virtual Machine Contributor** | Subscription or VM Resource Group | Start and stop Session Host VMs (`Start-AzVM`, `Stop-AzVM`) |
| 3 | **Reader** | Subscription | Discover resources (`Get-AzResource`), read VM status, list host pools |
| 4 | **Automation Contributor** | Automation Account Resource Group | Create, read, update, and delete Automation Variables for state tracking; discover the Automation Account via `Get-AzAutomationJob` |

#### How to Assign Roles

**Option A: Azure Portal**

1. Navigate to the target **Subscription** (or Resource Group)
2. Go to **Access control (IAM)** > **+ Add** > **Add role assignment**
3. Select the role (e.g., `Desktop Virtualization Contributor`)
4. Click **Members** > **+ Select members** > change **Assign access to** to **Managed identity**
5. Select the Automation Account's System-Assigned Managed Identity
6. Click **Review + assign**
7. Repeat for each role

**Option B: PowerShell**

```powershell
# Variables
$AutomationAccountName = "aa-avd-patching-prod-01"
$AutomationRG          = "RG-AVD-Automation"
$SubscriptionId        = "<your-subscription-id>"

# Get the Managed Identity Object ID
$identity = (Get-AzAutomationAccount -ResourceGroupName $AutomationRG `
    -Name $AutomationAccountName).Identity.PrincipalId

# Assign roles at subscription scope
$roles = @(
    "Desktop Virtualization Contributor",
    "Virtual Machine Contributor",
    "Reader"
)

foreach ($role in $roles) {
    New-AzRoleAssignment -ObjectId $identity `
        -RoleDefinitionName $role `
        -Scope "/subscriptions/$SubscriptionId"
}

# Assign Automation Contributor at the Automation Account's resource group
New-AzRoleAssignment -ObjectId $identity `
    -RoleDefinitionName "Automation Contributor" `
    -Scope "/subscriptions/$SubscriptionId/resourceGroups/$AutomationRG"
```

### Step 4: Import the Runbooks

1. In the Automation Account, go to **Process Automation** > **Runbooks**
2. Click **+ Create a runbook**

**Pre-Patching Runbook:**
   - **Name**: `AVD-PrePatching-Runbook`
   - **Runbook type**: PowerShell
   - **Runtime version**: 5.1 (or 7.2)
   - Paste the contents of `AVD-PrePatching-Runbook.ps1`
   - Click **Save** > **Publish**

**Post-Patching Runbook:**
   - **Name**: `AVD-PostPatching-Runbook`
   - **Runbook type**: PowerShell
   - **Runtime version**: 5.1 (or 7.2) — must match the pre-patching runbook
   - Paste the contents of `AVD-PostPatching-Runbook.ps1`
   - Click **Save** > **Publish**

### Step 5: Schedule or Trigger the Runbooks

#### Option A: Manual Execution

1. Go to the runbook > **Start**
2. Fill in optional parameters:
   - `SubscriptionId` — target subscription (leave blank for default)
   - `MessageTitle` / `MessageBody` — custom user notification
   - `DisconnectDelaySeconds` — wait time before disconnecting (default: 90)
3. Click **OK** to start

#### Option B: Schedule-Based Execution

1. Go to the runbook > **Schedules** > **+ Add a schedule**
2. Create a schedule for the pre-patching runbook (e.g., every Tuesday at 22:00)
3. Create a schedule for the post-patching runbook (e.g., every Wednesday at 06:00)

#### Option C: Webhook or Event-Driven

Create a webhook on the runbook and trigger it from an external system (e.g., Intune compliance policy, Azure DevOps pipeline).

### Step 6: Verify Execution

After the pre-patching runbook runs, check:

1. **Runbook output** — look for:
   - `Data to store:` lines showing collected state
   - `SET OK` or `RECREATED OK` for variable updates
   - `VERIFICATION` block showing stored values match expectations
2. **Automation Variables** — navigate to **Shared Resources** > **Variables** and confirm:
   - `PrePatching-YYYYMMDD-HHmmss-StartedVMs` contains VM resource IDs
   - `PrePatching-YYYYMMDD-HHmmss-DisabledAutoscale` contains scaling plan entries
   - `PrePatching-YYYYMMDD-HHmmss-DrainedVMs` contains session host IDs
3. **AVD Host Pools** — verify drain mode is enabled and autoscale is off
4. **VMs** — should all be in `Running` state

---

## Code Explanation

### Pre-Patching Runbook (`AVD-PrePatching-Runbook.ps1`)

#### Authentication & Context Management

```powershell
Disable-AzContextAutosave -Scope Process
$AzureContext = (Connect-AzAccount -Identity).Context
$AzureContext = Set-AzContext -SubscriptionId $AzureContext.Subscription.Id -DefaultProfile $AzureContext
$OriginalSubId = $AzureContext.Subscription.Id    # <-- Plain string, immune to mutation
```

- `Disable-AzContextAutosave` prevents the runbook from using a cached context from a previous run
- `Connect-AzAccount -Identity` authenticates using the System-Assigned Managed Identity
- `$OriginalSubId` is stored as a **plain string** — this is critical because `$AzureContext` is a reference type that can be mutated when `Set-AzContext` is called for VMs in other subscriptions. The string ensures we can always return to the correct subscription

#### Automation Account Discovery

```powershell
$AutomationResource = Get-AzResource -ResourceType Microsoft.Automation/AutomationAccounts
foreach ($Automation in $AutomationResource) {
    $Job = Get-AzAutomationJob ... -Id $PSPrivateMetadata.JobId.Guid
    if (-not [string]::IsNullOrEmpty($Job)) {
        $ResourceGroup     = $Job.ResourceGroupName
        $AutomationAccount = $Job.AutomationAccountName
        break
    }
}
```

Uses `$PSPrivateMetadata.JobId.Guid` (a built-in variable containing the current job ID) to match against all Automation Accounts and discover which one is running this runbook. This avoids hardcoding the Automation Account name or resource group.

#### State Variable Creation (Ransom Pattern)

```powershell
$runId = "PrePatching-" + (Get-Date -Format "yyyyMMdd-HHmmss")

New-AzAutomationVariable ... -Name "$runId-StartedVMs"        -Value "" -Encrypted $false
New-AzAutomationVariable ... -Name "$runId-DisabledAutoscale"  -Value "" -Encrypted $false
New-AzAutomationVariable ... -Name "$runId-DrainedVMs"         -Value "" -Encrypted $false
```

Following Timothy Ransom's pattern: three Automation Variables are created at the start with empty values. The unique `$runId` timestamp prefix allows multiple runs to coexist without overwriting each other. Variables are updated at the end of the script with actual data.

#### Step 3: Disable Autoscale (Niels Kok Method)

```powershell
$updatedRefs += @{
    'HostPoolArmPath'    = $ref.HostPoolArmPath
    'ScalingPlanEnabled' = $false
}

Update-AzWvdScalingPlan `
    -ResourceGroupName $scalingPlanRg `
    -Name $scalingPlanName `
    -HostPoolReference $updatedRefs
```

Uses `Update-AzWvdScalingPlan` with the `-HostPoolReference` parameter to toggle autoscaling on/off per host pool, as described in [Niels Kok's blog](https://www.nielskok.tech/azure-virtual-desktop/enable-or-disable-autoscaling-on-avd-hostpool-with-powershell/). **All** host pool references must be passed because the parameter replaces the entire list (not a merge operation).

Each disabled entry is tracked as `"ScalingPlanRG/ScalingPlanName/HostPoolArmPath"` for the post-patching runbook to re-enable.

#### Step 4: Drain Mode

```powershell
Update-AzWvdSessionHost `
    -HostPoolName $AVDHostPool.Name `
    -ResourceGroupName $AVDHostPool.ResourceGroupName `
    -Name $sessionHostShortName `
    -AllowNewSession:$false `
    -DefaultProfile $AzureContext
```

Sets `AllowNewSession` to `$false`, preventing new user connections while existing sessions finish. The session host's ARM ID is stored for the post-patching runbook to reverse.

#### Step 5: User Session Handling

```powershell
# Active sessions: warn first, then batch disconnect after delay
Send-AzWvdUserSessionMessage ... -MessageTitle $MessageTitle -MessageBody $MessageBody
$sessionsToDisconnect += [PSCustomObject]@{ ... }

# Non-active sessions: remove immediately
Remove-AzWvdUserSession ... -Force
```

Active sessions receive a warning message, then are batch-disconnected after a configurable delay (`-DisconnectDelaySeconds`, default 90s). Idle/disconnected sessions are removed immediately.

#### Step 6: Start VMs

```powershell
Start-AzVM -ResourceGroupName $vmRg -Name $vmName -NoWait -DefaultProfile $vmContext
```

Uses `-NoWait` for server-side async VM start. This avoids the need for `ThreadJob` module, which doesn't work reliably in Azure Automation because `Disable-AzContextAutosave -Scope Process` only affects the main runspace — thread jobs would inherit an empty context and fail silently.

#### State Storage with Verification

```powershell
$autoContext = Set-AzContext -SubscriptionId $OriginalSubId   # Reset to automation sub

Set-AzAutomationVariable ... -Name $varName -Value $varValue -DefaultProfile $autoContext

# Fallback if Set fails:
Remove-AzAutomationVariable ... ; New-AzAutomationVariable ... -Value $varValue

# Read back and verify:
$verify1 = (Get-AzAutomationVariable ... -DefaultProfile $autoContext).Value
```

The context is reset to the original subscription using the immutable `$OriginalSubId` string. Variables are updated with `Set-AzAutomationVariable`; if that fails (a known issue in some Az module versions), a fallback `Remove` + `New` pattern is used. Finally, all three variables are read back and compared against expected values.

---

### Post-Patching Runbook (`AVD-PostPatching-Runbook.ps1`)

#### RunId Auto-Detection

```powershell
$allVariables = Get-AzAutomationVariable ...
$prePatchingRunIds = $allVariables `
    | Where-Object { $_.Name -match "^PrePatching-\d{8}-\d{6}-" } `
    | ForEach-Object { $_.Name -replace "-(StartedVMs|DisabledAutoscale|DrainedVMs)$", "" } `
    | Select-Object -Unique | Sort-Object -Descending
$RunId = $prePatchingRunIds | Select-Object -First 1
```

If no `-RunId` is specified, the runbook scans all Automation Variables for the `PrePatching-*` naming pattern, extracts unique run IDs, and picks the most recent one (sorted descending by timestamp).

#### State Reading with Debug Output

```powershell
$startedVMsRaw = (Get-AzAutomationVariable ... -Name "$RunId-StartedVMs" -DefaultProfile $AzureContext).Value
Write-Output "  RAW StartedVMs: '$startedVMsRaw'"
$startedVMs = $startedVMsRaw -split "," | Where-Object { $_ }
```

Raw values are printed for debugging. CSV strings are split into arrays, filtering out empty entries.

#### Step 1: Remove Drain Mode

Parses the session host ARM resource ID to extract subscription, resource group, host pool name, and session host name. Sets `AllowNewSession` back to `$true`.

#### Step 2: Re-enable Autoscale

Groups disabled autoscale entries by scaling plan (since one plan can cover multiple host pools). Retrieves the current plan to preserve untouched host pool references, then uses `Update-AzWvdScalingPlan` with `ScalingPlanEnabled = $true` for the entries that were disabled.

#### Step 3: Stop VMs

Checks current power state before issuing `Stop-AzVM -Force -NoWait`. Skips VMs already deallocated.

#### Step 4: Cleanup

Resets context to `$OriginalSubId` and removes all three state variables. Can be skipped with `-CleanupVariables $false`.

---

## `-DefaultProfile` Everywhere

Every Az cmdlet call in both scripts includes `-DefaultProfile $context`. This is **critical** in Azure Automation because:

1. `Set-AzContext` can mutate the `$AzureContext` reference object (it's not a copy)
2. Processing VMs in different subscriptions changes the global default context
3. Without `-DefaultProfile`, subsequent cmdlets may silently operate on the wrong subscription
4. This was the root cause of state variables being stored as empty strings in earlier versions

---

## State Variable Format

| Variable Name | Format | Example Value |
|--------------|--------|---------------|
| `{RunId}-StartedVMs` | Comma-separated VM ARM resource IDs | `/subscriptions/xxx/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm-sh-01,/subscriptions/xxx/.../vm-sh-02` |
| `{RunId}-DisabledAutoscale` | Comma-separated `RG/PlanName/HostPoolArmPath` | `RG-AVD/ScalingPlan-01//subscriptions/xxx/.../hostPools/HP-01` |
| `{RunId}-DrainedVMs` | Comma-separated session host ARM resource IDs | `/subscriptions/xxx/.../hostPools/HP-01/sessionHosts/vm-sh-01.domain.com` |

---

## Parameters Reference

### Pre-Patching Runbook

| Parameter | Type | Required | Default | Description |
|-----------|------|----------|---------|-------------|
| `SubscriptionId` | String | No | MI default | Target subscription ID |
| `MessageTitle` | String | No | `"Azure Virtual Desktop - Scheduled Maintenance"` | Warning message title for active users |
| `MessageBody` | String | No | *(Multi-line maintenance message)* | Warning message body for active users |
| `DisconnectDelaySeconds` | Int | No | `90` | Seconds to wait before disconnecting active sessions |

### Post-Patching Runbook

| Parameter | Type | Required | Default | Description |
|-----------|------|----------|---------|-------------|
| `SubscriptionId` | String | No | MI default | Target subscription ID |
| `RunId` | String | No | Auto-detect latest | Specific PrePatching run ID to restore |
| `CleanupVariables` | Bool | No | `$true` | Remove state variables after restore |

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| Post-patching shows `0 / 0` for all items | State variables are empty — pre-patching didn't store values | Check pre-patching output for `SET OK` / `RECREATED OK` and `VERIFICATION` block |
| VMs not starting | `Start-AzVM` on wrong subscription context | Verify `-DefaultProfile $vmContext` is present; check the VM subscription matches |
| Autoscale not toggling | Passing only modified host pool references | Must pass ALL host pool references in `-HostPoolReference` (it replaces the list) |
| `"Automation Account discovery failed"` | Managed Identity cannot read Automation resources | Assign **Automation Contributor** role to the MI on the Automation Account's resource group |
| `Set-AzAutomationVariable` fails silently | Known Az module bug in some versions | Script includes automatic fallback to `Remove` + `New`; check output for `RECREATED OK` |
| Context corruption across subscriptions | `$AzureContext` reference type mutated by `Set-AzContext` | Script uses `$OriginalSubId` (plain string) + `-DefaultProfile` on all cmdlets |

---

## File Structure

```
AVD-IntunePatching/
├── AVD-PrePatching-Runbook.ps1    # Pre-patching runbook (run BEFORE Intune patching)
├── AVD-PostPatching-Runbook.ps1   # Post-patching runbook (run AFTER Intune patching)
└── README.md                      # This documentation file
```

---

## References

- [Timothy Ransom — Patch AVD Session Hosts using Azure Automation Update Management](https://medium.com/@xengrath/patch-avd-session-hosts-using-azure-automation-update-management-885e130054e6)
- [Timothy Ransom — GitHub Scripts](https://github.com/Xengrath/Scripts/tree/cc7d8a908f6cf98c6bf05d8b0ec0c64255cc481d/Azure%20Runbooks)
- [Niels Kok — Enable or Disable autoscaling on AVD hostpool with PowerShell](https://www.nielskok.tech/azure-virtual-desktop/enable-or-disable-autoscaling-on-avd-hostpool-with-powershell/)
- [Microsoft Docs — Update-AzWvdScalingPlan](https://learn.microsoft.com/en-us/powershell/module/az.desktopvirtualization/update-azwvdscalingplan)
- [Microsoft Docs — Azure Automation Variables](https://docs.microsoft.com/en-us/azure/automation/automation-variables)
