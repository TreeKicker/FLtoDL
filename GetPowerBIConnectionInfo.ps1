$OutputPath = 'C:\Users\garre\New folder\FLtoDL\powerbi-connections.csv'
$AccessToken = $null

if (-not (Get-Module -ListAvailable -Name Az.Accounts)) {
	throw "The Az.Accounts module is required. Install it with: Install-Module Az.Accounts -Scope CurrentUser"
}

if ([string]::IsNullOrWhiteSpace($AccessToken)) {
	Import-Module Az.Accounts

	$connectParams = @{}
	Connect-AzAccount @connectParams | Out-Null
	$tokenResult = Get-AzAccessToken -ResourceUrl 'https://api.fabric.microsoft.com'
	$AccessToken = $tokenResult.Token
	if ($AccessToken -is [System.Security.SecureString]) {
		$AccessToken = [System.Net.NetworkCredential]::new('', $AccessToken).Password
	}
}

$headers = @{
	Authorization = "Bearer $AccessToken"
}

$requestUri = 'https://api.fabric.microsoft.com/v1/connections'
$connections = New-Object System.Collections.Generic.List[object]

while ($requestUri) {
	$response = Invoke-RestMethod -Method Get -Uri $requestUri -Headers $headers

	foreach ($connection in @($response.value)) {
		$connections.Add([pscustomobject]@{
			Id                        = $connection.id
			DisplayName               = $connection.displayName
			ConnectivityType          = $connection.connectivityType
			GatewayId                 = $connection.gatewayId
			ConnectionType             = $connection.connectionDetails.type
			Path                      = $connection.connectionDetails.path
			PrivacyLevel              = $connection.privacyLevel
			CredentialType            = $connection.credentialDetails.credentialType
			ConnectionEncryption      = $connection.credentialDetails.connectionEncryption
			CreatedDateTime           = $connection.connectionRecency.createdDateTime
			LastBoundDateTime         = $connection.connectionRecency.lastBoundDateTime
			LastCredentialUsedDateTime = $connection.connectionRecency.lastCredentialUsedDateTime
		})
	}

	$requestUri = $response.continuationUri
}

$connections |
	Sort-Object DisplayName, Id |
	Export-Csv -LiteralPath $OutputPath -NoTypeInformation -Encoding UTF8

Write-Host "Exported $($connections.Count) connections to $OutputPath"
