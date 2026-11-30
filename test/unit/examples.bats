#!/usr/bin/env bats
#
# Render tests for the files in examples/. They protect the examples against
# chart changes that would break them. Run with: bats test/unit/examples.bats

load _helpers

# Offline renders need the CRD API versions that the examples use.
api_versions() {
  echo "--api-versions cert-manager.io/v1/Certificate" \
       "--api-versions cert-manager.io/v1/Issuer" \
       "--api-versions monitoring.coreos.com/v1/ServiceMonitor" \
       "--api-versions monitoring.coreos.com/v1/PrometheusRule" \
       "--api-versions route.openshift.io/v1/Route"
}

examples_dir() {
  echo ${BATS_TEST_DIRNAME}/../../examples
}

#--------------------------------------------------------------------
# dev.yaml

@test "examples/dev: renders with TLS off and dev bootstrap hook" {
  cd `chart_dir`
  local sts=$(helm template . $(api_versions) -f $(examples_dir)/dev.yaml \
      --show-only templates/server-statefulset.yaml)
  [ "$(echo "$sts" | yq -r '.spec.replicas')" = "1" ]
  [ "$(echo "$sts" | yq -r '.spec.template.spec.containers[0].env[] | select(.name=="BAO_ADDR") | .value')" = "http://127.0.0.1:8200" ]
  echo "$sts" | yq -r '.spec.template.spec.containers[0].lifecycle.postStart.exec.command[2]' | grep -q 'bootstrap-keys.json'
}

@test "examples/dev: no TLS objects are rendered" {
  cd `chart_dir`
  local out=$(helm template . $(api_versions) -f $(examples_dir)/dev.yaml)
  [ -z "$(echo "$out" | grep '^kind: Certificate$')" ]
}

#--------------------------------------------------------------------
# standalone.yaml

@test "examples/standalone: TLS listener, single-node raft storage and certificate" {
  cd `chart_dir`
  local cm=$(helm template . $(api_versions) -f $(examples_dir)/standalone.yaml \
      --show-only templates/server-config-configmap.yaml | yq -r '.data["extraconfig-from-values.hcl"]')
  echo "$cm" | grep -q 'tls_cert_file = "/openbao/tls/tls.crt"'
  echo "$cm" | grep -q 'storage "raft"'
  echo "$cm" | grep -q 'path = "/openbao/data"'
  # Single node: no joins, no Kubernetes service registration.
  [ -z "$(echo "$cm" | grep 'retry_join')" ]
  [ -z "$(echo "$cm" | grep 'service_registration')" ]
  [ -z "$(echo "$cm" | grep 'storage "file"')" ]

  helm template . $(api_versions) -f $(examples_dir)/standalone.yaml \
      --show-only templates/server-tls-certificate.yaml | yq -e '.kind == "Certificate"'
}

@test "examples/standalone: raft node id is the pod name" {
  cd `chart_dir`
  local actual=$(helm template . $(api_versions) -f $(examples_dir)/standalone.yaml \
      --show-only templates/server-statefulset.yaml |
      yq -r '.spec.template.spec.containers[0].env[] | select(.name=="BAO_RAFT_NODE_ID") | .valueFrom.fieldRef.fieldPath')
  [ "${actual}" = "metadata.name" ]
}

@test "examples/standalone + snapshot overlay: CronJob targets the main service" {
  cd `chart_dir`
  local addr=$(helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/standalone.yaml -f $(examples_dir)/overlays/snapshot-s3.yaml \
      --show-only templates/snapshotagent-configmap.yaml | yq -r '.data.BAO_ADDR')
  [ "${addr}" = "https://openbao.openbao.svc:8200" ]
}

@test "examples/standalone: drops all capabilities" {
  cd `chart_dir`
  local actual=$(helm template . $(api_versions) -f $(examples_dir)/standalone.yaml \
      --show-only templates/server-statefulset.yaml |
      yq -r '.spec.template.spec.containers[0].securityContext.capabilities.drop[0]')
  [ "${actual}" = "ALL" ]
}

#--------------------------------------------------------------------
# ha-raft.yaml

@test "examples/ha-raft: one retry_join per replica with CA" {
  cd `chart_dir`
  local cm=$(helm template openbao . $(api_versions) -f $(examples_dir)/ha-raft.yaml \
      --set server.ha.replicas=5 \
      --show-only templates/server-config-configmap.yaml | yq -r '.data["extraconfig-from-values.hcl"]')
  [ "$(echo "$cm" | grep -c 'retry_join {')" = "5" ]
  echo "$cm" | grep -q 'leader_api_addr = "https://openbao-4.openbao-internal:8200"'
  echo "$cm" | grep -q 'leader_ca_cert_file = "/openbao/tls/ca.crt"'
  echo "$cm" | grep -q 'service_registration "kubernetes"'
}

