// ==========================================================================
// Secondary-region Application Gateway (warm standby) for DR landing zone.
// Deploy once; the DR-test / failover scripts only update backend pools.
// ==========================================================================

@description('Azure region (must equal config.secondary.location).')
param location string

@description('App Gateway name.')
param appGwName string

@description('VNet name in this RG.')
param vnetName string

@description('VNet address space, e.g. 10.50.0.0/16.')
param vnetAddressPrefix string

@description('Subnet name and prefix for the App Gateway (delegated).')
param appGwSubnetName string
param appGwSubnetPrefix string

@description('Subnet name and prefix for workload VMs.')
param workloadSubnetName string
param workloadSubnetPrefix string

@description('Subnet name and prefix for isolated DR-test VMs.')
param drTestSubnetName string
param drTestSubnetPrefix string

@description('Public IP name for the App Gateway frontend.')
param publicIpName string

@description('SKU tier for the App Gateway.')
@allowed([ 'Standard_v2', 'WAF_v2' ])
param sku string = 'Standard_v2'

@description('Autoscale min/max capacity.')
param minCapacity int = 2
param maxCapacity int = 10

@description('Tags applied to all resources.')
param tags object = {}

resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [ vnetAddressPrefix ] }
    subnets: [
      { name: appGwSubnetName,    properties: { addressPrefix: appGwSubnetPrefix } }
      { name: workloadSubnetName, properties: { addressPrefix: workloadSubnetPrefix } }
      { name: drTestSubnetName,   properties: { addressPrefix: drTestSubnetPrefix } }
    ]
  }
}

resource pip 'Microsoft.Network/publicIPAddresses@2023-11-01' = {
  name: publicIpName
  location: location
  tags: tags
  sku: { name: 'Standard' }
  zones: [ '1', '2', '3' ]
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

var appGwId       = resourceId('Microsoft.Network/applicationGateways', appGwName)
var appGwSubnetId = '${vnet.id}/subnets/${appGwSubnetName}'

resource appGw 'Microsoft.Network/applicationGateways@2023-11-01' = {
  name: appGwName
  location: location
  tags: tags
  zones: [ '1', '2', '3' ]
  properties: {
    sku: { name: sku, tier: sku }
    autoscaleConfiguration: { minCapacity: minCapacity, maxCapacity: maxCapacity }
    gatewayIPConfigurations: [
      {
        name: 'appGwIpCfg'
        properties: { subnet: { id: appGwSubnetId } }
      }
    ]
    frontendIPConfigurations: [
      {
        name: 'feIpPublic'
        properties: { publicIPAddress: { id: pip.id } }
      }
    ]
    frontendPorts: [
      { name: 'fePort80',  properties: { port: 80 } }
      { name: 'fePort443', properties: { port: 443 } }
    ]
    backendAddressPools: [
      // Empty in steady state. Populated by 03-Invoke-DRTest.ps1 when VMs come up.
      { name: 'bep-app', properties: {} }
    ]
    backendHttpSettingsCollection: [
      {
        name: 'bes-http'
        properties: {
          port: 80
          protocol: 'Http'
          cookieBasedAffinity: 'Disabled'
          requestTimeout: 30
          pickHostNameFromBackendAddress: false
        }
      }
    ]
    httpListeners: [
      {
        name: 'listener-http'
        properties: {
          frontendIPConfiguration: { id: '${appGwId}/frontendIPConfigurations/feIpPublic' }
          frontendPort:            { id: '${appGwId}/frontendPorts/fePort80' }
          protocol: 'Http'
        }
      }
    ]
    requestRoutingRules: [
      {
        name: 'rule-http'
        properties: {
          ruleType: 'Basic'
          priority: 100
          httpListener:          { id: '${appGwId}/httpListeners/listener-http' }
          backendAddressPool:    { id: '${appGwId}/backendAddressPools/bep-app' }
          backendHttpSettings:   { id: '${appGwId}/backendHttpSettingsCollection/bes-http' }
        }
      }
    ]
  }
  dependsOn: [ vnet ]
}

output appGatewayId   string = appGw.id
output appGatewayName string = appGw.name
output publicIp       string = pip.properties.ipAddress
