SELECT seq.relname
FROM pg_class seq
JOIN pg_sequence ps ON seq.oid = ps.seqrelid
JOIN pg_depend d ON d.objid = seq.oid
JOIN pg_class tbl ON d.refobjid = tbl.oid
WHERE tbl.relname = 'logs';

BEGIN;

LOCK TABLE logs IN ACCESS EXCLUSIVE MODE;
LOCK TABLE logs_new IN ACCESS EXCLUSIVE MODE;

ALTER TABLE logs_new ALTER COLUMN id SET DEFAULT nextval('logs_id_seq');

ALTER SEQUENCE logs_id_seq OWNED BY logs_new.id;

ALTER TABLE logs RENAME TO logs_old;
ALTER TABLE logs_new RENAME TO logs;

COMMIT;