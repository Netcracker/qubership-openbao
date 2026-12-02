#!/usr/bin/env bats

load _helpers

@test "extraObjects: disabled by default" {
  cd `chart_dir`
  local actual=$( (helm template \
      --show-only templates/extra-objects.yaml \
      . || echo "---") | tee /dev/stderr |
      yq 'length > 0' | tee /dev/stderr)
  [ "${actual}" = "false" ]
}

@test "extraObjects: renders a YAML object with tpl" {
  cd `chart_dir`
  local output=$( (helm template \
      --show-only templates/extra-objects.yaml \
      --set 'extraObjects[0].apiVersion=v1' \
      --set 'extraObjects[0].kind=ConfigMap' \
      --set 'extraObjects[0].metadata.name=cm-{{ .Release.Name }}' \
      .) | tee /dev/stderr)

  [ "$(echo "$output" | yq -r '.kind')" = "ConfigMap" ]
  [ "$(echo "$output" | yq -r '.metadata.name')" = "cm-release-name" ]
}

@test "extraObjects: renders a string with chart helpers" {
  cd `chart_dir`
  local output=$( (helm template \
      --show-only templates/extra-objects.yaml \
      --set-string 'extraObjects[0]=apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ include "openbao.fullname" . }}-extra' \
      .) | tee /dev/stderr)

  [ "$(echo "$output" | yq -r '.kind')" = "ConfigMap" ]
  [ "$(echo "$output" | yq -r '.metadata.name')" = "release-name-openbao-extra" ]
}
