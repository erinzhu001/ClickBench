# Running the mongodb-timeseries workload

Operational instructions. For what the benchmark *is* and why the collection
is shaped the way it is, see [README.md](README.md).

---

## 0. Prerequisites

| need | check | if missing |
|---|---|---|
| a mongod you built | `~/mongo/bazel-bin/src/mongo/db/mongod --version` | `cd ~/mongo && bazel build --config=opt install-mongod` |
| mongosh | `mongosh --version` | `./install` will apt-install it |
| mongoimport | `mongoimport --version` | `./install` will apt-install it |
| the dataset | `ls -lh /var/tmp/hits.tsv.gz` | `../lib/download-hits-tsv` |
| free disk on the dbpath volume | `df -h .` | need **~30 GB** |

Use an **optimized build**. A debug/fastbuild mongod ingests at roughly 840
docs/s against the opt build's ~60k docs/s — the difference between a
30-minute load and a month.

---

## 1. The whole run, unattended

```bash
cd mongodb-timeseries
export MONGO_BIN=~/mongo/bazel-bin/src/mongo/db/mongod
chmod +x benchmark.sh
tmux                                    # it runs for hours; don't lose it to a dropped ssh
./benchmark.sh > ~/log.txt 2>&1
```

This downloads `hits.tsv` if absent, installs client tools, starts mongod,
loads, then runs all 43 queries three times each with a cold restart before
every first try. Ingestion time and data size go to `~/log.txt`; per-query
timings go to `result.json`.

Watch it: `tail -f ~/log.txt`.

---

## 2. Step by step

Preferred while iterating, because each step is separately checkable.

```bash
cd mongodb-timeseries
export MONGO_BIN=~/mongo/bazel-bin/src/mongo/db/mongod
export HITS_TSV_GZ=/var/tmp/hits.tsv.gz      # stream from the .gz
```

### 2a. Verify the environment

```bash
./install
```

Prints the resolved mongod, mongosh and mongoimport paths with versions, plus
the dbpath and port it will use. **Read this output** — it is the record of
which build the numbers describe. Installs no server.

### 2b. Start mongod

```bash
./start && ./check && echo up
```

Launches `$MONGO_BIN` with `--dbpath ./data --port 27017`, waits for it to
answer, exits 0. Idempotent: a second `./start` against the same dbpath is a
no-op.

### 2c. Load

```bash
time ./load
```

Creates the timeseries collection and imports. Expect **30–60 minutes** on an
opt build for 99,997,497 rows at ~60k docs/s.

It finishes by printing bucket count, storage bytes and the index list. The
index list must read exactly:

```
indexes:         CounterID_1_EventTime_1
```

If anything else appears, something created a secondary index and the run no
longer measures what it is supposed to.

A row-count mismatch fails the step. The dataset is **99,997,497 rows**, not
100,000,000 — do not "fix" the expected count upward.

### 2d. Run queries

One query, by line number (line N is QN):

```bash
sed -n '37p' queries.sql | ./query          # result on stdout, seconds on stderr
```

All 43, with timings:

```bash
n=0
while IFS= read -r q; do
    n=$((n+1))
    t=$(printf '%s' "$q" | ./query 2>&1 >/dev/null | tail -1)
    printf 'Q%-3s %ss\n' "$n" "$t"
done < queries.sql
```

### 2e. Stop

```bash
./stop
```

---

## 3. On a machine where port 27017 is taken

The scripts default to mongod's own default port, and refuse to start or stop
a server whose dbpath isn't this directory's. If something else is running:

```bash
export MONGO_PORT=27018
```

Everything else is unchanged. To check what is already there:

```bash
mongosh --quiet "mongodb://127.0.0.1:27017/test?directConnection=true" \
    --eval 'print(db.adminCommand({getCmdLineOpts: 1}).parsed.storage.dbPath)'
```

Running a second mongod alongside a first on a shared box: cap the cache, or
the two will each claim half of RAM and fight.

```bash
export MONGO_WIREDTIGER_CACHE_GB=1
```

---

## 4. Against a collection that is already loaded

To skip the load and query an existing instance, including a collection under
a different name:

```bash
export ALLOW_FOREIGN_MONGOD=1 MONGO_PORT=27017 MONGO_COLL=hits_ts_1d
./check && sed -n '37p' queries.sql | ./query
```

