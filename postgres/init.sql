-- Database per service: each service owns its schema; no cross-service joins or FKs.
-- metric-service stores its data in MongoDB (see docker-compose.yml).
CREATE DATABASE device_db;
CREATE DATABASE alert_rule_db;
CREATE DATABASE alert_db;
CREATE DATABASE user_db;
