#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication
<#
.SYNOPSIS
    Estimates what Microsoft 365 Backup would cost each month to protect your SharePoint sites,
    OneDrive accounts and mailboxes. Read-only.

.DESCRIPTION
    Reads the Microsoft 365 usage reports through Microsoft Graph and adds up the storage that
    Microsoft 365 Backup bills for:

    - SharePoint sites and OneDrive accounts: their size in the usage reports, which includes the
      first-stage recycle bin.
    - User and shared mailboxes: their size plus their recoverable items (deleted items and older
      versions of items that Exchange keeps for recovery).
    - Online archives, if you add -IncludeArchives. The usage reports don't include archives, so
      this also signs in to Exchange Online.

    It multiplies the total by the price per GiB, shows how much your storage grew over the last
    180 days, lists the largest items, and saves every site, OneDrive account and mailbox to a CSV
    file, so you can add up only the ones you would protect. It changes nothing.

    Not included: second-stage (site collection) recycle bins, which Microsoft Graph can't read,
    and Microsoft Entra Backup Premium, which is priced per object rather than per GiB. Deleted
    content stays billed until it ages out of the backup, so the bill can run higher than today's
    sizes.

    Works in PowerShell 7 on Windows, Linux and macOS.

.PARAMETER PricePerGiB
    Price in US dollars per GiB per month. Defaults to Microsoft's list price of 0.15. Check the
    current price on Microsoft's pricing page for Microsoft 365 Backup, or use your own if your
    agreement differs.

.PARAMETER IncludeArchives
    Also sign in to Exchange Online and add the size of each online archive. Needs the
    ExchangeOnlineManagement module.

.PARAMETER Top
    How many of the largest sites, OneDrive accounts and mailboxes to list. Defaults to 10.

.PARAMETER UseDeviceCode
    Sign in with a code on another device. Use this on a machine without a browser.

.PARAMETER OutputPath
    Where to save the CSV. Defaults to M365BackupEstimate.csv in the current folder.

.EXAMPLE
    ./Get-M365BackupCostEstimate.ps1

.EXAMPLE
    ./Get-M365BackupCostEstimate.ps1 -IncludeArchives -UseDeviceCode

.NOTES
    Needs the Microsoft.Graph.Authentication module and the Reports.Read.All permission. An admin
    has to consent to it the first time. Your account also needs the Reports Reader role, or an
    admin role such as Exchange Administrator or SharePoint Administrator. Global Reader isn't
    enough: it sees only tenant totals, not the per-site detail this script reads.

    -IncludeArchives also needs the ExchangeOnlineManagement module and an Exchange Online role
    that can read mailbox statistics. Exchange Administrator covers both.
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 100)]
    [decimal]$PricePerGiB = 0.15,
    [switch]$IncludeArchives,
    [ValidateRange(0, 1000)]
    [int]$Top = 10,
    [switch]$UseDeviceCode,
    [string]$OutputPath = './M365BackupEstimate.csv'
)

$ErrorActionPreference = 'Stop'
$invariant = [cultureinfo]::InvariantCulture
$services = 'SharePoint', 'OneDrive', 'Exchange', 'Exchange archive'
$items = [System.Collections.Generic.List[object]]::new()
$growth = [ordered]@{}
$script:concealed = $false

function ConvertTo-ByteCount {
    # A size column from a usage report. Blank means nothing stored.
    param($Value)
    $text = "$Value".Trim()
    if ($text -match '^\d+$') { [int64]$text } else { [int64]0 }
}

function ConvertFrom-ExchangeSize {
    # Exchange Online shows sizes as text such as "1.5 GB (1,610,612,736 bytes)". Use the exact byte
    # count in brackets, whatever digit grouping the machine's language uses (\s also matches the
    # non-breaking spaces some languages group with).
    param($Size)
    if ($null -eq $Size) { return [int64]0 }
    if ($Size -is [int64] -or $Size -is [int] -or $Size -is [double]) { return [int64]$Size }
    $text = "$Size"
    if ($text -match '\(([\d\s,.'']+) bytes\)') { return [int64]($Matches[1] -replace '\D', '') }
    if ($text -match '^\s*\d+\s*$') { return [int64]$text }
    throw "Unrecognized size: $text"
}

function Format-GiB {
    param([int64]$Bytes)
    ([decimal]$Bytes / 1GB).ToString('N2', $invariant)
}

function Get-Cost {
    # Monthly cost in dollars of storing this many bytes in Microsoft 365 Backup.
    param([int64]$Bytes)
    [math]::Round([decimal]$Bytes / 1GB * $PricePerGiB, 2)
}

