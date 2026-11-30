// garmin-sync on Azure, in its own resource group. setup.ps1 deploys this in three stages, each a
// superset of the one before, because each needs something the previous one made:
//   base   logs, the three identities, registry, Key Vault, the Container Apps environment
//          (then setup.ps1 generates the secrets and builds the images)
//   data   + PostgreSQL, the two DSN secrets, per-secret read access, the provision job
//          (then setup.ps1 runs the provision job: the database and its two roles)
//   apps   + garmin-ingest (no ingress, one replica) and garmin-mcp (bearer token in front)
//
// Who can do what:
//   <prefix>-id-ingest     reads garmin-dsn (and garmin-session-seed while seeding)
//   <prefix>-id-mcp        reads garmin-mcp-dsn and mcp-token
//   <prefix>-id-provision  reads pg-admin-password and the two role passwords
// All three may pull images. Nothing else can read a secret except the person deploying.

targetScope = 'resourceGroup'

@allowed([
  'base'
  'data'
  'apps'
])
param stage string = 'apps'
param location string = resourceGroup().location
@minLength(3)
@maxLength(12)
param prefix string = 'garmin'
@description('Makes the global names (registry, Key Vault, Postgres) unique.')
param suffix string = take(uniqueString(subscription().id, resourceGroup().id), 8)
@description('Object id of the person deploying: Key Vault Secrets Officer, so setup.ps1 can write secrets. Empty = skip.')
param deployerObjectId string = ''

@description('Tag of garmin-sync (deploy/Dockerfile) in the registry.')
param imageTag string = ''
@description('Tag of garmin-azure (deploy/azure/Dockerfile: the auth proxy and psql) in the registry.')
param opsImageTag string = ''

@description('The label the session and its auth errors are stored under (ingest_session.account_id). Not a credential.')
param account string = 'owner'
param timeZone string = 'UTC'
@description('Mount the Key Vault secret garmin-session-seed as /seed/session.json and point GARMIN_SESSION_FROM at it. One start only: see README.md.')
param seedSession bool = false
@description('Comma-separated IPv4 addresses or CIDR ranges allowed to reach garmin-mcp. Empty = any address (the bearer token is still required).')
param mcpAllowedIps string = ''
@description('Write the DSN secrets. A new secret version restarts the apps, so setup.ps1 sets it only when a DSN is missing.')
param writeDsns bool = true

param postgresLocation string = location
param postgresVersion string = '18'
param postgresAdminLogin string = 'garminadmin'

var tags = {
  app: 'garmin'
}
var names = {
  logs: '${prefix}-logs'
  env: '${prefix}-env'
  acr: toLower('${prefix}acr${suffix}')
  keyVault: '${prefix}-kv-${suffix}'
  // Its own suffix, from the region too: a server refused in one region (capacity) leaves its
  // name reserved there for a while, and the same name cannot then be created in another.
  postgres: '${prefix}-pg-${take(uniqueString(subscription().id, resourceGroup().id, postgresLocation), 8)}'
  ingest: '${prefix}-ingest'
  mcp: '${prefix}-mcp'
  provision: '${prefix}-provision'
}
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
var secretsOfficerRoleId = 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'

// ---------------------------------------------------------------------------------------- base

// The first 5 GB a month are free; the cap keeps a chatty bug from becoming a bill.
resource logs 'Microsoft.OperationalInsights/workspaces@2025-02-01' = {
  name: names.logs
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    workspaceCapping: {
      dailyQuotaGb: json('0.15')
    }
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
    }
  }
}

// Order matters below: ids[0] ingest, ids[1] mcp, ids[2] provision.
var identityNames = [
  'ingest'
  'mcp'
  'provision'
]

resource ids 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = [
  for n in identityNames: {
    name: '${prefix}-id-${n}'
    location: location
    tags: tags
  }
]

