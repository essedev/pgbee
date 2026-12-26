-- pgbee 0018: the user's row decides, not what the job remembers.
--
-- complete_job trusted the hash stored in the job, and the job could be wrong about the row. A
-- review and a randomized test found a family of defects with that cause, all reproduced:
-- 1. A row edited and edited back while its value was being computed (A, B, A) kept the value of
--    B: the trigger found a current result for A and left the claimed job on B.
-- 2. A dead job survived a human correction, and bee.retry_dead overwrote the corrected value.
-- 3. An answer that arrived after its claim had expired was recorded under the version of the
--    claim that followed. The worker now sends back the version it computed with.
-- 4. Hashes and keys were built with the TimeZone of the session: with timestamptz sources or
--    keys, two sessions disagreed, so rows were recomputed for nothing and corrections missed.
-- 5. A dropped or renamed table (or source column) made claim_jobs fail for every column.
-- 6. Policy hold left the previous value in the cell, computed on other sources.
-- 7. A call that failed on a text or prompt already replaced counted against the new one, and
--    could leave it dead without ever trying it.
-- 8. A backfill skipped the rows of override_policy until_source_change whose source had changed.
--
-- 9. The application, the claims and the management functions could deadlock on bee.job, and
--    bee.retry_dead could collide with a job queued meanwhile.
--
-- complete_job now locks the row, hashes its sources as they are, and compares that. Lock order,
-- everywhere: the user's table and row, then bee.column_def, then bee.job. On the definition,
-- whoever touches the job of a row takes FOR KEY SHARE and whoever touches many jobs takes FOR
-- UPDATE. claim_jobs and reclaim_stale skip what is locked and never wait.

ALTER TABLE bee.job ADD COLUMN IF NOT EXISTS claimed_hash bytea;
COMMENT ON COLUMN bee.job.claimed_hash IS
  'Hash of the sources handed to the worker by the last claim. Differs from source_hash when the row changed since.';

-- Ready jobs of one column, oldest first: a claim no longer walks the jobs of columns it cannot
-- serve (over budget, disabled, another backend).
CREATE INDEX IF NOT EXISTS job_ready_idx
  ON bee.job (column_def_id, next_attempt_at, id) WHERE status = 'pending';
DROP INDEX IF EXISTS bee.job_claim_idx;
CREATE INDEX IF NOT EXISTS job_dead_idx
  ON bee.job (column_def_id, row_pk) WHERE status = 'dead';


-- Internal helpers

-- What makes a definition impossible to serve, or NULL. Definer: the worker role reads it through
-- bee.columns and may have no USAGE on the schema of the user's table.
CREATE OR REPLACE FUNCTION bee._missing(p_def bee.column_def) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  v_rel regclass := to_regclass(format('%I.%I', p_def.table_schema, p_def.table_name));
  v_columns text;
BEGIN
  IF v_rel IS NULL THEN
    RETURN 'table not found';
  END IF;
  SELECT string_agg(DISTINCT c, ', ') INTO v_columns
  FROM unnest(p_def.pk_columns || p_def.source_columns || p_def.column_name) AS c
  WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a
                    WHERE a.attrelid = v_rel AND a.attname = c AND a.attnum > 0 AND NOT a.attisdropped);
  RETURN 'column not found: ' || v_columns;
END $$;

-- _missing, or a table recreated without the triggers. bee.columns shows it as "problem".
CREATE OR REPLACE FUNCTION bee._problem(p_def bee.column_def) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  v_missing text := bee._missing(p_def);
BEGIN
  IF v_missing IS NULL AND NOT EXISTS (
       SELECT 1 FROM pg_trigger
       WHERE tgrelid = format('%I.%I', p_def.table_schema, p_def.table_name)::regclass
         AND tgname = ('bee_enqueue_' || p_def.column_name)::name) THEN
    RETURN 'triggers not found: the table was recreated, drop and add the derived column again';
  END IF;
  RETURN v_missing;
END $$;

-- Query for the canonical key and the sources of one row, with $1 bound to the row_pk jsonb. Only
-- the columns that matter: to_jsonb of the whole row would render every vector in it.
CREATE OR REPLACE FUNCTION bee._row_query(p_def bee.column_def) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT format(
    'SELECT to_jsonb(bee_pk), to_jsonb(bee_src) FROM %I.%I t, LATERAL (SELECT %s) bee_pk, LATERAL (SELECT %s) bee_src WHERE %s',
    p_def.table_schema, p_def.table_name,
    (SELECT string_agg(format('t.%I', c), ', ' ORDER BY o) FROM unnest(p_def.pk_columns) WITH ORDINALITY AS u (c, o)),
    (SELECT string_agg(format('t.%I', c), ', ' ORDER BY o) FROM unnest(p_def.source_columns) WITH ORDINALITY AS u (c, o)),
    bee._pk_where(p_def));
$$;

-- Lock a user row and read its key and sources; both NULL when the row does not exist.
CREATE OR REPLACE FUNCTION bee._lock_row(p_def bee.column_def, p_row_pk jsonb, OUT pk jsonb, OUT src jsonb)
LANGUAGE plpgsql SET TimeZone = 'UTC' AS $$
BEGIN
  EXECUTE bee._row_query(p_def) || ' FOR NO KEY UPDATE OF t' INTO pk, src USING p_row_pk;
END $$;

-- True when a human value stands for these sources: always with policy pin, until the sources
-- change with until_source_change.
CREATE OR REPLACE FUNCTION bee._human_holds(p_def bee.column_def, p_row_pk jsonb, p_hash bytea) RETURNS boolean
LANGUAGE plpgsql STABLE AS $$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM bee.result r
    WHERE r.column_def_id = p_def.id AND r.row_pk = p_row_pk AND r.is_current AND r.source = 'human'
      AND (r.source_hash = p_hash OR coalesce(p_def.config ->> 'override_policy', 'pin') = 'pin'));
END $$;

