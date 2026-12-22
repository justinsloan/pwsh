#Requires -Version 7.0
<#
.SYNOPSIS
    Finds the accounts in your Microsoft 365 tenant that still send mail through SMTP AUTH with
    Basic authentication (a username and password). Read-only.

.DESCRIPTION
    Microsoft is retiring Basic authentication for SMTP AUTH client submission in Exchange Online.
    Printers, scanners, line-of-business apps and scripts that send mail through
    smtp.office365.com with a username and password stop sending when that happens.

    This script:

    - Reads the organization-wide SMTP AUTH setting and the SMTP AUTH setting on every mailbox
      (Exchange Online).
    - Reads the Microsoft Entra sign-in logs for Basic authentication sign-ins over SMTP (the
      "Authenticated SMTP" client app) in the last -Days days, with the IP addresses they came
      from, so you can track down the device (Microsoft Graph).
    - Lists each account that used Basic authentication over SMTP, or that has SMTP AUTH turned on
      by itself, with what to do next, and saves the list to a CSV file.

    It changes nothing.

    Sign-ins with OAuth (modern authentication) over SMTP don't show up as "Authenticated SMTP",
    so they aren't counted here. The SMTP AUTH Clients report in the Exchange admin center shows
    both kinds: Reports > Mail flow > SMTP AUTH Clients.

    Works in PowerShell 7 on Windows, Linux and macOS.

.PARAMETER Days
    How many days of sign-in logs to read, from 1 to 30. Defaults to 30, the most Microsoft Entra
    ID keeps.

.PARAMETER SkipSignInLogs
    Don't read the sign-in logs. Use this if your tenant doesn't have Microsoft Entra ID P1 or
    you can't consent to AuditLog.Read.All. You'll get the SMTP AUTH settings only.

.PARAMETER UseDeviceCode
    Sign in with a code on another device. Use this on a machine without a browser.

.PARAMETER OutputPath
    Where to save the CSV. Defaults to SmtpAuthReport.csv in the current folder.

.EXAMPLE
    ./Get-SmtpAuthReport.ps1

.EXAMPLE
    ./Get-SmtpAuthReport.ps1 -Days 7 -UseDeviceCode

.EXAMPLE
    ./Get-SmtpAuthReport.ps1 -SkipSignInLogs

.NOTES
    Needs the ExchangeOnlineManagement module and an account that can read Exchange Online
    settings, such as Global Reader or Exchange Administrator.

    The sign-in logs also need the Microsoft.Graph.Authentication module, the AuditLog.Read.All
    permission (an admin has to consent to it the first time), a role that can read sign-in logs
    (Reports Reader, Global Reader or Security Reader), and Microsoft Entra ID P1 or P2 in the
    tenant. Microsoft 365 Business Premium includes P1.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 30)]
    [int]$Days = 30,
    [switch]$SkipSignInLogs,
    [switch]$UseDeviceCode,
    [string]$OutputPath = './SmtpAuthReport.csv'
)

$ErrorActionPreference = 'Stop'
$invariant = [cultureinfo]::InvariantCulture
# The client app name the Entra sign-in logs use for SMTP AUTH with Basic authentication.
$smtpClientApp = 'Authenticated SMTP'


function Write-Table {
    # Prints a formatted table without the blank lines Format-Table adds above and below it.
    param([Parameter(ValueFromPipeline)][string]$Text)
    process { Write-Host $Text.Trim("`r", "`n") }
}

function Protect-CsvCell {
    # Spreadsheets run cells that start with = + - or @ as formulas, and some importers trim
    # leading whitespace first, so look past any leading whitespace. Prefix an apostrophe so a
    # hostile display name is shown as text instead of executed.
    param($Value)
    if ($Value -is [string] -and $Value -match '^\s*[=+\-@]') { "'" + $Value } else { $Value }
}

