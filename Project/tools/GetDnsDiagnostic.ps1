$ErrorActionPreference = 'Stop'

try {
    # Ignore stale DNS on disconnected adapters and local-only virtual networks.
    $interfaces = @(Get-NetIPConfiguration | Where-Object {
        $_.NetAdapter.Status -eq 'Up' -and $_.IPv4DefaultGateway
    })
    if ($interfaces.Count -eq 0) {
        'Unknown'
        return
    }

    $addresses = @($interfaces | ForEach-Object {
        Get-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 |
            ForEach-Object { $_.ServerAddresses } |
            Where-Object { $_ }
    })
    if ($addresses.Count -eq 0) {
        'Missing'
    }
    elseif ($addresses -match '^192\.168\.') {
        'Local'
    }
    else {
        'Ok'
    }
}
catch {
    'Unknown'
}
