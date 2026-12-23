#!/usr/bin/env bash
# End-to-end smoke test of the docker compose stack.
# Written by Claude, checked by human.
#
# Starts a separate test stack (own project, image tag, ports, database and watch
# folder, so a running stack on the same machine is not touched), puts one image
# into the watch folder and checks that it flows through every service:
#   ML pipeline -> pipeline -> database -> daily analysis -> move images, and the
#   dashboard is up.
# The test stack is removed at the end, also when a check fails.
#
# Usage (from the sentinel-rat directory, next to the other sentinel-rat repos):
#   ./smoke_test.sh          # build, test, clean up
#   ./smoke_test.sh --keep   # keep the test stack running afterwards, for debugging
#   ./smoke_test.sh --editable ../sentinel-rat-dashboard
#       # the pipeline, daily-analysis and move-images services use the dashboard
#       # package of this checkout (its current working tree) instead of the one
#       # installed in the pipeline image from GitHub, e.g. to test with unmerged
#       # dashboard changes
#
# The ML pipeline runs its real default models. They are downloaded on the first run
# (about 1 GB) and kept for the next ones, in ../sentinel-rat-models if it exists, else
# in .smoke_test_models; set SMOKE_MODELS_FOLDER for another folder (absolute path).
#
# Host ports can be changed with SMOKE_POSTGRES_PORT, SMOKE_ML_PIPELINE_PORT,
# SMOKE_PIPELINE_PORT and SMOKE_DASHBOARD_PORT, if the defaults are taken.

set -euo pipefail

usage() {
  echo "Usage: $0 [--keep] [--editable <path to sentinel-rat-dashboard>]" >&2
  exit 2
}

# --- check parameter values ---
KEEP=false
DASHBOARD_SRC=""
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=true ;;
    --editable)
      [ $# -ge 2 ] || usage
      if [ ! -d "$2/src/dashboard/db" ]; then
        echo "No dashboard package in '$2' (expected $2/src/dashboard)." >&2
        exit 2
      fi
      DASHBOARD_SRC=$(cd "$2/src" && pwd) # absolute, before the cd below
      shift
      ;;
    *) usage ;;
  esac
  shift
done

# --- check that we are in the sentinel-rat directory ---
cd "$(dirname "$0")"
if [ ! -f docker-compose.yml ] || [ ! -f .env.example ]; then
  echo "Run this script from the sentinel-rat directory." >&2
  exit 2
fi

# --- prepare the test stack ---
PROJECT=sentinel-rat-test
TIMEOUT=120 # seconds to wait for each result
MODELS_TIMEOUT=1800 # seconds to wait until the models are downloaded and loaded
# a photo of a mouse; not copied into this repo, as the ML repo is needed anyway
TEST_IMAGE=../sentinel-rat-ml-pipeline/tests/data/rodent.jpg
# capture time of the test image, in the file name; it must be a past day, since
# the daily analysis only aggregates days before today
IMAGE_NAME=image_20250601T120000Z.jpg
CAMERA=hd-zoo-01 # seeded by db-init

if [ ! -f "$TEST_IMAGE" ]; then
  echo "Test image $TEST_IMAGE not found, is sentinel-rat-ml-pipeline up to date?" >&2
  exit 2
fi

# keep the downloaded models between runs. ../sentinel-rat-models is not created here,
# since setup.sh links it to another folder only if it is missing or empty
MODELS_DIR=${SMOKE_MODELS_FOLDER:-}
if [ -z "$MODELS_DIR" ]; then
  MODELS_DIR="$PWD/.smoke_test_models"
  if [ -d ../sentinel-rat-models ]; then MODELS_DIR=$(cd ../sentinel-rat-models && pwd -P); fi
fi
mkdir -p "$MODELS_DIR"

# inside the repo, not /tmp: Docker Desktop only mounts folders shared with it,
# such as the home directory
WORK_DIR=$(mktemp -d "$PWD/.smoke_test.XXXXXX")
WATCH_DIR="$WORK_DIR/watched-images"
PROCESSED_DIR="$WORK_DIR/processed-images"
ENV_FILE="$WORK_DIR/test.env"
# the camera folder exists before the stack starts, like on a server
mkdir -p "$WATCH_DIR/$CAMERA" "$PROCESSED_DIR"
# readable by the user in the containers
chmod 755 "$WORK_DIR" "$WATCH_DIR" "$WATCH_DIR/$CAMERA" "$PROCESSED_DIR"

