#Requires -Version 7.2
<#
.SYNOPSIS
  Deploys or updates garmin-sync on Azure. Idempotent; the only thing done by hand is `az login`.

.DESCRIPTION
      .\deploy\azure\setup.ps1          # first setup, and every update after it
      .\deploy\azure\setup.ps1 -Seed    # one start with the session seed mounted (README.md)

  What a run does:
    1. Creates the resource group and deploys main.bicep stage "base".
    2. Generates the secrets that are missing straight into Key Vault (Postgres admin password,
       the two role passwords, the MCP bearer token). Never prints or overwrites them.
    3. Builds the two images in the registry with `az acr build` when their tags are not there:
       garmin-sync:<last commit to its sources> from this checkout, garmin-azure:<hash of its sources>.
    4. Deploys stage "data" (PostgreSQL, DSN secrets, secret access, the provision job), runs
       the provision job and waits for it.
    5. Deploys stage "apps" (garmin-ingest, garmin-mcp) and prints the MCP address.

.PARAMETER Seed
  Mount the Key Vault secret garmin-session-seed into garmin-ingest as /seed/session.json and
  set GARMIN_SESSION_FROM. Run once more without it afterwards to take both away again.
.PARAMETER McpAllowedIps
  Comma-separated IPv4 addresses / CIDR ranges that may reach garmin-mcp. Empty (default) allows
  any address; the bearer token is required either way. Not remembered: pass it on every run.
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'garmin',
    [string]$Location = 'swedencentral',
    # Only when PostgreSQL is refused in -Location (RegionalAllocationFailed), e.g. northeurope.
    [string]$PostgresLocation,
    [string]$Account = 'owner',
    [string]$TimeZone = 'Europe/Copenhagen',
    [string]$McpAllowedIps = '',
    [switch]$Seed
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
$vault = $null

function Say([string]$Text) { Write-Host $Text -ForegroundColor Cyan }
function Fail([string]$Text) { Write-Host $Text -ForegroundColor Red; exit 1 }

# az with a JSON answer; stops the script when az fails.
function Az-Json {
    $out = az @args -o json
    if ($LASTEXITCODE -ne 0) { Fail "az $($args[0..2] -join ' ') failed (above)." }
    if ($out) { $out | ConvertFrom-Json }
}

