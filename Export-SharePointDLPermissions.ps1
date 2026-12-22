<#
.SYNOPSIS
Exports access grants for selected SharePoint document libraries.

.DESCRIPTION
Connects interactively to the SharePoint Online admin center, scans each site
collection's root web for selected document libraries and exports library-level
and unique file/folder permission assignments to CSV. SharePoint group members
are expanded. Entra ID/security groups and sharing links are retained as
unresolved grants because their membership or users cannot be determined.
Principals classified as internal are omitted; external and unresolved
permissions are reported. By default, unique file/folder permissions are
included; set $IncludeItemLevelPermissions to $false to scan library-level
permissions only.

.EXAMPLE
Edit the configuration values in the script, then run the script in PowerShell.

.NOTES
Requires PnP.PowerShell and an Entra app registration configured for interactive
sign-in. The signed-in account must have sufficient SharePoint permissions to
enumerate sites and read the requested permissions. Run in PowerShell 7.
#>

# Required module install (run once in PowerShell 7):
# Install-Module PnP.PowerShell -Scope CurrentUser

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Edit these settings before running the script.
$Tenant = 'YOUR_TENANT.onmicrosoft.com'
$AdminUrl = 'https://YOUR_TENANT-admin.sharepoint.com'
$ClientId = '00000000-0000-0000-0000-000000000000'
$InternalDomains = @(
    'YOUR_INTERNAL_DOMAIN.com'
)
$OutputPath = Join-Path $PSScriptRoot 'SharePoint-WIP-PIW-permissions.csv'
$IncludeOneDriveSites = $false
# Set to $false for library-level permissions only; $true also scans unique item permissions.
$IncludeItemLevelPermissions = $true

# Set to @() or $null to scan all document libraries; otherwise list exact titles.
$LibraryNames = @(
    'WIP',
    'PIW'
)

if ($Tenant -match 'YOUR_TENANT' -or $AdminUrl -match 'YOUR_TENANT' -or
    $InternalDomains -contains 'YOUR_INTERNAL_DOMAIN.com') {
    throw 'Edit the tenant, admin URL, and internal domain values in the configuration section before running.'
}
$allDocumentLibraries = $null -eq $LibraryNames -or $LibraryNames.Count -eq 0

$parsedClientId = [guid]::Empty
if (-not [guid]::TryParse($ClientId, [ref]$parsedClientId) -or $parsedClientId -eq [guid]::Empty) {
    throw 'Set $ClientId in the configuration section to your Entra app registration client ID.'
}

if (-not (Get-Module -ListAvailable -Name PnP.PowerShell)) {
    throw 'PnP.PowerShell is required. Install it with: Install-Module PnP.PowerShell -Scope CurrentUser'
}

Import-Module PnP.PowerShell -ErrorAction Stop

