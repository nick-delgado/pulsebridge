# health-sync's backfill (T49) as a standing Cloud Run JOB: `health-sync-backfill --days N`
# (services/health-sync/README.md, "Backfill") from the service's own image, as the service's own
# account, with the service's environment and secret mounts (local.health_sync_runtime in
# health_sync.tf, the one definition both read).
#
# When it is needed: the 15-minute sync looks back only a few hours (LOOKBACK_MINUTES), so a gap
# longer than that, typically a Google Health refresh token that expired (the OAuth app stays in
# Testing, where a refresh token lasts 7 days) and was reconnected late, is never filled by the
# schedule. Run this job by hand after such a reconnect (infra/envs/README.md, "Backfill").
#
# A job, not a service: it has no port, no URL and no invoker. One "execution" runs the container
# until the program exits and then stops; nothing runs, or is billed, between executions. Nothing
# starts it automatically: no Scheduler job, no trigger, no IAM grant (tests/static_checks.sh
# checks that only outputs reference it). Whoever runs it needs run.jobs.runWithOverrides to pass
# their own --days; the deployer's roles/run.admin and the project owner have it.

locals {
  health_sync_backfill_name = "${local.health_sync_name}-backfill"

  # The default arguments: the days the demo shows plus one (the stack passes history_days + 1),
  # so an execution without --args refills everything a visitor can see. A longer outage passes
  # its own: --args=--days,N (1 to 366, the backfill's own limit).
  health_sync_backfill_args = ["--days", tostring(var.health_sync_backfill_days)]
}

resource "google_cloud_run_v2_job" "health_sync_backfill" {
  # The same condition as the sync trigger: health-sync exists (real data) AND the setup step has
  # run (ingest_enabled). Before the connect script has written the full Patient (D11), any sync,
  # this one included, would create an identifier-only Patient by conditional create; and before
  # the connect there is no refresh token to backfill with.
  count = local.deploy_health_sync && var.ingest_enabled ? 1 : 0

  project             = var.project_id
  location            = var.region
  name                = local.health_sync_backfill_name
  labels              = var.labels
  deletion_protection = var.deletion_protection

  template {
    # One task per execution: the backfill is a single process that walks its 14-day pieces
    # oldest first. Two in parallel would only fetch and write the same windows twice.
    task_count  = 1
    parallelism = 1

    template {
      service_account = local.health_sync_runtime.service_account

      # No retries: a failed backfill exits 1 (or 3: reconnect needed) and says how many ranges
      # completed; a person reads that and re-runs. Re-running is safe (every window lands on the
      # same Observation), but an automatic retry of "reconnect needed" would only fail again.
      max_retries = 0
      timeout     = var.health_sync_backfill_task_timeout

      # The same three secret volumes as the service, at version "latest": a reconnect writes a
      # new refresh token version, and the next execution reads it without any apply.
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

        # The image's CMD starts gunicorn (the service). `command` replaces the image's
        # ENTRYPOINT/CMD with the backfill's console script (pyproject.toml, [project.scripts]),
        # and `args` are its arguments; an execution's --args replaces `args` only.
        command = ["health-sync-backfill"]
        args    = local.health_sync_backfill_args

        # The service's limits. A job has no request-based CPU (cpu_idle): it holds its CPU for
        # the whole execution, which is the whole time it is billed.
        resources {
          limits = {
            cpu    = "1"
            memory = "512Mi"
          }
        }

        dynamic "volume_mounts" {
          for_each = local.health_sync_runtime.secret_volumes
          content {
            name       = volume_mounts.key
            mount_path = volume_mounts.value.mount_path
          }
        }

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
}