function Format-Money {
    param([decimal]$Amount)
    '$' + $Amount.ToString('N2', $invariant)
}

function Add-Entry {
    # One site, OneDrive account, mailbox or archive.
    param([string]$Service, [string]$Name, [string]$Owner, [int64]$Live, [int64]$Recoverable = 0)
    $items.Add([pscustomobject]@{
            Service = $Service; Name = $Name; Owner = $Owner
            Live = $Live; Recoverable = $Recoverable; Total = $Live + $Recoverable
        })
}

function Get-UsageReport {
    # Downloads one Microsoft 365 usage report (a CSV file) and returns its rows. Graph answers with
    # a redirect to the file, which Invoke-MgGraphRequest follows.
    param([string]$Name, [string]$Period = 'D7')
    $file = Join-Path ([IO.Path]::GetTempPath()) "m365-usage-$([guid]::NewGuid()).csv"
    try {
        Invoke-MgGraphRequest -Method GET -Uri "v1.0/reports/$Name(period='$Period')" -OutputFilePath $file
        if (Test-Path $file) { Import-Csv -Path $file }
    }
    finally {
        # The reports can hold names and email addresses, so don't leave them in the temp folder.
        Remove-Item -Path $file -Force -ErrorAction SilentlyContinue
    }
}

function Get-StorageGrowth {
    # Storage on the first and last day of a storage history report. Where a report has a row for
    # each site type and an 'All' row, only the 'All' rows are used; otherwise each day's rows are
    # added up.
    param($Rows)
    $rows = @($Rows | Where-Object { $_.'Report Date' })
    $all = @($rows | Where-Object { $_.'Site Type' -eq 'All' })
    if ($all.Count -gt 0) { $rows = $all }
    $days = @($rows | Group-Object 'Report Date' | ForEach-Object {
            $bytes = [int64]0
            foreach ($row in $_.Group) { $bytes += ConvertTo-ByteCount $row.'Storage Used (Byte)' }
            [pscustomobject]@{ Date = [datetime]$_.Name; Bytes = $bytes }
        } | Where-Object Bytes -gt 0 | Sort-Object Date)
    if ($days.Count -lt 2) { return }
    [pscustomobject]@{
        Days   = [int]($days[-1].Date - $days[0].Date).TotalDays
        Change = $days[-1].Bytes - $days[0].Bytes
    }
}

function Write-Table {
    # Prints a formatted table without the blank lines Format-Table adds above and below it.
    param([Parameter(ValueFromPipeline)][string]$Text)
    process { Write-Host $Text.Trim("`r", "`n") }
}

function Protect-CsvCell {
    # Spreadsheets run cells that start with = + - or @ as formulas, and some importers trim
    # leading whitespace first, so look past any leading whitespace. Prefix an apostrophe so a
    # hostile site, owner or mailbox name is shown as text instead of executed.
    param($Value)
    if ($Value -is [string] -and $Value -match '^\s*[=+\-@]') { "'" + $Value } else { $Value }
}

# ---- 1. Usage reports from Microsoft Graph ----
$connect = @{ Scopes = @('Reports.Read.All'); NoWelcome = $true }
if ($UseDeviceCode) { $connect.UseDeviceCode = $true }
Connect-MgGraph @connect

try {
    try {
        $siteRows = @(Get-UsageReport 'getSharePointSiteUsageDetail')
        $driveRows = @(Get-UsageReport 'getOneDriveUsageAccountDetail')
        $mailboxRows = @(Get-UsageReport 'getMailboxUsageDetail')
    }
    catch {
        if ("$($_.Exception.Message)" -match '403|Forbidden') {
            throw ("Microsoft Graph refused to read the usage reports (403 Forbidden). Your account needs the Reports Reader " +
                'role, or an admin role such as Exchange Administrator or SharePoint Administrator. Global Reader sees only ' +
                "tenant totals, not per-site detail. The error was: $($_.Exception.Message)")
        }
        throw
    }

    # Storage history, to show growth. The estimate doesn't depend on it, so a failure only warns.
    $history = [ordered]@{
        SharePoint = 'getSharePointSiteUsageStorage'
        OneDrive   = 'getOneDriveUsageStorage'
        Exchange   = 'getMailboxUsageStorage'
    }
    foreach ($service in $history.Keys) {
        try {
            $result = Get-StorageGrowth (Get-UsageReport $history[$service] 'D180')
            if ($result) { $growth[$service] = $result }
        }
        catch { Write-Warning "Couldn't read the $service storage history: $($_.Exception.Message)" }
    }
}
finally {
    Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
}

$refreshDate = @($siteRows + $driveRows + $mailboxRows | ForEach-Object { $_.'Report Refresh Date' } | Where-Object { $_ } |
        Sort-Object -Descending)[0]

