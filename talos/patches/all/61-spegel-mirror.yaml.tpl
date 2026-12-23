---
# Every registry pulls through Spegel first, falling back to upstream. Talos
# owns /etc/cri/conf.d/hosts and rebuilds it on every config change
# (upgrade-k8s included), which wiped the file Spegel's init container used to
# write, so the mirror lives here and Spegel only serves.
#
# The hostPort always reaches this node's own Spegel, so its metrics describe
# this node's pulls. The NodePort (externalTrafficPolicy: Cluster) lands on any
# node's Spegel and only covers the local pod being down.
apiVersion: v1alpha1
kind: RegistryMirrorConfig
name: "*"
endpoints:
  - url: "http://{{ .Node.IP }}:29999"
  - url: "http://{{ .Node.IP }}:30020"
