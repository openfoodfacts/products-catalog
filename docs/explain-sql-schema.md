# Explanation of SQL database schema

## PostgreSQL

We use PostgreSQL, see [database choice decision record](./decisions/database-choice.md).

## Product tables

The product catalog is divided in three tables:
* the table with the latest revisions: `product`
* the table with the history: `product_revision`
* the table with the changes: `change`

`product` and `product_revision` have the same fields.
The `change` table has no current/history split:
it stores the changes of every revision in a single table,
keyed by `(code, rev)`.

Having latest revisions in `product` is sensible because
most of the requests we expect will be to query latest revision.

We considered also storing the latest revision in `product_revision`
to simplify full-history requests,
but kept the latest revision only in `product`
to keep a small table for the hot path and for partial replication.
See [the decision record on latest revision storage](./decisions/latest-revision-storage.md).


### The product table fields

`product` and `product_revision` contains following fields:

* `catalog_product_id` - is a product numeric id in the catalog (one by product) (integer)
* `code` - is product code (varchar)
* `product_type` - is the product type (at this revision) mapped to a smallint
* `rev` - is the revision number (integer)
* `lifecycle` - state of the product at this revision
  * it is either "deleted", "active" or "obsolete" represented by a smallint (0, 1, 2)
* `last_modified_t` - the date the revision was created
   (corresponding to `last_modified_t` in the product data)
* `last_updated_t` - the date of update,
   corresponding to `last_updated_t` in the product data
  (different from `last_modified_t` in case of in-place update)
