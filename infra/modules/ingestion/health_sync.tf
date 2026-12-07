# health-sync (T10): pulls five-minute heart-rate roll-ups from the Google Health API and writes
# them to the FHIR store. Created only for a real-data deployment (use_synthetic_data = false).
# Its settings follow services/health-sync/README.md, "For T20".
#
# The service and the backfill job (backfill.tf, T49) run the same program with the same identity
# and configuration. Everything they must agree on is defined ONCE, in local.health_sync_runtime,
# and both resources read it from there; neither names the image, the service account, a secret,
# an environment variable or its CPU and memory limits itself (tests/static_checks.sh refuses that). A copy in each resource
# could drift: a new environment variable added to the service only, and the backfill would fail
# at start-up, or a different image, and it would write with other code than the sync.

locals {
  # null with synthetic data: the map lookups below would fail without the keys health-sync
  # needs, and nothing reads this local then (both resources have count 0).
  health_sync_runtime = local.deploy_health_sync ? {
    image           = var.health_sync_image
    service_account = var.service_account_emails["health-sync"]

    # The container's CPU and memory limits. The backfill runs the same code over far more
    # windows than a sync, a 14-day piece at a time; 512Mi holds one piece with room to spare.
    limits = {
      cpu    = "1"
      memory = "512Mi"
    }

    # One secret volume per Google Health secret, keyed by identity's secret key (also the volume
    # name): the secret ID and the directory it is mounted at. Cloud Run refuses two secret
    # volumes in one directory, hence one each; the file inside is always "value".
    secret_volumes = {
      for key in keys(local.google_health_secrets) : key => {
        secret     = var.secret_ids[key]
        mount_path = "/secrets/${key}"
      }
    }

    # services/health-sync/README.md, "Configuration". Only file PATHS are in the environment;
    # no secret value is ever an environment variable (tests/static_checks.sh refuses
    # value_source / secret_key_ref anywhere in this module). The backfill reads the same
    # configuration (README, "Backfill"); it ignores RUN_DEADLINE_SECONDS (no overall deadline)
    # but still checks SYNC_INTERVAL_MINUTES against the lookback, so both get the same map.
    env = merge(
      local.healthcare_env,
      {
        TIME_ZONE             = var.time_zone
        SYNC_INTERVAL_MINUTES = tostring(local.sync_interval_minutes)
        RUN_DEADLINE_SECONDS  = tostring(local.sync_run_deadline_seconds)
      },
      { for key, env_name in local.google_health_secrets : env_name => "/secrets/${key}/value" },
    )
  } : null
}