function ConvertTo-UtcTime {
    # Graph can hand back createdDateTime as a DateTime or as an ISO 8601 string.
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    [datetime]::Parse("$Value", $invariant, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}

function Format-AddressList {
    # Up to three addresses on screen, with a count of the rest.
    param([string[]]$Addresses)
    $list = @($Addresses | Where-Object { $_ })
    if ($list.Count -le 3) { return $list -join ', ' }
    (($list[0..2]) -join ', ') + " (+$($list.Count - 3) more)"
}

# ---- 1. SMTP AUTH settings from Exchange Online ----
if (-not (Get-Module -ListAvailable ExchangeOnlineManagement)) {
    throw 'The ExchangeOnlineManagement module is not installed. Run: Install-Module ExchangeOnlineManagement -Scope CurrentUser'
}
Import-Module ExchangeOnlineManagement
$exo = @{ ShowBanner = $false }
if ($UseDeviceCode) { $exo.Device = $true }
Connect-ExchangeOnline @exo
try {
    $orgDisabled = [bool](Get-TransportConfig).SmtpClientAuthenticationDisabled
    $mailboxes = @(Get-EXOCasMailbox -ResultSize Unlimited -Properties SmtpClientAuthenticationDisabled, ExternalDirectoryObjectId)
}
finally {
    Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
}

# ---- 2. Basic authentication sign-ins over SMTP from the Entra sign-in logs ----
$signIns = [System.Collections.Generic.List[object]]::new()
$signInsRead = $false
if (-not $SkipSignInLogs) {
    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        Write-Warning ('The Microsoft.Graph.Authentication module is not installed, so the sign-in logs were not read. ' +
            'Run: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser')
    }
    else {
        Import-Module Microsoft.Graph.Authentication
        $connect = @{ Scopes = @('AuditLog.Read.All'); NoWelcome = $true }
        if ($UseDeviceCode) { $connect.UseDeviceCode = $true }
        Connect-MgGraph @connect
        try {
            $since = [datetime]::UtcNow.AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ssZ', $invariant)
            $filter = "createdDateTime ge $since and clientAppUsed eq '$smtpClientApp'"
            $uri = 'v1.0/auditLogs/signIns?$filter=' + [uri]::EscapeDataString($filter)
            while ($uri) {
                $page = Invoke-MgGraphRequest -Method GET -Uri $uri
                foreach ($entry in @($page['value'])) { if ($entry) { $signIns.Add($entry) } }
                $uri = $page['@odata.nextLink']
            }
            $signInsRead = $true
        }
        catch {
            $message = "$($_.Exception.Message)"
            if ($message -match 'NonPremiumTenant|premium license') {
                Write-Warning ('Microsoft Graph only serves sign-in logs to tenants with Microsoft Entra ID P1 or P2, so they were not read. ' +
                    'Use the SMTP AUTH Clients report in the Exchange admin center instead, or run with -SkipSignInLogs.')
            }
            elseif ($message -match '403|Forbidden') {
                Write-Warning ('Microsoft Graph refused to read the sign-in logs (403 Forbidden). Your account needs the Reports Reader, ' +
                    "Global Reader or Security Reader role, and AuditLog.Read.All needs admin consent. The error was: $message")
            }
            else {
                Write-Warning "Couldn't read the sign-in logs: $message"
            }
        }
        finally {
            Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

# ---- 3. Put the two together ----
# Sign-ins carry the Entra user ID, which is the mailbox's ExternalDirectoryObjectId.
$usage = @{}
foreach ($entry in $signIns) {
    $key = if ($entry['userId']) { "$($entry['userId'])".ToLowerInvariant() } else { "upn:$("$($entry['userPrincipalName'])".ToLowerInvariant())" }
    if (-not $usage.ContainsKey($key)) {
        $usage[$key] = [pscustomobject]@{
            Account     = "$($entry['userPrincipalName'])"
            DisplayName = "$($entry['userDisplayName'])"
            Ok          = 0
            Failed      = 0
            LastOk      = $null
            OkFrom      = [System.Collections.Generic.List[string]]::new()
            FailedFrom  = [System.Collections.Generic.List[string]]::new()
        }
    }
    $u = $usage[$key]
    $ip = "$($entry['ipAddress'])"
    $status = $entry['status']
    $errorCode = if ($status) { $status['errorCode'] } else { $null }
    if ($null -ne $errorCode -and [int]$errorCode -eq 0) {
        $u.Ok++
        $when = ConvertTo-UtcTime $entry['createdDateTime']
        if ($null -eq $u.LastOk -or $when -gt $u.LastOk) { $u.LastOk = $when }
        if ($ip -and -not $u.OkFrom.Contains($ip)) { $u.OkFrom.Add($ip) }
    }
    else {
        $u.Failed++
        if ($ip -and -not $u.FailedFrom.Contains($ip)) { $u.FailedFrom.Add($ip) }
    }
}

$rows = [System.Collections.Generic.List[object]]::new()
$matched = @{}
foreach ($mailbox in $mailboxes) {
    $id = "$($mailbox.ExternalDirectoryObjectId)".ToLowerInvariant()
    $u = if ($id -and $usage.ContainsKey($id)) { $usage[$id] } else { $null }
    if ($u) { $matched[$id] = $true }
    $setting = $mailbox.SmtpClientAuthenticationDisabled
    # List a mailbox if it signed in over SMTP with Basic auth, or if SMTP AUTH was turned on for it
    # by itself. Mailboxes that only follow the organization setting are counted in the summary.
    if (-not $u -and $setting -ne $false) { continue }
    $label = if ($setting -eq $false) { 'On (mailbox)' }
    elseif ($setting -eq $true) { 'Off (mailbox)' }
    elseif ($orgDisabled) { 'Off (organization)' }
    else { 'On (organization)' }
    $account = if ($u -and $u.Account) { $u.Account } else { "$($mailbox.PrimarySmtpAddress)" }
    $rows.Add([pscustomobject]@{ Account = $account; DisplayName = "$($mailbox.DisplayName)"; SmtpAuth = $label; Usage = $u })
}
foreach ($key in $usage.Keys) {
    if ($matched.ContainsKey($key)) { continue }
    $u = $usage[$key]
    $rows.Add([pscustomobject]@{ Account = $u.Account; DisplayName = $u.DisplayName; SmtpAuth = 'No mailbox found'; Usage = $u })
}

$report = foreach ($row in $rows) {
    $u = $row.Usage
    $ok = if ($u) { $u.Ok } else { 0 }
    $failed = if ($u) { $u.Failed } else { 0 }
    $advice = if ($ok -gt 0) {
        $text = 'Sends with Basic authentication. Move it to OAuth, an SMTP relay connector or Microsoft Graph, or exempt the mailbox while you do.'
        if ($row.SmtpAuth -like 'Off*') { $text += ' SMTP AUTH is off for this mailbox, so Exchange may already be refusing its mail.' }
        $text
    }
    elseif ($failed -gt 0) {
        'Only failed Basic sign-ins: a device with an old password, or someone guessing passwords. Check where they came from.'
    }
    elseif ($signInsRead) {
        "SMTP AUTH is on for this mailbox, but it had no Basic sign-ins in $Days days. If the SMTP AUTH Clients report shows no OAuth use either, turn SMTP AUTH off for it."
    }
    else {
        'SMTP AUTH is on for this mailbox. Check the SMTP AUTH Clients report to see whether anything uses it.'
    }
    [pscustomobject]@{
        Account         = $row.Account
        DisplayName     = $row.DisplayName
        SmtpAuth        = $row.SmtpAuth
        BasicSignIns    = $ok
        FailedSignIns   = $failed
        LastBasicSignIn = if ($u -and $u.LastOk) { $u.LastOk.ToString('yyyy-MM-dd HH:mm', $invariant) + ' UTC' } else { '' }
        SentFrom        = if ($u) { $u.OkFrom -join ', ' } else { '' }
        FailedFrom      = if ($u) { $u.FailedFrom -join ', ' } else { '' }
        Advice          = $advice
    }
}
$report = @($report | Sort-Object -Property @{ Expression = 'BasicSignIns'; Descending = $true },
    @{ Expression = 'FailedSignIns'; Descending = $true }, @{ Expression = 'Account'; Descending = $false })

# ---- 4. Report ----
$followers = @($mailboxes | Where-Object { $null -eq $_.SmtpClientAuthenticationDisabled }).Count
$senders = @($report | Where-Object BasicSignIns -gt 0).Count
$failedOnly = @($report | Where-Object { $_.BasicSignIns -eq 0 -and $_.FailedSignIns -gt 0 }).Count
$turnedOn = @($mailboxes | Where-Object { $_.SmtpClientAuthenticationDisabled -eq $false }).Count

Write-Host ''
Write-Host "Organization-wide SMTP AUTH: $(if ($orgDisabled) { 'Off' } else { 'On' }) ($followers of $($mailboxes.Count) mailbox(es) follow it)"
Write-Host "Mailboxes with SMTP AUTH turned on by themselves: $turnedOn"
if ($signInsRead) {
    Write-Host "Accounts that sent with Basic authentication in the last $Days day(s): $senders"
    Write-Host "Accounts with only failed Basic sign-ins: $failedOnly"
}
else {
    Write-Host 'Sign-in logs: not read'
}
Write-Host ''

if ($report.Count -gt 0) {
    $report | Format-Table -AutoSize -Property Account, SmtpAuth,
    @{ Label = 'OK'; Expression = { $_.BasicSignIns } },
    @{ Label = 'Failed'; Expression = { $_.FailedSignIns } },
    @{ Label = 'Last OK (UTC)'; Expression = { if ($_.LastBasicSignIn) { $_.LastBasicSignIn.Substring(0, 10) } else { '' } } },
    @{ Label = 'Sent from'; Expression = { Format-AddressList ($_.SentFrom -split ', ') } } | Out-String -Width 200 | Write-Table
    Write-Host ''

    $report | ForEach-Object {
        $safe = [ordered]@{}
        foreach ($property in $_.PSObject.Properties) { $safe[$property.Name] = Protect-CsvCell $property.Value }
        [pscustomobject]$safe
    } | Export-Csv -Path $OutputPath -Encoding utf8
    Write-Host "Saved $($report.Count) account(s), with what to do next for each, to $OutputPath"
}
elseif ($signInsRead) {
    Write-Host "No account used Basic authentication over SMTP in the last $Days day(s), and no mailbox has SMTP AUTH turned on by itself."
}
else {
    Write-Host 'No mailbox has SMTP AUTH turned on by itself.'
}

if (-not $orgDisabled) {
    Write-Host ''
    Write-Host 'SMTP AUTH is on for the whole organization. Microsoft recommends turning it off there and turning it on only for the'
    Write-Host 'mailboxes that still need it.'
}
Write-Host ''
Write-Host 'The SMTP AUTH Clients report in the Exchange admin center (Reports > Mail flow) shows which senders use Basic'
Write-Host 'authentication and which use OAuth, for up to 90 days. Turning SMTP AUTH on for a mailbox does not exempt it from the'
Write-Host 'Basic authentication retirement.'