-- True when the cell needs no computation for these sources: a human value stands, or the current
-- version already answered.
CREATE OR REPLACE FUNCTION bee._is_settled(p_def bee.column_def, p_row_pk jsonb, p_hash bytea) RETURNS boolean
LANGUAGE plpgsql STABLE AS $$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM bee.result r
    WHERE r.column_def_id = p_def.id AND r.row_pk = p_row_pk AND r.is_current
      AND CASE r.source
            WHEN 'human' THEN r.source_hash = p_hash OR coalesce(p_def.config ->> 'override_policy', 'pin') = 'pin'
            ELSE r.source_hash = p_hash AND r.column_version_id = p_def.current_version_id
          END);
END $$;

-- A pending job whose sources changed starts over: the failures and the backoff were of the old
-- text. The caller holds the definition FOR KEY SHARE.
CREATE OR REPLACE FUNCTION bee._enqueue(p_def_id bigint, p_row_pk jsonb, p_hash bytea) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO bee.job AS j (column_def_id, row_pk, source_hash)
  VALUES (p_def_id, p_row_pk, p_hash)
  ON CONFLICT (column_def_id, row_pk) WHERE status IN ('pending', 'claimed')
  DO UPDATE SET source_hash = EXCLUDED.source_hash, updated_at = now(),
    attempts = CASE WHEN j.status = 'pending' AND j.source_hash <> EXCLUDED.source_hash THEN 0 ELSE j.attempts END,
    next_attempt_at = CASE WHEN j.status = 'pending' AND j.source_hash <> EXCLUDED.source_hash THEN now() ELSE j.next_attempt_at END;
  PERFORM pg_notify('bee_jobs', p_def_id::text);
END $$;


-- Triggers on user tables. SECURITY DEFINER and search_path repeated (0008): CREATE OR REPLACE
-- resets them. TimeZone is fixed because to_jsonb renders a timestamptz in the session's.

CREATE OR REPLACE FUNCTION bee.enqueue_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET TimeZone = 'UTC' AS $$
DECLARE
  def bee.column_def;
  rec jsonb;
  pk jsonb;
  h bytea;
BEGIN
  SELECT * INTO def FROM bee.column_def WHERE id = TG_ARGV[0]::bigint;
  IF def.id IS NULL OR def.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;
  IF def.enabled THEN
    rec := to_jsonb(NEW);
    h := bee._source_hash(rec, def.source_columns);
    IF TG_OP = 'UPDATE' AND h = bee._source_hash(to_jsonb(OLD), def.source_columns) THEN
      RETURN NULL;
    END IF;
  END IF;
  -- Before touching the job, and against the definition that is current now: update_column and
  -- enable hold this lock while they change it and queue the first rows. Taken on a disabled
  -- column too, so that enable waits for this row to be visible to its backfill.
  SELECT * INTO def FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
  IF NOT def.enabled THEN
    RETURN NULL;
  END IF;
  IF rec IS NULL THEN
    -- Enabled while we waited for the lock.
    rec := to_jsonb(NEW);
    h := bee._source_hash(rec, def.source_columns);
  END IF;
  pk := bee._row_pk(rec, def.pk_columns);
  IF bee._is_settled(def, pk, h) THEN
    -- Back to sources already answered: nothing to compute. A worker may still be computing the
    -- text in between; its job learns that the row moved on, and its answer is not written.
    DELETE FROM bee.job
    WHERE column_def_id = def.id AND row_pk = pk AND status = 'pending';
    DELETE FROM bee.job
    WHERE column_def_id = def.id AND row_pk = pk AND status = 'dead';
    UPDATE bee.job SET source_hash = h, updated_at = now()
    WHERE column_def_id = def.id AND row_pk = pk AND status = 'claimed' AND source_hash <> h;
    RETURN NULL;
  END IF;
  PERFORM bee._enqueue(def.id, pk, h);
  RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION bee.override_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET TimeZone = 'UTC' AS $$
DECLARE
  def bee.column_def;
  new_rec jsonb := to_jsonb(NEW);
  old_rec jsonb := to_jsonb(OLD);
  new_val jsonb;
  pk jsonb;
  h bytea;
BEGIN
  IF coalesce(current_setting('bee.writer', true), '') = 'worker' THEN
    RETURN NULL;
  END IF;
  SELECT * INTO def FROM bee.column_def WHERE id = TG_ARGV[0]::bigint;
  IF def.id IS NULL OR def.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;
  new_val := new_rec -> def.column_name;
  IF new_val IS NOT DISTINCT FROM (old_rec -> def.column_name) THEN
    RETURN NULL;
  END IF;
  SELECT * INTO def FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
  pk := bee._row_pk(new_rec, def.pk_columns);
  h := bee._source_hash(new_rec, def.source_columns);
  UPDATE bee.result SET is_current = false
  WHERE column_def_id = def.id AND row_pk = pk AND is_current;
  IF jsonb_typeof(new_val) = 'null' THEN
    -- Setting the target to NULL by hand asks for a recompute: the pin is gone, enqueue.
    IF def.enabled THEN
      PERFORM bee._enqueue(def.id, pk, h);
    END IF;
    RETURN NULL;
  END IF;
  INSERT INTO bee.result (column_def_id, column_version_id, row_pk, source_hash, value, source, is_current, written)
  VALUES (def.id, NULL, pk, h, new_val, 'human', true, true);
  -- Dead jobs too: retrying one would compute a value the person has already given.
  DELETE FROM bee.job
  WHERE column_def_id = def.id AND row_pk = pk AND status IN ('pending', 'claimed');
  DELETE FROM bee.job
  WHERE column_def_id = def.id AND row_pk = pk AND status = 'dead';
  RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION bee.forget_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET TimeZone = 'UTC' AS $$
DECLARE
  def bee.column_def;
  pk jsonb;
