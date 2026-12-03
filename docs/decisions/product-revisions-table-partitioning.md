# Partitioning of the product revisions table

## Context and Problem Statement

`product_revision` holds one row per archived product revision
and grows monotonically as products are edited.
We expect the whole database to stay below 2T for the foreseeable future,
which fits on a reasonably sized SSD.

PostgreSQL offers declarative range partitioning
(see [PostgreSQL table partitioning](https://www.postgresql.org/docs/current/ddl-partitioning.html)).
The question is whether `product_revision` should be created partitioned,
and if so on which column.

This concerns `product_revision` only:
`product` holds exactly one row per product and is rewritten on every revision,
so it is not a partitioning candidate.

`changes` might also be considered, but at the moment,
we anticipate it to be small enough not to be worth it.


## Decision Drivers

- We want the stack to stay simple enough to be maintained by a small dedicated team
  (see [database choice](./database-choice.md)).
- We might want to be able
  to change the content of stored revisions over time
  (schema migrations, removal of data such as `user_id`),
  so we cannot rely on old rows being written once and never touched again.
- The database size is expected to stay modest (< 2T),
  and `product` can already be placed on a separate tablespace from `product_revision`.
- Inserts should stay cheap and predictable.

## Considered Options

- No partitioning
- Range partitioning on `rev_archived_t`
- Range partitioning on another field
  (`last_modified_t`, `product_type`, hash on `code`, …)

## Decision Outcome

Chosen option: **"No partitioning"**,
because the expected database size does not require it,
it avoids the extra schema complexity and recurring maintenance
(creating future partitions) for a small core team,
and it keeps open schema migrations on historical revisions straightforward.

The `rev_archived_t` column is kept non-null and indexed from day one,
so that partitioning can still be introduced later if growth requires it
(see [Consequences](#consequences)).


## Pros and Cons of the Options

### No partitioning

- Good: the simplest schema; no per-partition unique key constraints
  and no partition-creation job to maintain.
- Good: schema migrations on historical revisions are ordinary `UPDATE`s,
  with no risk of a rewrite crossing partition boundaries.
- Good: the tables are small enough (< 2T expected) to fit on a single SSD,
  and `product` and `product_revision` can already be spread over two tablespaces.
- Neutral: some benefits are given up (see below),
  notably the ability to detach old data for backups or cheaper storage.
- Bad: large indexes on `product_revision` stay in memory and on one device,
  so cache behaviour degrades as the table grows.
- Bad: introducing partitioning later is a full table rewrite,
  the most expensive migration we may have to run on a multi-terabyte table.


### Range partitioning on `rev_archived_t`

- Good: `rev_archived_t` is the date at which a revision stopped being current,
  so a newly archived revision is written at write time
  and inserts naturally land in the newest partition,
  which gives sequential inserts at the right edge instead of random pages.
- Good: it maps directly onto the retention question
  ("keep the last N years on fast storage"), since the column orders revisions by age.
- Good: it is already part of the design
  (see [the explanation of the schema](../explain-sql-schema.md#table-partitioning)),
  so partitioning would not require a new column.
- Bad: the right-edge insert property only holds
  as long as archived rows are never rewritten.
  The schema migrations mentioned in the drivers
  (and data removal such as `user_id`) rewrite old revisions,
  so the property is a usage assumption, not a guarantee;
  reworking historical data would spread writes across old partitions.
- Bad: being the partition key, it must be part of every unique key,
  so the natural key of `product_revision` becomes `(code, rev, rev_archived_t)`
  instead of `(code, rev)`.
  This is harmless (it is functionally determined by `(code, rev)`),
  but it means uniqueness across the whole table is not provable by the database alone.

### Range partitioning on another field

Candidates examined:

- `last_modified_t`: present on both `product` and `product_revision`
  and already indexed, so it is the most natural column,
  and it matches "the state of products at some point in time".
  However, it does not bound writes to the newest partition:
  a product edited today that had not changed for two years
  archives a revision with an old `last_modified_t`,
  so old partitions keep receiving inserts and the right-edge pattern is lost.
  It would also make the key `(code, rev, last_modified_t)`.
- `product_type`: a poor discriminator, since about 90% of products are food,
  and `product_type` can change between revisions of the same product.
- Hash on `code`: makes every partition grow forever with no predictable insert edge,
  and does not group revisions of a product in a way that helps the main queries.

- Neutral: none of these candidates is clearly better than `rev_archived_t`
  for the main access patterns, and all of them
  carry the same "partition key in the unique key" cost.

## Consequences
If partitioning becomes necessary (e.g. `product_revision` outgrows a single device,
or backups become too slow), the chosen migration path is,
as already sketched in the schema explanation:

1. create `product_revision` partitioned by range on `rev_archived_t`,
2. `ATTACH PARTITION` the existing table under the new range scheme
   (a metadata-only operation),
3. split the existing data progressively.

Only step 3 rewrites data, so planning for this path
is limited to keeping `rev_archived_t` non-null and indexed,
which the current schema already does.