foreach ($row in $siteRows) {
    if ($row.'Is Deleted' -eq 'True') { continue }
    $url = "$($row.'Site URL')"
    # OneDrive accounts are counted from their own report, so skip one here in case it appears.
    if ($url -match '-my\.sharepoint\.[a-z.]+/personal/') { continue }
    $name = if ($url) { $url } else { "Site $($row.'Site Id')" }
    Add-Entry -Service 'SharePoint' -Name $name -Owner $row.'Owner Display Name' -Live (ConvertTo-ByteCount $row.'Storage Used (Byte)')
}

foreach ($row in $driveRows) {
    if ($row.'Is Deleted' -eq 'True') { continue }
    $owner = "$($row.'Owner Principal Name')"
    # Hidden names show up as codes instead of email addresses. (A blank site URL can have other causes.)
    if ($owner -and $owner -notmatch '@') { $script:concealed = $true }
    $name = if ($owner) { $owner } else { "$($row.'Site URL')" }
    Add-Entry -Service 'OneDrive' -Name $name -Owner $row.'Owner Display Name' -Live (ConvertTo-ByteCount $row.'Storage Used (Byte)')
}

$withArchive = 0
foreach ($row in $mailboxRows) {
    if ($row.'Is Deleted' -eq 'True') { continue }
    $upn = "$($row.'User Principal Name')"
    if ($upn -and $upn -notmatch '@') { $script:concealed = $true }
    if ($row.'Has Archive' -eq 'True') { $withArchive++ }
    # Storage Used and Deleted Item Size (the Recoverable Items folder) have separate quotas, so
    # they don't overlap. Backup bills for both.
    Add-Entry -Service 'Exchange' -Name $upn -Owner $row.'Display Name' -Live (ConvertTo-ByteCount $row.'Storage Used (Byte)') `
        -Recoverable (ConvertTo-ByteCount $row.'Deleted Item Size (Byte)')
}

# ---- 2. Online archives from Exchange Online (optional) ----
$archivesRead = $false
if ($IncludeArchives) {
    if (-not (Get-Module -ListAvailable ExchangeOnlineManagement)) {
        Write-Warning 'The ExchangeOnlineManagement module is not installed, so archives are not included. Run: Install-Module ExchangeOnlineManagement -Scope CurrentUser'
    }
    else {
        Import-Module ExchangeOnlineManagement
        $exo = @{ ShowBanner = $false }
        if ($UseDeviceCode) { $exo.Device = $true }
        $exoConnected = $false
        try {
            Connect-ExchangeOnline @exo
            $exoConnected = $true
            $unreadable = 0
            $archived = @(Get-EXOMailbox -Archive -RecipientTypeDetails UserMailbox, SharedMailbox -ResultSize Unlimited)
            foreach ($mailbox in $archived) {
                try {
                    $stats = Get-EXOMailboxStatistics -Identity $mailbox.UserPrincipalName -Archive
                    Add-Entry -Service 'Exchange archive' -Name $mailbox.UserPrincipalName -Owner $mailbox.DisplayName `
                        -Live (ConvertFrom-ExchangeSize $stats.TotalItemSize) -Recoverable (ConvertFrom-ExchangeSize $stats.TotalDeletedItemSize)
                }
                catch { $unreadable++ }
            }
            $archivesRead = $true
            if ($unreadable -gt 0) { Write-Warning "$unreadable archive(s) couldn't be read, so they are not included." }
        }
        catch {
            Write-Warning "Couldn't read the online archives from Exchange Online, so they are not included: $($_.Exception.Message)"
        }
        finally {
            if ($exoConnected) { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue | Out-Null }
        }
    }
}

# ---- 3. The estimate ----
$summary = foreach ($service in $services) {
    $group = @($items | Where-Object Service -eq $service)
    if ($group.Count -eq 0) { continue }
    $bytes = [int64]0
    foreach ($item in $group) { $bytes += $item.Total }
    [pscustomobject]@{ Service = $service; Items = $group.Count; Bytes = $bytes }
}
$totalBytes = [int64]0
foreach ($row in @($summary)) { $totalBytes += $row.Bytes }

Write-Host ''
Write-Host "Microsoft 365 Backup estimate$(if ($refreshDate) { ", from usage data as of $refreshDate" })"
Write-Host "Price: $(Format-Money $PricePerGiB) per GiB per month. Change it with -PricePerGiB."

