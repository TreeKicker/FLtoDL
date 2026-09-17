Clear-Host
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Edit these values before running the script.
$OutputPath = 'C:\Users\gpearl\Desktop\OneDrive - edg.net\SourceControl\raw_loading_documents_metadata_upd.sql'
$BackupPath = ''
$ServerInstance = 'SQL22DEV.EDG.NET'
$Database = 'FLDataMartDEV'
$Projects = @(
    [pscustomobject]@{
        WorkSpaceId   = 9876543
        ProjectNumber = '12345.876'
        FolderPattern = '%12345.876%'
    }
    ,
    [pscustomobject]@{
        WorkSpaceId   = 9876543
        ProjectNumber = '5465446.654'
        FolderPattern = '%5465446.654%'
    }
    ,
    [pscustomobject]@{
        WorkSpaceId   = 1234567
        ProjectNumber = '9854677.0000'
        FolderPattern = '%9854677.0000%'
    }
)

# Validate required runtime settings.
if ([string]::IsNullOrWhiteSpace($ServerInstance)) {
    throw 'Set $ServerInstance before running the script.'
}

if ($Projects.Count -eq 0) {
    throw 'Add at least one project to $Projects.'
}

if (-not (Get-Command Invoke-Sqlcmd -ErrorAction SilentlyContinue)) {
    throw 'Invoke-Sqlcmd was not found. Install/import the SqlServer PowerShell module.'
}

# Create a timestamped rollback file when none is supplied.
if ([string]::IsNullOrWhiteSpace($BackupPath)) {
    $timestamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    $fileName = [System.IO.Path]::GetFileNameWithoutExtension($OutputPath)
    $BackupPath = Join-Path (Split-Path -Parent $OutputPath) "${fileName}_backup_${timestamp}.sql"
}

# Pull the current procedure definition from SQL Server.
$query = "SELECT OBJECT_DEFINITION(OBJECT_ID(N'dbo.raw_loading_documents_metadata_upd')) AS ProcedureDefinition;"
$result = Invoke-Sqlcmd `
    -Query $query `
    -ServerInstance $ServerInstance `
    -Database $Database `
    -TrustServerCertificate `
    -MaxCharLength 2147483647 `
    -ErrorAction Stop
$definition = [string]$result.ProcedureDefinition

if ([string]::IsNullOrWhiteSpace($definition)) {
    throw 'The stored procedure dbo.raw_loading_documents_metadata_upd was not found.'
}

# Keep the downloaded definition untouched as the rollback copy.
Set-Content -LiteralPath $BackupPath -Value $definition -Encoding ASCII
$lines = [System.Collections.Generic.List[string]]((Get-Content -LiteralPath $BackupPath))

# Make the generated script executable as an ALTER statement.
$procedureHeaderIndex = -1
for ($index = 0; $index -lt $lines.Count; $index++) {
    if ($lines[$index] -match '^\s*CREATE\s+PROCEDURE\b') {
        $procedureHeaderIndex = $index
        break
    }
}

if ($procedureHeaderIndex -lt 0) {
    throw 'The downloaded definition does not contain a CREATE PROCEDURE header.'
}

$lines[$procedureHeaderIndex] = $lines[$procedureHeaderIndex] -replace '(?i)\bCREATE\s+PROCEDURE\b', 'ALTER PROCEDURE'

