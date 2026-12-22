param(
    [string]$TenantId,

    [string]$OutputPath = (Join-Path $PWD 'powerbi-dataset-datasources.csv'),

    [string]$AccessToken
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Module -ListAvailable -Name Az.Accounts)) {
    throw "The Az.Accounts module is required. Install it with: Install-Module Az.Accounts -Scope CurrentUser"
}

if ([string]::IsNullOrWhiteSpace($AccessToken)) {
    Import-Module Az.Accounts

    $connectParams = @{}
    if (-not [string]::IsNullOrWhiteSpace($TenantId)) {
        $connectParams.Tenant = $TenantId
    }

    Connect-AzAccount @connectParams | Out-Null
    $tokenResult = Get-AzAccessToken -ResourceUrl 'https://analysis.windows.net/powerbi/api'
    $AccessToken = $tokenResult.Token
    if ($AccessToken -is [System.Security.SecureString]) {
        $AccessToken = [System.Net.NetworkCredential]::new('', $AccessToken).Password
    }
}

$headers = @{
    Authorization = "Bearer $AccessToken"
}

$workspaces = New-Object System.Collections.Generic.List[object]
$skip = 0
$pageSize = 5000

do {
    $uri = "https://api.powerbi.com/v1.0/myorg/admin/groups?`$expand=datasets&`$top=$pageSize&`$skip=$skip"
    $response = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers
    $page = @($response.value)

    foreach ($workspace in $page) {
        if ($workspace.state -eq 'Active' -and $workspace.type -eq 'Workspace') {
            $workspaces.Add($workspace)
        }
    }

    $skip += $page.Count
} while ($page.Count -eq $pageSize)

$results = New-Object System.Collections.Generic.List[object]
$datasetCount = 0

foreach ($workspace in $workspaces) {
    foreach ($dataset in @($workspace.datasets)) {
        $datasetCount++
        $datasourceUri = "https://api.powerbi.com/v1.0/myorg/admin/datasets/$($dataset.id)/datasources"

        try {
            $datasourceResponse = Invoke-RestMethod -Method Get -Uri $datasourceUri -Headers $headers
        }
        catch {
            Write-Warning "Could not retrieve data sources for '$($dataset.name)' ($($dataset.id)): $($_.Exception.Message)"
            continue
        }

        foreach ($datasource in @($datasourceResponse.value)) {
            $results.Add([pscustomobject]@{
                WorkspaceId       = $workspace.id
                WorkspaceName     = $workspace.name
                DatasetId         = $dataset.id
                DatasetName       = $dataset.name
                DatasourceType    = $datasource.datasourceType
                DatasourceId      = $datasource.datasourceId
                GatewayId         = $datasource.gatewayId
                ConnectionDetails = $datasource.connectionDetails | ConvertTo-Json -Compress -Depth 10
            })
        }
    }
}

$results |
    Sort-Object WorkspaceName, DatasetName, DatasourceType |
    Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "Scanned $($workspaces.Count) active workspaces and $datasetCount semantic models."
Write-Host "Exported $($results.Count) data sources to $OutputPath"