@test "examples/ha-raft: PDB, active service and node id" {
  cd `chart_dir`
  local out=$(helm template openbao . $(api_versions) -f $(examples_dir)/ha-raft.yaml)
  echo "$out" | grep -q '^kind: PodDisruptionBudget$'
  echo "$out" | grep -q 'name: openbao-active$'
  helm template openbao . $(api_versions) -f $(examples_dir)/ha-raft.yaml \
      --show-only templates/server-statefulset.yaml |
      yq -e '.spec.template.spec.containers[0].env[] | select(.name=="BAO_RAFT_NODE_ID")'
}

@test "examples/ha-raft + monitoring overlay: ServiceMonitor and rules" {
  cd `chart_dir`
  local out=$(helm template openbao . $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/monitoring.yaml)
  echo "$out" | grep -q '^kind: ServiceMonitor$'
  echo "$out" | grep -q '^kind: PrometheusRule$'
  echo "$out" | grep -q 'alert: OpenBaoSealed'
}

@test "examples/ha-raft + snapshot overlay: CronJob targets the active service" {
  cd `chart_dir`
  local addr=$(helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/snapshot-s3.yaml \
      --show-only templates/snapshotagent-configmap.yaml | yq -r '.data.BAO_ADDR')
  [ "${addr}" = "https://openbao-active.openbao.svc:8200" ]
}

@test "examples/ha-raft: zone spread is only a preference (usable in one zone)" {
  cd `chart_dir`
  local tsc=$(helm template openbao . $(api_versions) -f $(examples_dir)/ha-raft.yaml \
      --show-only templates/server-statefulset.yaml |
      yq -r '.spec.template.spec.topologySpreadConstraints')
  [ "$(echo "$tsc" | yq -r 'length')" = "1" ]
  [ "$(echo "$tsc" | yq -r '.[0].topologyKey')" = "topology.kubernetes.io/zone" ]
  [ "$(echo "$tsc" | yq -r '.[0].whenUnsatisfiable')" = "ScheduleAnyway" ]
}

#--------------------------------------------------------------------
# multi-az overlay

multi_az_spec() {
  helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/multi-az.yaml "$@" \
      --show-only templates/server-statefulset.yaml | yq -r '.spec.template.spec'
}

@test "examples/ha-raft + multi-az: strict one-voter-per-zone spread" {
  cd `chart_dir`
  local spec=$(multi_az_spec)
  # The overlay replaces the ScheduleAnyway constraint instead of adding to it.
  [ "$(echo "$spec" | yq -r '.topologySpreadConstraints | length')" = "1" ]
  local tsc=$(echo "$spec" | yq -r '.topologySpreadConstraints[0]')
  [ "$(echo "$tsc" | yq -r '.topologyKey')" = "topology.kubernetes.io/zone" ]
  [ "$(echo "$tsc" | yq -r '.whenUnsatisfiable')" = "DoNotSchedule" ]
  [ "$(echo "$tsc" | yq -r '.maxSkew')" = "1" ]
  [ "$(echo "$tsc" | yq -r '.minDomains')" = "3" ]
  [ "$(echo "$tsc" | yq -r '.nodeAffinityPolicy')" = "Honor" ]
  [ "$(echo "$tsc" | yq -r '.nodeTaintsPolicy')" = "Honor" ]
  # The selector must match the server pods of this release.
  [ "$(echo "$tsc" | yq -r '.labelSelector.matchLabels["app.kubernetes.io/name"]')" = "openbao" ]
  [ "$(echo "$tsc" | yq -r '.labelSelector.matchLabels["app.kubernetes.io/instance"]')" = "openbao" ]
  [ "$(echo "$tsc" | yq -r '.labelSelector.matchLabels.component')" = "server" ]
}

