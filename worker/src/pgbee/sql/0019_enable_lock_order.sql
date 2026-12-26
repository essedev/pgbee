-- pgbee 0019: bee.enable takes the lock on the definition before changing it.
--
-- It updated the definition (a lock compatible with the FOR KEY SHARE of the triggers) and then
-- asked for FOR UPDATE inside bee.backfill, waiting for the open writes with its change already in
-- place. A trigger that had just waited for bee.disable follows the definition to its last version
-- and waits for whoever is updating it, whatever the lock mode: enable waited for a transaction,
-- that one for the row of the trigger, the trigger for enable. The victim could be the
-- application. bee.disable, bee.retry_dead and bee.update_column already took it first.

CREATE OR REPLACE FUNCTION bee.enable(p_table regclass, p_column text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
  def bee.column_def;
BEGIN
  def := bee._find_def(p_table, p_column);
  PERFORM 1 FROM bee.column_def WHERE id = def.id FOR UPDATE;
  UPDATE bee.column_def SET enabled = true, updated_at = now() WHERE id = def.id;
  RETURN bee.backfill(def.id);
END $$;
