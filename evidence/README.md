# Evidence

Every evidence script writes a timestamped log here. Commit the logs you want
reviewers to see. **Nothing in this folder was produced by the template
itself - each file is created when you run the corresponding command.**

| Requirement | Command | Files | Status |
|---|---|---|---|
| Deploy under load, no errors | `make deploy-under-load STACK=prod-shared` | `loadtest-deploy-*.log`, `promote-*` | NOT YET RUN |
| Automatic rollback of a bad release | `make bad-release STACK=staging` | `bad-release-*.log` | NOT YET RUN |
| 15x load test (scale out + in, no dropped jobs) | `make load-peak STACKS=prod-shared SCALE=0.2` | `loadtest-peak-*.log`, `*-timeline.csv` | NOT YET RUN |
| Restore test | `make restore-test STACK=prod-shared` | `restore-test-*.log` | NOT YET RUN |
| New tenant < 30 min | `scripts/new-tenant.sh demo` + `scripts/onboard-timer.sh tenant-demo <merge-epoch>` | `onboard-*.log` | NOT YET RUN |
| Gate output per promotion | release workflow | `promote-*.log` (CI artifacts) | NOT YET RUN |
| Platform health report | `make platform-status` | `platform-status-*.log` | RUN 2026-12-01 (before fix): `platform-status-20261201T153216Z.log` |
| Local platform incident (real data) | captured by hand | `2026-12-01-local-cluster-snapshot.log`, `2026-12-01-platform-incident.md` | RECORDED 2026-12-01 (fix not yet verified) |
| AWS restore (PITR) | `scripts/restore-test-aws.sh eu1-shared` | `restore-test-aws-*.log` | NOT RUN - AWS target not deployed (cost) |

Update the Status column (RUN on <date>, target: local kind | AWS) as you go.
Anything left "NOT YET RUN" must stay labelled that way in the submission.
