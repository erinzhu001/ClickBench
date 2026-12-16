# MongoDB timeseries collection

ClickBench against a MongoDB **timeseries collection**, running on a server
build you compiled yourself.

Two things make this directory different from [`../mongodb`](../mongodb):

1. **The data lives in a timeseries collection**, so the 100M hits are stored
   as compressed, columnar buckets rather than one document per row.
2. **There are no hand-picked indexes.** `../mongodb/load` creates 15 secondary
   indexes chosen per query; here the collection runs with the single index a
   timeseries collection creates for itself, `{CounterID: 1, EventTime: 1}`.
   The point is to measure what the storage format does on its own.

It also runs against a local build rather than a packaged release — `install`
never installs a server, it locates yours.

## Quick start

From a clone of this repository, on a machine with a mongod you have built:

```bash
cd mongodb-timeseries
export MONGO_BIN=~/mongo/bazel-bin/src/mongo/db/mongod   # your build
chmod +x benchmark.sh
tmux
./benchmark.sh > ~/log.txt 2>&1
```

`benchmark.sh` downloads `hits.tsv` (~70 GB uncompressed), runs `./install`,
`./start`, `./load`, then every query in `queries.sql` three times each, cold
and warm. Ingestion time and data size land in `log.txt`; timings land in
`result.json`.

Running the steps by hand, which is what you want while iterating:

```bash
./install            # locate mongod/mongosh/mongoimport, print their versions
./start              # launch mongod on ./data
./create             # create the timeseries collection (no secondary indexes)
./load               # import hits.tsv, verify the row count, print bucket stats
sed -n '37p' queries.sql | ./query     # run one query (Q37); timing on stderr
./stop
```

`./load` calls `./create` itself, so you only run `./create` separately when
you want to inspect or recreate the empty collection.

### Loading from a gzipped TSV

The uncompressed TSV is ~70 GB and usually will not fit next to everything
else. `./load` streams from a `.gz` without ever materializing it:

```bash
HITS_TSV_GZ=/var/tmp/hits.tsv.gz ./load
```

It looks for `$HITS_TSV_GZ`, then `./hits.tsv.gz`, then `./hits.tsv`.

## Configuration

Everything is an environment variable; with none set, a fresh workstation gets
a self-contained run inside this directory.

| variable | default | meaning |
|---|---|---|
| `MONGO_BIN` | probes `~/mongo/bazel-bin/src/mongo/db/mongod`, then `~/mongo/build/install/bin/mongod`, then `mongod` on `PATH` | your mongod binary, or the directory holding it |
| `MONGO_PORT` | `27017` | port mongod listens on |
| `MONGO_DBPATH` | `./data` | `--dbpath`; this is where the ~25 GB of data lands |
| `MONGO_LOGPATH` | `./mongod.log` | `--logpath` |
| `MONGO_DB` | `test` | database name |
| `MONGO_COLL` | `hits` | collection name |
| `MONGO_WIREDTIGER_CACHE_GB` | mongod's default (half of RAM, less 1 GB) | `--wiredTigerCacheSizeGB` |
| `MONGOD_SET_PARAMETERS` | unset | comma-separated `name=value` runtime setParameters, re-applied on every start |
| `LOAD_JOBS` | `8` | `mongoimport --numInsertionWorkers` |
| `HITS_TSV_GZ` | unset | gzipped TSV to stream from |
| `EXPECTED_ROWS` | `99997497` | post-load row count check; `0` disables it |
| `FORCE_RECREATE` | `0` | let `./create` drop an existing collection |
| `ALLOW_FOREIGN_MONGOD` | `0` | let `./start`/`./stop` drive a mongod this directory does not own |

### Driving a mongod that is already running

The default port is mongod's default, so `./start` and `./stop` first check
that whatever is listening on `MONGO_PORT` has *this* directory's dbpath, and
refuse otherwise — nobody wants a benchmark script shutting down a server
somebody else is using. To point the harness at an existing instance and an
already-loaded collection:

```bash
export ALLOW_FOREIGN_MONGOD=1 MONGO_PORT=27017 MONGO_COLL=my_existing_hits
./check && sed -n '37p' queries.sql | ./query
```

`./query` rebinds Q10's `$lookup.from` to `$MONGO_COLL`, so the self-join
reads the collection under test rather than whatever is named `hits`.

## The collection

```js
db.createCollection("hits", {
    timeseries: {
        timeField: "EventTime",
        metaField: "CounterID",
        bucketMaxSpanSeconds: 86400,
        bucketRoundingSeconds: 86400
    }
})
```

**`CounterID` as the metaField.** It is the series identifier, and the only
equality-filtered column in the whole benchmark — Q37–Q43 all begin
`CounterID = 62`, which becomes a `meta` equality that prunes buckets. Its
cardinality also lands in the right band: ~6,500 values over 100M rows, where
`UserID` or `WatchID` would shatter the data into tiny buckets and
`SearchEngineID` would prune nothing. The TSV is sorted by `CounterID`, so
ingestion keeps very few buckets open at a time.

**One-day buckets.** The constraint that closes a bucket here is
`timeseriesBucketMaxSize` (128 kB, measured against the *compressed* bucket),
not the 1,000-measurement cap and not the span: measurements average ~2.2 kB
and compress about 7x columnar, so a few hundred fit. By one day the buckets
are already size-closed, so a longer span packs no better, while one-hour
spans truncate at hour boundaries and cost ~43% more buckets and ~85% more
storage for this data.

## Notes

- **The dataset is 99,997,497 rows.** It is universally called 100M, and a
  completeness check written against 100,000,000 silently never passes.
- **`EJSON.parse` needs `relaxed: false`.** In relaxed mode it decodes a
  `$numberLong` into a JavaScript double, so the three 64-bit literals in the
  queries (Q20 `UserID`, Q41 `RefererHash`, Q42 `URLHash`) round past 2^53 and
  match nothing — `435090932899640449` is looked up as `...450`. `./query`
  parses and prints canonically for this reason, which is also why its output
  is in canonical Extended JSON.
- **The planner is left at its defaults.** `../mongodb/start` enables
  `internalQueryPlannerGenerateCoveredWholeIndexScans`; this directory does
  not, so the numbers describe an out-of-the-box server. Use
  `MONGOD_SET_PARAMETERS` to A/B it.
- `queries.sql` holds one aggregation pipeline per line in Extended JSON, in
  the same order as the SQL in `../clickhouse/queries.sql`.
