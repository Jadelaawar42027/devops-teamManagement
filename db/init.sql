-- Local only: run by the one-off db-init service in docker-compose.yml.
-- Idempotent: every statement checks first, so it is safe on every `docker compose up`.
-- Each service gets its own database and its own login, and the login is a user only in
-- its own database, so kpi_svc cannot read routing's tables and vice versa.
-- Same roles as on Azure (infra/setup.sh, section 4): db_ddladmin so the service can run its
-- own migrations (CREATE/ALTER TABLE), db_datareader and db_datawriter for its data. Not
-- db_owner: the service cannot change permissions or drop the database.
IF DB_ID('kpi') IS NULL CREATE DATABASE kpi;
GO
IF DB_ID('routing') IS NULL CREATE DATABASE routing;
GO
IF SUSER_ID('kpi_svc') IS NULL CREATE LOGIN kpi_svc WITH PASSWORD = '$(KPI_DB_PASSWORD)', CHECK_POLICY = OFF;
GO
IF SUSER_ID('routing_svc') IS NULL CREATE LOGIN routing_svc WITH PASSWORD = '$(ROUTING_DB_PASSWORD)', CHECK_POLICY = OFF;
GO
USE kpi;
IF USER_ID('kpi_svc') IS NULL CREATE USER kpi_svc FOR LOGIN kpi_svc;
IF IS_ROLEMEMBER('db_ddladmin', 'kpi_svc') = 0 ALTER ROLE db_ddladmin ADD MEMBER kpi_svc;
IF IS_ROLEMEMBER('db_datareader', 'kpi_svc') = 0 ALTER ROLE db_datareader ADD MEMBER kpi_svc;
IF IS_ROLEMEMBER('db_datawriter', 'kpi_svc') = 0 ALTER ROLE db_datawriter ADD MEMBER kpi_svc;
-- an older version of this script made the user db_owner: take that back on existing volumes
IF IS_ROLEMEMBER('db_owner', 'kpi_svc') = 1 ALTER ROLE db_owner DROP MEMBER kpi_svc;
GO
USE routing;
IF USER_ID('routing_svc') IS NULL CREATE USER routing_svc FOR LOGIN routing_svc;
IF IS_ROLEMEMBER('db_ddladmin', 'routing_svc') = 0 ALTER ROLE db_ddladmin ADD MEMBER routing_svc;
IF IS_ROLEMEMBER('db_datareader', 'routing_svc') = 0 ALTER ROLE db_datareader ADD MEMBER routing_svc;
IF IS_ROLEMEMBER('db_datawriter', 'routing_svc') = 0 ALTER ROLE db_datawriter ADD MEMBER routing_svc;
IF IS_ROLEMEMBER('db_owner', 'routing_svc') = 1 ALTER ROLE db_owner DROP MEMBER routing_svc;
GO