if ($items.Count -eq 0) {
    Write-Host 'The usage reports returned no sites, OneDrive accounts or mailboxes.'
}
else {
    $table = @($summary | ForEach-Object {
            [pscustomobject]@{ Service = $_.Service; Items = $_.Items; 'Size (GiB)' = Format-GiB $_.Bytes; 'Per month' = Format-Money (Get-Cost $_.Bytes) }
        })
    $table += [pscustomobject]@{ Service = 'Total'; Items = $items.Count; 'Size (GiB)' = Format-GiB $totalBytes; 'Per month' = Format-Money (Get-Cost $totalBytes) }
    Write-Host ''
    $table | Format-Table Service, @{ Label = 'Items'; Expression = { $_.Items }; Alignment = 'Right' },
    @{ Label = 'Size (GiB)'; Expression = { $_.'Size (GiB)' }; Alignment = 'Right' },
    @{ Label = 'Per month'; Expression = { $_.'Per month' }; Alignment = 'Right' } | Out-String -Width 200 | Write-Table

    $recoverable = [int64]0
    foreach ($item in $items) { $recoverable += $item.Recoverable }
    if ($recoverable -gt 0) {
        Write-Host ''
        Write-Host "That includes $(Format-GiB $recoverable) GiB of recoverable mail items (deleted items and older versions), which Backup also bills for."
    }

    if ($growth.Count -gt 0) {
        Write-Host ''
        Write-Host 'Growth in stored data:'
        $yearly = [int64]0
        foreach ($service in $growth.Keys) {
            $g = $growth[$service]
            $sign = if ($g.Change -ge 0) { '+' } else { '-' }
            Write-Host ("  {0,-11} {1}{2} GiB over the last {3} days" -f $service, $sign, (Format-GiB ([math]::Abs($g.Change))), $g.Days)
            # Shrinking data doesn't shrink the bill right away, because deleted content stays billed until
            # it ages out of the backup, so only growth counts toward the projection.
            if ($g.Change -gt 0 -and $g.Days -gt 0) { $yearly += [int64]($g.Change * 365 / $g.Days) }
        }
        if ($yearly -gt 0) {
            Write-Host "If it keeps growing at that rate, the estimate in 12 months is about $(Format-Money (Get-Cost ($totalBytes + $yearly))) per month. That's a straight-line guess."
        }
    }

    if ($Top -gt 0) {
        Write-Host ''
        Write-Host "Largest $([math]::Min($Top, $items.Count)):"
        $items | Sort-Object Total -Descending | Select-Object -First $Top |
            Format-Table Service, Name, @{ Label = 'Size (GiB)'; Expression = { Format-GiB $_.Total }; Alignment = 'Right' },
            @{ Label = 'Per month'; Expression = { Format-Money (Get-Cost $_.Total) }; Alignment = 'Right' } -Wrap |
            Out-String -Width 200 | Write-Table
    }
}

Write-Host ''
Write-Host 'Not included in this estimate:'
Write-Host '- Second-stage (site collection) recycle bins in SharePoint and OneDrive. Backup bills for them, but Microsoft Graph cannot read them.'
if ($withArchive -gt 0 -and -not $archivesRead) {
    Write-Host "- Online archives: $withArchive mailbox(es) have one. Run again with -IncludeArchives to add them."
}
Write-Host '- Microsoft Entra Backup Premium, which is priced per object, not per GiB.'
Write-Host '- Content deleted after you start backing up. It stays billed until it ages out of your recovery window.'
if ($script:concealed) {
    Write-Host ''
    Write-Host 'Names are hidden in your usage reports (the Microsoft default), so the CSV shows codes instead of names. The totals are still right.'
    Write-Host 'To see names, a Global Administrator can clear "Conceal user, group, and site names in all reports" in the Microsoft 365 admin center, under Settings > Org settings > Services > Reports.'
}

$items | Sort-Object Service, Name | ForEach-Object {
    [pscustomobject]@{
        Service                = $_.Service
        Name                   = $_.Name
        Owner                  = $_.Owner
        SizeGiB                = [math]::Round([decimal]$_.Live / 1GB, 3)
        RecoverableItemsGiB    = [math]::Round([decimal]$_.Recoverable / 1GB, 3)
        TotalGiB               = [math]::Round([decimal]$_.Total / 1GB, 3)
        EstimatedMonthlyCost   = Get-Cost $_.Total
    }
} | ForEach-Object {
    $row = [ordered]@{}
    foreach ($property in $_.PSObject.Properties) { $row[$property.Name] = Protect-CsvCell $property.Value }
    [pscustomobject]$row
} | Export-Csv -Path $OutputPath -Encoding utf8
Write-Host ''
Write-Host "Saved $($items.Count) row(s) to $OutputPath. You pay only for what you protect, so add up the rows you would put in a backup policy."
