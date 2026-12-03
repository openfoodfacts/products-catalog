# Storage of the latest product revision: which table holds the authoritative row

## Context and Problem Statement

The schema currently splits the catalog in three tables:
`product` holds the latest revision of each product (one row per `code`),
`product_revision` holds archived revisions,
and `change` holds the changes of every revision.

Where the **latest revision** lives is a real design choice,
because it drives:

- what a full-history request has to read
  (one table or two, and whether it needs a consistent snapshot
  across two tables, see [Find a product revision](../explain-sql-schema.md#find-a-product-revision--iterate-on-revisions));
- which table the hot path (latest-revision lookup) reads,
  and therefore which table we tune for memory
  and which table we could replicate partially
  (see [partial replication](../explain-sql-schema.md#partial-replication));
- whether the latest revision exists in one place or several,
  and how much work a write has to do to keep that true.

## Decision Drivers

- Most expected requests target the latest revision,
  so this path must stay fast and cheap in memory
  (see [product tables](../explain-sql-schema.md#product-tables)).
- We want `product` to be a small, dedicated table we can
  tune for memory and/or replicate partially
  (see [partial replication](../explain-sql-schema.md#partial-replication)).
- We want a single authoritative copy of the latest revision,
  so that it cannot drift between two tables.
- A full-history request should be simple to write and to get right.
- We want to keep the stack simple enough for a small dedicated team
  (see [database choice](./database-choice.md)).
- Storage is not the main constraint:
  the database is expected to stay below 2T,
  and the mean number of revisions per product is around 10,
  so duplicating the latest revision is roughly a 10% size increase.

## Considered Options

- **Option 1**: duplicate the latest revision
  in `product` **and** in `product_revision`.
- **Option 2**: the latest revision is in `product` only,
  and `product_revision` holds past revisions only.
  The write atomically replaces the current `product` row
  and moves the previous current row into `product_revision`.
- **Option 3**: every revision, including the latest, is in `product_revision`;
  `product` is a lightweight table without `data`
  (only the key and pointers such as the current `rev`)
  that points to a row in `product_revision`.

## Decision Outcome

Chosen option: **"Option 2" (latest in `product`, past in `product_revision`, atomic move)**,
because it keeps a single authoritative copy of the latest revision
in a small, dedicated table that can be tuned and replicated on its own,
without the duplication and drift risk of Option 1
and without the extra indirection, and loss of the latest revision's data
from the hot table, of Option 3.

This decision is taken on the balance of the drivers,
not on measured performance.
The cost of Option 1 is modest (~10% size),
and the benefit Option 2 gives up (one-table history reads)
is real and recurring;
we accept it knowingly
and make it cheap to live with
(see [Consequences](#consequences)).


## Pros and Cons of the Options

### Option 1: duplicate the latest revision

The latest revision is stored both in `product` and in `product_revision`,
so `product_revision` always contains the full history.

- Good: `product_revision` holds the complete history,
  so a full-history request is a single-table read,
  on the single natural key `(code, rev)`,
  with no cross-table snapshot concern.
- Good: the current revision is also present in any history-only copy
  (e.g. a read replica that only replicates `product_revision`).
- Neutral: about a 10% larger database,
  acceptable in principle but only buys the simpler history query.
- Bad: the latest revision is written twice,
  so a write must update two tables for the same row
  and the two copies can drift if a write is partial;
  this must be enforced (same transaction, or triggers)
  and checked (both rows equal on `rev`, `data`, …).
- Bad: `product` is no longer the "current revision" dataset by construction,
  but one of two copies;
  the hot path and any export must trust or verify that the copy is up to date.
- Bad: memory tuning targets a table that repeats data
  already present elsewhere, so the working set we keep hot is larger than it needs to be.

### Option 2: latest in `product`, past in `product_revision`

`product` holds exactly the current revision of each product,
with the same fields (including `data`) as `product_revision`.
`product_revision` holds archived revisions only.
Inserting a revision is one atomic operation:
copy the previous current `product` row into `product_revision`,
then overwrite `product` with the new revision
(and add the change to `change`).

- Good: a single authoritative copy of the latest revision, in `product`,
  so the latest revision is written once and cannot drift.
- Good: `product` stays small and strictly one row per product,
  which makes it the natural first target for
  memory tuning (dedicated shared buffers, tablespace on fast storage)
  since it is the table most requests read.
- Good: `product` can be replicated on its own
  (`CREATE PUBLICATION latest_products FOR TABLE product`),
  which could later serve cheap latest-revision lookups without shipping history,
  and without carrying history rows along as in Option 1 or an indirection as in Option 3.
- Good: the hot path reads the data it serves directly, in the table we tune;
  no join, no extra lookup.
- Good: the archived data and the current data are cleanly separated,
  which matches the partitioning and migration thinking
  that treats past revisions differently from the current one.
- Bad: full-history requests must read both tables,
  and any multi-statement history operation needs a consistent snapshot
  (`REPEATABLE READ`), which is easy to get wrong
  and must be provided as helpers.
- Bad: the write path moves rows between two tables,
  so it must be exactly atomic and ordered
  (copy the old row, then overwrite `product`, in the same transaction),
  and the invariant "latest revision is in `product`"
  must be maintained and checked
  (`product.rev = 1 + COALESCE(MAX(product_revision.rev), 0)` for the product).
- Neutral: the database stays smaller than with Option 1;
  at ~10% this is not a deciding factor on its own.

### Option 3: all revisions in `product_revision`, `product` is a pointer table

Every revision, including the latest, lives in `product_revision`,
so `product_revision` is the only table with the product `data`.
`product` is a lightweight table without `data`
(typically `code`, current `rev`, maybe `lifecycle`, `raw` flags)
that points to the row in `product_revision` holding the current revision.

- Good: `product_revision` holds the complete history,
  so a full-history request is a single-table read,
  with no duplication.
- Good: `product` is very small
  (no `data`), so it is cheap in memory and cheap to replicate partially;
  this is the most extreme version of the "small current table" argument.
- Good: the latest revision is stored once,
  so there is no drift between two copies,
  and the write path is a single insert into `product_revision`
  plus a small `product` update.
- Bad: the hot path no longer reads the product data from the tuned table;
  every latest-revision lookup needs a second step
  (a join to `product_revision`, or a fetch by `(code, rev)`),
  so the small table only saves the key part and
  the cost is paid on every request.
- Bad: an index/index-only lookup on `product`
  is not enough to answer the main request,
  so we cannot rely on `product` being small to serve it;
  the data itself lives in the large table
  that also accumulates history, which weakens the memory argument.
- Bad: partial replication of `product` alone is useless for serving products:
  the data is on the side that is not replicated,
  so a `product`-only replica needs the corresponding `product_revision` rows,
  i.e. effectively the whole history table.
- Bad: it keeps the two-table read for "current revision data"
  in the same way Option 2 keeps it for history,
  only this time on the hot path rather than the cold path.
- Neutral: no duplication, so the database is the smallest of the three.

## Consequences

With Option 2, the schema explanation,
the partitioning decision
(see [partitioning of `product_revision`](./product-revisions-table-partitioning.md)),
and the transaction-isolation guidance stay as written:
the current revision lives in `product` and nowhere else,
`product_revision` holds archived revisions,
and history reads span both tables under a consistent snapshot.

The trade-off is accepted knowingly:
full-history requests pay the cross-table complexity
(on the cold path, which we expect to be the minority of requests),
in exchange for a single authoritative latest revision
on a small, tunable, replicable table on the hot path.

Implementation must therefore:

- perform the revision move atomically
  (copy the previous current row to `product_revision`,
  overwrite `product`, and add the `change` row, in one transaction),
  so a concurrent reader cannot see the revision twice or miss it;
- provide helpers that run multi-statement history reads
  under `REPEATABLE READ` (and write paths under `FOR UPDATE`),
  as described in [transaction isolation](../explain-sql-schema.md#transaction-isolation);
- keep the "latest revision is in `product`" invariant checkable
  (see [revision consistency](../explain-sql-schema.md#revision-consistency)).

## Confirmation

- The schema and the code only write the latest revision to `product`,
  and archive the previous one to `product_revision` in the same transaction.
- A test asserts that for every product,
  `product.rev = 1 + COALESCE(MAX(product_revision.rev), 0)`.
- A test asserts that a history read issued through the provided helper
  never returns a revision twice and never misses one
  while a concurrent write is running.
- A test asserts that after each write
  the revision is either in `product` or in `product_revision`, never both and never none.

## More Information

This decision should be revisited if, in practice:

- full-history requests turn out to be frequent enough that
  their cross-table complexity and snapshot requirements dominate the API code,
  which would favour the simplicity of Option 1 despite its duplication; or
- the partial-replication experiment
  (see [partial replication](../explain-sql-schema.md#partial-replication))
  shows that latest-revision lookups need so little data
  that Option 3's pointer table would be preferable,
  or that `product`-only replication cannot serve them acceptably,
  which would remove one of the main gains of Option 2.

Because the size difference between Option 1 and Option 2 is modest (~10%),
and Option 3 saves storage but moves the cost onto the hot path,
the decision rests on operational simplicity,
on the replication and memory-tuning benefits of a self-contained `product` table,
and on keeping a single authoritative copy of the latest revision,
not on an assumption that storage is scarce.