BEGIN
  SELECT * INTO def FROM bee.column_def WHERE id = TG_ARGV[0]::bigint;
  IF def.id IS NULL OR def.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;
  PERFORM 1 FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
  IF TG_OP = 'TRUNCATE' THEN
    UPDATE bee.result SET is_current = false WHERE column_def_id = def.id AND is_current;
    DELETE FROM bee.job WHERE column_def_id = def.id AND status <> 'done';
    RETURN NULL;
  END IF;
  pk := bee._row_pk(to_jsonb(OLD), def.pk_columns);
  UPDATE bee.result SET is_current = false
  WHERE column_def_id = def.id AND row_pk = pk AND is_current;
  DELETE FROM bee.job
  WHERE column_def_id = def.id AND row_pk = pk AND status IN ('pending', 'claimed');
  DELETE FROM bee.job
  WHERE column_def_id = def.id AND row_pk = pk AND status = 'dead';
  RETURN NULL;
END $$;
COMMENT ON FUNCTION bee.forget_trigger() IS
  'Trigger on user tables: a deleted row or a truncated table leaves the current lineage and its unfinished jobs are dropped.';


-- Backfill

-- Same contract as 0007. Reads only the key and the sources, leaves alone the jobs already live
-- (claim_jobs reads the row again anyway) and applies the override policy of the column.
CREATE OR REPLACE FUNCTION bee._backfill_step(p_def_id bigint, p_chunk integer) RETURNS bigint
LANGUAGE plpgsql SET TimeZone = 'UTC' AS $$
DECLARE
  def bee.column_def;
  v_rel regclass;
  v_keys text;
  v_cursor text;
  v_sources text;
  v_cond text;
  v_scanned bigint;
  v_enqueued bigint;
  v_last jsonb;
BEGIN
  SELECT * INTO def FROM bee.column_def WHERE id = p_def_id;
  IF def.id IS NULL OR def.deleted_at IS NOT NULL OR NOT def.backfill_pending THEN
    RETURN 0;
  END IF;
  v_rel := format('%I.%I', def.table_schema, def.table_name)::regclass;
  SELECT string_agg(format('t.%I', c), ', ' ORDER BY o),
         string_agg(format('($4 ->> %L)::%s', c, bee._column_type(v_rel, c)), ', ' ORDER BY o)
  INTO v_keys, v_cursor
  FROM unnest(def.pk_columns) WITH ORDINALITY AS u (c, o);
  SELECT string_agg(format('t.%I', c), ', ' ORDER BY o) INTO v_sources
  FROM unnest(def.source_columns) WITH ORDINALITY AS u (c, o);
  v_cond := CASE WHEN def.backfill_cursor IS NULL THEN 'true'
                 ELSE format('(%s) > (%s)', v_keys, v_cursor) END;
  EXECUTE format($q$
    WITH chunk AS (
      SELECT to_jsonb(bee_pk) AS pk, bee._source_hash(to_jsonb(bee_src), $1) AS h,
             row_number() OVER (ORDER BY %3$s) AS n
      FROM (SELECT t.* FROM %1$I.%2$I t WHERE %4$s ORDER BY %3$s LIMIT $5) t,
           LATERAL (SELECT %3$s) bee_pk, LATERAL (SELECT %5$s) bee_src
    ), ins AS (
      INSERT INTO bee.job (column_def_id, row_pk, source_hash)
      SELECT $2, c.pk, c.h FROM chunk c
      WHERE NOT EXISTS (
        SELECT 1 FROM bee.result x
        WHERE x.column_def_id = $2 AND x.row_pk = c.pk AND x.is_current
          AND CASE x.source WHEN 'human' THEN x.source_hash = c.h OR $6
              ELSE x.source_hash = c.h AND x.column_version_id = $3 END)
      ORDER BY c.n
      ON CONFLICT (column_def_id, row_pk) WHERE status IN ('pending', 'claimed') DO NOTHING
      RETURNING 1
    )
    SELECT (SELECT count(*) FROM chunk), (SELECT count(*) FROM ins),
           (SELECT pk FROM chunk ORDER BY n DESC LIMIT 1)
  $q$, def.table_schema, def.table_name, v_keys, v_cond, v_sources)
  INTO v_scanned, v_enqueued, v_last
  USING def.source_columns, def.id, def.current_version_id, def.backfill_cursor, p_chunk,
        coalesce(def.config ->> 'override_policy', 'pin') = 'pin';

  UPDATE bee.column_def
  SET backfill_pending = v_scanned >= p_chunk,
      backfill_cursor = CASE WHEN v_scanned >= p_chunk THEN v_last END,
      backfill_scanned = backfill_scanned + v_scanned
  WHERE id = def.id;
  IF v_enqueued > 0 THEN
    PERFORM pg_notify('bee_jobs', def.id::text);
  END IF;
  RETURN v_enqueued;
END $$;

-- FOR UPDATE keeps out the application's triggers (FOR KEY SHARE) while the first chunk is queued:
-- otherwise the two could wait for each other's jobs.
CREATE OR REPLACE FUNCTION bee.backfill(p_def_id bigint) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
  def bee.column_def;
BEGIN
  SELECT * INTO def FROM bee.column_def WHERE id = p_def_id AND deleted_at IS NULL FOR UPDATE;
  IF def.id IS NULL THEN
    RAISE EXCEPTION 'bee: derived column % does not exist', p_def_id;
  END IF;
  UPDATE bee.column_def
  SET backfill_pending = true, backfill_cursor = NULL, backfill_scanned = 0
  WHERE id = def.id;
  RETURN bee._backfill_step(def.id, bee._backfill_chunk(def.config));
END $$;

-- Same body as 0007, plus: columns that cannot be served are skipped, and a chunk that meets a
-- row an open transaction is writing gives up after 200 ms and is tried again by the next claim.
-- It must yield well before deadlock_timeout (1 s): past that Postgres picks the victim, and it
-- could be the application.
CREATE OR REPLACE FUNCTION bee._drive_backfills() RETURNS void
LANGUAGE plpgsql SET lock_timeout = '200ms' AS $$
DECLARE
  d bee.column_def;
  v_chunk integer;
  v_queued bigint;
  v_steps integer;
  v_still boolean;
  v_yielded integer := 0;
