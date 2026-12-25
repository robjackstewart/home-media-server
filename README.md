# Home Media Server

A Jellyfin-centred media stack running on **native k3s** on bare-metal Linux, with the NVIDIA
GPU attached directly for hardware transcoding, exposed to the LAN via k3s's built-in ServiceLB
and to your own devices, wherever they are, over a private [Tailscale](https://tailscale.com)
tailnet. Nothing is reachable from the public internet.

## Requirements

1. A Tailscale account and tailnet, with MagicDNS and HTTPS Certificates enabled
1. An Azure account and subscription
1. A Linux host with an NVIDIA GPU (Ubuntu 24.04 LTS or similar)

Note this runs **directly on the host**, not inside Docker or WSL2. Docker is not required.

## Host setup

Order matters: install the container toolkit **before** k3s, because k3s only probes for
`nvidia-container-runtime` when it starts.

1. **NVIDIA driver and device nodes**

    ``` shell
    sudo ubuntu-drivers install
    sudo systemctl enable --now nvidia-persistenced
    nvidia-smi          # must list the GPU
    ls /dev/nvidia*     # nvidia0, nvidiactl, nvidia-uvm must exist
    ```

1. **NVIDIA Container Toolkit** — see
   [NVIDIA's installation guide](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html).

1. **k3s** — installed with the declarative config in [`k3s/config.yaml`](k3s/config.yaml),
   which disables Traefik (this chart uses no in-cluster Ingress controller - see
   [Remote access](#remote-access)) and labels the node as GPU-capable:

    ``` shell
    task k3s:cluster:install
    task k3s:use-kube-context
    ```

1. **Confirm k3s found the GPU runtime.** k3s writes the nvidia runtime into containerd's
   config itself once it detects the host toolkit — there is no custom node image to build:

    ``` shell
    task k3s:gpu:check
    ```

Host storage needs no step of its own. The `config` and `media` directories are created and
chowned to `puid`/`guid` by a pre-install/pre-upgrade hook in the chart
([`helm/templates/host-storage.bootstrap.yaml`](helm/templates/host-storage.bootstrap.yaml)),
so `task recreate` prepares them. Only data you restore onto the host by hand needs its own
`chown -R`, since the release cannot know about files it did not put there.

## Getting started

1. Install the [Task CLI](https://taskfile.dev/installation/), plus `helm`, `kubectl`,
   `terraform` and `az`. `task environment:check` verifies all of them.
1. Check the environment. This errors if any tooling, the k3s service, or the GPU is missing:

    ``` shell
    task environment:check
    ```

1. Create [`config/variables.tfvars`](config/variables.tfvars) and populate it. For example:

    ```
    azure_subscription_id="<your-azure-subscription-id>"
    azure_common_keyvault_name="terraform-kv"
    azure_common_keyvault_resource_group="tfstate"
    azure_common_keyvault_vpn_wireguard_private_key_secret_name="vpn-private-key-secret"
    azure_common_keyvault_hardcover_api_token_secret_name="home-media-server-hardcover-api-token"
    azure_common_keyvault_comicvine_api_key_secret_name="home-media-server-comicvine-api-key"
    azure_common_keyvault_tailscale_terraform_oauth_client_id_secret_name="home-media-server-tailscale-terraform-oauth-client-id"
    azure_common_keyvault_tailscale_terraform_oauth_client_secret_secret_name="home-media-server-tailscale-terraform-oauth-client-secret"
    tailscale_tailnet_name="tailxxxx.ts.net"
    timezone="Europe/London"
    transmission_vpn_provider_name="mullvad"
    transmission_vpn_provider_environment_variables=[]
    host_storage_config_dir="/srv/home-media-server/config"
    host_storage_config_capacity="5Gi"
    host_storage_media_dir="/srv/home-media-server/media"
    host_storage_media_capacity="600Gi"
    ```

    See [`infrastructure/variables.tf`](infrastructure/variables.tf) for all variables and
    descriptions, [Secrets reference](#secrets-reference) below for the full list of external
    accounts/API keys this depends on, and [Remote access](#remote-access) for the Tailscale ones
    specifically. Secret *values* live in Azure Key Vault; only their names go here.

1. Deploy:

    ``` shell
    task recreate
    ```

1. Configure the individual apps via their UIs. See [Books & comics](#books--comics) below for
   the one-time wiring needed between Prowlarr, Bookshelf/Mylar3 and Kavita.

## Remote access

Every app is exposed individually to your tailnet by the [Tailscale Kubernetes
operator](https://tailscale.com/kb/1236/kubernetes-operator) (`helm/templates/tailscale.yaml`,
plus a `tailscaleIngress` template helper each app calls) at
`https://<subdomain>.<your-tailnet>` — e.g. `https://jellyfin.tailxxxx.ts.net` — with a
Tailscale-issued TLS certificate. Nothing is reachable except from a device signed into the
tailnet; there is no public DNS record and no port exposed to the internet.

**One-time setup**, before your first `task recreate`:

1. Note your tailnet's MagicDNS suffix from the admin console's **DNS** page (e.g.
   `tailxxxx.ts.net`) — this is `tailscale_tailnet_name` in `config/variables.tfvars`. Terraform
   enables MagicDNS and HTTPS Certificates itself (`tailscale_dns_preferences`,
   `tailscale_tailnet_settings` in `infrastructure/main.tf`); it doesn't need to be turned on by
   hand first.
1. Create **one** bootstrap OAuth client (Settings → OAuth clients) named `terraform`, scoped to
   **write** on: `policy file` (the tailnet ACL), `dns` (MagicDNS), `feature_settings` (HTTPS
   certificates), and `oauth_keys` (creating the Kubernetes operator's own OAuth client below).
   No tag needed - this client only manages tailnet-wide settings, not devices.
1. Put its client ID and secret in your common Key Vault, and reference their secret names from
   `azure_common_keyvault_tailscale_terraform_oauth_client_id_secret_name` and
   `..._client_secret_secret_name`.
1. Install Tailscale on every device that should reach the server, and sign in.

Terraform creates the Kubernetes operator's own OAuth client itself
(`tailscale_oauth_client.k8s_operator`), scoped to `devices:core`, `auth_keys` and `services`,
tagged `tag:k8s-operator`, and wires its resulting credentials straight into the Kubernetes
secret the operator reads - no second manually-created client or extra Key Vault secrets needed.

The operator's CRDs (ProxyGroup, ProxyClass, ...) are installed and upgraded by the Helm release
itself (`installCRDs: true` in `helm/values.yaml`). Two consequences:

- A cluster whose CRDs were applied some other way (e.g. the old `task helm:crds:apply`) must hand
  them to Helm once, or `helm upgrade` aborts with an "invalid ownership metadata" error:

  ```sh
  for crd in $(kubectl get crd -o name | grep '\.tailscale\.com$'); do
    kubectl label "$crd" app.kubernetes.io/managed-by=Helm --overwrite
    kubectl annotate "$crd" meta.helm.sh/release-name=home-media-server \
      meta.helm.sh/release-namespace=home-media-server --overwrite
  done
  ```

- Helm checks every resource kind against the cluster before it creates anything, so on a cluster
  that has never had these CRDs, the release's own `ProxyGroup`/`ProxyClass`
  (`helm/templates/tailscale.yaml`) fail that check and the very first install aborts. On a brand-new
  cluster, apply the CRDs once, run the adoption loop above, then `task recreate`:

  ```sh
  helm template tailscale-operator helm/charts/tailscale-operator-*.tgz --set installCRDs=true \
    --show-only 'templates/tailscale.com_*.yaml' | kubectl apply --server-side -f -
  ```

Two things worth knowing before your first apply:

- `tailscale_acl` **replaces the entire tailnet policy file**, and `tailscale_tailnet_settings`
  manages the tailnet's settings as a whole singleton whose provider docs don't say whether
  omitted fields are left alone or reset - if your tailnet already has hand-written ACL rules,
  or non-default tailnet settings beyond HTTPS certificates, `terraform import` them first
  (`terraform import tailscale_tailnet_settings.settings tailnet_settings`) and check the plan
  proposes changing only what you intended before applying.
- The bootstrap client's scope grants it write access to create further OAuth clients
  (`oauth_keys`) and edit the ACL (`policy file`) - treat its Key Vault secret with the same care
  as any other admin-level credential in this repo.

A few apps bake their own hostname into their own configuration rather than reading it from this
chart: Heimdall's dashboard tiles, Jellyfin's published server URL (Dashboard → Networking),
Seerr's application URL, and Home Assistant's `external_url`. Point these at your tailnet
addresses once, after your first deploy.

## Secrets reference

The number of external accounts/API keys this stack depends on has grown past the point of
tracking by memory, so here's the full list. The rule throughout this repo (see the top-level
philosophy: infrastructure lives in the repo, not configured by hand on the host) is: if
Terraform can plumb a credential in automatically, it goes in the common Azure Key Vault, named
by a variable in `config/variables.tfvars`, and flows Key Vault → this project's own Key Vault →
a Kubernetes Secret → the pod that needs it. If a credential only ever matters inside one app's
own UI and doesn't gate whether `task recreate` reproduces a working deployment, it's entered
there directly instead, to avoid plumbing that buys nothing.

**Key Vault-managed** (`config/variables.tfvars` names the secret; `infrastructure/main.tf` does
the wiring):

| `config/variables.tfvars` key | External account needed | Used by | What it's for |
|---|---|---|---|
| `azure_common_keyvault_vpn_wireguard_private_key_secret_name` | Mullvad | Transmission, indexer-proxy | The WireGuard tunnel both gluetun instances connect through |
| `azure_common_keyvault_tailscale_terraform_oauth_client_id/secret_secret_name` | Tailscale (bootstrap OAuth client, one-time console step) | Terraform itself | Manages the tailnet ACL, MagicDNS, HTTPS certs, and creates the operator's own OAuth client below |
| *(none - created automatically)* | — | Tailscale Kubernetes operator | Its own OAuth client, minted by Terraform from the bootstrap client above; never touches Key Vault by hand |
| `azure_common_keyvault_hardcover_api_token_secret_name` | Hardcover.app | rreading-glasses (Bookshelf's metadata backend) | Its own Hardcover API quota, so ebook search doesn't share the public proxy's rate limit with every other self-hosted Bookshelf - see [Books & comics](#books--comics) |
| `azure_common_keyvault_comicvine_api_key_secret_name` | ComicVine (free, GameSpot account) | Mylar3 | Comic search/metadata - patched into `config.ini` by an init container on every start |

**Entered directly in an app's own UI** (not in this repo or Key Vault):

| Credential | Where | Why it stays out of Key Vault |
|---|---|---|
| SMTP account (e.g. Brevo) | Kavita → Settings → Email | Only Kavita ever reads it, and losing it doesn't break `task recreate` - just Send-to-Kindle until re-entered |
| Private tracker accounts | Prowlarr → Indexers, per indexer added | Same reasoning - one-off, app-local, doesn't gate a reproducible deploy |

If a Key Vault-managed credential is ever rotated or expires (the Hardcover token expires
annually on 1 January), update its value in the common Key Vault and run `task recreate` -
Terraform picks up the new value and the owning pod gets a fresh Secret automatically. A pod does
**not** hot-reload an env var sourced from a Secret though, so if `task recreate` doesn't restart
it for you, `kubectl delete pod -n home-media-server <pod>` to force it to pick the new value up.

## LAN access

Jellyfin's `jellyfin-lan` Service is `type: LoadBalancer`. k3s's built-in ServiceLB (klipper)
binds its ports **directly onto the host's LAN interface**, so clients such as an NVIDIA Shield
reach the server on its real ports with no forwarding layer:

| Port | Protocol | Purpose |
|---|---|---|
| 8096 | TCP | HTTP |
| 8920 | TCP | HTTPS |
| 7359 | UDP | Client auto-discovery |
| 1900 | UDP | DLNA/SSDP |

Give the host a fixed address — a DHCP reservation on the router against its MAC is simpler to
manage than static network configuration on the host.

If `ufw` is enabled, the pod and service CIDRs must be allowed or cluster networking breaks:

``` shell
sudo ufw allow from 10.42.0.0/16 to any
sudo ufw allow from 10.43.0.0/16 to any
sudo ufw allow 22,6443,8096,8920/tcp
sudo ufw allow 7359,1900/udp
```

## Books & comics

Ebooks and comics are downloaded the same way as everything else - Prowlarr syncs indexers to an
`*arr`-style app, which grabs via Transmission - but land in their own `books`/`comics` folders
under the `media` volume, read only by Kavita. Jellyfin deliberately does **not** mount these:
Jellyfin has no actual reader built in (its own Books support is a catalog view - cover art and
titles, nothing you can open and read), so there was no upside to it also holding read access,
only one more thing that could confuse where a file "lives". Kavita is the one place to read
from, or to send a book to a Kindle.

- **[Bookshelf](https://github.com/pennydreadful/bookshelf)** (`helm/templates/bookshelf.yaml`)
  finds and downloads ebooks. It's a maintained fork of Readarr, so it behaves like Sonarr/Radarr
  in every way that matters here - same External-auth handling, same Prowlarr "Readarr" app type.
  Set its root folder to `/books` and its download client to Transmission.
- **[rreading-glasses](https://github.com/blampe/rreading-glasses)**
  (`helm/templates/rreading-glasses.yaml`) is Bookshelf's metadata backend - the software behind
  the public `hardcover.bookinfo.pro` proxy the image points at by default, self-hosted here with
  its own Postgres cache so author/book searches use this deployment's own free Hardcover API
  quota instead of sharing that public instance's rate limit with every other self-hosted
  Bookshelf (a multi-word search can burn through it in a handful of keystrokes). It's
  Bookshelf-internal only - no Ingress, nothing to configure in its own UI. The one manual step:
  mint a token at Hardcover.app → account icon → Settings → Hardcover API and store just the bare
  token (no `Bearer ` prefix - Terraform builds the full header value) in the common Key Vault
  under the name given by `azure_common_keyvault_hardcover_api_token_secret_name` in
  `config/variables.tfvars`, the same pattern as the VPN and Tailscale credentials. It expires
  every 1 January - renew it by hand in Hardcover's console and update the Key Vault secret's
  value; Terraform picks up the new value on the next `task recreate`.
- **[Mylar3](https://github.com/mylar3/mylar3)** (`helm/templates/mylar3.yaml`) does the same for
  comics, with its comic location set to `/comics`. Add it to Prowlarr as a "Mylar" app. It needs
  a free [ComicVine](https://comicvine.gamespot.com/api/) API key - mint one (sign in with a
  GameSpot account) and store the bare key in the common Key Vault under the name given by
  `azure_common_keyvault_comicvine_api_key_secret_name` in `config/variables.tfvars`, the same
  pattern as the Hardcover token above. An init container patches it into Mylar3's `config.ini` on
  every start, so nothing needs entering by hand in its UI.
- **[Kavita](https://www.kavitareader.com/)** (`helm/templates/kavita.yaml`) reads `/books` and
  `/comics` read-only and is the only place in this stack you actually read them, including
  **emailing a book to a Kindle**: Settings → Email, with an SMTP account entered directly in
  Kavita's UI (nothing in this repo or Key Vault - see [Secrets reference](#secrets-reference)
  below for why), and the sending address added to your Amazon account's *Approved Personal
  Document E-mail List*.

## Subtitle translation

Bazarr's **Translate** action goes to **[Lingarr](https://github.com/lingarr-translate/lingarr)**
(`helm/templates/lingarr.yaml`), which uses a self-hosted
**[LibreTranslate](https://github.com/LibreTranslate/LibreTranslate)** sidecar as its engine. No
external API, quota or key is involved. Bazarr's translator type and Lingarr URL are enforced by its
init container (`bazarr.translator` in `values.yaml`). Lingarr's own auth is off (`AUTH_ENABLED=false`),
so Bazarr needs no token. LibreTranslate only loads the languages in
`lingarr.libretranslate.languages` (`en,hu`), so add a code there when adding a language.

- **One-time setup:** after the first deploy, open `https://lingarr.<tailnet>.ts.net` and complete
  onboarding. Lingarr rejects API calls with `403 Onboarding required` until you do. The first boot
  also downloads the LibreTranslate models, which takes a few minutes.
- **Translating:** you need a *text* subtitle (`.srt`/`.ass`) in the source language. Image-based
  embedded tracks (VobSub `dvd_subtitle`, PGS) can't be translated because Bazarr has no OCR.
  `bazarr.ignoreBitmapSubs` makes Bazarr treat them as missing, so it downloads a text subtitle
  first. In Bazarr, open the episode's subtitle row → Tools → **Translate** → pick the target
  language.

## Cluster DNS

`k3s/config.yaml` points CoreDNS at `k3s/resolv.conf` (public resolvers, currently 1.1.1.1 and
9.9.9.9) via k3s's `resolv-conf` server flag, instead of the node's own `/etc/resolv.conf` — i.e.
the LAN router. This isn't cosmetic: this router's upstream (a UK ISP) intercepts DNS lookups for
many torrent tracker domains and returns a block record
(`ukispblk.vo.llnwd.net.edgesuite.net`) instead of failing the query, which Prowlarr surfaces as
`Unable to connect to indexer ... Name does not resolve`. Restoring the router as CoreDNS's
upstream (removing or emptying `resolv-conf`) will silently reintroduce that failure for every
indexer on a hijacked domain — if a LAN-only hostname ever needs resolving from inside the
cluster, add a scoped `coredns-custom` `.server` block for just that zone instead (the Corefile
already carries `import /etc/coredns/custom/*.server`).

`k3s/resolv.conf` only takes effect after `task k3s:config:install` (or `k3s:cluster:install`) has
run and the k3s service restarted.

## Nightly reboot

The host reboots nightly so kernel and driver updates (installed by unattended-upgrades, which
does not reboot itself) take effect. The schedule is declared in [`host/`](host/) and defaults to
05:00; install or change it with:

```sh
task host:install                    # 05:00
task host:install REBOOT_TIME=04:30  # any 24h HH:MM, host-local time
```

This also installs `hms-healthcheck`, which runs 10 minutes after every boot
(`journalctl -u hms-healthcheck`). It is relative to boot, so it follows the reboot time.

## Graceful shutdown

The host reboots nightly (see above). `k3s/kubelet-graceful-shutdown.yaml` is installed as a kubelet
config drop-in (`/var/lib/rancher/k3s/agent/etc/kubelet.conf.d/10-graceful-shutdown.conf`) and sets
`shutdownGracePeriod`, so kubelet stops pods gracefully before the reboot proceeds. Without it
systemd kills every container's processes itself after a 90s timeout, which leaves SQLite-backed
apps (Jellyfin, Sonarr, Radarr, Home Assistant, ...) uncleanly shut down every night. It takes
effect after `task k3s:config:install` (or `k3s:cluster:install`) has run and k3s restarted;
confirm with `kubectl get --raw /api/v1/nodes/<node>/proxy/configz | grep shutdownGracePeriod`.

## GPU scheduling

Pods that need the GPU set `runtimeClassName: nvidia` (see
[`helm/templates/jellyfin.yaml`](helm/templates/jellyfin.yaml)) alongside a
`nvidia.com/gpu` resource limit. `nvidia-device-plugin` advertises the GPU as a schedulable
resource.

The `nvidia` RuntimeClass itself is **not** part of this chart. k3s creates it automatically
when it detects `nvidia-container-runtime` on the host, from its own bundled addon at
`/var/lib/rancher/k3s/server/manifests/runtimes.yaml`. That object carries no Helm ownership
metadata and is continuously reconciled by the k3s addon controller, so a chart-managed copy
cannot coexist with it - `helm upgrade --install` aborts with an ownership error. Confirm k3s
made it with `kubectl get runtimeclass nvidia`.

To verify hardware transcoding end to end, start a transcode in Jellyfin and check that the
encoder is actually busy:

``` shell
nvidia-smi dmon      # the `enc` column must be non-zero
```

## Notes on the cluster lifecycle

k3s is a long-lived systemd service, not a disposable container. `task recreate` applies
infrastructure and upgrades the Helm release **against the existing cluster** — it does not
tear the cluster down first, as the previous k3d-based setup did.

To rebuild the cluster from scratch:

``` shell
task k3s:cluster:delete     # destructive, prompts for confirmation
task k3s:cluster:install
```
