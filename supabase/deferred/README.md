# Deferred migrations (not run)

Migrations that are written and tested but must wait for something outside the database (usually a customer-app
release becoming the minimum supported version). The release pipeline (washup-vendor `db-deploy.yml`) applies every
file in `../migrations/` to **stage** on each stage release, and the stage database is still used by the app builds
in the stores, so a file that would break those builds waits here.

To release one: move it to `../migrations/` with a **new version later than every file there** (the pipeline refuses
out-of-order versions), keep its test in `../tests/`, and release it to stage, then production (docs/RELEASE.md).

| File | Waiting for |
|---|---|
| `20261127150000_reviews_private_columns.sql` | GAP-062 stage 2: the customer-app release that reads reviews through `branch_reviews()` is the minimum version (force update). Test: `../tests/20261127150000_reviews_private_columns.test.sql` (4/4, rolled back). |