resource acr 'Microsoft.ContainerRegistry/registries@2025-04-01' = {
  name: names.acr
  location: location
  tags: tags
  sku: {
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: 'Enabled'
  }
}

resource pull 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for (n, i) in identityNames: {
    name: guid(acr.id, n, acrPullRoleId)
    scope: acr
    properties: {
      principalId: ids[i].properties.principalId
      principalType: 'ServicePrincipal'
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    }
  }
]

// RBAC mode, soft delete 7 days, purge protection off so a teardown can purge the name.
// enabledForTemplateDeployment lets this template hand the passwords to data.bicep
// (getSecret) without them ever being a command-line parameter.
resource kv 'Microsoft.KeyVault/vaults@2024-11-01' = {
  name: names.keyVault
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    accessPolicies: []
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    enabledForDeployment: false
    enabledForDiskEncryption: false
    enabledForTemplateDeployment: true
    publicNetworkAccess: 'Enabled'
  }
}

resource deployerSecrets 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(deployerObjectId)) {
  name: guid(kv.id, deployerObjectId, secretsOfficerRoleId)
  scope: kv
  properties: {
    principalId: deployerObjectId
    principalType: 'User'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', secretsOfficerRoleId)
  }
}

// Serverless Consumption profile only: pay per second, no VNet.
resource env 'Microsoft.App/managedEnvironments@2025-07-01' = {
  name: names.env
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    zoneRedundant: false
  }
}

// ---------------------------------------------------------------------------------------- data

module data 'data.bicep' = if (stage != 'base') {
  name: 'data'
  params: {
    location: location
    postgresLocation: postgresLocation
    tags: tags
    names: names
    identities: {
      ingest: {
        id: ids[0].id
        principalId: ids[0].properties.principalId
      }
      mcp: {
        id: ids[1].id
        principalId: ids[1].properties.principalId
      }
      provision: {
        id: ids[2].id
        principalId: ids[2].properties.principalId
      }
    }
    postgresVersion: postgresVersion
    postgresAdminLogin: postgresAdminLogin
    postgresAdminPassword: kv.getSecret('pg-admin-password')
    ingestPassword: kv.getSecret('db-ingest-password')
    mcpPassword: kv.getSecret('db-mcp-password')
    writeDsns: writeDsns
    seedSession: seedSession
    environmentId: env.id
    registryServer: acr.properties.loginServer
    opsImage: '${acr.properties.loginServer}/garmin-azure:${opsImageTag}'
  }
  dependsOn: [
    pull
  ]
}

// ---------------------------------------------------------------------------------------- apps

var vaultUri = kv.properties.vaultUri
var image = '${acr.properties.loginServer}/garmin-sync:${imageTag}'
var mcpHost = '${names.mcp}.${env.properties.defaultDomain}'
var allowedIps = filter(map(split(mcpAllowedIps, ','), ip => trim(ip)), ip => !empty(ip))

// No ingress and exactly one replica: two ingesters would race for the rolling refresh token.
resource ingest 'Microsoft.App/containerApps@2025-07-01' = if (stage == 'apps') {
  name: names.ingest
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${ids[0].id}': {}
    }
  }
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      maxInactiveRevisions: 3
      registries: [
        {
          server: acr.properties.loginServer
          identity: ids[0].id
        }
      ]
      secrets: concat(
        [
          {
            name: 'garmin-dsn'
            keyVaultUrl: '${vaultUri}secrets/garmin-dsn'
            identity: ids[0].id
          }
        ],
        seedSession
          ? [
              {
                name: 'session-seed'
                keyVaultUrl: '${vaultUri}secrets/garmin-session-seed'
                identity: ids[0].id
              }
            ]
          : []
      )
    }
    template: {
      containers: [
        {
          name: 'ingest'
          image: image
          command: [
            '/usr/local/bin/garmin-ingest'
          ]
          env: concat(
            [
              {
                name: 'GARMIN_DSN'
                secretRef: 'garmin-dsn'
              }
              {
                name: 'GARMIN_ACCOUNT'
                value: account
              }
              {
                name: 'TZ'
                value: timeZone
              }
            ],
            seedSession
              ? [
                  {
                    name: 'GARMIN_SESSION_FROM'
                    value: '/seed/session.json'
                  }
                ]
              : []
          )
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          volumeMounts: seedSession
            ? [
                {
                  volumeName: 'seed'
                  mountPath: '/seed'
                }
              ]
            : []
        }
      ]
      volumes: seedSession
        ? [
            {
              name: 'seed'
              storageType: 'Secret'
              secrets: [
                {
                  secretRef: 'session-seed'
                  path: 'session.json'
                }
              ]
            }
          ]
        : []
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
  dependsOn: [
    data
  ]
}

