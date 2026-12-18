# Sentinel Rat

Work in progress...

## Overview

Orchestration repository for the SENTINEL-RAT project.

General purpose: Rodent and predator (peacock / snake) detection from RGB and thermal cameras for leptospirosis risk in Sri Lanka.

## Version

| Version | Date | Notes |
|---------|------|------|
| 0.0.1 | 2026-07-30 | Initial version with scaffolded code for all components. |

## Developers
- Tuyen Le, ssc@iwr.uni-heidelberg.de

## Components

- `database` — PostgreSQL 17 with PostGIS extension. Located in the same repository with `dashboard`.
- `ml-pipeline` — FastAPI microservice for animal detection and species classification. Located in [sentinel-rat-ml-pipeline](https://github.com/ssciwr/sentinel-rat-ml-pipeline) repository.
- `pipeline` — Orchestration service for processing images and storing results in the database. Located in [sentinel-rat-pipeline](https://github.com/ssciwr/sentinel-rat-pipeline) repository.
- `dashboard` — R Shiny app for displaying analysis results. Located in [sentinel-rat-dashboard](https://github.com/ssciwr/sentinel-rat-dashboard) repository.

## General workflow

1. Place images in the `watch folder`.
2. The watcher of `pipeline` detects new images and triggers the `ml-pipeline`.
3. The `ml-pipeline` analyzes the image and returns the results (if there are animals detected and what species they are with corresponding amount and confidence scores).
4. The `pipeline` persists the results in the database.
5. The `dashboard` displays the results retrieved from the database.

## Quick Start (Docker Compose)

No local Python, R, or conda installation is required. Everything runs inside Docker containers.

### Step 1: Setup the environment

Clone the repository and run the setup script `setup.sh` from the `sentinel-rat` directory to initialize the environment with the paths of the watch folder and, optionally, of the folder for the models of the ML pipeline.

**Note**: both paths must be absolute paths or relative paths from the `sentinel-rat` directory.

```bash
git clone https://github.com/ssciwr/sentinel-rat.git
cd sentinel-rat
./setup.sh /path/to/your/watch/folder /path/to/your/models/folder
```

The setup script will:

* create the models folder if it doesn't exist, and link `../sentinel-rat-models` to it (without a second path, `../sentinel-rat-models` is a normal folder)
* ask for the password of the first dashboard user (`admin`), at least 12 characters; if `.env` already has one, press Enter to keep it
* clone other repositories (ML pipeline, dashboard, and orchestration pipeline)
* create a `.env` inside `sentinel-rat` folder file with the `WATCH_FOLDER_HOST` pointing to the given path, the `MODELS_FOLDER_HOST` and the `DASHBOARD_PASSWORD`
    * This is a Docker Compose config file with key-value pairs for environment variables
    * You can edit `.env` later if you want to change ports or the watch folder path

### Step 2: Start all services

Run Docker command from the `sentinel-rat` directory:

```bash
docker compose up --build
```

Docker Compose will:
1. Start PostgreSQL 17 and wait for it to be healthy
2. Run the one-shot `db-init` service, which creates the database schema and loads the required **seed data** (reference data such as cameras and taxonomy, and the first dashboard user, from `seed_db.py`), then exits
3. Start the `sentinel-rat-dashboard`, `sentinel-rat-ml-pipeline`, `sentinel-rat-pipeline` and `daily-analysis` services (they wait for `db-init` to finish so the schema and seed data exist first)
4. The `sentinel-rat-pipeline` service will start watching the watch folder for new images
5. The `daily-analysis` service groups the detections of each past day (from `ANALYSIS_TIME` to `ANALYSIS_TIME`, by default noon to noon, so that a whole night falls into one day) into **events** (images of a species at most `EVENT_GAP_SECONDS` apart, see below), and stores them in the `analysis_day`, `event` and `daily_analysis_result` tables, every day at `ANALYSIS_TIME` in the timezone `ANALYSIS_TZ` (see below). A day is named after the date it starts on: with the defaults, day `2026-12-10` covers the images captured from 2026-12-10 12:00 to 2026-12-11 12:00, and is aggregated by the run at noon on 2026-12-11 (see the README of `sentinel-rat-pipeline` for more examples)

> [!NOTE]
> The images of each camera are stored in a sub-folder of the watch folder named after the camera (e.g. `watched-images/hd-zoo-01/...jpg` → camera `hd-zoo-01`). The watcher resolves the camera of each image as follows:
> - image in a sub-folder: the camera named after the sub-folder, else the `device_id` in the image's EXIF `ImageDescription`;
> - image directly in the watch folder: the `device_id` in the image's EXIF `ImageDescription`, else `DEFAULT_CAMERA_NAME` (default `hd-zoo-01`).
>
> That camera must exist in the database (`hd-zoo-01` is created by the seed data), otherwise persistence of the image is skipped.

### Optional: load sample (demo) data

The seed data above is the minimum the system needs to run. To additionally load **illustrative sample data** (e.g. example image captures) so the dashboard has something to display, enable the `demo` profile:

```bash
docker compose --profile demo up load-sample-data
```

This runs the one-shot `load-sample-data` service (defined in `sample_data.py`), which loads demo rows after `db-init` has completed, then exits. It is safe to re-run — it skips rows that already exist. A normal `docker compose up` does **not** load this data, so it never ends up in a real deployment.

### Optional: run the daily analysis by hand

The `daily-analysis` service runs on its own every day. To run it once by hand, e.g. after a downtime or to rebuild a day:

```bash
# aggregate all past days that have images not aggregated yet
docker compose run --rm daily-analysis --once
# aggregate one day: with the defaults, 2026-10-01 12:00 to 2026-10-02 12:00 (in
# ANALYSIS_TZ); --recompute rebuilds it from all its images
docker compose run --rm daily-analysis --date 2026-10-01 --recompute
# rebuild all past days with the thresholds and event settings in .env; run
# `docker compose up -d` first, so that the running services use them as well
docker compose run --rm daily-analysis --recompute-all
```

Without Docker Compose, use `docker run` with the pipeline image on the network of the stack:

```bash
docker run --rm --network sentinel-rat_sentinel-rat-net \
  -e DATABASE_URL=postgresql+psycopg://sentinel_user:sentinel_pass@db:5432/sentinel_db \
  -e ANALYSIS_TZ=Europe/Berlin \
  sentinel-rat-pipeline:local python -m sentinel_rat_pipeline.daily_analysis --once
```

### Step 3: View results

> [!IMPORTANT]
> * One might need to run the one-time daily analysis service after all the services are available to fill the daily analysis results in the database. 
>    * The daily analysis service does run once at the start up but if images are processing by ML pipeline at the moment, there might be no detection or classification results to aggregate, hence emtpy daily analysis.
>    * `docker compose run --rm daily-analysis --once`
> * Until the [dashboard#34](https://github.com/ssciwr/sentinel-rat-dashboard/issues/34) issue is resolved, one need to restart the dashboard manually after running the one-time daily analysis service
>     * `docker compose restart sentinel-rat-dashboard`

- **Dashboard**: open `http://localhost:8501` (or the port set in `.env`).
    - If the docker is running on a server, then run `ssh -L 8501:localhost:8501 <user>@<server>` on local PC to create an ssh tunnel first 
- **ML pipeline**: open `http://localhost:8000/docs` (or the port set in `.env`) to see the FastAPI Swagger UI
- **Service health**: `docker compose ps` shows `(healthy)` or `(unhealthy)` for each running service:

  | Service | Healthy while |
  |---------|---------------|
  | `db` | PostgreSQL accepts connections |
  | `sentinel-rat-ml-pipeline` | its `/health` endpoint answers |
  | `sentinel-rat-pipeline` | the watcher of the watch folder runs |
  | `daily-analysis` | the last daily analysis succeeded (see its logs if not) |
  | `sentinel-rat-dashboard` | the app answers on its port |

  A service that crashes is restarted automatically, also after a reboot of the server (if Docker starts at boot), unless it was stopped with `docker compose stop`. A service that runs but is unhealthy is not restarted; check its logs with `docker compose logs <service>`. Docker keeps at most 50 MB of logs per service.

### Step 4: Stop the stack

Press `Ctrl+C` in the terminal where Docker Compose is running, then:

```bash
docker compose down
```

**Note**: use `docker compose down -v` to remove volumes (including the database) if you want a fresh start the next time you run `docker compose up --build`.

## Environment variables

See `.env.example`. Key variables:

- `IMAGE_TAG` (tag of the images built from `sentinel-rat-ml-pipeline`, `sentinel-rat-pipeline` and `sentinel-rat-dashboard`, default `local`; set another tag for a second stack on the same machine, e.g. a test stack, so that its builds don't replace the images of this one)
- `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`, `POSTGRES_HOST`, `POSTGRES_PORT`
- `ML_PIPELINE_PORT`
- `PIPELINE_PORT`
- `WATCH_FOLDER_DOCKER` (watch folder path inside the Docker container)
- `WATCH_FOLDER_HOST` (watch folder path on the host machine)
- `MODELS_FOLDER_HOST` (folder on the host machine for the models of the ML pipeline, mounted at `/models` in the container, default `../sentinel-rat-models`; downloaded models are kept there, also after `docker compose down -v`. Create it before the first start, otherwise Docker creates it as root)
- `DETECTOR_CONFIG`, `CLASSIFIER_CONFIG` (model config files of the ML pipeline, as paths inside the container, default: the SpeciesNet configs built into the image; use `/models/<file>.yaml` for a config file in `MODELS_FOLDER_HOST`)
- `ML_TIMEOUT_SECONDS` (seconds the pipeline waits for the results of one request to the ML pipeline, i.e. of up to `MAX_BATCH_SIZE` images, default `1800`; increase it, or decrease `MAX_BATCH_SIZE`, if the logs of `sentinel-rat-pipeline` show a timeout)
- `DEFAULT_CAMERA_NAME` (camera of images directly in the watch folder without a `device_id` in their metadata, default `hd-zoo-01`)
- `DASHBOARD_PORT`
- `DASHBOARD_USER`, `DASHBOARD_PASSWORD` (login of the first dashboard user, created at startup if it doesn't exist yet; username default `admin`, letters and numbers only; password at least 12 characters, set by `setup.sh`; no user is created if it is empty. Changing the password here later doesn't change it in the database)
- `DATABASE_URL`
- `ANALYSIS_TZ` (timezone in which a day of the daily analysis starts and ends, default `Europe/Berlin`)
- `ANALYSIS_TIME` (local time at which the daily analysis runs every day, default `12:00`; each run covers the day since the previous run, so it is also when a day starts and ends; passed to both the dashboard and the daily analysis)
- `DET_CONF_THRESHOLD`, `CLAS_CONF_THRESHOLD` (results of all detection and classification models below these confidence thresholds are left out of the daily analysis, `0` to `1`, default `0`, which keeps all results)
- `EVENT_GAP_SECONDS` (images of a species at most this many seconds apart belong to the same event of the daily analysis, default `1800`, 30 minutes) and `SINGLE_IMAGE_EVENT_LENGTH_SECONDS` (duration of an event whose images were all taken at the same time, e.g. an event of one image, default `30`); passed to both the dashboard and the daily analysis, which refuses to start if they differ. After changing them, or the thresholds, rebuild the past days with `--recompute-all` (see above)

## What to expect

### 1. Database schema

The database is PostgreSQL with PostGIS enabled. Its schema is defined in `src/dashboard/db/data_model.py` of [sentinel-rat-dashboard](https://github.com/ssciwr/sentinel-rat-dashboard) and created by the `db-init` service. See the [data model](https://github.com/ssciwr/sentinel-rat-dashboard#data-model) in its README for all columns and relations.

| Table | Content | Written by |
|-------|---------|------------|
| `camera` | Cameras, with their current location and status | `db-init` (seed data in `seed_db.py`) |
| `camera_location_history` | Previous locations of a camera | `sentinel-rat-dashboard` |
| `ml_model` | Detection and classification models | `sentinel-rat-pipeline` |
| `taxonomy` | Species, with `is_predator` (`false` for rodents, `true` for snakes, owls, peafowl and cats, empty for others) | `db-init` (seed data in `seed_db.py`); `sentinel-rat-pipeline` |
| `image_capture` | One row per image: camera, capture time, `analyzed_at` and `file_status` | `sentinel-rat-pipeline`; `daily-analysis` sets `analyzed_at` |
| `object_detection` | Detections of an image: bounding box, class and confidence | `sentinel-rat-pipeline` |
| `species_classification` | Species of a detection, with confidence | `sentinel-rat-pipeline` |
| `detection_correction`, `classification_correction` | Corrections of detections and species made by users | `sentinel-rat-dashboard` |
| `app_user` | Dashboard users | `db-init` (first user); `sentinel-rat-dashboard` |
| `analysis_day` | One row per camera and day that was analyzed, with the confidence thresholds used and the number of analyzed images | `daily-analysis`; `sentinel-rat-dashboard` rebuilds a day when a user corrects it |
| `event` | Events: images of a species at most `EVENT_GAP_SECONDS` apart, per camera, day and detection model, with start, end, duration, number of images, MaxN (`max_n`) and average classification confidence | the same |
| `daily_analysis_result` | The events of each species per camera, day and detection model, summarized: number of events, total duration, most active and most busy event | the same |

> [!IMPORTANT]
> `db-init` creates missing tables but doesn't change existing ones. If data model is updated, recreate database (`docker compose down -v`, which deletes all data), then start the stack again and rebuild the results of all days with `docker compose run --rm daily-analysis --recompute-all`.

### 2. ML pipeline service

`sentinel-rat-ml-pipeline` detects objects in each image and classifies the species of every detected `animal`. The `pipeline` service calls it at `POST /api/v1/analyze`.

**Input**: image paths relative to the watch folder.

```json
{"image_paths": ["hd-zoo-01/image1.jpg"]}
```

**Output**: one result per image that could be read, with the models used and the detections (example values). Unreadable images are left out.

```json
{
  "results": [
    {
      "image_path": "hd-zoo-01/image1.jpg",
      "detection_model": {"name": "speciesnet-detector", "version": "v4.0.3b", "description": "..."},
      "classification_model": {"name": "speciesnet-classifier", "version": "v4.0.3a", "description": "..."},
      "detections": [
        {
          "detected_class": "animal",
          "confidence": 0.92,
          "bbox": {"x_min": 0.1, "y_min": 0.2, "x_max": 0.4, "y_max": 0.5},
          "classifications": [
            {
              "kingdom": null, "phylum": null, "class_name": null, "order": null, "family": null,
              "genus": "Rattus", "species": "rattus", "common_name": "black rat",
              "confidence": 0.87
            }
          ]
        },
        {
          "detected_class": "human",
          "confidence": 0.81,
          "bbox": {"x_min": 0.6, "y_min": 0.1, "x_max": 0.9, "y_max": 0.95},
          "classifications": []
        }
      ]
    }
  ]
}
```

- `bbox`: corners relative to the image size (0 to 1).
- `classifications`: species candidates, most likely first. If no species is confident enough, a higher level (e.g. genus or family) is returned, with `null` for the lower ones. Empty for detections other than `animal`.

The detector and classifier are set by the model config files named in `DETECTOR_CONFIG` and `CLASSIFIER_CONFIG` (see [Environment variables](#environment-variables)), by default SpeciesNet. They are loaded, and downloaded into `MODELS_FOLDER_HOST` if needed, on the first request, which can therefore take a while.

See the [README of sentinel-rat-ml-pipeline](https://github.com/ssciwr/sentinel-rat-ml-pipeline#readme) for the full API, the supported models and their configuration.

### 3. Dashboard display

`sentinel-rat-dashboard` renders results from the database. The Shiny app displays results in a table. For example, if the ML pipeline returns the example output above, the dashboard will display:

>SENTINEL-RAT Dashboard
>
>| id |	image_capture_id | det_model_id | created_at | confidence | bbox | detected_class | species | species_confidence | role |
>| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
>| 1 | 1 | 1| 2026-10-28 14:54:02.802789 | 0.92 | x_max: 0.4, x_min: 0.1, y_max: 0.5, y_min: 0.2 | animal | black rat | 0.87 | not assessed |
>| 2 | 1 | 1 | 2026-10-28 14:54:02.802789 | 0.81 | x_max: 0.9, x_min: 0.6, y_max: 0.95, y_min: 0.1 | human | NA | NA | NA |

---

## Development

Refer to the repository of each component for development instructions.

### Smoke test

`smoke_test.sh` tests the whole stack end to end.

* It starts a separate test stack (Compose project `sentinel-rat-test`, image tag `test`, its own ports, database and watch folder, so a running stack on the same machine is not touched),
* loads the real default models of the ML pipeline, 
* puts one photo of a mouse into the watch folder, 
* and checks that it is analyzed, stored, aggregated by the daily analysis, and that the dashboard responds. 
* The test stack is removed afterwards.

```bash
./smoke_test.sh                                       # build, test, clean up
./smoke_test.sh --keep                                # keep the test stack for debugging
./smoke_test.sh --editable ../sentinel-rat-dashboard  # use the current dashboard code in the pipeline image
```

The first run downloads the models (about 1 GB) and keeps them for the next runs, in `../sentinel-rat-models` if it exists, else in `.smoke_test_models`; set `SMOKE_MODELS_FOLDER` for another folder. 

The test doesn't expect a certain species or confidence, since they depend on the model version: it checks that an animal is detected and classified, and that the daily results match the stored species.

`--editable` is needed while the pipeline needs dashboard changes that are not in the dashboard version locked in the pipeline's `uv.lock` yet.

The GitHub workflow `.github/workflows/smoke-test.yml` runs the smoke test with all four repositories checked out side by side:

- on pull requests that change the stack (`docker-compose.yml`, `.env.example`, the seed and sample data, the smoke test), with the `main` branches of the other repositories;
- on the 1st and 15th of each month (about every 2 weeks), with the `main` branches of all repositories, to catch a change in any of them that breaks the stack;
- by hand (Actions → Smoke test → Run workflow), with a branch, tag or commit of each repository, e.g. to test branches of several repositories together before merging them. By default, the chosen dashboard code is also used in the pipeline image (`--editable`); untick `editable_dashboard` to use the dashboard version locked in the pipeline's `uv.lock` there, as in a deployment.


## Visualization of the workflow

*(Images below were generated by Claude and modified by human)*

When running `docker compose up`, the following services are started:

![Workflow diagram](docs/figures/sentinel-rat-stage1-boot-order.png)

The sentinel-rat-pipeline service runs continuously, with every image getting its own transaction to store data to the DB

![From image to db](docs/figures/sentinel-rat-stage2-image-flow.png)

An image is counted in the daily results only after the day it was captured on has ended at `ANALYSIS_TIME` in `ANALYSIS_TZ`.

![Nightly aggregation](docs/figures/sentinel-rat-stage3-daily-dashboard.png)