# the defaults of .env.example, then the overrides of the test stack (later wins)
cp .env.example "$ENV_FILE"
cat >> "$ENV_FILE" <<EOF

# smoke test overrides
IMAGE_TAG=test
POSTGRES_PORT=${SMOKE_POSTGRES_PORT:-15432}
ML_PIPELINE_PORT=${SMOKE_ML_PIPELINE_PORT:-18000}
PIPELINE_PORT=${SMOKE_PIPELINE_PORT:-18001}
DASHBOARD_PORT=${SMOKE_DASHBOARD_PORT:-18501}
WATCH_FOLDER_HOST=$WATCH_DIR
PROCESSED_FOLDER_HOST=$PROCESSED_DIR
MODELS_FOLDER_HOST=$MODELS_DIR
# the image can be moved right after the daily analysis
KEEP_ANALYZED_DAYS=0
# the strictest setting for moved images: the watcher sees a moved image as deleted, but
# must not delete its results
FORCE_DELETE_IMAGE_IN_DB=true
BATCH_WINDOW_SECONDS=2
# shorter than TIMEOUT: if the ML pipeline is too slow, sentinel-rat-pipeline gives up
# and logs the reason before this test fails and prints the logs
ML_TIMEOUT_SECONDS=$((TIMEOUT - 20))
EOF

# --- extract values from the environment file ---
ML_PIPELINE_PORT=$(grep '^ML_PIPELINE_PORT=' "$ENV_FILE" | tail -1 | cut -d= -f2)
DASHBOARD_PORT=$(grep '^DASHBOARD_PORT=' "$ENV_FILE" | tail -1 | cut -d= -f2)
POSTGRES_USER=$(grep '^POSTGRES_USER=' "$ENV_FILE" | tail -1 | cut -d= -f2)
POSTGRES_DB=$(grep '^POSTGRES_DB=' "$ENV_FILE" | tail -1 | cut -d= -f2)

COMPOSE_FILES=(-f docker-compose.yml)

# --- use the dashboard package of a local checkout instead of the one installed in the pipeline image ---
if [ -n "$DASHBOARD_SRC" ]; then
  # mount the dashboard package into the containers of the pipeline image; it comes
  # first on PYTHONPATH, so it is imported instead of the installed one
  OVERRIDE_FILE="$WORK_DIR/editable-dashboard.yml"
  cat > "$OVERRIDE_FILE" <<EOF
services:
  sentinel-rat-pipeline: &editable-dashboard
    volumes:
      - $DASHBOARD_SRC/dashboard:/editable/dashboard:ro
    environment:
      PYTHONPATH: /editable:/workflow/src
  daily-analysis: *editable-dashboard
  move-images: *editable-dashboard
EOF
  COMPOSE_FILES+=(-f "$OVERRIDE_FILE")
fi

# -- helper functions for docker compose and the smoke test ---
compose() {
  docker compose -p "$PROJECT" --env-file "$ENV_FILE" "${COMPOSE_FILES[@]}" "$@"
}

step() { echo; echo "==> $*"; }
pass() { echo "    ok: $*"; }

FAILED_STEP=""
fail() {
  FAILED_STEP="$*"
  echo "    FAILED: $*" >&2
  exit 1
}

