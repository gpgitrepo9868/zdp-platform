{{- define "zdp.image" -}}
{{- if .Values.image.digest -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- else -}}
{{ .Values.image.repository }}:{{ required "set image.digest (promoted) or image.tag (local bootstrap)" .Values.image.tag }}
{{- end -}}
{{- end -}}

{{- define "zdp.labels" -}}
app.kubernetes.io/name: zdp
app.kubernetes.io/part-of: zdp-platform
app.kubernetes.io/managed-by: {{ .Release.Service }}
stack: {{ .Values.stack.name }}
tier: {{ .Values.stack.tier }}
{{- end -}}

{{- define "zdp.selector" -}}
app.kubernetes.io/name: zdp
component: {{ .component }}
{{- end -}}

{{/* Settings shared by api and worker containers */}}
{{- define "zdp.commonEnv" -}}
- name: QUEUE_NAME
  value: {{ .Values.redis.queue | quote }}
- name: REDIS_TLS
  value: {{ .Values.redis.tls | quote }}
{{- end -}}

{{- define "zdp.podSecurity" -}}
automountServiceAccountToken: false
securityContext:
  runAsNonRoot: true
  runAsUser: 65532
  seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{- define "zdp.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: { drop: ["ALL"] }
{{- end -}}

{{- define "zdp.spread" -}}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels: {{- include "zdp.selector" . | nindent 8 }}
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels: {{- include "zdp.selector" . | nindent 8 }}
{{- end -}}

{{- define "zdp.hpaBehavior" -}}
advanced:
  horizontalPodAutoscalerConfig:
    behavior:
      scaleUp:
        stabilizationWindowSeconds: 0
        selectPolicy: Max
        policies:
          - { type: Percent, value: 100, periodSeconds: 15 }
          - { type: Pods, value: 10, periodSeconds: 15 }
      scaleDown:
        stabilizationWindowSeconds: 300
        selectPolicy: Min
        policies:
          - { type: Percent, value: 20, periodSeconds: 60 }
{{- end -}}