* `data` - is the product data as JSON (jsonb)
* `data_schema_version` - is the schema version number for data.
  It's important to know what to expect,
  (and to eventually conduct in place migrations, see [Migrating schemas](#migrating-schemas))
* `rev_archived_t` - the time the revision was archived,
  that is, was replaced by a newer revision.
  In `product` table `rev_archived_t`
  is always the same and it is the maximum date that can be set.

In `product`, `catalog_product_id` is the primary key (natural key is `code` but we prefer an efficient integer key).
In `product_revision`, the key of this table is `(catalog_product_id, rev)`.
(natural key would be `(code, rev)`)

`lifecycle` defaults to 1,
so that if it's accidentally forgotten it does not result in a silent deletion.

<a id="schema-version"></a>

`data` and `changes` schemas are under the control of Product Opener,
but `data_schema_version` (in `product` and `product_revision`)
and `changes_schema_version` (in `change`) help have an indication
on their schema version.

`data` contains the full product information, `code`, `product_type`, `rev`, `lifecycle` columns are duplicate of the information in `data`.

The `rev_archived_t` enables partitioning the `product_revision` table
(see [Table partitioning](#table-partitioning), below).
It also helps querying  run a query like "get me all products that were active on xxx date".

### The change table fields

`change` contains the changes associated with each product revision:

* `catalog_product_id` - is product id (integer)
* `code` - is product code (varchar)
* `rev` - is the revision number (int)
* `changes` - is a JSON containing data about the change (jsonb)
* `changes_schema_version` - is the schema version number for changes
  (see [the explanation above for `data_schema_version`](#schema-version))

The primary key of the table is `(catalog_product_id, rev)`
(natural key of this table is `(code, rev)`).
There is no current/history split for changes:
`change` stores one row per product revision,
including the latest revision.

### Indexes (and keys)

We will start with minimal useful indexes:

On `product` and `product_revision`:
  * `catalog_product_id`
    * note: on `product` it's the (primary key)
    * on `product_revision` it helps fetch all revisions for a single product
  * `(catalog_product_id, code)`
    * on `product` unique, it is the parent key of the composite foreign keys
      (see [Enforcing the id/code association](#enforcing-the-idcode-association))
  * `code`
    * on `product` it must be unique
  * `last_modified_t`
  * `last_updated_t`

on `product`:
  * `(product_type,lifecycle, code)`
    * to iterate products filtering by product_type and lifecycle

on `product_revision`:
  * `(catalog_product_id,rev)` (primary key)
  * `(code,rev)` unique
  * `(catalog_product_id, code)` foreign key to `product`
    (see [Enforcing the id/code association](#enforcing-the-idcode-association))

on `change`:
  * `(catalog_product_id,rev)` (primary key)
  * `(code, rev)` unique
  * `(catalog_product_id, code)` foreign key to `product`
    (see [Enforcing the id/code association](#enforcing-the-idcode-association))

After running performances tests, and developing the API,
we might add more indexes if needed.

### `catalog_product_id`

The product `catalog_product_id` is owned by Products Catalog.

Product Opener needs not handle it,
it will receive it, but may or may not use it.

An eventual `catalog_product_id` given at write time should be ignored.

Also the `product_id`, `code` association should stay stable over time.
(see [Product code change](#product-code-change))

## Operations

Some guidelines for operations on the database.

### Inserting a product revision

If it's a new product it just lands in `product`,
and its changes are added to the `change` table,
keyed by `(catalog_product_id, rev)`.

If it's a revision of an existing product (be it deleted or obsolete),
it must:
* get the `catalog_product_id` associated with the `code`
* copy last revision data to the `product_revision` table
  (its changes are already in the `change` table)
* update the `product` row for this `catalog_product_id` with the new values
* add the changes for this revision to the `change` table,
  keyed by `(catalog_product_id, rev)`


### Deleting a product

Deleting a product inserts a new revision with lifecycle set to the right value.

The `data` field might not be empty
as it contains information like revision, etc. (metadata)
But it should normally be quite small (it's up to the service to ensure that).

### Hard deleting a product

Product Opener is completely removing products
when the information is almost empty and we have no previous revision.

This correspond to a real removal of a line in `product` table.
But we must ensure `rev` is `1`.

### About in place updates

In place updates happens when Product Opener re-process a product.
That is, it should never touch the product primary (non inferred) data,
but might touch the product inferred data
(*_tags, ingredient analysis, scores, etc.)

Also it should not touch the `changes` field in the `change` table.

### Find a product revision / iterate on revisions

A product revision may be either the current one in `product`
or an archived one in `product_revision`.
Because a revision is moved between the two tables atomically
(see [Inserting a product revision](#inserting-a-product-revision)),
a lookup that needs to consider both tables must read them in the same snapshot,
otherwise a revision can be seen twice (still in `product`, already copied to `product_revision`)
or missed (removed from `product`, copy not yet visible).

Under `READ COMMITTED`, PostgreSQL's default,
a single statement always uses a single snapshot.
So if the lookup is expressed as one statement
(`SELECT … FROM product WHERE … UNION ALL SELECT … FROM product_revision WHERE …`),
it is already consistent and needs no special handling.

Any operation that issues more than one statement
(a count followed by a fetch, a lookup completed by a second query on `change`,
several pages, or a retry after a conflict)
needs the whole transaction to share one snapshot:

```sql
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
```

see [Transaction isolation section below](#transaction-isolation)

### Fetching a product revision history

Beware that a product, `product_type` might change between revisions.
Your query must cope with it.

### Product code change

It sometimes happens that a product is requalified to another barcode.

In this case, It is **not** an in-place `UPDATE` of the code.
It is has if:
* the product corresponding to old code is marked removed
* a new revision
  on the product corresponding to the new code is created,
  replacing what was eventually there before with this product data

The change log of both revision change should contain an indication that this is a code change.
This also means that the product `catalog_product_id` changes with the `code`.


## Invariants and consistency

### data_hash idempotency

If an update comes with same data_hash as current revision,
it must end with a `conflict` instead of creating a revision
(eg. http code 409).

### Revision consistency

It's up to the Product catalog service to ensure consistency in the revision list.
The concurrency models is part of its definition.

It must ensure that
* revisions for a single product start at 1, are consecutive,
  and follow in time (`last_modified_t` is always increasing)
  (if a revision is problematic for some reason,
  keep it but remove problematic data).
* latest revision is in `product`

Also it must ensure that `catalog_product_id`, `code`
is always the same.
This is enforced by the database, see [Enforcing the id/code association](#enforcing-the-idcode-association).

The best way to do that, though, is to use a transaction,
immediately lock the row for update (`SELECT … FOR UPDATE`),
and add one to current revision.

### Enforcing the id/code association

We want to guarantee the invariant
that a `catalog_product_id` is bound to
one and only one `code`, in the database itself
(for robustness reason).

we use a **composite foreign key**:
instead of referencing `catalog_product_id` alone,
referencing the pair `(catalog_product_id, code)`.
For that, the pair must be unique somewhere to be referenced.

`product` is the natural parent: `catalog_product_id` is its primary key, so `(catalog_product_id, code)` is unique by construction.

Notes:
* The foreign key is `ON UPDATE NO ACTION` (the default),
  so a direct `UPDATE` of `product.code` (or of a child `code`)
  that would break the association is rejected.
  A code change also means a `product_catalog_id` change
  (see [Product code change](#product-code-change))
* The children's existing primary keys
  (`(catalog_product_id, rev)`) are unchanged;
  the foreign key adds an index on
  `(catalog_product_id, code)` on both children,
  which is cheap and small (`code` is short).
* Under a composite key,
  the child rows cannot exist before the parent `product` row;
  the write path inserts `product` first anyway.
* This prevents an existing id from **gaining** a different code
  (in `product` or in the children)
  and reciprocally (because of unique index on `code`)

### Time consistency

All timestamps must be UTC (it's up to the API to decide if it only accept UTC),
the schema definition of the database and query design
might help handle this smoothly.

`last_modified_t`, `last_updated_t` and `rev_archived_t` must come from the database clock
(eg `NOW() / CURRENT_TIMESTAMP` in the insert statement)

### Tables are not redundant

`product` can't be rebuilt from `product_revision`,
and changes are stored separately in `change`,
so back-ups must include all three tables.


### Migrating schemas

This is an open question.

Should we migrate old revisions schema to newer schema versions ?

This seems a good idea at least for products in `product` table,
as data exports will lean on that,
and also it would avoid version transformation on Product Opener side
and enable tools to read directly the catalog
(eg. robotoff / search-a-licious / openfoodfacts-query ),
making them more efficient (and saving Product Opener queries).

This is also too be considered for `product_revision` and `change` tables.
This would ease re-users working with old version to have a consistent schema,
and there again avoid Product Opener conversions.
This might happen at a lower pace than for `product` table.
Non consistent revisions that Product Opener can't convert
could be left has is.

However, this is a decision left to Product Opener.
The API should allow modifying historical data schema,
but is kept agnostic of it (for now).

## Table partitioning

We will not partition at start.
See [Decision on partitioning of the product revisions table](./decisions/product-revisions-table-partitioning.md)

## Some database considerations

### Transaction isolation

PostgreSQL is MVCC: readers never block writers and writers never block readers,
and every statement sees a snapshot of the database taken when it starts.
There is no storage engine to choose, unlike MariaDB,
so the relevant choice is the isolation level of the transactions.

PostgreSQL's default is `READ COMMITTED`. Each statement takes a new snapshot,
so two statements in the same transaction can see different states of the database
(see [PostgreSQL transaction isolation](https://www.postgresql.org/docs/current/transaction-iso.html)).

Most of the time this is fine, because a single statement is enough
to answer a request (see [Find a product revision](#find-a-product-revision--iterate-on-revisions)).
But some operations must be coherent across several statements:
reading both `product` and `product_revision`,
reading a revision and its `change` row,
or checking the current `rev` before inserting the next one.
For these, use **repeatable reads** — that is,
`REPEATABLE READ`, which runs the whole transaction on one snapshot
(see [Inserting a product revision](#inserting-a-product-revision)):

```sql
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
```

Compared with `READ COMMITTED`,
`REPEATABLE READ` guarantees that all statements in the transaction
see the same version of the data, which removes the possibility of
a revision being seen in both tables or in neither.
It does not prevent write conflicts: two transactions trying to insert
the same next `rev` for the same product can both succeed under
`REPEATABLE READ` unless the row is locked,
so write paths must still use `SELECT … FOR UPDATE` on the `product` row.
And when such a conflict is detected,
`REPEATABLE READ` (or `SERIALIZABLE`, its stricter variant)
raises a **serialization failure** that the service must handle by retrying
the transaction — this must be accounted for in the write paths,
and is the main reason not to use `SERIALIZABLE` everywhere.

`SERIALIZABLE` is not used for now:
it provides stronger guarantees but fails more transactions,
and the explicit `FOR UPDATE` lock already covers the revision numbering invariant.

The code should provide helpers to have the right transaction level.

### Partial replication

It seems tempting to have a read-only PostgreSQL instance
that only replicates the `product` table,
to serve cheap latest-revision lookups without paying for the history.

PostgreSQL can restrict a replication publication to chosen tables:

```sql
CREATE PUBLICATION latest_products FOR TABLE product;
```

(see [PostgreSQL logical replication](https://www.postgresql.org/docs/current/logical-replication.html)).
But beware of the drawbacks:

* consistency is not ensured.
  Logical replication applies changes table by table,
  so on the subscriber a transaction touching `product`, `product_revision` and `change`
  becomes three independent changes that can be applied at different times
  and in an interleaved order with other transactions.

  A reader on the subscriber can therefore see a half-applied update:
  in our case, a next `rev` in `product` while the previous revision
  is not yet in `product_revision`, which breaks the
  [revision consistency](#revision-consistency) invariant.
  So this instance can only serve reads that tolerate drift,
  not queries used to check invariants or to write.

  Note that normally the atomicity of revision write should not enable this.

* the target instance still receives the whole replication stream
  unless the filtering also happens at the publisher.
  Filtering on the subscriber only (by ignoring other tables) does not save network bandwidth,
  and filtering at the publisher (`FOR TABLE product`)
  means the stream carries only that table, but the subscriber
  then cannot rebuild anything else from the stream.

* a table-filtered publication cannot use `TRUNCATE` or row-level filters
  to repair drift, and resynchronising one table requires a full copy
  (initial table sync), which is expensive for `product` at our scale.

Partial replication could be tested
during a reasonable amount of time (say 1 month)
while measuring the drift at regular intervals
(comparing catalog_product_id and rev could be enough).
Based on that it could be decided to use it
for fast read of current product version.

`changes` could also be considered as part of a partial replication
(depending on the target usage).

This is left out of scope at the moment.