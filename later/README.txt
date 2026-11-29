Held back on purpose (assignment §4.3 and §4.6): the first deploy to Azure runs only migration
001, so the demo data lands in the routing database first. Only THEN apply this, so the report
can show the same rows before and after a migration that changes a table holding data.

What is here
  002_add_contact_name.sql   the migration: adds leads.contact_name, backfills existing rows with
                             "Lead #<id>", then makes the column NOT NULL (three GO batches, one
                             transaction)
  002-contact-name.patch     everything else that has to change with it, tested together:
                             routing service.py (create_lead takes and validates contact_name),
                             app.py (POST /leads requires it), seed.py (demo leads get names),
                             openapi.yaml, the routing tests (plus a test that runs 001, inserts
                             leads, runs 002 and checks the backfill), the integration test, and
                             the UI (form field, Contact column, lead detail)

Rehearsed on 2026-11-28 against the current code: the patch applies with no offsets, the routing
tests pass (114, 100% core coverage), and on a local database already holding 33 leads, running
as routing_svc (db_ddladmin + db_datareader + db_datawriter), the service logged
"applied migration 002_add_contact_name.sql" once and kept every row.

The full steps, with the evidence to take before and after, are in README.md, section
"Migration 002 on Azure".
