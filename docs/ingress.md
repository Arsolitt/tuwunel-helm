# Exposing the homeserver with Ingress

> How to publish the chart's headless Service through an Ingress: the values, the rendered host and path layout, TLS, and the client-IP settings an ingress makes necessary.

## Table of Contents

- [The Service](#the-service)
- [Enabling an Ingress](#enabling-an-ingress)
- [TLS](#tls)
- [Serving the Matrix hostnames](#serving-the-matrix-hostnames)
- [Client IP behind a proxy](#client-ip-behind-a-proxy)
- [A complete example](#a-complete-example)
- [Troubleshooting pointers](#troubleshooting-pointers)

---

## The Service

The chart renders exactly one Service for the homeserver. It is **headless** by default and it is not meant to be the object your users reach (labels and selector omitted from this excerpt):

```yaml
apiVersion: v1
kind: Service
metadata:
  name: ingress-demo-tuwunel
spec:
  clusterIP: "None"
  ports:
    - name: http
      protocol: TCP
      port: 8080
      targetPort: http
  type: ClusterIP
```

`spec.clusterIP` is rendered from `service.clusterIP`, whose default is the string `None`, because the StatefulSet names this Service as its governing service — and `None` (a headless Service) is only legal on a `ClusterIP` Service. A `NodePort`/`LoadBalancer` therefore renders the field only when it names an explicit address, and omits it otherwise so the cluster allocates a VIP. Exposure is a separate object: an Ingress (this page) or a Gateway API route (see [Exposing the homeserver with Gateway API](./gateway-api.md)).

| Value | Default | Notes |
| --- | --- | --- |
| `service.port` | `8080` | The chart's single port knob: the Service port, the Ingress backend, the container port and `TUWUNEL_PORT` all come from it. Must be 1024–65535; a Service on 80 is not supported |
| `service.type` | `ClusterIP` | Rendered verbatim; `NodePort`/`LoadBalancer` install as configured (no `clusterIP` unless you set one). `ExternalName` is not offered — the chart has no `externalName` value and the schema refuses it |
| `service.clusterIP` | `None` | `None` keeps the Service headless, which is what the StatefulSet needs and what only a `ClusterIP` Service may carry. On a `ClusterIP` Service an address — or `""`, letting the cluster allocate — pins a VIP; on `NodePort`/`LoadBalancer`, `None`/`""` omit the field |
| `service.annotations` | `{}` | Rendered only when non-empty |
| `service.externalIPs` | `[]` | Rendered only when non-empty, on any type |
| `service.loadBalancerIP` | `""` | `LoadBalancer` only, rendered when set. Deprecated upstream: a cloud controller ignores it on a Service whose `loadBalancerClass` is not the cluster default; prefer `loadBalancerClass` on new installs |
| `service.loadBalancerSourceRanges` | `[]` | `LoadBalancer` only, rendered when non-empty; each entry must be an IPv4 or IPv6 CIDR block |
| `service.loadBalancerClass` | `""` | `LoadBalancer` only, rendered when non-empty. Names the load balancer implementation (Kubernetes 1.24+); empty uses the cluster default provider |

The Service exposes one port named `http` and points at the named container port `http`. The full reference is in the [chart README § Service Configuration](../charts/tuwunel/README.md#service-configuration).

### Changing type, or losing headless DNS

`spec.clusterIP` is immutable, so a type change the API server would refuse is caught before
anything is applied (the guard uses `lookup`, so it is silent under `helm template`/`lint`):

```text
Error: execution error at (tuwunel/templates/tuwunnel/service.yaml): service.type="LoadBalancer"/service.clusterIP="None" cannot replace the live headless Service "ingress-demo-tuwunel": a Service's clusterIP is immutable, so the Service must be deleted and recreated. Run:

  kubectl -n default delete service ingress-demo-tuwunel
```

The same refusal covers the reverse direction (a live VIP Service being replaced by a headless one).
`service.loadBalancerClass` is immutable as well, but only while both the live and the rendered
Service are `LoadBalancer`s: adding, changing or removing it then is refused with the same
delete/recreate command, while changing `service.type` away from `LoadBalancer` is allowed by the
API and is not guarded. That guard is upgrade-only — `lookup` returns nothing under
`helm template`/`lint` and the kind fixtures set no `loadBalancerClass`, so neither exercises the
class branch.
Moving off `clusterIP: None` is not just an object change: the StatefulSet keeps the Service as its
governing Service, but per-pod DNS (`<pod>.<service>.<namespace>.svc`) is a property of a headless
Service. Once the Service is no longer headless that name stops resolving; the Service DNS name
(`<fullname>.<namespace>.svc`) and the in-cluster address `helm test` uses keep working. A
`NodePort`/`LoadBalancer` is therefore the supported way to publish the same one port directly, at
the cost of the per-pod name — the pod is still a single replica, so nothing in the chart relied on
per-pod addressing.

`service.port` is also the *only* port the chart has: it is the Service port, the Ingress backend,
the container port and `TUWUNEL_PORT`. The schema bounds it to 1024–65535 because a privileged port
would need capabilities the chart does not grant, and a Service on 80 cannot be configured — publish
HTTPS through the Ingress or Gateway, where the front-end owns the privileged port.

### `config.global.port` must equal `service.port`

The chart pushes `service.port` into the container as `TUWUNEL_PORT`, and an environment variable beats the configuration file. Rather than let a conflicting file value be silently ignored, the chart refuses the render:

```text
Error: execution error at (tuwunel/templates/tuwunnel/statefulset.yaml:24:4): config.global.port (8008) must equal service.port (8080): the chart sets TUWUNEL_PORT from service.port
```

So don't set `config.global.port` at all, or set it to the same number as `service.port`. `config.global.server_name` has the same rule against the top-level `server_name` (the chart sets `TUWUNEL_SERVER_NAME`), which is also why `server_name` is the host a federation peer resolves:

```text
Error: execution error at (tuwunel/templates/tuwunnel/statefulset.yaml:28:4): config.global.server_name (other.example) must equal server_name (matrix.ci.example): the chart sets TUWUNEL_SERVER_NAME from server_name
```

### There is no `externalTrafficPolicy` on this Service

The homeserver Service has no traffic-policy key. Handing the chart the value fails schema validation, not the render:

```text
at '/service': additional properties 'externalTrafficPolicy' not allowed
```

If you expected that knob because you came from a WebRTC deployment, it lives under `rtc.livekit.service`, where it defaults to `Cluster`.

> **Note:** `service.type: NodePort` or `LoadBalancer` installs as configured. The chart renders no `clusterIP` for those types unless `service.clusterIP` names an explicit address — the headless `None` default is legal on a `ClusterIP` Service only — and `loadBalancerIP`/`loadBalancerSourceRanges` render for a `LoadBalancer` alone, so a leftover value cannot leak into a `ClusterIP` or `NodePort` render. This is what the CI fixture renders, source ranges included:

```yaml
spec:
  loadBalancerSourceRanges:
    - 203.0.113.0/24
  ports:
    - name: http
      protocol: TCP
      port: 8080
      targetPort: http
  type: LoadBalancer
```

> **Tip:** The headless `None` is what gives the StatefulSet its stable per-pod DNS, so keep it unless you have a reason not to. For an ordinary (non-headless) `ClusterIP` Service, leave `service.type` at `ClusterIP` and set `service.clusterIP: ""` — the cluster allocates a VIP.

## Enabling an Ingress

The Ingress is off by default; a default install exposes nothing but the headless ClusterIP Service.

```yaml
ingress:
  enabled: true
  class: nginx
  path: /
  annotations:
    nginx.ingress.kubernetes.io/proxy-body-size: "0"
```

| Value | Default | Notes |
| --- | --- | --- |
| `ingress.enabled` | `false` | Renders the Ingress resource |
| `ingress.class` | `""` | **Required whenever `enabled` is true** — see the refusal below |
| `ingress.annotations` | `{}` | Merged into `metadata.annotations` verbatim; the chart adds none of its own |
| `ingress.path` | `/` | The catch-all path; the schema requires a leading `/` |
| `ingress.extraHosts` | `[]` | One extra rule (and one extra TLS host) per entry; a trailing `:port` is stripped in the rendered host, a scheme is refused |
| `ingress.tls` | `false` | Renders `spec.tls`; read [TLS](#tls) before enabling it |
| `ingress.tlsSecretName` | `""` | Empty means `<fullname>-tls` |

`ingress.class` is documented with an empty default, but an empty value cannot be used:

```text
Error: execution error at (tuwunel/templates/tuwunnel/ingress.yaml:61:23): If ingress.enabled is set to true, ingress.class is required
```

The template wraps the value in `required`, so name the class your controller watches (`nginx`, `traefik`, …). The complete value list is in the [chart README § Ingress Configuration](../charts/tuwunel/README.md#ingress-configuration).

### What the chart renders

The object is a `networking.k8s.io/v1` Ingress named after the release (`<fullname>`), with `spec.ingressClassName` set from `ingress.class` and your annotations copied through unchanged. Every rule points at the chart's own Service on `service.port`, and every path is `pathType: Prefix`.

Without a delegated domain there is exactly **one** rule — a single prefix that already covers `/.well-known/matrix`, `/_matrix` and `/_tuwunel`:

```console
$ helm template ci charts/tuwunel --set server_name=matrix.ci.example --set ingress.enabled=true --set ingress.class=nginx
```

```yaml
spec:
  ingressClassName: "nginx"
  rules:
    - host: matrix.ci.example
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ci-tuwunel
                port:
                  number: 8080
```

There is no `ingress.hosts` value. The host list is derived: `server_name` is present unless `includeServerName: false` leaves it out (see [Serving the Matrix hostnames](#serving-the-matrix-hostnames)), the delegated domain (from `config.global.well_known.server`) takes over the catch-all rule when delegation is on, and every `ingress.extraHosts` entry gets a rule of its own. The values file states this directly: "Your server_name and delegated domain (if any) are already added to the Ingress".

Those values are Matrix names, not Kubernetes host fields, so each one is normalised by a single chart helper before it reaches a host. A trailing `:port` is stripped: Matrix allows `server_name: matrix.ci.example:8448` (see [Federation and delegation](./federation.md)) while `Ingress.spec.rules[].host`, `Ingress.spec.tls[].hosts[]` and `HTTPRoute.spec.hostnames[]` all take a bare hostname — a port would also end up in the certificate's SNI name. An `ingress.extraHosts` entry is treated the same way, and only the host field loses the port: `TUWUNEL_SERVER_NAME` and the rendered `config.toml` keep the configured value verbatim, so the Matrix identity does not change. `charts/tuwunel/ci/server-name-with-port-values.yaml` renders `server_name: matrix.ci.example:8448` with `extraHosts: [alias.ci.example:8443]` as:

```yaml
spec:
  tls:
    - hosts:
        - matrix.ci.example
        - alias.ci.example
      secretName: ci-tuwunel-tls
  rules:
    - host: matrix.ci.example
      # ...
    - host: alias.ci.example
      # ...
```

A scheme cannot be normalised that way, so it is refused instead: there is nothing to strip, and guessing the host behind `https://` would put a name in the manifest that appears nowhere in the values. The render fails naming the value and the label it came from — `server_name`, `ingress.extraHosts` or `gateway.hostnames` (a scheme in `config.global.well_known.server` is refused one step earlier, by the [ConfigMap guard](./troubleshooting.md#rejected-at-render-time-template-guards) that runs on every install, with its own message):

```text
Error: execution error at (tuwunel/templates/tuwunnel/ingress.yaml:10:23): server_name must be a bare hostname, not a URL: "https://matrix.ci.example"
```

The helper does more than strip a port: it lowercases the name, then validates it and refuses what
the API server would reject. A value must be an RFC 1123 DNS name — no IP literal, no trailing dot,
labels of at most 63 characters and a whole name of at most 253 — and the rendered host is
**quoted** in the manifest, so a name YAML would otherwise reinterpret stays a string. The failures
name the value and the label it came from:

```text
Error: execution error at (tuwunel/templates/tuwunnel/ingress.yaml:10:23): server_name must be a DNS hostname, not an IP address: "203.0.113.10"
Error: execution error at (tuwunel/templates/tuwunnel/ingress.yaml:10:23): server_name must be a DNS hostname (lowercase RFC 1123 labels, no IP literal and no trailing dot): "matrix.ci.example."
```

So the chart *does* validate hosts, and the schema does not: `server_name`, the delegated domain and
`ingress.extraHosts` are free strings until an Ingress, Gateway route or the NOTES block renders them.
Validation applies only to a host that is actually rendered. With `includeServerName: false` the
`server_name` value reaches no Ingress rule and no TLS host, so it is never validated as a host: a
legal Matrix name that is not a DNS name — an IPv6 literal, for example — installs fine and reaches
only `TUWUNEL_SERVER_NAME` and `config.toml`.
`ingress.extraHosts` is the only place a wildcard is meaningful — those entries are aliases the
operator points at this Ingress, so `*.example.com` is accepted there and rendered quoted as-is. A
wildcard in `server_name` or in `config.global.well_known.server` fails the same way:

```text
Error: execution error at (tuwunel/templates/tuwunnel/ingress.yaml:10:23): server_name must not be a wildcard hostname: "*.matrix.ci.example"
```

> **Note:** With an empty `ingress.annotations` the template still emits an `annotations:` key with nothing under it, so the rendered manifest carries `metadata.annotations: null`. It is cosmetic, but it shows up in diffs.

## TLS

`ingress.tls` is a boolean, not a list of hosts. When it is true the chart renders one `spec.tls` entry whose hosts are, in this order:

1. `server_name` — unless `includeServerName: false` excludes it,
2. the delegated domain derived from `config.global.well_known.server` — only when that block sets one,
3. every `ingress.extraHosts` entry.

All three are the normalised hosts from [What the chart renders](#what-the-chart-renders): a trailing `:port` is stripped from each of them, so no port reaches a host — or the certificate's SNI name — and a scheme fails the render. The list is **deduplicated**, so delegating to your own `server_name` renders that host once, and an `ingress.extraHosts` entry that repeats `server_name` adds no second copy. The secret name is `ingress.tlsSecretName`, or `<fullname>-tls` when the value is empty.

`serverNameWellKnownOnly` does not touch this list: the apex still resolves to this Ingress, which is why the chart serves it at all, so it keeps its place in `spec.tls.hosts` and the certificate has to cover it. The value only shrinks the paths its rule carries (see [Serving the Matrix hostnames](#serving-the-matrix-hostnames)).

```yaml
ingress:
  enabled: true
  class: nginx
  tls: true
  annotations:
    cert-manager.io/cluster-issuer: "letsencrypt-prod"
```

**The chart never creates certificates.** There is no `Certificate`, no `Issuer` and no cert-manager annotation in the chart's templates — TLS is a `secretName` reference plus whatever you put in `ingress.annotations`. The values file puts it plainly: "If you enable TLS, don't forget to set annotations for cert-manager". The annotations used by the chart's own examples and CI fixture are `cert-manager.io/cluster-issuer: letsencrypt-prod` and (for uploads) `nginx.ingress.kubernetes.io/proxy-body-size: "0"`; the secret named in `spec.tls` has to exist by the time the controller serves the host.

The chart also renders no redirect and no forced-HTTPS behaviour: `ingress.annotations` is passed through verbatim, so HTTP→HTTPS redirection is a controller concern, not a chart feature. Write your published URLs as `https://` — the chart's own delegation example uses `client: "https://matrix.example.com"` and `server: "matrix.example.com:443"` (the exact shapes belong to [Federation and delegation](./federation.md)).

> **Note:** `ingress.tls: true` installs with or without delegation: the delegated host joins `spec.tls.hosts` only when `config.global.well_known.server` is set, so a non-delegated install renders a TLS block holding `server_name` and your `ingress.extraHosts`, and nothing else. The CI fixture for exactly that case renders:

```yaml
spec:
  tls:
    - hosts:
        - matrix.ci.example
        - alias.ci.example
      secretName: ci-tuwunel-tls
```

> Enabling delegation later adds its host to that list automatically, so no `ingress` value changes with it.

## Serving the Matrix hostnames

The layout depends on three values: `config.global.well_known.server`, which decides whether the chart splits the two host roles, `includeServerName`, which decides whether the apex entry is rendered at all, and `serverNameWellKnownOnly`, which trims the apex rule to the discovery documents. Setting only `config.global.well_known.client` changes nothing in the Ingress.

**No delegation** (`well_known.server` unset) — one catch-all rule on `server_name`, which serves everything: the client API, the well-known documents and the federation endpoints alike.

**Delegated** (`well_known.server` set) — the chart splits the two host roles:

| Host | Paths | Purpose |
| --- | --- | --- |
| `server_name` | `/.well-known/matrix`, `/_matrix` and `/_tuwunel` (Prefix) | The documents that tell peers and clients where the server actually lives, the federation path space, and the `/_tuwunel` surface (SSO callback, built-in OIDC, LiveKit webhook, `server_version`) |
| `server_name` with `serverNameWellKnownOnly: true` | `/.well-known/matrix` (Prefix) | The documents alone; the client API, the federation path space and `/_tuwunel` stay on the delegated host |
| delegated domain | `ingress.path` (`/`) | The catch-all: every other API path |
| each `ingress.extraHosts` entry | `ingress.path` (`/`) | Same catch-all on an alias host |

> **Note:** `/_tuwunel` is on the apex because of the 2.1.0 path move. The SSO callback is `/_tuwunel/sso/callback/<client_id>`, derived from `config.global.well_known.client` when a provider sets no `callback_url`, and the built-in OIDC surface, the LiveKit webhook and `/_tuwunel/server_version` share that prefix. An apex that routed only `/.well-known/matrix` and `/_matrix` broke an SSO login that starts from `server_name`; register the callback with the IdP before upgrading a release to 2.1.0 ([Upgrading the image to tuwunel 2.1.0](./upgrade.md#upgrading-the-image-to-tuwunel-210)).

Rendering `server_name: example.com` with `config.global.well_known.server: "matrix.example.com:443"` therefore produces:

```yaml
spec:
  ingressClassName: "nginx"
  tls:
    - hosts:
        - example.com
        - matrix.example.com
        - alias.example.com
      secretName: ingress-demo-tuwunel-tls
  rules:
    - host: example.com
      http:
        paths:
          - path: "/.well-known/matrix"
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
          - path: "/_matrix"
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
          - path: "/_tuwunel"
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
    - host: matrix.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
    - host: alias.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
```

**The apex root is free.** The apex rule carries only the three Matrix prefixes — `/.well-known/matrix`, `/_matrix` and `/_tuwunel` — so nothing in this Ingress claims `https://example.com/`: a request for the root — or for any path outside the prefixes — matches no rule on that host, which is what lets you attach an object of your own for it. A second Ingress on the apex coexists with this one:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: apex-site
spec:
  ingressClassName: "nginx"
  rules:
    - host: example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: apex-site
                port:
                  number: 80
```

Whether two Ingress objects for the same host are merged into one rule set is the controller's behaviour — ingress-nginx merges them, and some controllers refuse the second object — while on the Gateway API side you attach your own `HTTPRoute` to the same listener ([Exposing the homeserver with Gateway API](./gateway-api.md#the-apex-route)). Without delegation there is nothing to share: the single apex rule is the catch-all, so the root belongs to the homeserver.

**Apex discovery-only** (`serverNameWellKnownOnly: true`) — the apex rule keeps only the `/.well-known/matrix` path; `/_matrix` and `/_tuwunel` are not rendered, so the apex serves the discovery documents and nothing else. This is the layout upstream's [root-domain delegation guide](https://matrix-construct.github.io/tuwunel/deploying/root-domain-delegation.html) describes, whose Caddy, Nginx and Traefik examples all proxy only `/.well-known/matrix/*` from the apex to the homeserver. The delegated catch-all rule, every `ingress.extraHosts` rule and the whole `spec.tls` host list are unchanged: the apex resolves to this Ingress — that is why the chart serves it at all — so it keeps its place in `spec.tls.hosts` and its certificate.

```yaml
server_name: "example.com"
serverNameWellKnownOnly: true

ingress:
  enabled: true
  class: nginx
  tls: true
  extraHosts:
    - alias.example.com

config:
  global:
    well_known:
      server: "matrix.example.com:443"
```

Rendering that with the release name `ingress-demo` produces the delegated Ingress above with one path fewer on the apex:

```yaml
spec:
  ingressClassName: "nginx"
  tls:
    - hosts:
        - example.com
        - matrix.example.com
        - alias.example.com
      secretName: ingress-demo-tuwunel-tls
  rules:
    - host: example.com
      http:
        paths:
          - path: "/.well-known/matrix"
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
    - host: matrix.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
    - host: alias.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
```

What the value gives up is the `/_matrix` and `/_tuwunel` prefixes on the apex: the compatibility net for clients and scripts that address `server_name` directly and skip discovery, the federation path space, and the `/_tuwunel` surface (SSO callback, built-in OIDC, LiveKit webhook, `server_version`). None of them is routed there any more, so a client or a peer that insists on the apex finds no client API and no federation endpoints — those live on the delegated host, and the well-known documents, still served here, are what point at it. The apex certificate is unaffected for the same reason it is needed at all: the host list did not move.

> **Note:** the path is `/.well-known/matrix` without a trailing slash, deliberately. `pathType: Prefix` matches on path element boundaries, so `/.well-known/matrix/` would stop matching the bare `/.well-known/matrix` path that probes and clients request before they append `/client` or `/server`.

A delegated domain equal to `server_name` is a self-delegation, and the chart collapses it: the
narrowed apex rule is not rendered, the one host is served by the delegated catch-all with
`ingress.path`, and the host appears once in `spec.tls.hosts` (the TLS list is deduplicated). The
effective result is the same as with `well_known.server` unset, without a second rule or a duplicate
certificate name. `serverNameWellKnownOnly: true` is refused in that case, because narrowing the only
host to `/.well-known/matrix` would leave every other path unroutable:

```text
Error: execution error at (tuwunel/templates/tuwunnel/ingress.yaml): serverNameWellKnownOnly=true cannot narrow the only host to discovery: config.global.well_known.server equals server_name (example.com), so that host carries both the discovery documents and the client API; drop the value to keep the catch-all rule, or delegate to a different host
```

> **Warning:** Enabling delegation is not additive. Any path on the `server_name` host outside `/.well-known/matrix*`, `/_matrix*` and `/_tuwunel*` matches no rule of this Ingress — including the RTC endpoints and admin paths. Those belong on the delegated host, or on a host you add through `ingress.extraHosts`. Setting `serverNameWellKnownOnly: true` takes the `/_matrix` and `/_tuwunel` prefixes off that host as well, so the apex routes the documents alone. If RTC is involved, add its own routing ([Matrix RTC with LiveKit](./rtc.md)).

**Apex served elsewhere** (`includeServerName: false`) — the chart leaves the `server_name` entry out of every host field it renders, so there is no apex rule at all: no `/.well-known/matrix`, `/_matrix` or `/_tuwunel` paths on the apex, and no apex entry in `spec.tls` either. The delegated domain and every `ingress.extraHosts` entry keep the catch-all rule, and the identity does not move — `TUWUNEL_SERVER_NAME` and the rendered `config.toml` still carry `server_name`. The apex then has to be answered by whatever serves that host: `/.well-known/matrix/client` and `/.well-known/matrix/server` as static files, upstream's [Option 1: static JSON files](https://matrix-construct.github.io/tuwunel/deploying/root-domain-delegation.html#option-1-static-json-files), and its DNS record belongs to that host rather than to this Ingress. With no apex rule rendered there is nothing for `serverNameWellKnownOnly` to trim, so the value is inert in this layout. Rendering `server_name: example.com` with `includeServerName: false`, `config.global.well_known.server: "matrix.example.com:443"` and `ingress.extraHosts: [alias.example.com]` produces:

```yaml
spec:
  ingressClassName: "nginx"
  tls:
    - hosts:
        - matrix.example.com
        - alias.example.com
      secretName: ingress-demo-tuwunel-tls
  rules:
    - host: matrix.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
    - host: alias.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ingress-demo-tuwunel
                port:
                  number: 8080
```

What the value avoids: `spec.tls` is one entry with one secret, so the certificate covers the entire host list. An apex whose DNS points elsewhere cannot pass an HTTP-01 challenge, and one failed authorization fails the order as a whole — the delegated host's certificate never issues either, although its DNS is correct. Dropping the apex from the list is what lets the certificate cover exactly the names that resolve here. The render refuses to leave the Ingress with nothing to route: with `includeServerName: false` and neither a delegated domain nor an `ingress.extraHosts` entry it stops with `includeServerName=false leaves the Ingress without a hostname: server_name is its only host unless the delegated domain (config.global.well_known.server) or ingress.extraHosts supplies one` ([Troubleshooting](./troubleshooting.md#rejected-at-render-time-template-guards)).

The chart routes paths; it serves no JSON. The homeserver answers `/.well-known/matrix/*` from `config.global.well_known.*`, and the chart publishes no DNS records — the delegated name has to resolve to this Ingress for any of it to be reachable. The DNS and delegation side is covered in [Federation and delegation](./federation.md).

## Client IP behind a proxy

Once a proxy is in front, the address of the TCP connection belongs to the proxy. `config.global.ip_source` is unset by default, which means `connect_info`: every client then looks like the same IP, and rate limiting, invites and moderation all key off that address. Correct it in the same values file as the Ingress:

```yaml
config:
  global:
    ip_source: rightmost_x_forwarded_for
    ip_source_trusted_subnets:
      - 10.42.0.0/16
```

The accepted sources are `connect_info`, `rightmost_x_forwarded_for`, `rightmost_forwarded`, `x_real_ip`, `cf_connecting_ip`, `true_client_ip`, `fly_client_ip` and `cloudfront_viewer_address`; anything else stops the server at startup. A header-based source only works when the proxy sets that header on **every** request — otherwise requests that need the client IP answer `500 M_UNKNOWN` / `Can't extract client IP from configured ip_source` while paths that don't, such as `/_tuwunel/server_version`, still answer 200.

`ip_source_trusted_subnets` is the escape hatch for peers whose connection address is already trustworthy: they bypass `ip_source`. Put the in-cluster pod CIDR there so probes and in-cluster calls do not depend on a header. The trade-offs (spoofing, header trust) are on [Secrets and hardening](./security.md); the value reference is in the [chart README § Client IP behind a proxy](../charts/tuwunel/README.md#client-ip-behind-a-proxy).

## A complete example

`values.yaml` for a federating install on the apex domain, with the homeserver served from the delegated `matrix.` host:

```yaml
server_name: "example.com"

ingress:
  enabled: true
  class: nginx
  tls: true
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt-prod
    nginx.ingress.kubernetes.io/proxy-body-size: "0"
  extraHosts:
    - alias.example.com

config:
  global:
    allow_federation: true
    trusted_servers:
      - matrix.org
    ip_source: rightmost_x_forwarded_for
    ip_source_trusted_subnets:
      - 10.42.0.0/16
    well_known:
      client: "https://matrix.example.com"
      server: "matrix.example.com:443"
```

Install it, then check that the object the chart rendered is attached and that the Service answers on the port the chart chose:

```console
$ helm install ingress-demo tuwunel/tuwunel -f values.yaml
$ kubectl get ingress ingress-demo-tuwunel
$ helm test ingress-demo
```

`kubectl get ingress` has to show your class (`nginx`) and all three hosts — `example.com`, `matrix.example.com`, `alias.example.com` — otherwise the values did not reach the Ingress. The test hook is a busybox pod that fetches `http://ingress-demo-tuwunel.<namespace>.svc:8080/_tuwunel/server_version` from inside the cluster, the one check a rendered manifest cannot make; `helm test` reports success when that pod exits 0 ([chart README § Verifying the deployment](../charts/tuwunel/README.md#verifying-the-deployment)). Finally, verify the path through the Ingress from outside. With delegation enabled the readiness path is served by the *delegated* host, not the apex, and it answers `200`:

```console
$ curl -sS -o /dev/null -w '%{http_code}\n' https://matrix.example.com/_tuwunel/server_version
```

Creating the first account is a registration concern, not an ingress one — see [Installing the chart](./installation.md). `/.well-known/matrix/client` and `/_matrix/federation/v1/version` are answered by the homeserver according to the delegation values; their reachability and DNS are covered in [Federation and delegation](./federation.md).

## Troubleshooting pointers

| Symptom | Where to look |
| --- | --- |
| `helm install` aborts with "If ingress.enabled is set to true, ingress.class is required", or with the `config.global.port`/`server_name` equality message | [Rejected at render time (template guards)](./troubleshooting.md#rejected-at-render-time-template-guards) |
| The render stops with `server_name must be a bare hostname, not a URL: "https://…"` (or the same sentence naming `ingress.extraHosts`/`gateway.hostnames`; a scheme in `config.global.well_known.server` is stopped by the ConfigMap guard instead, ingress or not) | [Rejected at render time (template guards)](./troubleshooting.md#rejected-at-render-time-template-guards) |
| `service.type: ExternalName` is refused by the schema (`value must be one of 'ClusterIP', 'NodePort', 'LoadBalancer'`) | [Rejected before render (schema)](./troubleshooting.md#rejected-before-render-schema) |
| Everything worked until delegation was switched on; now other endpoints on the apex host return no route / 404 | [Delegation narrowed the server_name host](./troubleshooting.md#delegation-narrowed-the-server-name-host) |
| Requests fail with `500 M_UNKNOWN` / `Can't extract client IP from configured ip_source`, or every client has the same IP in the logs | [Client IP and ip_source](./troubleshooting.md#client-ip-and-ip_source) |
| A certificate never issues (`Order`/`Certificate` stuck or failing on the apex), or `helm install` aborts with `includeServerName=false leaves the Ingress without a hostname` | [A certificate that never issues](./troubleshooting.md#a-certificate-that-never-issues) |
| The apex should answer the discovery documents only, but it also serves `/_matrix` and `/_tuwunel` (the client API, the federation path space and the SSO/OIDC surface) | [Delegation narrowed the server_name host](./troubleshooting.md#delegation-narrowed-the-server-name-host) |
| The render stops with `serverNameWellKnownOnly=true needs config.global.well_known.server: …` | [Rejected at render time (template guards)](./troubleshooting.md#rejected-at-render-time-template-guards) |
| Peers or clients cannot find the server at all, well-known documents missing | [Exposure and federation](./troubleshooting.md#exposure-and-federation) |