BEGIN
  FOR d IN
    SELECT * FROM bee.column_def
    WHERE backfill_pending AND enabled AND deleted_at IS NULL
    FOR NO KEY UPDATE SKIP LOCKED
  LOOP
    CONTINUE WHEN bee._over_budget(d.id, d.config) OR bee._missing(d) IS NOT NULL;
    v_chunk := bee._backfill_chunk(d.config);
    SELECT count(*) INTO v_queued
    FROM (SELECT 1 FROM bee.job WHERE column_def_id = d.id AND status = 'pending' LIMIT v_chunk) q;
    v_steps := 0;
    v_still := true;
    BEGIN
      WHILE v_queued < v_chunk AND v_steps < 10 AND v_still LOOP
        v_queued := v_queued + bee._backfill_step(d.id, v_chunk);
        v_steps := v_steps + 1;
        SELECT backfill_pending INTO v_still FROM bee.column_def WHERE id = d.id;
      END LOOP;
    EXCEPTION WHEN lock_not_available THEN
      v_yielded := v_yielded + 1;
      EXIT WHEN v_yielded >= 3;
      CONTINUE;
    END;
    IF v_steps > 0 AND v_still THEN
      PERFORM pg_notify('bee_jobs', d.id::text);
    END IF;
  END LOOP;
END $$;


-- Management

