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
| the dataset | `ls -lh hits.tsv` | `benchmark.sh` downloads it; or `../lib/download-hits-tsv .` |
| free disk on the dbpath volume | `df -h .` | need **~30 GB** for the data plus **~75 GB** for `hits.tsv` |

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
every first try. Everything goes to `~/log.txt`: load time, data size, the 43
`[t1,t2,t3],` timing lines, and the startup and concurrent-QPS figures. The
per-try timings are also written to `result.csv` in this directory.

Watch it: `tail -f ~/log.txt`.

When it finishes, run the §4 checkpoints, then build the results file (§6).

---

## 2. Step by step

Preferred while iterating, because each step is separately checkable.

```bash
cd mongodb-timeseries
export MONGO_BIN=~/mongo/bazel-bin/src/mongo/db/mongod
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
../lib/download-hits-tsv .      # leaves ./hits.tsv (~75 GB); skip if it is already there
time ./load
```

Creates the timeseries collection and imports. Expect **30–60 minutes** on an
opt build for 99,997,497 rows at ~60k docs/s.

`./load` checks two things and fails the step if either is wrong:

- the row count, taken from `mongoimport`'s own "N document(s) imported
  successfully" line (no query against the collection, so it adds nothing to
  the measured Load time): exactly 99,997,497 imported and 0 failed;
- the only index is `CounterID_1_EventTime_1`. If anything else appears,
  something created a secondary index and the run no longer measures what it
  is supposed to.

The dataset is **99,997,497 rows**, not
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

The scripts default to mongod's own default port. If something else is
running there:

```bash
export MONGO_PORT=27018
```

Everything else is unchanged, and `./stop` shuts down whatever is on
`MONGO_PORT`, so set it the same way for every step.

Running a second mongod alongside a first on a shared box: cap the cache, or
the two will each claim half of RAM and fight.

```bash
export MONGO_WIREDTIGER_CACHE_GB=1
```

---

## 4. Checkpoints

Confirm these before trusting any number.

```bash
mongosh --quiet "mongodb://127.0.0.1:${MONGO_PORT:-27017}/test?directConnection=true" --eval '
print("rows:    " + db.hits.countDocuments({}));
print("indexes: " + db.hits.getIndexes().map(i => i.name).join(", "));
const o = db.getCollectionInfos({name: "hits"})[0].options.timeseries;
print("ts:      " + JSON.stringify(o));
'
```

Expected:

```
rows:    99997497
indexes: CounterID_1_EventTime_1
ts:      {"timeField":"EventTime","metaField":"CounterID","bucketRoundingSeconds":86400,"bucketMaxSpanSeconds":86400,"fixedBucketing":true}
```

The planner is left at its defaults: `../mongodb/start` turns on
`internalQueryPlannerGenerateCoveredWholeIndexScans`, this directory does not,
so the numbers describe an out-of-the-box planner.

---

## 5. Troubleshooting

**`No mongod found.`** — `export MONGO_BIN=/path/to/mongod`. It accepts the
binary or the directory containing it.

**`mongod` fails to start because the port is in use** — another server is
on 27017. Use `MONGO_PORT=27018` (§3).

**`Collection 'hits' already exists`** — `./create` won't silently destroy
data. `FORCE_RECREATE=1 ./load` to drop and reload.

**`import incomplete`** — the import died partway or rows failed. The
collection is incomplete; reload with `FORCE_RECREATE=1`. Any timing taken against a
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

## 6. Results file

```bash
./make-result ~/log.txt                 # machine type is read from the EC2 metadata service
./make-result ~/log.txt c6a.4xlarge 20261217    # or give the machine and the UTC date of the run
```

This writes `results/YYYYMMDD/<machine>.json` from the log and `template.json`,
the same fields the CI pipeline extracts: load time, data size, the 43 query
rows, concurrent QPS, startup time. It refuses to write a file if the log has
no load time, a data size under 5 GB, or anything other than 43 query lines.
Check the result with `python3 ../validate-results.py ..` from this directory,
and file it under the machine type the run actually used: numbers from a
different instance must not be submitted as `c6a.4xlarge`.

---

## 7. Teardown

```bash
./stop
rm -rf data mongod.log          # ~25 GB
```

`data/`, `*.log` and `hits.tsv*` are gitignored, so none of this is at risk of
being committed.
