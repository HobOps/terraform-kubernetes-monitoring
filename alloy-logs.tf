# Grafana Alloy as the cluster log shipper: one pod per node tails the
# container logs under /var/log/pods (CRI format) of the pods on its node and
# pushes them to a Loki, typically a central multi-tenant one. Independent of
# enable_alloy (metrics) and of kube-prometheus-stack.

locals {
  alloy_logs_enabled = var.enable_alloy_logs && nonsensitive(var.alloy_logs_loki != null)

  alloy_logs_secret_name = local.alloy_logs_enabled ? coalesce(
    try(nonsensitive(var.alloy_logs_loki.existing_secret), null),
    "alloy-logs-loki",
  ) : null
  alloy_logs_has_password = local.alloy_logs_enabled && (
    try(nonsensitive(var.alloy_logs_loki.password != null), false) ||
    try(nonsensitive(var.alloy_logs_loki.existing_secret != null), false)
  )

  alloy_logs_exclude_rule = length(var.alloy_logs_exclude_namespaces) == 0 ? "" : format(<<-EOT
      rule {
        source_labels = ["namespace"]
        regex         = %q
        action        = "drop"
      }
    EOT
    , join("|", var.alloy_logs_exclude_namespaces),
  )

  alloy_logs_external_labels = !local.alloy_logs_enabled ? "" : join("\n", [
    for k, v in merge(nonsensitive(var.alloy_logs_loki.external_labels), { cluster = var.cluster_name }) :
    format("    %s = %q,", k, v)
  ])

  alloy_logs_auth = !local.alloy_logs_enabled ? "" : join("", [
    try(nonsensitive(var.alloy_logs_loki.tenant_id), null) != null ? format("    tenant_id = %q\n", nonsensitive(var.alloy_logs_loki.tenant_id)) : "",
    try(nonsensitive(var.alloy_logs_loki.username), null) != null ? format(
      "    basic_auth {\n      username = %q\n      password = sys.env(\"LOKI_PASSWORD\")\n    }\n",
      nonsensitive(var.alloy_logs_loki.username),
    ) : "",
  ])

  alloy_logs_config = !local.alloy_logs_enabled ? "" : <<-EOT
    discovery.kubernetes "pods" {
      role = "pod"
      selectors {
        role  = "pod"
        field = "spec.nodeName=" + sys.env("K8S_NODE_NAME")
      }
    }

    discovery.relabel "pods" {
      targets = discovery.kubernetes.pods.targets

      rule {
        source_labels = ["__meta_kubernetes_namespace"]
        target_label  = "namespace"
      }
      rule {
        source_labels = ["__meta_kubernetes_pod_name"]
        target_label  = "pod"
      }
      rule {
        source_labels = ["__meta_kubernetes_pod_container_name"]
        target_label  = "container"
      }
      rule {
        source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name", "__meta_kubernetes_pod_label_app"]
        separator     = ";"
        regex         = "^;*([^;]+).*$"
        target_label  = "app"
      }
      rule {
        source_labels = ["__meta_kubernetes_namespace", "__meta_kubernetes_pod_name", "__meta_kubernetes_pod_uid", "__meta_kubernetes_pod_container_name"]
        separator     = ";"
        regex         = "^(.+);(.+);(.+);(.+)$"
        replacement   = "/var/log/pods/$${1}_$${2}_$${3}/$${4}/*.log"
        target_label  = "__path__"
      }
    ${local.alloy_logs_exclude_rule}}

    local.file_match "pods" {
      path_targets = discovery.relabel.pods.output
    }

    loki.source.file "pods" {
      targets    = local.file_match.pods.targets
      forward_to = [loki.process.pods.receiver]
    }

    loki.process "pods" {
      stage.cri {}
      forward_to = [loki.write.default.receiver]
    }

    loki.write "default" {
      endpoint {
        url = ${jsonencode(nonsensitive(var.alloy_logs_loki.url))}
    ${local.alloy_logs_auth}  }
      external_labels = {
    ${local.alloy_logs_external_labels}
      }
    }
  EOT

  alloy_logs_values = {
    controller = {
      type = "daemonset"
      # Every node, tainted ones included: their pods log too.
      tolerations = [{ operator = "Exists" }]
    }
    alloy = {
      configMap = {
        content = local.alloy_logs_config
      }
      clustering = {
        enabled = false
      }
      mounts = {
        varlog = true
      }
      resources = var.alloy_logs_resources
      extraEnv = local.alloy_logs_has_password ? [{
        name = "LOKI_PASSWORD"
        valueFrom = {
          secretKeyRef = {
            name = local.alloy_logs_secret_name
            key  = try(nonsensitive(var.alloy_logs_loki.password_key), "password")
          }
        }
      }] : []
    }
  }
}

resource "kubernetes_secret" "alloy_logs_loki" {
  count = local.alloy_logs_enabled && try(nonsensitive(var.alloy_logs_loki.existing_secret), null) == null && try(nonsensitive(var.alloy_logs_loki.password != null), false) ? 1 : 0

  metadata {
    name      = local.alloy_logs_secret_name
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    (var.alloy_logs_loki.password_key) = var.alloy_logs_loki.password
  }
}

resource "helm_release" "alloy_logs" {
  count = local.alloy_logs_enabled ? 1 : 0

  name             = "alloy-logs"
  repository       = "https://grafana.github.io/helm-charts"
  chart            = "alloy"
  version          = local.chart_versions.alloy
  namespace        = var.namespace
  create_namespace = false
  timeout          = 600
  wait             = true

  values = [
    yamlencode(local.alloy_logs_values),
    yamlencode(var.alloy_logs_values),
  ]

  depends_on = [
    kubernetes_namespace.monitoring,
    kubernetes_secret.alloy_logs_loki,
  ]
}

check "alloy_logs_loki" {
  assert {
    condition     = !var.enable_alloy_logs || var.alloy_logs_loki != null
    error_message = "enable_alloy_logs needs alloy_logs_loki (the Loki push URL)."
  }
}