$normalizedDomains = @(
    $InternalDomains |
        ForEach-Object { $_.Trim().TrimStart('@').ToLowerInvariant() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique
)
if ($normalizedDomains.Count -eq 0) {
    throw 'Add at least one internal email domain in the configuration section.'
}

$results = New-Object 'System.Collections.Generic.List[object]'
$siteConnectionParameters = @{
    ClientId    = $ClientId
    Tenant      = $Tenant
    Interactive = $true
    ErrorAction = 'Stop'
}

function Get-UserClassification {
    param(
        [string]$LoginName,
        [string]$Email,
        [bool]$IsUser
    )

    if (-not $IsUser) {
        return 'Group (membership not expanded)'
    }

    if ($LoginName -match '(?i)#EXT#|urn:spo:guest|guest') {
        return 'External'
    }

    $address = $Email
    if ([string]::IsNullOrWhiteSpace($address) -and
        $LoginName -match '(?i)membership\|([^|]+)$') {
        $address = $Matches[1]
    }

    if ($address -match '^[^@]+@([^@]+)$') {
        $domain = $Matches[1].ToLowerInvariant()
        if ($normalizedDomains -contains $domain) {
            return 'Internal'
        }
        return 'External'
    }

    return 'Unknown'
}

function Add-ReportRow {
    param(
        [string]$RecordType,
        [string]$SiteTitle,
        [string]$SiteUrl,
        [string]$LibraryTitle,
        [string]$LibraryUrl,
        [string]$ScopeType,
        [string]$ScopeName,
        [string]$ItemId,
        [string]$ItemUrl,
        [string]$GrantPrincipal,
        [string]$GrantPrincipalType,
        [string]$GrantPrincipalLogin,
        [string]$RecipientName,
        [string]$RecipientEmail,
        [string]$RecipientLogin,
        [string]$RecipientType,
        [string]$Classification,
        [string]$PermissionLevels,
        [string]$PermissionOrigin,
        [string]$ScanStatus,
        [string]$Details
    )

    if ($RecordType -eq 'Permission' -and $Classification -eq 'Internal') {
        return
    }

    $results.Add([pscustomobject]@{
        RecordType           = $RecordType
        SiteTitle            = $SiteTitle
        SiteUrl              = $SiteUrl
        LibraryTitle         = $LibraryTitle
        LibraryUrl           = $LibraryUrl
        ScopeType            = $ScopeType
        ScopeName            = $ScopeName
        ItemId               = $ItemId
        ItemUrl              = $ItemUrl
        GrantPrincipal       = $GrantPrincipal
        GrantPrincipalType   = $GrantPrincipalType
        GrantPrincipalLogin  = $GrantPrincipalLogin
        RecipientName        = $RecipientName
        RecipientEmail       = $RecipientEmail
        RecipientLogin       = $RecipientLogin
        RecipientType        = $RecipientType
        Classification       = $Classification
        PermissionLevels     = $PermissionLevels
        PermissionOrigin     = $PermissionOrigin
        ScanStatus           = $ScanStatus
        Details              = $Details
    })
}

function Add-ScopePermissions {
    param(
        [Parameter(Mandatory)]$SecurableObject,
        [Parameter(Mandatory)][string]$SiteTitle,
        [Parameter(Mandatory)][string]$SiteUrl,
        [Parameter(Mandatory)][string]$LibraryTitle,
        [Parameter(Mandatory)][string]$LibraryUrl,
        [Parameter(Mandatory)][string]$ScopeType,
        [Parameter(Mandatory)][string]$ScopeName,
        [string]$ItemId = '',
        [string]$ItemUrl = '',
        [Parameter(Mandatory)][string]$PermissionOrigin
    )

    $null = Get-PnPProperty -ClientObject $SecurableObject -Property RoleAssignments
    foreach ($assignment in $SecurableObject.RoleAssignments) {
        $null = Get-PnPProperty -ClientObject $assignment -Property Member, RoleDefinitionBindings
        $grantPrincipal = $assignment.Member
        $null = Get-PnPProperty -ClientObject $grantPrincipal -Property Title, LoginName, PrincipalType, Id

        $principalType = [string]$grantPrincipal.PrincipalType
        $roleNames = @($assignment.RoleDefinitionBindings | ForEach-Object { $_.Name })
        $permissionLevels = $roleNames -join '; '
        $principalIsUser = $principalType -match 'User'
        $principalEmail = ''
        if ($principalIsUser) {
            $null = Get-PnPProperty -ClientObject $grantPrincipal -Property Email
            $principalEmail = [string]$grantPrincipal.Email
        }

        if ($principalType -match 'SharePointGroup') {
            try {
                $members = @(Get-PnPGroupMember -Identity $grantPrincipal.Id -ErrorAction Stop)
                if ($members.Count -eq 0) {
                    Add-ReportRow -RecordType 'Permission' -SiteTitle $SiteTitle -SiteUrl $SiteUrl `
                        -LibraryTitle $LibraryTitle -LibraryUrl $LibraryUrl -ScopeType $ScopeType `
                        -ScopeName $ScopeName -ItemId $ItemId -ItemUrl $ItemUrl `
                        -GrantPrincipal $grantPrincipal.Title -GrantPrincipalType $principalType `
                        -GrantPrincipalLogin $grantPrincipal.LoginName -RecipientName $grantPrincipal.Title `
                        -RecipientEmail '' -RecipientLogin $grantPrincipal.LoginName `
                        -RecipientType 'SharePointGroup' -Classification 'Group (no members returned)' `
                        -PermissionLevels $permissionLevels -PermissionOrigin $PermissionOrigin `
                        -ScanStatus 'Complete' -Details ''
                }

                foreach ($member in $members) {
                    $memberType = [string]$member.PrincipalType
                    $memberEmail = ''
                    if ($memberType -match 'User') {
                        $null = Get-PnPProperty -ClientObject $member -Property Email, LoginName, Title
                        $memberEmail = [string]$member.Email
                    }

                    Add-ReportRow -RecordType 'Permission' -SiteTitle $SiteTitle -SiteUrl $SiteUrl `
                        -LibraryTitle $LibraryTitle -LibraryUrl $LibraryUrl -ScopeType $ScopeType `
                        -ScopeName $ScopeName -ItemId $ItemId -ItemUrl $ItemUrl `
                        -GrantPrincipal $grantPrincipal.Title -GrantPrincipalType $principalType `
                        -GrantPrincipalLogin $grantPrincipal.LoginName -RecipientName $member.Title `
                        -RecipientEmail $memberEmail -RecipientLogin $member.LoginName `
                        -RecipientType $memberType `
                        -Classification (Get-UserClassification -LoginName $member.LoginName `
                            -Email $memberEmail -IsUser ($memberType -match 'User')) `
                        -PermissionLevels $permissionLevels -PermissionOrigin $PermissionOrigin `
                        -ScanStatus 'Complete' -Details ''
                }
            }
            catch {
                $message = "Could not expand SharePoint group '$($grantPrincipal.Title)': $($_.Exception.Message)"
                Write-Warning "$SiteUrl - $message"
                Add-ReportRow -RecordType 'Permission' -SiteTitle $SiteTitle -SiteUrl $SiteUrl `
                    -LibraryTitle $LibraryTitle -LibraryUrl $LibraryUrl -ScopeType $ScopeType `
                    -ScopeName $ScopeName -ItemId $ItemId -ItemUrl $ItemUrl `
                    -GrantPrincipal $grantPrincipal.Title -GrantPrincipalType $principalType `
                    -GrantPrincipalLogin $grantPrincipal.LoginName -RecipientName $grantPrincipal.Title `
                    -RecipientEmail '' -RecipientLogin $grantPrincipal.LoginName `
                    -RecipientType 'SharePointGroup' -Classification 'Group (membership unavailable)' `
                    -PermissionLevels $permissionLevels -PermissionOrigin $PermissionOrigin `
                    -ScanStatus 'GroupMembersUnavailable' -Details $message
            }
            continue
        }

        Add-ReportRow -RecordType 'Permission' -SiteTitle $SiteTitle -SiteUrl $SiteUrl `
            -LibraryTitle $LibraryTitle -LibraryUrl $LibraryUrl -ScopeType $ScopeType `
            -ScopeName $ScopeName -ItemId $ItemId -ItemUrl $ItemUrl `
            -GrantPrincipal $grantPrincipal.Title -GrantPrincipalType $principalType `
            -GrantPrincipalLogin $grantPrincipal.LoginName -RecipientName $grantPrincipal.Title `
            -RecipientEmail $principalEmail -RecipientLogin $grantPrincipal.LoginName `
            -RecipientType $principalType `
            -Classification (Get-UserClassification -LoginName $grantPrincipal.LoginName `
                -Email $principalEmail -IsUser $principalIsUser) `
            -PermissionLevels $permissionLevels -PermissionOrigin $PermissionOrigin `
            -ScanStatus 'Complete' -Details ''
    }
}

