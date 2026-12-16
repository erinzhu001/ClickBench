# Shared configuration for the mongodb-timeseries benchmark scripts.
# Sourced (not executed) by install/start/stop/check/create/load/query/data-size.
#
# Everything is overridable from the environment; with nothing set, a fresh
# workstation gets a self-contained run inside this directory.
#
#   MONGO_BIN      Path to the mongod binary, or to a directory containing it.
#                  Unset -> probe the usual locations of a local server build.
#   MONGO_PORT     Port mongod listens on. Default 27017 (mongod's own default).
#   MONGO_DBPATH   --dbpath. Default ./data, i.e. inside this directory.
#   MONGO_LOGPATH  --logpath. Default ./mongod.log.
#   MONGO_DB       Database name. Default "test".
#   MONGO_COLL     Collection name. Default "hits".
#   MONGO_WIREDTIGER_CACHE_GB  --wiredTigerCacheSizeGB. Unset -> mongod default
#                  (50% of RAM - 1GB).

MONGO_PORT="${MONGO_PORT:-27017}"
MONGO_DBPATH="${MONGO_DBPATH:-$PWD/data}"
MONGO_LOGPATH="${MONGO_LOGPATH:-$PWD/mongod.log}"
MONGO_DB="${MONGO_DB:-test}"
MONGO_COLL="${MONGO_COLL:-hits}"
MONGO_URI="mongodb://127.0.0.1:${MONGO_PORT}/${MONGO_DB}?directConnection=true"

# The timeseries collection definition. One day of data per bucket, keyed by
# CounterID. See README.md for why these values.
TS_TIME_FIELD="EventTime"
TS_META_FIELD="CounterID"
TS_BUCKET_SPAN_SECONDS=86400

# hits.tsv is 99,997,497 rows, not the 100,000,000 the dataset is nicknamed
# after. Overridable so a smaller slice can be loaded for a smoke test.
EXPECTED_ROWS="${EXPECTED_ROWS:-99997497}"

# Resolve the mongod binary. Prints its path; exits non-zero with an
# explanation if there is nothing to run.
resolve_mongod() {
    local candidate

    if [ -n "${MONGO_BIN:-}" ]; then
        if [ -d "$MONGO_BIN" ]; then
            candidate="$MONGO_BIN/mongod"
        else
            candidate="$MONGO_BIN"
        fi
        if [ ! -x "$candidate" ]; then
            echo "MONGO_BIN=$MONGO_BIN does not point at an executable mongod" >&2
            return 1
        fi
        echo "$candidate"
        return 0
    fi

    # No MONGO_BIN: probe where a local build normally lands. Bazel first
    # (the current build system), then the SCons install tree, then a mongod
    # already on PATH.
    for candidate in \
        "$HOME/mongo/bazel-bin/src/mongo/db/mongod" \
        "$HOME/mongo/build/install/bin/mongod" \
        "$(command -v mongod 2>/dev/null)"
    do
        if [ -n "$candidate" ] && [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done

    cat >&2 <<'EOF'
No mongod found.

This benchmark runs against a local server build rather than a packaged
release, so point it at your build:

    export MONGO_BIN=~/mongo/bazel-bin/src/mongo/db/mongod

MONGO_BIN may be the binary itself or the directory holding it. Without it,
these locations are probed:

    ~/mongo/bazel-bin/src/mongo/db/mongod   (bazel)
    ~/mongo/build/install/bin/mongod        (scons install tree)
    whatever `mongod` resolves to on PATH
EOF
    return 1
}

# Print the dbpath of the mongod currently answering on MONGO_PORT, or
# nothing if no server is reachable there.
running_dbpath() {
    mongosh --quiet "$MONGO_URI" --eval \
        'print(db.adminCommand({getCmdLineOpts: 1}).parsed.storage.dbPath)' \
        2>/dev/null || true
}

# Refuse to start or stop a mongod that isn't the one this directory owns —
# the default port is 27017, so without this a stray ./stop would take down
# an unrelated server someone else is using. Set ALLOW_FOREIGN_MONGOD=1 to
# deliberately drive an existing instance (e.g. to query a collection that is
# already loaded elsewhere).
assert_not_foreign() {
    local running
    [ "${ALLOW_FOREIGN_MONGOD:-0}" = 1 ] && return 0

    running=$(running_dbpath)
    [ -z "$running" ] && return 0
    [ "$running" = "$MONGO_DBPATH" ] && return 0

    cat >&2 <<EOF
A mongod is already listening on port $MONGO_PORT, but its dbpath is

    $running

which is not this benchmark's dbpath

    $MONGO_DBPATH

Refusing to touch a server this directory does not own. Either pick a free
port (MONGO_PORT=27018 ./start), or set ALLOW_FOREIGN_MONGOD=1 if driving
that server is what you meant.
EOF
    return 1
}
