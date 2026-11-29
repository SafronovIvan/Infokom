-- Пользователь для streaming replication
-- (база appdb создаётся автоматически через POSTGRES_DB в docker-compose.yml,
--  поэтому CREATE DATABASE здесь НЕ нужен — иначе entrypoint упадёт с
--  'database "appdb" already exists' и контейнер завершится с кодом 3)
CREATE USER replicator WITH REPLICATION ENCRYPTED PASSWORD 'replpass';