@test "examples/ha-raft + multi-az: selector matches the pod template labels" {
  cd `chart_dir`
  local sts=$(helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/multi-az.yaml \
      --show-only templates/server-statefulset.yaml)
  local labels=$(echo "$sts" | yq -r '.spec.template.metadata.labels')
  local sel=$(echo "$sts" | yq -r '.spec.template.spec.topologySpreadConstraints[0].labelSelector.matchLabels')
  for k in app.kubernetes.io/name app.kubernetes.io/instance component; do
    [ "$(echo "$labels" | yq -r ".[\"$k\"]")" = "$(echo "$sel" | yq -r ".[\"$k\"]")" ]
  done
}

@test "examples/ha-raft + multi-az: per-host anti-affinity is kept" {
  cd `chart_dir`
  local aa=$(multi_az_spec | yq -r '.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution')
  [ "$(echo "$aa" | yq -r 'length')" = "1" ]
  [ "$(echo "$aa" | yq -r '.[0].topologyKey')" = "kubernetes.io/hostname" ]
}

@test "examples/ha-raft + multi-az: 3 voters, PDB allows one disruption" {
  cd `chart_dir`
  local out=$(helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/multi-az.yaml)
  [ "$(echo "$out" | yq -r 'select(.kind=="StatefulSet") | .spec.replicas')" = "3" ]
  [ "$(echo "$out" | yq -r 'select(.kind=="PodDisruptionBudget") | .spec.maxUnavailable')" = "1" ]
  local cm=$(echo "$out" | yq -r 'select(.kind=="ConfigMap" and .metadata.name=="openbao-config") | .data["extraconfig-from-values.hcl"]')
  [ "$(echo "$cm" | grep -c 'retry_join {')" = "3" ]
}

@test "examples/ha-raft + multi-az: 5 replicas keep the same zone constraint" {
  cd `chart_dir`
  local spec=$(multi_az_spec --set server.ha.replicas=5)
  [ "$(echo "$spec" | yq -r '.topologySpreadConstraints[0].minDomains')" = "3" ]
  [ "$(echo "$spec" | yq -r '.topologySpreadConstraints[0].whenUnsatisfiable')" = "DoNotSchedule" ]
  local cm=$(helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/multi-az.yaml \
      --set server.ha.replicas=5 \
      --show-only templates/server-config-configmap.yaml | yq -r '.data["extraconfig-from-values.hcl"]')
  [ "$(echo "$cm" | grep -c 'retry_join {')" = "5" ]
}

@test "examples/ha-raft + multi-az: storageClass is passed to the data PVC" {
  cd `chart_dir`
  local sc=$(helm template openbao . -n openbao $(api_versions) \
      -f $(examples_dir)/ha-raft.yaml -f $(examples_dir)/overlays/multi-az.yaml \
      --set server.dataStorage.storageClass=zonal-ssd \
      --show-only templates/server-statefulset.yaml |
      yq -r '.spec.volumeClaimTemplates[] | select(.metadata.name=="data") | .spec.storageClassName')
  [ "${sc}" = "zonal-ssd" ]
}

#--------------------------------------------------------------------
# ha-postgresql.yaml

@test "examples/ha-postgresql: postgresql storage, no data PVC, URL from secret" {
  cd `chart_dir`
  local cm=$(helm template . $(api_versions) -f $(examples_dir)/ha-postgresql.yaml \
      --show-only templates/server-config-configmap.yaml | yq -r '.data["extraconfig-from-values.hcl"]')
  echo "$cm" | grep -q 'storage "postgresql"'
  # `! cmd` does not fail a bats test unless it is the last command.
  [ -z "$(echo "$cm" | grep consul)" ]

  local sts=$(helm template . $(api_versions) -f $(examples_dir)/ha-postgresql.yaml \
      --show-only templates/server-statefulset.yaml)
  [ "$(echo "$sts" | yq -r '[.spec.volumeClaimTemplates[].metadata.name] | join(",")')" = "audit" ]
  [ "$(echo "$sts" | yq -r '.spec.template.spec.containers[0].env[] | select(.name=="BAO_PG_CONNECTION_URL") | .valueFrom.secretKeyRef.name')" = "openbao-pg" ]
}

#--------------------------------------------------------------------
# external.yaml

@test "examples/external: no server, reviewer service account" {
  cd `chart_dir`
  local out=$(helm template openbao . $(api_versions) -f $(examples_dir)/external.yaml)
  [ -z "$(echo "$out" | grep '^kind: StatefulSet$')" ]
  echo "$out" | grep -q '^kind: ClusterRoleBinding$'
  echo "$out" | grep -q 'type: kubernetes.io/service-account-token'
}

#--------------------------------------------------------------------
# openshift overlay

@test "examples/openshift-route: passthrough route to the active service" {
  cd `chart_dir`
  local route=$(helm template openbao . $(api_versions) \
      -f values.openshift.yaml \
      -f $(examples_dir)/ha-raft.yaml \
      -f $(examples_dir)/overlays/openshift-route.yaml \
      --show-only templates/server-route.yaml)
  [ "$(echo "$route" | yq -r '.spec.tls.termination')" = "passthrough" ]
  [ "$(echo "$route" | yq -r '.spec.host')" = "openbao.apps.example.com" ]
}
