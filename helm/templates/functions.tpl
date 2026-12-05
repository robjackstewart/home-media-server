# image - builds an image string from the following structure:

# registry: string
# repository: string
# tag: string

{{- define "image" -}}
{{- $image := printf "%s/%s:%s" .registry .repository .tag -}}
{{- $image | quote -}}
{{- end -}}

# tailscaleIngress - renders a Tailscale Ingress exposing one Service as its own MagicDNS name
# (https://<subdomain>.<tailnet>.ts.net), proxied through the shared ProxyGroup. Takes a dict:

# name: string       - the Ingress' own name
# subdomain: string  - short MagicDNS name (no tailnet suffix - the operator appends that)
# service: string    - backend Service name
# port: int          - backend Service port
# proxyGroup: string - the ProxyGroup (see templates/tailscale.yaml) to proxy through

{{- define "tailscaleIngress" -}}
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: {{ .name }}
  annotations:
    tailscale.com/proxy-group: {{ .proxyGroup }}
spec:
  ingressClassName: tailscale
  tls:
  - hosts:
    - {{ .subdomain }}
  rules:
  - http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: {{ .service }}
            port:
              number: {{ .port }}
{{- end -}}

# arrExternalAuthInitContainer - patches a *arr app's config.xml to AuthenticationMethod:External
# on every pod start, before the main container reads it. Sonarr/Radarr's own auth is redundant
# here - tailnet membership is this chart's whole authorization boundary, nothing else can reach
# these apps at all - and their "Disabled for Local Addresses" mode never actually applies over
# the tailnet anyway, since Tailscale's IP range (100.64.0.0/10) isn't one of the ranges *arr
# apps treat as local (a deliberate "Won't Fix" upstream, not a bug: github.com/Radarr/Radarr/issues/9242).
# External is a real, supported *arr setting for exactly this "something in front of me already
# handles trust" case - just not exposed in the UI, only settable in config.xml directly.
#
# Runs on every start, not just once, because Radarr has a known bug (Radarr#9353) where this
# setting can get reverted or duplicated in config.xml across restarts - reapplying it here on
# every boot makes that self-healing instead of a one-off manual fix. Skips silently if
# config.xml doesn't exist yet (a brand new install's first boot, before the app has created it);
# takes effect from that pod's next restart onward.
#
# Searches for config.xml with `find` rather than assuming it sits directly at /config/config.xml,
# because not every *arr image puts it there: Bookshelf's Dockerfile sets XDG_CONFIG_HOME=/config/xdg
# (unlike the mainline linuxserver Sonarr/Radarr/Prowlarr images this was written against), so its
# config.xml actually lands a couple of directories deeper, under /config/xdg/<app>/. The search is
# still scoped correctly since this container's /config is already that one app's own subPath, never
# shared with another app's config.

# image: dict    - {registry, repository, tag, pullPolicy} - reuses hostStorageBootstrap's busybox
# subPath: string - the app's own subdirectory under the shared config PVC (e.g. "sonarr")

{{- define "arrExternalAuthInitContainer" -}}
- name: force-external-auth
  image: {{ include "image" .image }}
  imagePullPolicy: {{ .image.pullPolicy }}
  command:
    - sh
    - -c
    - |
      find /config -name config.xml -exec sed -i 's|<AuthenticationMethod>.*</AuthenticationMethod>|<AuthenticationMethod>External</AuthenticationMethod>|' {} +
  volumeMounts:
    - name: config
      mountPath: /config
      subPath: {{ .subPath }}
{{- end -}}

# bazarrSubsyncInitContainer - patches Bazarr's config.yaml subsync settings on every pod start,
# before the main container reads them. Bazarr's own UI is the only place these are otherwise
# settable, so without this a redeploy or a fresh PVC silently loses them - and off is a bad
# default: `use_subsync: false` means subtitles are never aligned to the film's audio, while
# `no_fix_framerate: true` skips the 23.976-vs-25fps correction that is the classic cause of drift
# that gets steadily worse through a film.
#
# Runs on every start, not just once, so the settings self-heal if the app rewrites them, and
# skips silently if config.yaml doesn't exist yet (a brand new install's first boot, before the
# app has created it); takes effect from that pod's next restart onward. The sed is scoped to the
# top-level `subsync:` block so it can never touch a same-named key elsewhere (e.g. `subtitlecat:`),
# and anchors each key with its exact `: ` suffix so `use_subsync` never matches
# `use_subsync_threshold`. Both `use_subsync_*_threshold` flags are forced on so the series/movie
# thresholds actually gate syncing rather than being ignored.
#
# image: dict    - {registry, repository, tag, pullPolicy} - reuses hostStorageBootstrap's busybox
# subPath: string - the app's own subdirectory under the shared config PVC (e.g. "bazarr")
# subsync: dict  - {useSubsync, seriesThreshold, movieThreshold, fixFramerate, maxOffsetSeconds}
# ignoreBitmapSubs: bool - general.ignore_vobsub_subs / ignore_pgs_subs (see values.yaml)
# translator: dict - {type, url} - translator.translator_type / lingarr_url
#
# The same scoped-sed approach also enforces those general: and translator: keys.

{{- define "bazarrSubsyncInitContainer" -}}
- name: force-subsync
  image: {{ include "image" .image }}
  imagePullPolicy: {{ .image.pullPolicy }}
  command:
    - sh
    - -c
    - |
      if [ -f /config/config/config.yaml ]; then
        sed -i -e '/^subsync:/,/^[a-z_]*:$/{ s|^  use_subsync: .*|  use_subsync: {{ .subsync.useSubsync }}|; s|^  use_subsync_threshold: .*|  use_subsync_threshold: true|; s|^  use_subsync_movie_threshold: .*|  use_subsync_movie_threshold: true|; s|^  subsync_threshold: .*|  subsync_threshold: {{ .subsync.seriesThreshold }}|; s|^  subsync_movie_threshold: .*|  subsync_movie_threshold: {{ .subsync.movieThreshold }}|; s|^  no_fix_framerate: .*|  no_fix_framerate: {{ not .subsync.fixFramerate }}|; s|^  max_offset_seconds: .*|  max_offset_seconds: {{ .subsync.maxOffsetSeconds }}| }' /config/config/config.yaml
        sed -i -e '/^general:/,/^[a-z_]*:$/{ s|^  ignore_vobsub_subs: .*|  ignore_vobsub_subs: {{ .ignoreBitmapSubs }}|; s|^  ignore_pgs_subs: .*|  ignore_pgs_subs: {{ .ignoreBitmapSubs }}| }' /config/config/config.yaml
        sed -i -e '/^translator:/,/^[a-z_]*:$/{ s|^  translator_type: .*|  translator_type: {{ .translator.type }}|; s|^  lingarr_url: .*|  lingarr_url: {{ .translator.url }}| }' /config/config/config.yaml
      fi
  volumeMounts:
    - name: config
      mountPath: /config
      subPath: {{ .subPath }}
{{- end -}}