cleanup() {
  local status=$?
  if [ $status -ne 0 ]; then
    echo
    echo "==> Logs of the test stack (last 40 lines per service)"
    compose logs --no-color --tail 40 2>/dev/null || true
  fi
  if $KEEP; then
    echo
    echo "Test stack kept running. Inspect it with:"
    echo "  docker compose -p $PROJECT --env-file $ENV_FILE ps"
    echo "Remove it with:"
    echo "  docker compose -p $PROJECT --env-file $ENV_FILE down -v && rm -rf $WORK_DIR"
  else
    echo
    echo "==> Removing the test stack"
    compose --profile demo down -v --remove-orphans >/dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
  fi
  echo
  if [ $status -eq 0 ]; then
    echo "SMOKE TEST PASSED"
  else
    echo "SMOKE TEST FAILED${FAILED_STEP:+: $FAILED_STEP}"
  fi
  exit $status
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# run a query in the test database, print the result without headers
sql() {
  compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "$1"
}

# wait until the query returns the expected value, or fail
wait_for_sql() {
  local description=$1 query=$2 expected=$3 result=""
  for ((i = 0; i < TIMEOUT; i += 2)); do
    result=$(sql "$query" 2>/dev/null || true)
    if [ "$result" = "$expected" ]; then
      pass "$description"
      return
    fi
    sleep 2
  done
  fail "$description (expected '$expected', got '$result' after ${TIMEOUT}s)"
}

# wait until the logs of a service contain the text, or fail
wait_for_log() {
  local description=$1 service=$2 text=$3 logs
  for ((i = 0; i < TIMEOUT; i += 2)); do
    logs=$(compose logs --no-color "$service" 2>/dev/null || true)
    if grep -qF "$text" <<< "$logs"; then
      pass "$description"
      return
    fi
    sleep 2
  done
  fail "$description ('$text' not in the logs of $service after ${TIMEOUT}s)"
}

# --- show which dashboard code is being used ---
if [ -n "$DASHBOARD_SRC" ]; then
  step "Using the dashboard package of $DASHBOARD_SRC/dashboard in sentinel-rat-pipeline, daily-analysis and move-images"
  echo "    $(git -C "$DASHBOARD_SRC" log -1 --format='%D, commit %h' 2>/dev/null || echo 'not a git checkout')"
  # only the Python files of the mounted folder count; it also holds the R code of
  # the dashboard app, which the pipeline doesn't use (in git pathspecs, * also
  # matches subfolders)
  if [ -n "$(git -C "$DASHBOARD_SRC" status --porcelain -- 'dashboard/*.py' 2>/dev/null)" ]; then
    echo "    with uncommitted changes in the Python files of src/dashboard"
  fi
  # the dashboard image is always built from the build context in docker-compose.yml
  if [ "$DASHBOARD_SRC" != "$(cd ../sentinel-rat-dashboard/src 2>/dev/null && pwd)" ]; then
    echo "    note: the dashboard, db-init and load-sample-data services still use"
    echo "    ../sentinel-rat-dashboard, the build context in docker-compose.yml"
  fi
fi

# --- start the test stack and check that all services are up ---
step "Starting the test stack '$PROJECT' (building images with tag 'test')"
compose up --build --wait --wait-timeout 300 ||
  fail "a service did not start or is unhealthy, see the logs below"
pass "all services started"

# the service is healthy before it has models: load them now, since the download can
# take longer than the pipeline waits for the results of an image
step "Loading the models of the ML pipeline (the first run downloads them to $MODELS_DIR)"
SESSION=$(curl -sS --fail-with-body --max-time "$MODELS_TIMEOUT" \
  "http://localhost:$ML_PIPELINE_PORT/api/v1/session") ||
  fail "the ML pipeline could not load its models: $SESSION"
pass "models loaded"

step "Adding a test image to the watch folder"
cp "$TEST_IMAGE" "$WATCH_DIR/$CAMERA/$IMAGE_NAME"
chmod 644 "$WATCH_DIR/$CAMERA/$IMAGE_NAME"
pass "$CAMERA/$IMAGE_NAME"

step "Checking that the pipeline stored the image and the ML pipeline's results"
wait_for_sql "image stored for camera $CAMERA" \
  "SELECT count(*) FROM image_capture i JOIN camera c ON c.id = i.camera_id
   WHERE i.image_path = '$CAMERA/$IMAGE_NAME' AND c.name = '$CAMERA'" "1"
# only checks that hold for any model: which species and confidences the models return
# for the photo may change with their version
wait_for_sql "at least one animal detected" \
  "SELECT count(*) > 0 FROM object_detection WHERE detected_class = 'animal'" "t"
wait_for_sql "at least one species candidate, only for animals" \
  "SELECT count(*) > 0 AND bool_and(d.detected_class = 'animal')
   FROM species_classification s JOIN object_detection d ON d.id = s.object_detection_id" "t"
echo "    stored results (detection, confidence, species candidate, confidence):"
sql "SELECT d.detected_class, round(d.confidence::numeric, 2),
       coalesce(t.common_name, concat_ws(' ', t.genus, t.species)), round(s.confidence::numeric, 2)
     FROM object_detection d
     LEFT JOIN species_classification s ON s.object_detection_id = d.id
     LEFT JOIN taxonomy t ON t.id = s.taxonomy_id
     ORDER BY d.confidence DESC, d.id, s.confidence DESC" | sed 's/^/      /'

step "Running the daily analysis"
compose run --rm daily-analysis --once || fail "daily analysis exited with an error"
pass "daily analysis exited with 0"
# the scheduler of the stack may have aggregated the image first; either way, each
# species that is the most confident candidate of a detection must have one event in a
# day with 1 analyzed image, with the number and average confidence of its detections
EXPECTED_EVENTS=$(sql "
  SELECT string_agg(taxonomy_id || '|1|' || n || '|' || confidence || '|1', ';' ORDER BY taxonomy_id)
  FROM (
    SELECT taxonomy_id, count(*) AS n, round(avg(confidence)::numeric, 4) AS confidence
    FROM (
      SELECT DISTINCT ON (object_detection_id) taxonomy_id, confidence
      FROM species_classification ORDER BY object_detection_id, confidence DESC
    ) AS top_candidate
    GROUP BY taxonomy_id
  ) AS species")
[ -n "$EXPECTED_EVENTS" ] || fail "no species candidates to compare the daily results with"
wait_for_sql "daily results match the stored species (taxonomy id|events|max_n|confidence|images)" \
  "SELECT string_agg(r.taxonomy_id || '|' || r.event_count || '|' || e.max_n || '|'
          || round(e.avg_confidence::numeric, 4) || '|' || d.image_count, ';'
          ORDER BY r.taxonomy_id)
   FROM daily_analysis_result r
   JOIN analysis_day d ON d.id = r.analysis_day_id
   JOIN event e ON e.analysis_day_id = r.analysis_day_id
     AND e.det_model_id = r.det_model_id AND e.taxonomy_id = r.taxonomy_id" \
  "$EXPECTED_EVENTS"
wait_for_sql "image marked as analyzed" \
  "SELECT count(*) FROM image_capture WHERE analyzed_at IS NOT NULL" "1"

step "Moving the image out of the watch folder"

WATCHED_IMAGE="$WATCH_DIR/$CAMERA/$IMAGE_NAME"
PROCESSED_IMAGE="$PROCESSED_DIR/$CAMERA/$IMAGE_NAME"
# the path of the moved image inside the containers, as stored in the database
STORED_PATH="/data/processed/$CAMERA/$IMAGE_NAME"

# number of detections before the move, to compare with later
DETECTIONS=$(sql "SELECT count(*) FROM object_detection")

# 1. move the image
compose run --rm move-images --once || fail "move-images exited with an error"
pass "move-images exited with 0"

# 2. the file is gone from the watch folder, and unchanged in the processed folder
[ ! -e "$WATCHED_IMAGE" ] || fail "the image is still in the watch folder"

cmp "$TEST_IMAGE" "$PROCESSED_IMAGE" ||
  fail "the image is not in the processed folder, or was changed"

pass "image moved to the same sub-folder of the processed folder"

# 3. the database has the new status and path
wait_for_sql "image marked as moved, with its new path" \
  "SELECT file_status || '|' || stored_path FROM image_capture
   WHERE image_path = '$CAMERA/$IMAGE_NAME'" \
  "moved|$STORED_PATH"

# 4. the watcher sees the move as a deletion, but must keep the detections
wait_for_log "watcher noticed that the image left the watch folder" \
  sentinel-rat-pipeline "Delete issued for $CAMERA/$IMAGE_NAME"

wait_for_sql "detections of the moved image kept" \
  "SELECT count(*) FROM object_detection d
   JOIN image_capture i ON i.id = d.image_capture_id
   WHERE i.file_status = 'moved'" \
  "$DETECTIONS"

# 5. the dashboard can read the file at its new path
compose exec -T sentinel-rat-dashboard test -r "$STORED_PATH" ||
  fail "the dashboard can't read the moved image"

pass "dashboard can read the moved image"

step "Checking that the dashboard responds"
for ((i = 0; i < TIMEOUT; i += 2)); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$DASHBOARD_PORT/" || true)
  [ "$code" = "200" ] && break
  sleep 2
done
[ "$code" = "200" ] || fail "dashboard on port $DASHBOARD_PORT (HTTP $code after ${TIMEOUT}s)"
pass "dashboard answers with HTTP 200 on port $DASHBOARD_PORT"