resource "google_cloud_run_v2_service" "health_sync" {
  count = local.deploy_health_sync ? 1 : 0

  project     = var.project_id
  location    = var.region
  name        = local.health_sync_name
  description = "PulseBridge health-sync: Google Health heart-rate roll-ups to FHIR R4 Observations, every 15 minutes."
  labels      = var.labels

  # Internal-only by default: Cloud Scheduler in the same project counts as internal. fhir-proxy
  # must route its /status call through the VPC for it to count (README, "Ingress").
  ingress              = var.health_sync_ingress
  invoker_iam_disabled = false
  deletion_protection  = var.deletion_protection

  template {
    service_account = local.health_sync_runtime.service_account

    # min 0: scale to zero between runs. max 1: the in-process "one run at a time" lock then
    # covers the whole service, so a second POST /sync can never start a parallel run on
    # another instance (README "Deadline: one run at a time").
    scaling {
      min_instance_count = 0
      max_instance_count = 1
    }

    max_instance_request_concurrency = 4

    # At least the Scheduler attempt deadline (180 s, below), so Cloud Run never cuts a run that
    # Scheduler is still waiting for. The run itself stops at RUN_DEADLINE_SECONDS (150 s).
    timeout = var.health_sync_request_timeout

    # One secret volume per Google Health secret. A secret VOLUME is read from Secret Manager on
    # every file read, always at the version named here, "latest"; a secret ENVIRONMENT
    # VARIABLE is resolved once at instance start-up. Files let the next run pick up a
    # reconnect (a new refresh token version) without a redeploy, and keep the values out of
    # the service's environment and configuration.
    dynamic "volumes" {
      for_each = local.health_sync_runtime.secret_volumes
      content {
        name = volumes.key
        secret {
          secret = volumes.value.secret
          items {
            version = "latest"
            path    = "value"
          }
        }
      }
    }

    containers {
      image = local.health_sync_runtime.image

      ports {
        container_port = 8080
      }

      resources {
        limits            = local.health_sync_runtime.limits
        cpu_idle          = true
        startup_cpu_boost = false
      }

      # Proves the app really answers. The image starts gunicorn with --preload, so a bad
      # configuration (for example an unknown TIME_ZONE) fails create_app() before port 8080
      # opens, and the default TCP probe alone would already fail. This probe is kept because it
      # also proves the app answers HTTP on its own route, and it still protects an image built
      # without --preload (README, "What a bad configuration does"). GET /status answers 200 in
      # every state once create_app() has succeeded, and nothing at all otherwise. Probes come from
      # Cloud Run inside the instance, not through the service URL, so IAM and ingress do not
      # apply. /status makes one token request to Google when the secrets exist (README
      # "GET /status"); the probe stops at its first success, so that is once per instance
      # start. Cloud Run: "Any 2XX or 3XX response is a success"; timeout must not exceed the
      # period; failureThreshold x periodSeconds must not exceed 600 s.
      startup_probe {
        initial_delay_seconds = 5
        period_seconds        = 25
        timeout_seconds       = 22 # /status's own budget is 20 s
        failure_threshold     = 5  # 5 + 5 x 25 = 130 s for a cold start
        http_get {
          path = "/status"
          port = 8080
        }
      }

      # /secrets/<secret key>/value, one directory per secret.
      dynamic "volume_mounts" {
        for_each = local.health_sync_runtime.secret_volumes
        content {
          name       = volume_mounts.key
          mount_path = volume_mounts.value.mount_path
        }
      }

      # The environment (local.health_sync_runtime.env): healthcare coordinates, the time zone,
      # the run budget and the three secret file paths.
      dynamic "env" {
        for_each = local.health_sync_runtime.env
        content {
          name  = env.key
          value = env.value
        }
      }
    }
  }
}

# The sync trigger. Absent (count 0) until ingest_enabled is true: the setup step (the connect
# script, T11) must write the full Patient first (D11), or the first sync would create an
# identifier-only one by conditional create and race the setup.
resource "google_cloud_scheduler_job" "health_sync" {
  count = local.deploy_health_sync && var.ingest_enabled ? 1 : 0

  project     = var.project_id
  region      = var.region
  name        = "${local.health_sync_name}-every-15-min"
  description = "PulseBridge: POST /sync on health-sync every ${local.sync_interval_minutes} minutes."

  schedule  = "*/${local.sync_interval_minutes} * * * *"
  time_zone = "Etc/UTC" # a fixed interval is the same in every zone; UTC has no DST gaps

  # Scheduler waits this long for the answer (180 s is the HTTP-target default, stated
  # explicitly because health-sync's run budget is sized to it).
  attempt_deadline = "${local.sync_attempt_deadline_seconds}s"

  # No retries: the next scheduled run is the retry, and its range overlaps this one. A retry
  # could also start a second run while the first is still writing.
  retry_config {
    retry_count = 0
  }

  http_target {
    http_method = "POST"
    uri         = "${google_cloud_run_v2_service.health_sync[0].uri}/sync"

    # Scheduler mints an OIDC ID token for scheduler-invoker. Cloud Run checks its audience
    # against the service URL, so set it to the URL; Scheduler's default would be the full
    # target URI including "/sync".
    oidc_token {
      service_account_email = var.service_account_emails["scheduler-invoker"]
      audience              = google_cloud_run_v2_service.health_sync[0].uri
    }
  }

  # The invoker binding must exist before the first call, or the first runs answer 403.
  depends_on = [google_cloud_run_v2_service_iam_member.invoker]
}