function Deploy-Stage([string]$Stage, [hashtable]$Extra = @{}) {
    Say "Deploying stage '$Stage' ..."
    $p = @{ stage = $Stage; deployerObjectId = $script:deployer; account = $Account; timeZone = $TimeZone
        mcpAllowedIps = $McpAllowedIps; seedSession = $Seed.IsPresent.ToString().ToLower() } + $Extra
    $pairs = $p.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }
    (Az-Json deployment group create --resource-group $ResourceGroup --name "garmin-$Stage" `
        --template-file (Join-Path $here 'main.bicep') --parameters @pairs).properties.outputs
}

function Test-Secret([string]$Name) {
    az keyvault secret show --vault-name $script:vault --name $Name --query id -o tsv 2>$null | Out-Null
    $LASTEXITCODE -eq 0
}

# 32 random bytes as hex: safe in a DSN and in an HTTP header without any escaping.
function New-Secret([string]$Name) {
    if (Test-Secret $Name) { return }
    $bytes = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $file = New-TemporaryFile
    try {
        [System.IO.File]::WriteAllText($file, [Convert]::ToHexString($bytes).ToLower())
        az keyvault secret set --vault-name $script:vault --name $Name --file $file --encoding utf-8 -o none
        if ($LASTEXITCODE -ne 0) { Fail "could not write the secret $Name." }
        Say "  generated $Name"
    }
    finally { Remove-Item $file -Force }
}

function Test-Image([string]$Registry, [string]$Repository, [string]$Tag) {
    $tags = az acr repository show-tags --name $Registry --repository $Repository -o tsv 2>$null
    $LASTEXITCODE -eq 0 -and ($tags -split '\s+') -contains $Tag
}

# ---------------------------------------------------------------------------------------- login
$acct = Az-Json account show
$script:deployer = az ad signed-in-user show --query id -o tsv
if ($LASTEXITCODE -ne 0) { Fail 'az ad signed-in-user show failed: run az login first.' }
Say "Subscription '$($acct.name)', resource group '$ResourceGroup' in $Location."

if ($Seed) {
    # Checked before anything changes: the mount would otherwise fail the new revision.
    $kv = az keyvault list --resource-group $ResourceGroup --query '[0].name' -o tsv 2>$null
    if (-not $kv) { Fail '-Seed needs a finished deployment first: run setup.ps1 without it.' }
    $script:vault = $kv
    if (-not (Test-Secret 'garmin-session-seed')) { Fail "-Seed needs the secret garmin-session-seed in $kv (README.md, 'Seeding the session')." }
}

az group create --name $ResourceGroup --location $Location --tags app=garmin -o none
if ($LASTEXITCODE -ne 0) { Fail 'could not create the resource group.' }

# ---------------------------------------------------------------------------------------- base
$base = Deploy-Stage 'base'
$registry = $base.registry.value
$script:vault = $base.keyVault.value

Say 'Secrets ...'
# The Secrets Officer role from stage base takes a moment to reach the vault's data plane.
for ($i = 0; $i -lt 30; $i++) {
    az keyvault secret list --vault-name $vault --query '[].name' -o tsv 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { break }
    Start-Sleep -Seconds 10
}
if ($LASTEXITCODE -ne 0) { Fail "no access to the secrets in $vault after 5 minutes." }
'pg-admin-password', 'db-ingest-password', 'db-mcp-password', 'mcp-token' | ForEach-Object { New-Secret $_ }

# ---------------------------------------------------------------------------------------- images
# Tagged by the last commit that touched what the image is built from, so a change to the
# documentation or to this directory does not cost a 20-minute rebuild.
$imageSources = 'Cargo.toml', 'Cargo.lock', 'crates', 'src', 'db-migrations', 'deploy/Dockerfile'
if (git -C $repo status --porcelain -- @imageSources) { Fail 'commit or stash the changes to the image sources first: the image is tagged by git commit.' }
$imageTag = (git -C $repo log -1 --format=%h --abbrev=12 -- @imageSources).Trim()
$opsFiles = 'Dockerfile', 'Caddyfile', 'provision.sql' | ForEach-Object { (Get-FileHash (Join-Path $here $_) -Algorithm SHA256).Hash }
$opsTag = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($opsFiles -join ''))).Substring(0, 12).ToLower()

if (-not (Test-Image $registry 'garmin-sync' $imageTag)) {
    Say "Building garmin-sync:$imageTag in Azure (a release build of the workspace: 10-25 minutes) ..."
    az acr build --registry $registry --image "garmin-sync:$imageTag" --file (Join-Path $repo 'deploy\Dockerfile') `
        --build-arg "GIT_SHA=$imageTag" --no-logs $repo -o none
    if ($LASTEXITCODE -ne 0) { Fail "the build failed: az acr task list-runs --registry $registry -o table" }
}
if (-not (Test-Image $registry 'garmin-azure' $opsTag)) {
    Say "Building garmin-azure:$opsTag in Azure ..."
    az acr build --registry $registry --image "garmin-azure:$opsTag" --no-logs $here -o none
    if ($LASTEXITCODE -ne 0) { Fail "the build failed: az acr task list-runs --registry $registry -o table" }
}
$tags = @{ imageTag = $imageTag; opsImageTag = $opsTag }

# ---------------------------------------------------------------------------------------- data
# A new DSN version restarts the apps, so the DSNs are written only when one is missing.
$writeDsns = -not ((Test-Secret 'garmin-dsn') -and (Test-Secret 'garmin-mcp-dsn'))
if (-not $PostgresLocation) {
    # An existing server keeps its region, so a later plain run does not try to move it.
    $PostgresLocation = az postgres flexible-server list --resource-group $ResourceGroup --query '[0].location' -o tsv 2>$null
    if ($PostgresLocation) { $PostgresLocation = $PostgresLocation.Replace(' ', '').ToLower() } else { $PostgresLocation = $Location }
}
$tags.postgresLocation = $PostgresLocation
$data = Deploy-Stage 'data' ($tags + @{ writeDsns = $writeDsns.ToString().ToLower() })

Say 'Running the provision job (database + roles) ...'
$job = $data.provisionJob.value
$run = (Az-Json containerapp job start --name $job --resource-group $ResourceGroup).name
do {
    Start-Sleep -Seconds 10
    $status = az containerapp job execution show --name $job --resource-group $ResourceGroup `
        --job-execution-name $run --query properties.status -o tsv
} while ($status -in 'Running', 'Processing', 'Unknown', '')
if ($status -ne 'Succeeded') { Fail "the provision job ended '$status': az containerapp job logs show -n $job -g $ResourceGroup --execution $run --container psql" }

# ---------------------------------------------------------------------------------------- apps
$apps = Deploy-Stage 'apps' ($tags + @{ writeDsns = 'false' })

Say ''
Say "MCP address : $($apps.mcpUrl.value)"
Say 'MCP header  : Authorization: Bearer <token>'
Say "MCP token   : az keyvault secret show --vault-name $vault --name mcp-token --query value -o tsv"
if ($Seed) { Say 'Seed mounted. Check the ingest log, then run setup.ps1 again WITHOUT -Seed and delete the secret (README.md).' }