Write-Host "Connecting to $AdminUrl ..."
Connect-PnPOnline -Url $AdminUrl @siteConnectionParameters

$tenantSiteParameters = @{ ErrorAction = 'Stop' }
if ($IncludeOneDriveSites) {
    $tenantSiteParameters.IncludeOneDriveSites = $true
}
$sites = @(Get-PnPTenantSite @tenantSiteParameters)
$itemScanDescription = if ($IncludeItemLevelPermissions) {
    'including unique file/folder permissions'
}
else {
    'library-level permissions only'
}
$libraryScanDescription = if ($allDocumentLibraries) {
    'all document libraries'
}
else {
    "libraries: $($LibraryNames -join ', ')"
}
Write-Host "Found $($sites.Count) site collections. Scanning $libraryScanDescription ($itemScanDescription)..."

$siteNumber = 0
foreach ($site in $sites) {
    $siteNumber++
    Write-Progress -Activity 'Scanning SharePoint sites' `
        -Status "$siteNumber of $($sites.Count): $($site.Url)" `
        -PercentComplete (($siteNumber / [Math]::Max($sites.Count, 1)) * 100)

    try {
        Connect-PnPOnline -Url $site.Url @siteConnectionParameters
        $web = Get-PnPWeb
        $null = Get-PnPProperty -ClientObject $web -Property Title, Url, HasUniqueRoleAssignments
        $siteTitle = [string]$web.Title
        if ([string]::IsNullOrWhiteSpace($siteTitle)) {
            $siteTitle = [string]$site.Title
        }

        $libraries = @(
            Get-PnPList -ErrorAction Stop |
                Where-Object {
                    $_.BaseTemplate -eq 101 -and
                    ($allDocumentLibraries -or $LibraryNames -contains $_.Title)
                }
        )

        foreach ($library in $libraries) {
            try {
                $null = Get-PnPProperty -ClientObject $library -Property RootFolder, HasUniqueRoleAssignments
                $null = Get-PnPProperty -ClientObject $library.RootFolder -Property ServerRelativeUrl
                $libraryUrl = [string]$library.RootFolder.ServerRelativeUrl

                $permissionScope = $library
                $permissionOrigin = 'Unique'
                if (-not $library.HasUniqueRoleAssignments) {
                    $permissionScope = $web
                    $permissionOrigin = "Inherited from web '$($web.Title)'"
                }

                Add-ScopePermissions -SecurableObject $permissionScope -SiteTitle $siteTitle `
                    -SiteUrl $web.Url -LibraryTitle $library.Title -LibraryUrl $libraryUrl `
                    -ScopeType 'Library' -ScopeName $library.Title -PermissionOrigin $permissionOrigin

                if ($IncludeItemLevelPermissions) {
                    $items = @(
                        Get-PnPListItem -List $library.Id -PageSize 1000 `
                            -Fields 'FileRef', 'FileLeafRef', 'FSObjType' -ErrorAction Stop
                    )
                    foreach ($item in $items) {
                        try {
                            $null = Get-PnPProperty -ClientObject $item -Property HasUniqueRoleAssignments
                            if (-not $item.HasUniqueRoleAssignments) {
                                continue
                            }

                            $isFolder = [int]$item['FSObjType'] -eq 1
                            $scopeType = if ($isFolder) { 'Folder' } else { 'File' }
                            $scopeName = [string]$item['FileLeafRef']
                            if ([string]::IsNullOrWhiteSpace($scopeName)) {
                                $scopeName = [string]$item['FileRef']
                            }
                            $itemUrl = [string]$item['FileRef']
                            $itemId = [string]$item.Id

                            Add-ScopePermissions -SecurableObject $item -SiteTitle $siteTitle `
                                -SiteUrl $web.Url -LibraryTitle $library.Title -LibraryUrl $libraryUrl `
                                -ScopeType $scopeType -ScopeName $scopeName -ItemId $itemId `
                                -ItemUrl $itemUrl -PermissionOrigin 'Unique'
                        }
                        catch {
                            $message = "Could not inspect item ID $($item.Id): $($_.Exception.Message)"
                            Write-Warning "$($web.Url) - $($library.Title) - $message"
                            Add-ReportRow -RecordType 'ScanError' -SiteTitle $siteTitle -SiteUrl $web.Url `
                                -LibraryTitle $library.Title -LibraryUrl $libraryUrl -ScopeType 'Item' `
                                -ScopeName '' -ItemId ([string]$item.Id) -ItemUrl ([string]$item['FileRef']) `
                                -GrantPrincipal '' -GrantPrincipalType '' -GrantPrincipalLogin '' `
                                -RecipientName '' -RecipientEmail '' -RecipientLogin '' -RecipientType '' `
                                -Classification 'Not evaluated' -PermissionLevels '' -PermissionOrigin '' `
                                -ScanStatus 'Failed' -Details $message
                        }
                    }
                }
            }
            catch {
                $message = "Could not scan library '$($library.Title)': $($_.Exception.Message)"
                Write-Warning "$($web.Url) - $message"
                Add-ReportRow -RecordType 'ScanError' -SiteTitle $siteTitle -SiteUrl $web.Url `
                    -LibraryTitle $library.Title -LibraryUrl '' -ScopeType 'Library' `
                    -ScopeName $library.Title -ItemId '' -ItemUrl '' -GrantPrincipal '' `
                    -GrantPrincipalType '' -GrantPrincipalLogin '' -RecipientName '' `
                    -RecipientEmail '' -RecipientLogin '' -RecipientType '' `
                    -Classification 'Not evaluated' -PermissionLevels '' -PermissionOrigin '' `
                    -ScanStatus 'Failed' -Details $message
            }
        }
    }
    catch {
        $message = "Could not scan site: $($_.Exception.Message)"
        Write-Warning "$($site.Url) - $message"
        Add-ReportRow -RecordType 'ScanError' -SiteTitle ([string]$site.Title) -SiteUrl $site.Url `
            -LibraryTitle '' -LibraryUrl '' -ScopeType 'Site' -ScopeName '' -ItemId '' -ItemUrl '' `
            -GrantPrincipal '' -GrantPrincipalType '' -GrantPrincipalLogin '' -RecipientName '' `
            -RecipientEmail '' -RecipientLogin '' -RecipientType '' `
            -Classification 'Not evaluated' -PermissionLevels '' -PermissionOrigin '' `
            -ScanStatus 'Failed' -Details $message
    }
}

Write-Progress -Activity 'Scanning SharePoint sites' -Completed

$outputDirectory = Split-Path -Parent $OutputPath
if (-not [string]::IsNullOrWhiteSpace($outputDirectory) -and -not (Test-Path -LiteralPath $outputDirectory)) {
    $null = New-Item -ItemType Directory -Path $outputDirectory -Force
}

$results |
    Sort-Object SiteUrl, LibraryTitle, ScopeType, ScopeName, GrantPrincipal, RecipientEmail |
    Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8

if ($results.Count -eq 0) {
    $emptyRow = [pscustomobject]@{
        RecordType = ''; SiteTitle = ''; SiteUrl = ''; LibraryTitle = ''; LibraryUrl = ''
        ScopeType = ''; ScopeName = ''; ItemId = ''; ItemUrl = ''; GrantPrincipal = ''
        GrantPrincipalType = ''; GrantPrincipalLogin = ''; RecipientName = ''; RecipientEmail = ''
        RecipientLogin = ''; RecipientType = ''; Classification = ''; PermissionLevels = ''
        PermissionOrigin = ''; ScanStatus = ''; Details = ''
    }
    $header = $emptyRow | ConvertTo-Csv -NoTypeInformation | Select-Object -First 1
    Set-Content -LiteralPath $OutputPath -Value $header -Encoding UTF8
}

$externalCount = @($results | Where-Object {
    $_.RecordType -eq 'Permission' -and $_.Classification -eq 'External'
}).Count
$unresolvedCount = @($results | Where-Object {
    $_.RecordType -eq 'Permission' -and $_.Classification -ne 'External'
}).Count
$scanErrorCount = @($results | Where-Object { $_.RecordType -eq 'ScanError' }).Count
Write-Host "Exported $($results.Count) rows to $OutputPath"
Write-Host "Confirmed external permission rows: $externalCount"
Write-Host "Unresolved permission rows requiring review: $unresolvedCount"
Write-Host "Scan errors: $scanErrorCount"
