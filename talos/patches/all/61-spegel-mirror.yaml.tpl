---
# Every registry pulls through Spegel on this node's registry NodePort first,
# falling back to upstream. Talos owns /etc/cri/conf.d/hosts and rebuilds it
# on every config change (upgrade-k8s included), which wiped the file Spegel's
# init container used to write, so the mirror lives here and Spegel only serves.
apiVersion: v1alpha1
kind: RegistryMirrorConfig
name: "*"
endpoints:
  - url: "http://{{ .Node.IP }}:30020"
