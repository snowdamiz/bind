-- Test schema. The lease functions come from the real loader metadata migration.
CREATE TABLE fence_target (
    target text PRIMARY KEY,
    data_incarnation uuid NOT NULL,
    ingress_generation integer NOT NULL CHECK (ingress_generation > 0),
    frozen boolean NOT NULL DEFAULT false
);

INSERT INTO fence_target (target, data_incarnation, ingress_generation)
VALUES ('ch-a', gen_random_uuid(), 1);

CREATE TABLE fence_manifest (
    shard integer REFERENCES loader_shards (shard_id),
    unit_ordinal bigint NOT NULL,
    chunk integer NOT NULL,
    table_name text CHECK (table_name IN ('logs', 'events')),
    partition_day date,
    expected bigint[] NOT NULL CHECK (cardinality(expected) > 0),
    PRIMARY KEY (shard, unit_ordinal, chunk, table_name, partition_day)
);

CREATE TABLE fence_attempt (
    query_id uuid PRIMARY KEY,
    target text NOT NULL REFERENCES fence_target (target),
    ingress_generation integer NOT NULL,
    shard integer NOT NULL,
    epoch bigint NOT NULL,
    unit_ordinal bigint NOT NULL,
    chunk integer NOT NULL,
    table_name text NOT NULL,
    partition_day date NOT NULL,
    missing bigint[] NOT NULL CHECK (cardinality(missing) > 0),
    token text NOT NULL,
    state text NOT NULL DEFAULT 'reserved',
    evidence text,
    FOREIGN KEY (shard, unit_ordinal, chunk, table_name, partition_day)
        REFERENCES fence_manifest (shard, unit_ordinal, chunk, table_name, partition_day),
    CHECK (state IN ('reserved', 'dispatched', 'terminal')),
    CHECK ((state = 'terminal') = (evidence IS NOT NULL))
);

-- The fixture lets an entire shard have only one outstanding attempt.
CREATE UNIQUE INDEX fence_one_open_attempt ON fence_attempt (shard) WHERE state <> 'terminal';

CREATE TABLE fence_mark (
    shard integer REFERENCES loader_shards (shard_id),
    unit_ordinal bigint NOT NULL,
    chunk integer NOT NULL,
    table_name text NOT NULL CHECK (table_name IN ('logs', 'events')),
    epoch bigint NOT NULL,
    PRIMARY KEY (shard, unit_ordinal, chunk, table_name)
);
