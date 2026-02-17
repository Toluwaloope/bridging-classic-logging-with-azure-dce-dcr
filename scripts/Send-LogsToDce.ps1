<#
.SYNOPSIS
Send plaintext log lines to Azure Monitor via Data Collection Endpoint (DCE) and Data Collection Rule (DCR) using API ingestion.

.DESCRIPTION
Reads a local log file and posts each entry to the specified DCE/DCR stream. Authenticates using an Azure AD app registration (client credentials). The access token is cached and refreshed before expiry.

.PARAMETER Log
Path to the plaintext log file to process.

.PARAMETER DcrImmutableId
Immutable ID (GUID) of the DCR.

.PARAMETER DceURI
Data Collection Endpoint base URI (e.g., https://<dce>.<region>-ingest.monitor.azure.com).

.PARAMETER Table
Custom log table name including suffix _CL (e.g., MyMailLogs_CL).

.PARAMETER TenantId
Azure AD tenant ID for app registration auth.

.PARAMETER ClientId
App registration client ID.

.PARAMETER ClientSecret
App registration client secret as SecureString.

.PARAMETER DelaySeconds
Delay in seconds between API sends per line. Default: 1.

.EXAMPLE
pwsh ./Send-LogsToDce.ps1 -Log ./sample-logs.txt -DcrImmutableId "00000000-0000-0000-0000-000000000000" -DceURI "https://mydce.westus2-1.ingest.monitor.azure.com" -Table "MyMailLogs_CL" -TenantId "<tenant-guid>" -ClientId "<app-client-id>" -ClientSecret (Read-Host "Secret" -AsSecureString)

.NOTES
Token scope: https://monitor.azure.com//.default. Do not hardcode secrets in source code.
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory=$true)] [string] $Log,
    [Parameter(Mandatory=$true)] [string] $DcrImmutableId,
    [Parameter(Mandatory=$true)] [string] $DceURI,
    [Parameter(Mandatory=$true)] [string] $Table,
    [string] $TenantId,
    [string] $ClientId,
    [securestring] $ClientSecret,
    [int] $DelaySeconds = 1
)

$ErrorActionPreference = 'Stop'

# Token cache
$script:AccessToken = $null
$script:TokenExpiresOn = $null
$script:TokenBufferSeconds = 120

function Get-PlainTextFromSecure {
    param([securestring] $Secure)
    if (-not $Secure) { return $null }
    return (New-Object System.Net.NetworkCredential('', $Secure)).Password
}

function Get-AccessTokenCached {
    if ($script:AccessToken -and $script:TokenExpiresOn) {
        $remaining = ($script:TokenExpiresOn - (Get-Date)).TotalSeconds
        if ($remaining -gt $script:TokenBufferSeconds) { return $script:AccessToken }
    }

    if (-not $TenantId -or -not $ClientId -or -not $ClientSecret) {
        throw 'TenantId, ClientId, and ClientSecret are required for token acquisition.'
    }

    $secretPlain = Get-PlainTextFromSecure -Secure $ClientSecret
    if (-not $secretPlain) { throw 'ClientSecret must be provided.' }

    $tokenEndpoint = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    $scope = [System.Web.HttpUtility]::UrlEncode('https://monitor.azure.com//.default')
    $body = "client_id=$ClientId&scope=$scope&client_secret=$secretPlain&grant_type=client_credentials"

    try {
        $resp = Invoke-RestMethod -Method Post -Uri $tokenEndpoint -Body $body -ContentType 'application/x-www-form-urlencoded'
        $script:AccessToken = $resp.access_token
        $script:TokenExpiresOn = (Get-Date).AddSeconds([int]$resp.expires_in)
        if (-not $script:AccessToken) { throw 'No access_token in response.' }
        return $script:AccessToken
    } catch {
        throw "Failed to acquire token: $($_.Exception.Message)"
    }
}


if (-not (Test-Path -Path $Log)) { throw "Log file not found: $Log" }


$file_data = Get-Content -Path $Log
{
    ############
    ## Send the content to the data collection endpoint
    ############
    if (-not $TenantId) { $TenantId = Read-Host "Enter Tenant ID" }
    if (-not $ClientId) { $ClientId = Read-Host "Enter Client ID" }
    if (-not $ClientSecret) { $ClientSecret = Read-Host -Prompt "Enter Client Secret" -AsSecureString }

    ## Obtain/cached bearer token used to authenticate against the data collection endpoint
    $bearerToken = Get-AccessTokenCached
    $loggerBody = @{
        host = 'Test-hostname'
        name = 'test-env'
        domain = 'test-domain'
    }

    ## Generate and send some data
    foreach ($line in $file_data) {
        # We are going to send log entries one by one with a small delay
        $log_entry = @{
            # Define the structure of log entry, as it will be sent
            LogTime = Get-Date ([datetime]::UtcNow) -Format O
            Source = "test-logger"
            LoggerBody = $loggerBody
            Data = $line
        }
        # Sending the data to Azure Monitor via the DCR stream
        $body = $log_entry | ConvertTo-Json -AsArray
        $headers = @{"Authorization" = "Bearer $bearerToken"; "Content-Type" = "application/json" }
        $uri = "$DceURI/dataCollectionRules/$DcrImmutableId/streams/Custom-$Table"+"?api-version=2023-01-01"
        try {
            $uploadResponse = Invoke-RestMethod -Uri $uri -Method Post -Body $body -Headers $headers -TimeoutSec 60
            Write-Host "Sent 1 entry to $Table" -ForegroundColor Green
        } catch {
            Write-Error "Failed to upload entry: $($_.Exception.Message)"
            if ($_.ErrorDetails) { Write-Error $_.ErrorDetails }
        }

        # optional pause between entries
        if ($DelaySeconds -gt 0) { Start-Sleep -Seconds $DelaySeconds }
    }
}