`ALLOW_FOREIGN_MONGOD=1` disables the ownership guard, so `./stop` will then
shut that server down. Don't run `./stop` unless you mean it.

Note that a collection loaded elsewhere probably carries secondary indexes,
which is precisely what this benchmark is defined to exclude. Check first:

```bash
mongosh --quiet "mongodb://127.0.0.1:27017/test?directConnection=true" \
    --eval 'db.hits_ts_1d.getIndexes().forEach(i => print(i.name))'
```

---

## 5. Smoke test before committing to a full load

A full load is an hour you don't want to spend on a typo. Take a slice:

```bash
zcat /var/tmp/hits.tsv.gz | head -100000 | gzip -1 > ~/hits_100k.tsv.gz

export MONGO_PORT=27018 MONGO_WIREDTIGER_CACHE_GB=1
export HITS_TSV_GZ=~/hits_100k.tsv.gz EXPECTED_ROWS=100000
./install && ./start && ./load
```

Then run all 43 as in §2d. Expect **43/43 to succeed in a few seconds each**.

Many will return `[]`, and that is correct: the head of the TSV is sorted by
CounterID, so a 100k slice holds only CounterIDs 17/20/38 on a single day. It
contains no CounterID 62 (Q37–Q43), no `google` URLs (Q21/Q22/Q24), and none
of the specific 64-bit IDs (Q20/Q41/Q42). Q28/Q29 filter on `c > 100000`,
which no group can reach in a 100k-row slice. **Failures are what matter, not
empties.**

Tear down afterwards so the slice isn't mistaken for the real thing:

```bash
./stop && rm -rf data mongod.log
```

---

## 6. Checkpoints

Confirm these before trusting any number.

```bash
mongosh --quiet "mongodb://127.0.0.1:${MONGO_PORT:-27017}/test?directConnection=true" --eval '
print("rows:    " + db.hits.countDocuments({}));
print("indexes: " + db.hits.getIndexes().map(i => i.name).join(", "));
const o = db.getCollectionInfos({name: "hits"})[0].options.timeseries;
print("ts:      " + JSON.stringify(o));
print("knob:    " + db.adminCommand({getParameter: 1,
    internalQueryPlannerGenerateCoveredWholeIndexScans: 1})
    .internalQueryPlannerGenerateCoveredWholeIndexScans);
'
```

Expected:

```
rows:    99997497
indexes: CounterID_1_EventTime_1
ts:      {"timeField":"EventTime","metaField":"CounterID","bucketRoundingSeconds":86400,"bucketMaxSpanSeconds":86400,"fixedBucketing":true}
knob:    false
```

`knob: false` is the intended default here. `../mongodb/start` turns it on;
this directory does not, so the numbers describe an out-of-the-box planner.
To A/B it:

```bash
MONGOD_SET_PARAMETERS='internalQueryPlannerGenerateCoveredWholeIndexScans=true' ./start
```

---

## 7. Troubleshooting

**`No mongod found.`** — `export MONGO_BIN=/path/to/mongod`. It accepts the
binary or the directory containing it.

**`A mongod is already listening on port 27017, but its dbpath is ...`** — the
ownership guard. Use `MONGO_PORT=27018`, or `ALLOW_FOREIGN_MONGOD=1` if
driving that server is deliberate.

**`Collection 'hits' already exists`** — `./create` won't silently destroy
data. `FORCE_RECREATE=1 ./load` to drop and reload.

**`row count mismatch`** — the import died partway. The collection is
incomplete; reload with `FORCE_RECREATE=1`. Any timing taken against a
partially loaded collection is void, not merely noisy.

**mongod won't start** — `tail -60 mongod.log`. Usual causes: dbpath still
locked by a process that didn't exit, or the disk is full.

**Load is crawling** — confirm you're on an opt build: `./install` prints the
version banner, and a debug build says so.

**A query returns `[]` on the full dataset** — on 100M rows Q20/Q41/Q42 should
return data. If they don't, check that `./query` still passes
`{relaxed: false}` to `EJSON.parse`; relaxed mode rounds their 64-bit literals
past 2^53 and they match nothing.

---

## 8. Teardown

```bash
./stop
rm -rf data mongod.log          # ~25 GB
```

`data/`, `*.log` and `hits.tsv*` are gitignored, so none of this is at risk of
being committed.