CREATE OR REPLACE FUNCTION bee.drop_column(p_table regclass, p_column text, p_drop_target boolean DEFAULT false) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  def bee.column_def;
BEGIN
  def := bee._find_def(p_table, p_column);
  EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I.%I', 'bee_enqueue_' || p_column, def.table_schema, def.table_name);
  EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I.%I', 'bee_override_' || p_column, def.table_schema, def.table_name);
  EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I.%I', 'bee_forget_' || p_column, def.table_schema, def.table_name);
  EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I.%I', 'bee_forget_all_' || p_column, def.table_schema, def.table_name);
  DELETE FROM bee.job WHERE column_def_id = def.id AND status <> 'done';
  UPDATE bee.column_def SET enabled = false, deleted_at = now(), updated_at = now() WHERE id = def.id;
  IF p_drop_target THEN
    EXECUTE format('ALTER TABLE %I.%I DROP COLUMN IF EXISTS %I', def.table_schema, def.table_name, p_column);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION bee.disable(p_table regclass, p_column text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  def bee.column_def;
BEGIN
  def := bee._find_def(p_table, p_column);
  PERFORM 1 FROM bee.column_def WHERE id = def.id FOR UPDATE;
  UPDATE bee.column_def SET enabled = false, updated_at = now() WHERE id = def.id;
  DELETE FROM bee.job WHERE column_def_id = def.id AND status = 'pending';
END $$;

CREATE OR REPLACE FUNCTION bee.retry_dead(p_table regclass, p_column text) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
  def bee.column_def;
  n integer;
BEGIN
  def := bee._find_def(p_table, p_column);
  PERFORM 1 FROM bee.column_def WHERE id = def.id FOR UPDATE;
  -- Rows that already have a live job, and all but the last of the dead jobs of a row.
  DELETE FROM bee.job d
  WHERE d.column_def_id = def.id AND d.status = 'dead'
    AND EXISTS (SELECT 1 FROM bee.job l WHERE l.column_def_id = d.column_def_id AND l.row_pk = d.row_pk
                AND (l.status IN ('pending', 'claimed') OR (l.status = 'dead' AND l.id > d.id)));
  UPDATE bee.job SET status = 'pending', attempts = 0, next_attempt_at = now(), updated_at = now()
  WHERE column_def_id = def.id AND status = 'dead';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n > 0 THEN
    PERFORM pg_notify('bee_jobs', def.id::text);
  END IF;
  RETURN n;
END $$;

CREATE OR REPLACE FUNCTION bee.retry_dead_row(p_table regclass, p_column text, p_row_pk jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  def bee.column_def;
  v_pk jsonb;
  v_job_id bigint;
BEGIN
  def := bee._find_def(p_table, p_column);
  SELECT pk INTO v_pk FROM bee._lock_row(def, p_row_pk);
  v_pk := coalesce(v_pk, p_row_pk);
  PERFORM 1 FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
  -- A live job already covers this row. Match retry_dead by dropping obsolete dead jobs.
  DELETE FROM bee.job d
  WHERE d.column_def_id = def.id AND d.row_pk = v_pk AND d.status = 'dead'
    AND EXISTS (SELECT 1 FROM bee.job l WHERE l.column_def_id = d.column_def_id AND l.row_pk = d.row_pk
                AND (l.status IN ('pending', 'claimed') OR (l.status = 'dead' AND l.id > d.id)));
  BEGIN
    UPDATE bee.job SET status = 'pending', attempts = 0, next_attempt_at = now(), updated_at = now()
    WHERE column_def_id = def.id AND row_pk = v_pk AND status = 'dead'
    RETURNING id INTO v_job_id;
  EXCEPTION WHEN unique_violation THEN
    -- A backfill queued the row in between: that job covers it.
    DELETE FROM bee.job WHERE column_def_id = def.id AND row_pk = v_pk AND status = 'dead';
  END;
  IF v_job_id IS NULL THEN
    RETURN false;
  END IF;
  PERFORM pg_notify('bee_jobs', def.id::text);
  RETURN true;
END $$;

-- The key is read back from the row, so {"id": "42"} names the same row as {"id": 42}.
CREATE OR REPLACE FUNCTION bee.unpin(p_table regclass, p_column text, p_row_pk jsonb) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
  def bee.column_def;
  v_pk jsonb;
  v_src jsonb;
BEGIN
  def := bee._find_def(p_table, p_column);
  SELECT pk, src INTO v_pk, v_src FROM bee._lock_row(def, p_row_pk);
  UPDATE bee.result SET is_current = false
  WHERE column_def_id = def.id AND row_pk = coalesce(v_pk, p_row_pk) AND is_current AND source = 'human';
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  SELECT * INTO def FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
  IF v_src IS NOT NULL AND def.enabled THEN
    PERFORM bee._enqueue(def.id, v_pk, bee._source_hash(v_src, def.source_columns));
  END IF;
  RETURN true;
END $$;

CREATE OR REPLACE FUNCTION bee.requeue(p_table regclass, p_column text, p_row_pk jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  def bee.column_def;
  v_pk jsonb;
  v_src jsonb;
BEGIN
  def := bee._find_def(p_table, p_column);
  IF NOT def.enabled THEN
    RETURN false;
  END IF;
  SELECT pk, src INTO v_pk, v_src FROM bee._lock_row(def, p_row_pk);
  IF v_pk IS NULL OR bee._is_pinned(def.id, v_pk) THEN
    RETURN false;
  END IF;
  PERFORM 1 FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
  PERFORM bee._enqueue(def.id, v_pk, bee._source_hash(v_src, def.source_columns));
  RETURN true;
END $$;


-- Worker contract

CREATE OR REPLACE FUNCTION bee.claim_jobs(p_worker_id text, p_batch_size integer DEFAULT 20, p_backends bee.backend[] DEFAULT NULL)
RETURNS TABLE (
  job_id bigint,
  column_def_id bigint,
  column_version_id bigint,
  backend bee.backend,
  model text,
  prompt text,
  output_type bee.output_type,
  output_schema jsonb,
  backend_config jsonb,
  config jsonb,
  row_pk jsonb,
  source_hash bytea,
  source jsonb,
  attempts integer
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET TimeZone = 'UTC' AS $$
DECLARE
  v_open bigint[];
  v_ids bigint[] := '{}';
  v_more bigint[];
  v_def_id bigint;
  v_pks jsonb[];
  pair record;
  v_query text;
  v_pk jsonb;
  j record;
  def bee.column_def;
  src jsonb;
  h bytea;
BEGIN
  PERFORM bee._drive_backfills();
  -- The columns this worker may serve now, checked once per definition and not per job. Those a
  -- management function is changing are left for the next claim.
  SELECT array_agg(o.id) INTO v_open
  FROM (SELECT d.id FROM bee.column_def d
        JOIN bee.column_version v ON v.id = d.current_version_id
        WHERE d.enabled AND d.deleted_at IS NULL
          AND (p_backends IS NULL OR v.backend = ANY (p_backends))
          AND NOT bee._over_budget(d.id, d.config)
          AND bee._missing(d) IS NULL
        FOR KEY SHARE OF d SKIP LOCKED) o;
  -- One column at a time, first the one whose oldest ready job has waited longest.
  FOR v_def_id IN
    SELECT o.id
    FROM unnest(v_open) AS o (id)
    CROSS JOIN LATERAL (
      SELECT jb.next_attempt_at, jb.id AS job FROM bee.job jb
      WHERE jb.column_def_id = o.id AND jb.status = 'pending' AND jb.next_attempt_at <= now()
      ORDER BY jb.next_attempt_at, jb.id LIMIT 1) head
    ORDER BY head.next_attempt_at, head.job
  LOOP
    EXIT WHEN cardinality(v_ids) >= p_batch_size;
    -- The table before its jobs: a TRUNCATE locks them in this order. One under an exclusive lock
    -- (ALTER TABLE, TRUNCATE) is left for later, and the other columns go on.
    BEGIN
      EXECUTE (SELECT format('LOCK TABLE %I.%I IN ACCESS SHARE MODE NOWAIT', d.table_schema, d.table_name)
               FROM bee.column_def d WHERE d.id = v_def_id);
    EXCEPTION WHEN lock_not_available THEN
      CONTINUE;
    END;
    SELECT array_agg(p.id) INTO v_more
    FROM (SELECT jb.id FROM bee.job jb
          WHERE jb.column_def_id = v_def_id AND jb.status = 'pending' AND jb.next_attempt_at <= now()
          ORDER BY jb.next_attempt_at, jb.id
          LIMIT p_batch_size - cardinality(v_ids)
          FOR UPDATE SKIP LOCKED) p;
    v_ids := v_ids || coalesce(v_more, '{}');
  END LOOP;
  -- Ready decision jobs of other columns on the same rows and model come along, so the worker can
  -- ask all the questions on a row in one call even during a backfill. In small steps, each with
  -- one possible index: as a single join, on a queue not analyzed yet, it walked every job.
  FOR pair IN
    SELECT pd.id AS def, d.id AS sibling
    FROM bee.column_def pd
    JOIN bee.column_version pv ON pv.id = pd.current_version_id AND pv.backend = 'decision'
    JOIN bee.column_def d ON d.table_schema = pd.table_schema AND d.table_name = pd.table_name AND d.id <> pd.id
    JOIN bee.column_version v ON v.id = d.current_version_id AND v.backend = 'decision' AND v.model = pv.model
    WHERE pd.id = ANY (v_open) AND d.id = ANY (v_open)
    ORDER BY pd.id, d.id
  LOOP
    SELECT array_agg(jb.row_pk) INTO v_pks
    FROM bee.job jb WHERE jb.id = ANY (v_ids) AND jb.column_def_id = pair.def;
    CONTINUE WHEN v_pks IS NULL;
    SELECT array_agg(jb.id) INTO v_more
    FROM bee.job jb
    WHERE jb.column_def_id = pair.sibling AND jb.row_pk = ANY (v_pks) AND jb.status IN ('pending', 'claimed');
    SELECT array_agg(p.id) INTO v_more
    FROM (SELECT jb.id FROM bee.job jb
          WHERE jb.id = ANY (v_more) AND jb.id <> ALL (v_ids)
            AND jb.status = 'pending' AND jb.next_attempt_at <= now()
          FOR UPDATE SKIP LOCKED) p;
    v_ids := v_ids || coalesce(v_more, '{}');
  END LOOP;

  FOR j IN
    SELECT jb.id, jb.column_def_id, jb.row_pk, jb.attempts + 1 AS attempts,
           v.id AS version_id, v.backend, v.model, v.prompt, v.output_schema, v.backend_config,
           d.output_type, d.config
    FROM bee.job jb
    JOIN bee.column_def d ON d.id = jb.column_def_id
    JOIN bee.column_version v ON v.id = d.current_version_id
    WHERE jb.id = ANY (v_ids)
    ORDER BY jb.column_def_id, jb.id
  LOOP
    IF def.id IS DISTINCT FROM j.column_def_id THEN
      SELECT * INTO def FROM bee.column_def WHERE id = j.column_def_id;
      v_query := bee._row_query(def);
    END IF;
    EXECUTE v_query INTO v_pk, src USING j.row_pk;
    h := bee._source_hash(src, def.source_columns);
    IF src IS NULL OR bee._human_holds(def, j.row_pk, h) THEN
      -- The row is gone, or a person has given the value: nothing left to compute.
      DELETE FROM bee.job WHERE id = j.id;
      CONTINUE;
    END IF;
    UPDATE bee.job
    SET status = 'claimed', claimed_by = p_worker_id, claimed_at = now(), attempts = j.attempts,
        claimed_version_id = j.version_id, source_hash = h, claimed_hash = h, updated_at = now()
    WHERE id = j.id;
    job_id := j.id;
    column_def_id := j.column_def_id;
    column_version_id := j.version_id;
    backend := j.backend;
    model := j.model;
    prompt := j.prompt;
    output_type := j.output_type;
    output_schema := j.output_schema;
    backend_config := j.backend_config;
    config := j.config;
    row_pk := j.row_pk;
    source_hash := h;
    source := src;
    attempts := j.attempts;
    RETURN NEXT;
  END LOOP;
  -- Refill after taking: the next claim finds the queue ready and the NOTIFY wakes a worker.
  PERFORM bee._drive_backfills();
END $$;
COMMENT ON FUNCTION bee.claim_jobs(text, integer, bee.backend[]) IS
  'Worker contract. Lock up to batch_size ready jobs (SKIP LOCKED), mark them claimed and return each with its source values and current version. Optionally restricted to some backends. Columns disabled, over budget or whose table or columns are gone are skipped. Decision jobs bring along the ready decision jobs of the same rows and model, so a batch can exceed batch_size. Advances the backfills whose queue runs low.';

-- One more parameter at the end. The old signature goes away: with both, a call that leaves out
-- the defaults would be ambiguous.
DROP FUNCTION IF EXISTS bee.complete_job(bigint, bytea, jsonb, real, text, jsonb, integer, jsonb);
CREATE FUNCTION bee.complete_job(
  p_job_id bigint,
  p_source_hash bytea,
  p_value jsonb,
  p_confidence real DEFAULT NULL,
  p_model text DEFAULT NULL,
  p_usage jsonb DEFAULT NULL,
  p_latency_ms integer DEFAULT NULL,
  p_details jsonb DEFAULT NULL,
  p_column_version_id bigint DEFAULT NULL
) RETURNS bee.complete_outcome
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  j bee.job;
  def bee.column_def;
  ver bee.column_version;
  used bee.column_version;
  v_src jsonb;
  v_hash bytea;
  v_value jsonb := p_value;
  v_lineage_value jsonb;
  v_held boolean;
BEGIN
  SELECT * INTO j FROM bee.job WHERE id = p_job_id;
  IF j.id IS NOT NULL THEN
    SELECT * INTO def FROM bee.column_def WHERE id = j.column_def_id;
    -- Lock order of the application: the row, the definition, the job. The definition is read
    -- again under its lock: update_column holds it while it changes the version.
    IF def.deleted_at IS NULL THEN
      SELECT src INTO v_src FROM bee._lock_row(def, j.row_pk);
    END IF;
    SELECT * INTO def FROM bee.column_def WHERE id = def.id FOR KEY SHARE;
    SELECT * INTO j FROM bee.job WHERE id = p_job_id FOR UPDATE;
  END IF;
  -- Without a claim the answer has nowhere to go, but it was paid. A claim that expired is
  -- different: when the worker says which version it used, its answer is as good as the next one.
  IF j.id IS NULL OR j.status = 'done' OR def.deleted_at IS NOT NULL OR v_src IS NULL
     OR (j.status <> 'claimed' AND p_column_version_id IS NULL) THEN
    IF p_column_version_id IS NOT NULL THEN
      PERFORM bee._add_spend(v.column_def_id, p_usage) FROM bee.column_version v WHERE v.id = p_column_version_id;
    END IF;
    DELETE FROM bee.job WHERE id = p_job_id AND status <> 'done' AND v_src IS NULL;
    RETURN 'cancelled';
  END IF;

  SELECT * INTO ver FROM bee.column_version WHERE id = def.current_version_id;
  -- The version the worker computed with: the one it names, or the one current at claim time.
  SELECT * INTO used FROM bee.column_version
  WHERE id = coalesce(p_column_version_id, j.claimed_version_id, ver.id) AND column_def_id = def.id;
  IF used.id IS NULL THEN
    RAISE EXCEPTION 'bee: version % is not of the column of job %', p_column_version_id, p_job_id;
  END IF;
  IF jsonb_typeof(v_value) = 'null' THEN
    v_value := NULL;
  END IF;
  PERFORM bee._validate_value(def.output_type, used.output_schema, v_value);
  -- A vector lives in its column; the lineage keeps who computed it, not a second copy.
  v_lineage_value := CASE WHEN def.output_type IN ('vector', 'halfvec') THEN NULL ELSE v_value END;
  v_hash := bee._source_hash(v_src, def.source_columns);

  -- The row changed, a new version arrived or a person gave the value while the worker was
  -- computing: keep the answer in the lineage under the version it was computed with, not current.
  IF p_source_hash <> v_hash OR used.id <> ver.id OR bee._human_holds(def, j.row_pk, v_hash) THEN
    INSERT INTO bee.result (column_def_id, column_version_id, row_pk, source_hash, value, confidence, source,
                           is_current, written, model, usage, latency_ms, details)
    VALUES (def.id, used.id, j.row_pk, p_source_hash, v_lineage_value, p_confidence, 'model',
            false, false, coalesce(p_model, used.model), p_usage, p_latency_ms, p_details);
    PERFORM bee._add_spend(def.id, p_usage);
    IF j.status <> 'claimed' OR p_column_version_id <> j.claimed_version_id OR p_source_hash <> j.claimed_hash THEN
      -- A late answer: the job already waits for another worker, or is in its hands.
      RETURN 'cancelled';
    END IF;
    IF bee._is_settled(def, j.row_pk, v_hash) THEN
      UPDATE bee.job SET status = 'done', source_hash = v_hash, last_error = NULL, updated_at = now() WHERE id = j.id;
      RETURN 'cancelled';
    END IF;
    UPDATE bee.job SET status = 'pending', source_hash = v_hash, attempts = 0, claimed_by = NULL, claimed_at = NULL,
                      claimed_version_id = NULL, claimed_hash = NULL, next_attempt_at = now(), updated_at = now()
    WHERE id = j.id;
    RETURN 'stale_requeued';
  END IF;

  v_held := ver.backend IN ('llm', 'decision') AND def.config ->> 'low_confidence_policy' = 'hold'
            AND coalesce(p_confidence < (def.config ->> 'confidence_threshold')::real, false);
  -- A held cell is empty: the value it had was computed on other sources or by another version.
  -- A cell that already holds the value is not written again (the operator = of the vector types
  -- is not in the search_path, so those always are).
  PERFORM set_config('bee.writer', 'worker', true);
  EXECUTE format('UPDATE %1$I.%2$I t SET %3$I = %4$s WHERE %5$s%6$s',
                 def.table_schema, def.table_name, def.column_name,
                 CASE WHEN v_held THEN 'NULL' ELSE bee._cast_expr(def.output_type, '$2') END,
                 bee._pk_where(def),
                 CASE WHEN v_held THEN format(' AND t.%I IS NOT NULL', def.column_name)
                      WHEN def.output_type IN ('vector', 'halfvec') THEN ''
                      ELSE format(' AND t.%I IS DISTINCT FROM %s', def.column_name, bee._cast_expr(def.output_type, '$2')) END)
  USING j.row_pk, v_value;
  PERFORM set_config('bee.writer', '', true);

  UPDATE bee.result SET is_current = false
  WHERE column_def_id = def.id AND row_pk = j.row_pk AND is_current;
  INSERT INTO bee.result (column_def_id, column_version_id, row_pk, source_hash, value, confidence, source,
                         is_current, written, model, usage, latency_ms, details)
  VALUES (def.id, ver.id, j.row_pk, v_hash, v_lineage_value, p_confidence, 'model',
          true, NOT v_held, coalesce(p_model, ver.model), p_usage, p_latency_ms, p_details);
  -- Earlier failures of this row are over: bee.dead_jobs lists the rows still without an answer.
  DELETE FROM bee.job
  WHERE column_def_id = def.id AND row_pk = j.row_pk AND status = 'dead' AND id <> j.id;
  UPDATE bee.job SET status = 'done', last_error = NULL, updated_at = now() WHERE id = j.id;
  -- Last: one row per column and day, contended by every worker until the commit.
  PERFORM bee._add_spend(def.id, p_usage);
  RETURN CASE WHEN v_held THEN 'held' ELSE 'written' END::bee.complete_outcome;
END $$;
COMMENT ON FUNCTION bee.complete_job(bigint, bytea, jsonb, real, text, jsonb, integer, jsonb, bigint) IS
  'Worker contract. Store a computed value: checks it against the row as it is now, validates it, writes the target column unless held by the low-confidence policy (a held cell becomes NULL), records lineage and spend, closes the job. Requeues if the row or the version changed meanwhile. Pass back source_hash and column_version_id as claim_jobs returned them: with the version, an answer that arrives after its claim expired is still used when it is valid, and its cost counted when it is not.';
REVOKE EXECUTE ON FUNCTION bee.complete_job(bigint, bytea, jsonb, real, text, jsonb, integer, jsonb, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION bee.complete_job(bigint, bytea, jsonb, real, text, jsonb, integer, jsonb, bigint) TO bee_worker;

CREATE OR REPLACE FUNCTION bee.fail_job(p_job_id bigint, p_error text, p_retryable boolean DEFAULT true) RETURNS bee.job_status
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  j bee.job;
  def bee.column_def;
  v_max integer;
  v_base numeric;
BEGIN
  SELECT * INTO j FROM bee.job WHERE id = p_job_id FOR UPDATE;
  IF j.id IS NULL THEN
    RETURN NULL;
  END IF;
  IF j.status <> 'claimed' THEN
    RETURN j.status;
  END IF;
  SELECT * INTO def FROM bee.column_def WHERE id = j.column_def_id;
  IF j.source_hash <> j.claimed_hash OR def.current_version_id <> j.claimed_version_id THEN
    -- The failure was of a text or a prompt that is no longer there: the new one starts over.
    UPDATE bee.job
    SET status = CASE WHEN bee._is_settled(def, j.row_pk, j.source_hash) THEN 'done' ELSE 'pending' END::bee.job_status,
        attempts = 0, next_attempt_at = now(), last_error = p_error, claimed_by = NULL, claimed_at = NULL, updated_at = now()
    WHERE id = j.id
    RETURNING * INTO j;
    RETURN j.status;
  END IF;
  v_max := coalesce((def.config ->> 'max_attempts')::integer, 5);
  v_base := coalesce((def.config ->> 'backoff_base_seconds')::numeric, 30);
  IF NOT p_retryable OR j.attempts >= v_max THEN
    UPDATE bee.job SET status = 'dead', last_error = p_error, claimed_by = NULL, claimed_at = NULL, updated_at = now()
    WHERE id = j.id;
    RETURN 'dead';
  END IF;
  UPDATE bee.job
  SET status = 'pending', last_error = p_error, claimed_by = NULL, claimed_at = NULL, updated_at = now(),
      next_attempt_at = now() + make_interval(secs => (v_base * power(2, j.attempts - 1))::double precision)
  WHERE id = j.id;
  RETURN 'pending';
END $$;
COMMENT ON FUNCTION bee.fail_job(bigint, text, boolean) IS
  'Worker contract. Record a failure: retryable errors go back to pending with exponential backoff until max_attempts, others (or exhausted ones) become dead. When the row or the version changed since the claim the job starts over instead.';

CREATE OR REPLACE FUNCTION bee.reclaim_stale(p_timeout interval DEFAULT '5 minutes') RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  n integer;
BEGIN
  UPDATE bee.job j
  SET status = CASE WHEN NOT c.moved_on AND j.attempts >= coalesce((c.config ->> 'max_attempts')::integer, 5)
                    THEN 'dead'::bee.job_status ELSE 'pending'::bee.job_status END,
      attempts = CASE WHEN c.moved_on THEN 0 ELSE j.attempts END,
      last_error = format('reclaimed: claimed by %s at %s and never completed', j.claimed_by, j.claimed_at),
      claimed_by = NULL, claimed_at = NULL, updated_at = now()
  FROM (
    -- The row or the version changed since the claim, as in fail_job.
    SELECT k.id, d.config,
           coalesce(k.source_hash <> k.claimed_hash OR d.current_version_id <> k.claimed_version_id, false) AS moved_on
    FROM bee.job k JOIN bee.column_def d ON d.id = k.column_def_id
    WHERE k.status = 'claimed' AND k.claimed_at < now() - p_timeout
    FOR UPDATE OF k SKIP LOCKED
  ) c
  WHERE c.id = j.id;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;


-- Views

CREATE OR REPLACE VIEW bee.columns AS
SELECT d.id, d.table_schema, d.table_name, d.column_name, d.source_columns, d.output_type, d.enabled,
       v.version, v.backend, v.model, v.prompt, v.output_schema, v.backend_config, d.config,
       (SELECT count(*) FROM bee.job j WHERE j.column_def_id = d.id AND j.status = 'pending') AS pending,
       (SELECT count(*) FROM bee.job j WHERE j.column_def_id = d.id AND j.status = 'claimed') AS claimed,
       (SELECT count(*) FROM bee.job j WHERE j.column_def_id = d.id AND j.status = 'done') AS done,
       (SELECT count(*) FROM bee.job j WHERE j.column_def_id = d.id AND j.status = 'dead') AS dead,
       (SELECT count(*) FROM bee.result r WHERE r.column_def_id = d.id AND r.is_current AND r.source = 'human') AS human_overrides,
       (SELECT count(*) FROM bee.result r WHERE r.column_def_id = d.id AND r.is_current AND r.source = 'model'
          AND r.column_version_id <> d.current_version_id) AS stale,
       d.backfill_pending, d.backfill_scanned,
       bee._problem(d) AS problem
FROM bee.column_def d
JOIN bee.column_version v ON v.id = d.current_version_id
WHERE d.deleted_at IS NULL;


-- Existing data

-- Keys with a timestamptz were written in the TimeZone of whoever wrote the row: rewrite the live
-- ones in UTC. When two spellings of one key exist, a human value wins, then the latest.
DO $$
DECLARE
  def bee.column_def;
  v_rel regclass;
  v_parts text;
BEGIN
  PERFORM set_config('TimeZone', 'UTC', true);
  FOR def IN SELECT * FROM bee.column_def WHERE deleted_at IS NULL LOOP
    v_rel := to_regclass(format('%I.%I', def.table_schema, def.table_name));
    SELECT string_agg(format('%L, to_jsonb((row_pk ->> %L)::timestamptz)', c, c), ', ') INTO v_parts
    FROM unnest(def.pk_columns) AS c
    WHERE v_rel IS NOT NULL AND bee._column_type(v_rel, c) LIKE 'timestamp%with time zone';
    CONTINUE WHEN v_parts IS NULL;
    EXECUTE format($q$
      WITH ranked AS (
        SELECT id, row_number() OVER (PARTITION BY row_pk || jsonb_build_object(%s)
                                      ORDER BY (source = 'human') DESC, id DESC) AS n
        FROM bee.result WHERE column_def_id = $1 AND is_current)
      UPDATE bee.result r SET is_current = false FROM ranked WHERE ranked.id = r.id AND ranked.n > 1
    $q$, v_parts) USING def.id;
    EXECUTE format($q$
      WITH ranked AS (
        SELECT id, row_number() OVER (PARTITION BY row_pk || jsonb_build_object(%s) ORDER BY id DESC) AS n
        FROM bee.job WHERE column_def_id = $1 AND status IN ('pending', 'claimed'))
      DELETE FROM bee.job j USING ranked WHERE ranked.id = j.id AND ranked.n > 1
    $q$, v_parts) USING def.id;
    EXECUTE format('UPDATE bee.result SET row_pk = row_pk || jsonb_build_object(%1$s)
                    WHERE column_def_id = $1 AND is_current AND row_pk <> row_pk || jsonb_build_object(%1$s)', v_parts)
    USING def.id;
    EXECUTE format('UPDATE bee.job SET row_pk = row_pk || jsonb_build_object(%1$s)
                    WHERE column_def_id = $1 AND status <> ''done'' AND row_pk <> row_pk || jsonb_build_object(%1$s)', v_parts)
    USING def.id;
  END LOOP;
END $$;

-- Dead jobs with nothing left to retry: dropped columns, rows corrected by a person or answered
-- since, rows deleted.
DELETE FROM bee.job j USING bee.column_def d
WHERE d.id = j.column_def_id AND j.status = 'dead'
  AND (d.deleted_at IS NOT NULL
       OR EXISTS (SELECT 1 FROM bee.result r
                  WHERE r.column_def_id = j.column_def_id AND r.row_pk = j.row_pk AND r.is_current
                    AND (r.source = 'human' OR r.created_at > j.updated_at)));
DO $$
DECLARE
  dead record;
BEGIN
  FOR dead IN
    SELECT j.id, j.row_pk, d AS def FROM bee.job j JOIN bee.column_def d ON d.id = j.column_def_id
    WHERE j.status = 'dead' AND bee._missing(d) IS NULL
  LOOP
    IF bee._current_row(dead.def, dead.row_pk) IS NULL THEN
      DELETE FROM bee.job WHERE id = dead.id;
    END IF;
  END LOOP;
END $$;
DROP FUNCTION bee._current_row(bee.column_def, jsonb);