function Get-WorkspaceHeaders {
    # Track section locations as mappings are inserted.
    $headers = New-Object System.Collections.Generic.List[object]
    for ($index = 0; $index -lt $lines.Count; $index++) {
        $match = [regex]::Match($lines[$index], $workspaceHeaderRegex, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($match.Success) {
            $headers.Add([pscustomobject]@{
                    Index = $index
                    WorkSpaceId = [int]$match.Groups[1].Value
                })
        }
    }
    return $headers
}

$workspaceHeaderRegex = '^\s*(?:IF|ELSE IF)\s+@WorkSpaceId\s*=\s*(\d+)\s*$'
$workspaceHeaders = Get-WorkspaceHeaders

if ($workspaceHeaders.Count -eq 0) {
    throw 'No @WorkSpaceId sections were found in the procedure.'
}

foreach ($project in $Projects) {
    # Add the mapping to an existing workspace or create a new workspace branch.
    if ([string]::IsNullOrWhiteSpace($project.FolderPattern) -or -not $project.FolderPattern.Contains('%')) {
        throw "FolderPattern for project '$($project.ProjectNumber)' must contain a % wildcard."
    }

    $existingHeader = $workspaceHeaders | Where-Object WorkSpaceId -eq $project.WorkSpaceId | Select-Object -First 1

    if ($existingHeader) {
        $sectionStart = $existingHeader.Index
        $nextHeader = $workspaceHeaders | Where-Object Index -gt $sectionStart | Select-Object -First 1
        $sectionEnd = if ($nextHeader) { $nextHeader.Index - 1 } else { $lines.Count - 1 }

        for ($index = $sectionStart; $index -le $sectionEnd; $index++) {
            if ($lines[$index] -match "^\s*WHEN\s+FolderName\s+LIKE\s+'.*'\s+THEN\s+'$([regex]::Escape($project.ProjectNumber))'\s*$") {
                throw "ProjectNumber '$($project.ProjectNumber)' already exists in WorkSpaceId $($project.WorkSpaceId)."
            }
        }

        $whenLineIndex = -1
        $whenIndent = "`t`t`t`t`t`t"
        for ($index = $sectionStart; $index -le $sectionEnd; $index++) {
            if ($lines[$index] -match '^(\s*)WHEN\s+FolderName\s+LIKE') {
                $whenLineIndex = $index
                $whenIndent = $Matches[1]
                break
            }
        }

        if ($whenLineIndex -lt 0) {
            throw "No WHEN mapping lines were found in WorkSpaceId $($project.WorkSpaceId)."
        }

        $caseElseIndex = -1
        for ($index = $whenLineIndex + 1; $index -le $sectionEnd; $index++) {
            if ($lines[$index] -match '^\s*ELSE\s+(?:NULL|''[^'']+'')\s+END\s*$') {
                $caseElseIndex = $index
                break
            }
        }

        if ($caseElseIndex -lt 0) {
            throw "No CASE ELSE line was found in WorkSpaceId $($project.WorkSpaceId)."
        }

        $newLine = "${whenIndent}WHEN FolderName LIKE '$($project.FolderPattern)' THEN '$($project.ProjectNumber)'"
        $lines.Insert($caseElseIndex, $newLine)
        $workspaceHeaders = Get-WorkspaceHeaders
        continue
    }

    $fallbackElseIndex = -1
    for ($index = $lines.Count - 2; $index -ge 0; $index--) {
        if ($lines[$index] -match '^\s*ELSE\s*$' -and $lines[$index + 1] -match '^\s*BEGIN\s*$') {
            $lookAhead = [Math]::Min($index + 8, $lines.Count - 1)
            $fallbackText = ($lines[$index..$lookAhead] -join "`n")
            if ($fallbackText -match 'dim_rpt_project') {
                $fallbackElseIndex = $index
                break
            }
        }
    }

    if ($fallbackElseIndex -lt 0) {
        throw 'The final dim_rpt_project fallback section was not found.'
    }

    $newSection = @(
        "ELSE IF @WorkSpaceId = $($project.WorkSpaceId)",
        "`tBEGIN",
        "`t`tUPDATE dbo.raw_fusionLive_documents_metadata",
        "`t`tSET ProjectNumber = CASE",
        "`t`t`t`tWHEN FolderName LIKE '$($project.FolderPattern)' THEN '$($project.ProjectNumber)'",
        "`t`t`t`tELSE NULL END",
        "`t`tWHERE WorkSpaceId = @WorkSpaceId;",
        "`tEND"
    )

    for ($offset = 0; $offset -lt $newSection.Count; $offset++) {
        $lines.Insert($fallbackElseIndex + $offset, $newSection[$offset])
    }

    $workspaceHeaders = Get-WorkspaceHeaders
}

Set-Content -LiteralPath $OutputPath -Value $lines -Encoding ASCII
Write-Output "Backup: $BackupPath"
Write-Output "Updated procedure: $OutputPath"
