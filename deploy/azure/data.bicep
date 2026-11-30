// Stage "data" of main.bicep: the dedicated PostgreSQL server, the two DSN secrets, who may read
// which secret, and the manual provision job that creates the `garmin` database and its two roles.
//
// PostgreSQL: Burstable B1ms (the smallest flexible server), 32 GB (the minimum), no HA.
// Network: public endpoint, TLS required, and the "Allow Azure services" rule, because a
// Consumption-only Container Apps environment has no fixed outbound address. That rule admits any
// Azure-hosted client to the port; each login still needs a 64-hex-character random password that
// exists only in Key Vault. The private alternative is a VNet-integrated environment with a
// delegated subnet, which costs more and recreates the environment.
//
// Operations on one flexible server must not run in parallel ("ServerIsBusy"), so the child
// resources are chained with dependsOn.

param location string
param postgresLocation string
param tags object
@description('Resource names from main.bicep: {postgres, keyVault, provision}.')
param names object
@description('{ingest, mcp, provision}, each {id, principalId}.')
param identities object

param postgresVersion string
param postgresAdminLogin string
@secure()
param postgresAdminPassword string
@secure()
param ingestPassword string
@secure()
param mcpPassword string
param writeDsns bool
param seedSession bool

param environmentId string
param registryServer string
param opsImage string

var secretsUserRoleId = '4633458b-17de-408a-b874-0445c86b69e6'
var vaultUri = 'https://${names.keyVault}${environment().suffixes.keyvaultDns}/'

resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2025-08-01' = {
  name: names.postgres
  location: postgresLocation
  tags: tags
  sku: {
    name: 'Standard_B1ms'
    tier: 'Burstable'
  }
  properties: {
    version: postgresVersion
    administratorLogin: postgresAdminLogin
    administratorLoginPassword: postgresAdminPassword
    authConfig: {
      activeDirectoryAuth: 'Disabled'
      passwordAuth: 'Enabled'
    }
    storage: {
      storageSizeGB: 32
      autoGrow: 'Disabled'
    }
    backup: {
      backupRetentionDays: 7
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: 'Disabled'
    }
    network: {
      publicNetworkAccess: 'Enabled'
    }
  }
}

// On by default; set explicitly so it can never be switched off silently.
resource tls 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2025-08-01' = {
  parent: pg
  name: 'require_secure_transport'
  properties: {
    value: 'on'
    source: 'user-override'
  }
}

resource allowAzure 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2025-08-01' = {
  parent: pg
  name: 'AllowAllAzureServicesAndResourcesWithinAzureIps'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '0.0.0.0'
  }
  dependsOn: [
    tls
  ]
}

resource kv 'Microsoft.KeyVault/vaults@2024-11-01' existing = {
  name: names.keyVault
}

// verify-full: sqlx checks the certificate chain and host name against its bundled web roots.
var dsnTail = '@${pg.properties.fullyQualifiedDomainName}:5432/garmin?sslmode=verify-full'

resource dsnIngest 'Microsoft.KeyVault/vaults/secrets@2024-11-01' = if (writeDsns) {
  parent: kv
  name: 'garmin-dsn'
  properties: {
    value: 'postgresql://garmin_ingest:${uriComponent(ingestPassword)}${dsnTail}'
    contentType: 'text/plain'
  }
}

resource dsnMcp 'Microsoft.KeyVault/vaults/secrets@2024-11-01' = if (writeDsns) {
  parent: kv
  name: 'garmin-mcp-dsn'
  properties: {
    value: 'postgresql://garmin_mcp:${uriComponent(mcpPassword)}${dsnTail}'
    contentType: 'text/plain'
  }
}

// ------------------------------------------------------------------ who may read which secret
var grants = concat(
  [
    {
      secret: 'garmin-dsn'
      principalId: identities.ingest.principalId
    }
    {
      secret: 'garmin-mcp-dsn'
      principalId: identities.mcp.principalId
    }
    {
      secret: 'mcp-token'
      principalId: identities.mcp.principalId
    }
    {
      secret: 'pg-admin-password'
      principalId: identities.provision.principalId
    }
    {
      secret: 'db-ingest-password'
      principalId: identities.provision.principalId
    }
    {
      secret: 'db-mcp-password'
      principalId: identities.provision.principalId
    }
  ],
  seedSession
    ? [
        {
          secret: 'garmin-session-seed'
          principalId: identities.ingest.principalId
        }
      ]
    : []
)

resource grantedSecrets 'Microsoft.KeyVault/vaults/secrets@2024-11-01' existing = [
  for g in grants: {
    parent: kv
    name: g.secret
  }
]

resource secretReaders 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for (g, i) in grants: {
    name: guid(kv.id, g.secret, g.principalId, secretsUserRoleId)
    scope: grantedSecrets[i]
    properties: {
      principalId: g.principalId
      principalType: 'ServicePrincipal'
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', secretsUserRoleId)
    }
    dependsOn: [
      dsnIngest
      dsnMcp
    ]
  }
]

// ------------------------------------------------------------------ provision job (manual)
// psql as the server admin over provision.sql: the `garmin` database, garmin_ingest and
// garmin_mcp with their passwords and grants. Idempotent; setup.ps1 runs it on every deploy.
// The schema itself is not applied here: garmin-ingest applies db-migrations/pg at boot.
resource provision 'Microsoft.App/jobs@2025-07-01' = {
  name: names.provision
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identities.provision.id}': {}
    }
  }
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 300
      replicaRetryLimit: 0
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: [
        {
          server: registryServer
          identity: identities.provision.id
        }
      ]
      secrets: [
        {
          name: 'pg-admin-password'
          keyVaultUrl: '${vaultUri}secrets/pg-admin-password'
          identity: identities.provision.id
        }
        {
          name: 'db-ingest-password'
          keyVaultUrl: '${vaultUri}secrets/db-ingest-password'
          identity: identities.provision.id
        }
        {
          name: 'db-mcp-password'
          keyVaultUrl: '${vaultUri}secrets/db-mcp-password'
          identity: identities.provision.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'psql'
          image: opsImage
          command: [
            'psql'
          ]
          args: [
            '--no-psqlrc'
            '--quiet'
            '--set=ON_ERROR_STOP=1'
            '--file=/opt/garmin/provision.sql'
          ]
          env: [
            {
              name: 'PGHOST'
              value: pg.properties.fullyQualifiedDomainName
            }
            {
              name: 'PGDATABASE'
              value: 'postgres'
            }
            {
              name: 'PGUSER'
              value: postgresAdminLogin
            }
            {
              name: 'PGSSLMODE'
              value: 'verify-full'
            }
            {
              name: 'PGSSLROOTCERT'
              value: 'system'
            }
            {
              name: 'PGPASSWORD'
              secretRef: 'pg-admin-password'
            }
            {
              name: 'INGEST_PW'
              secretRef: 'db-ingest-password'
            }
            {
              name: 'MCP_PW'
              secretRef: 'db-mcp-password'
            }
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
        }
      ]
    }
  }
  dependsOn: [
    secretReaders
    allowAzure
  ]
}
