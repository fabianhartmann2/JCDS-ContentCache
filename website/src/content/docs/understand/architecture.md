---
title: "Architecture"
description: "Follow a package request through the gateway, helper, and JCDS."
---

The cache runs on a single Mac. A sandboxed SwiftUI app uses signed XPC to read status and submit authorized changes. The gateway handles HTTPS, TLS, and reporting. The helper manages Jamf OAuth, package fills, and storage. Both services use the same local cache. Administrative changes do not require clients to know about the helper.

## Components at a glance

```mermaid
flowchart LR
    accTitle: Cache service topology
    accDescr: Managed Macs request packages from the gateway. A cache miss goes through the helper to Jamf Pro and JCDS.
    Client[Managed Macs] -->|HTTPS| Gateway[Gateway]
    Gateway -->|Read published package| Disk[(Local cache)]
    Gateway -->|Request a missing package| Helper[Helper]
    Helper -->|OAuth and package lookup| Jamf[Jamf Pro]
    Helper -->|Fetch signed HTTPS URL| JCDS[Jamf Cloud Distribution Service]
    Helper -->|Verify and publish| Disk
```

## A package request

```mermaid
sequenceDiagram
    accTitle: Package request lifecycle
    accDescr: The gateway serves a cache hit locally. A cache miss starts or shares a JCDS fill.
    participant Client as Managed Mac
    participant Gateway
    participant Cache as Local cache
    participant Helper
    participant Jamf as Jamf Pro
    participant JCDS
    Client->>Gateway: HTTPS GET package
    Gateway->>Cache: Look up published file
    alt Package already cached
        Cache-->>Gateway: Published file
        Gateway-->>Client: LOCAL response
    else Cache miss
        Gateway->>Helper: Request fill over Unix socket
        alt New fill
            Helper->>Jamf: Obtain or reuse OAuth token, resolve package
            Jamf-->>Helper: Catalog metadata and signed download URL
            Helper->>JCDS: Request package
            JCDS-->>Helper: Package stream
        else Fill already running
            Helper-->>Gateway: Join active fill
        end
        Helper->>Cache: Write incoming bytes to temporary file
        Cache-->>Gateway: Read growing file
        Gateway-->>Client: JCDS or INFLIGHT response
        Helper->>Cache: Verify final size and SHA3-512, then publish atomically
    end
```

Clients can start receiving bytes while the fill is still in progress. Publication happens after complete verification. A failed fill is discarded and a started transfer can end early. When Jamf or the helper is unavailable, existing cache hits can still work as long as the gateway is listening and can read the cache. [HTTP response reference](../reference/http-cli.md#package-requests)

## Settings and activation

```mermaid
flowchart LR
    accTitle: Setting precedence and activation
    accDescr: MDM overrides local settings and defaults. The last valid revision is kept if activation fails.
    Default[Built-in default] --> Resolve[Resolve each key]
    Local[Saved local value] -->|Overrides default| Resolve
    Managed[Enforced MDM value] -->|Overrides local and default| Resolve
    Resolve --> Check{Services validate change}
    Check -->|Valid| Active[Activate revision]
    Check -->|Invalid| Last[Keep last valid revision]
```

Runtime secrets and the TLS identity have their own storage and activation rules. Report and inventory controls can take effect without a complete service reload. [Precedence and activation](../reference/configuration.mdx#precedence-and-activation)

## Storage and cleanup

The store uses a package index and a content-specific file key derived from the package name, length, and digest. A successful fill writes the package and publishes the index entry. Reads protect files that are actively being served from eviction. Cleanup can reclaim older cache objects when space is needed. A manually removed package becomes eligible for a new fill on the next GET. The cache can be rebuilt from JCDS. [Storage operations](../operate/cache.md#manage-cache-storage)

The app’s metrics and event history are separate from cached package bytes. Metrics retention controls how long the event history is available in the app. Cache eviction depends on the free-space reserve and optional quota. [Trust boundaries](security.md#local-trust-boundaries)