// garmin-mcp has no authentication of its own, so the ingress points at the `auth` container
// (Caddy, deploy/azure/Caddyfile), which forwards to the server on loopback only when the
// request carries `Authorization: Bearer <mcp-token>`. Scales to zero when idle.
resource mcp 'Microsoft.App/containerApps@2025-07-01' = if (stage == 'apps') {
  name: names.mcp
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${ids[1].id}': {}
    }
  }
  properties: {
    environmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      maxInactiveRevisions: 3
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        ipSecurityRestrictions: map(allowedIps, (ip, i) => {
          name: 'allow-${i}'
          ipAddressRange: ip
          action: 'Allow'
        })
        traffic: [
          {
            latestRevision: true
            weight: 100
          }
        ]
      }
      registries: [
        {
          server: acr.properties.loginServer
          identity: ids[1].id
        }
      ]
      secrets: [
        {
          name: 'garmin-mcp-dsn'
          keyVaultUrl: '${vaultUri}secrets/garmin-mcp-dsn'
          identity: ids[1].id
        }
        {
          name: 'mcp-token'
          keyVaultUrl: '${vaultUri}secrets/mcp-token'
          identity: ids[1].id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'mcp'
          image: image
          command: [
            '/usr/local/bin/garmin-mcp'
          ]
          env: [
            {
              name: 'GARMIN_MCP_DSN'
              secretRef: 'garmin-mcp-dsn'
            }
            {
              // Loopback only: the auth container is the one way in.
              name: 'GARMIN_MCP_HOST'
              value: '127.0.0.1'
            }
            {
              name: 'GARMIN_MCP_PORT'
              value: '8000'
            }
            {
              // The proxy passes the public Host through, so this is the one name allowed.
              name: 'GARMIN_MCP_ALLOWED_HOSTS'
              value: mcpHost
            }
            {
              name: 'TZ'
              value: timeZone
            }
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
        }
        {
          name: 'auth'
          image: '${acr.properties.loginServer}/garmin-azure:${opsImageTag}'
          command: [
            '/bin/sh'
            '-c'
            // Fail closed: with no token the matcher would be the literal "Bearer ".
            '[ "\${#GARMIN_MCP_TOKEN}" -ge 32 ] || { echo "GARMIN_MCP_TOKEN is missing or too short" >&2; exit 1; }; exec /usr/local/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile'
          ]
          env: [
            {
              name: 'GARMIN_MCP_TOKEN'
              secretRef: 'mcp-token'
            }
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          probes: [
            {
              // Answers only once garmin-mcp behind it does: /healthz runs a query.
              type: 'Startup'
              httpGet: {
                path: '/healthz'
                port: 8080
              }
              periodSeconds: 3
              timeoutSeconds: 3
              failureThreshold: 40
            }
          ]
        }
      ]
      scale: {
        minReplicas: 0
        maxReplicas: 1
      }
    }
  }
  dependsOn: [
    data
    ingest
  ]
}

output registry string = acr.name
output keyVault string = kv.name
output postgres string = names.postgres
output provisionJob string = names.provision
output mcpUrl string = 'https://${mcpHost}/mcp'
