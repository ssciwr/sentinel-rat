#!/usr/bin/env bash
set -e # stop on error

## SENTINEL-RAT SETUP SCRIPT ##

# check input argument
if [ -z "$1" ]; then
  echo "Usage: $0 <path_to_watch_folder_host> [<path_to_models_folder_host>]"
  echo "  Paths are absolute, or relative to the sentinel-rat directory."
  echo "  The models folder is created if needed (default: ../sentinel-rat-models);"
  echo "  another folder is linked to ../sentinel-rat-models."
  exit 1
fi

WATCH_FOLDER_HOST="$1"
MODELS_LINK="../sentinel-rat-models"
MODELS_FOLDER="${2:-$MODELS_LINK}"
ENV_FILE=".env"

# make sure we are running this script inside the sentinel-rat directory
if [ ! -f "docker-compose.yml" ]; then
  echo "This script must be run from the sentinel-rat directory."
  exit 1
fi

# check if docker is installed
if ! command -v docker &> /dev/null; then
  echo "Docker is not installed. Please install Docker and try again."
  exit 1
fi

echo "Docker found: $(docker --version)"

# check if docker-compose is installed
if ! docker compose version &> /dev/null; then
  echo "Docker Compose is not installed. Please install Docker Compose and try again."
  exit 1
fi

echo "Docker Compose found: $(docker compose version)"

# check if user has permission to run docker commands
if ! docker info &> /dev/null; then
  echo "You do not have permission to run Docker commands."
  echo "Run: sudo usermod -aG docker \$USER"
  echo "Then log out and log back in, or restart your session."
  echo "Please contact your system administrator if you do not have sudo privileges."
  exit 1
fi

echo "Docker environement is ready. Setting up SENTINEL-RAT with watch folder: $WATCH_FOLDER_HOST"

# create the models folder, and link ../sentinel-rat-models to it if it is another one
mkdir -p "$MODELS_FOLDER"
MODELS_FOLDER=$(cd "$MODELS_FOLDER" && pwd -P)
if [ ! -d "$MODELS_LINK" ] || [ "$(cd "$MODELS_LINK" && pwd -P)" != "$MODELS_FOLDER" ]; then
  # replace an old link or an empty folder, but never a folder with models in it
  if [ -L "$MODELS_LINK" ]; then
    rm "$MODELS_LINK"
  elif [ -e "$MODELS_LINK" ] && ! rmdir "$MODELS_LINK" 2> /dev/null; then
    echo "$MODELS_LINK already exists and is not empty, so it can't be linked to $MODELS_FOLDER."
    echo "Move its content to $MODELS_FOLDER, remove it, and run this script again."
    exit 1
  fi
  ln -s "$MODELS_FOLDER" "$MODELS_LINK"
fi
echo "Models folder: $MODELS_FOLDER"

# ask for the password of the first dashboard user; empty keeps the one in .env, if
# there is one. Without a terminal, nothing is asked
DASHBOARD_PASSWORD=""
HAS_PASSWORD=false
if grep -q '^DASHBOARD_PASSWORD=.' "$ENV_FILE" 2> /dev/null; then HAS_PASSWORD=true; fi
if [ -t 0 ]; then
  HINT="at least 12 characters"
  if $HAS_PASSWORD; then HINT="$HINT, empty to keep the one in .env"; fi
  while true; do
    read -rsp "Password of the first dashboard user ($HINT): " DASHBOARD_PASSWORD
    echo
    if [ -z "$DASHBOARD_PASSWORD" ] && $HAS_PASSWORD; then break; fi
    if [ "${#DASHBOARD_PASSWORD}" -lt 12 ]; then
      echo "The password must have at least 12 characters."
      continue
    fi
    # it is stored in single quotes in .env
    case "$DASHBOARD_PASSWORD" in
      *\'* | *\\*) echo "The password must not contain ' or \\."; continue ;;
    esac
    read -rsp "Repeat the password: " CONFIRMATION
    echo
    if [ "$DASHBOARD_PASSWORD" = "$CONFIRMATION" ]; then break; fi
    echo "The passwords do not match."
  done
fi
if [ -z "$DASHBOARD_PASSWORD" ] && ! $HAS_PASSWORD; then
  echo "No password for the first dashboard user: set DASHBOARD_PASSWORD in .env, otherwise no user is created."
fi

# clone repositories if they don't exist
declare -A REPOS=(
  ["sentinel-rat-dashboard"]="https://github.com/ssciwr/sentinel-rat-dashboard.git"
  ["sentinel-rat-ml-pipeline"]="https://github.com/ssciwr/sentinel-rat-ml-pipeline.git"
  ["sentinel-rat-pipeline"]="https://github.com/ssciwr/sentinel-rat-pipeline.git"
)

# move out one level to clone other repositories
cd ..

for NAME in "${!REPOS[@]}"; do
  if [ ! -d "$NAME" ]; then
    echo "Cloning $NAME..."
    git clone "${REPOS[$NAME]}" "$NAME"
  else
    echo "$NAME already exists. Skipping clone."
  fi
done

# move back to sentinel-rat directory
cd sentinel-rat

# set a variable in .env: replace its line, or add it at the end
set_env() {
  local content
  content=$(NAME="$1" VALUE="$2" awk '
    index($0, ENVIRON["NAME"] "=") == 1 { print ENVIRON["NAME"] "=" ENVIRON["VALUE"]; found = 1; next }
    { print }
    END { if (!found) print ENVIRON["NAME"] "=" ENVIRON["VALUE"] }
  ' "$ENV_FILE")
  printf '%s\n' "$content" > "$ENV_FILE"
}

# create .env file inside sentinel-rat directory
if [ ! -f "$ENV_FILE" ]; then
  echo "Creating .env file in sentinel-rat directory..."
  cp .env.example "$ENV_FILE"
else
  echo ".env file already exists in sentinel-rat directory."
fi
echo "Setting the watch folder, models folder and dashboard password in .env"
set_env WATCH_FOLDER_HOST "$WATCH_FOLDER_HOST"
set_env MODELS_FOLDER_HOST "$MODELS_LINK"
if [ -n "$DASHBOARD_PASSWORD" ]; then
  # single quotes: Docker Compose takes the value as it is, e.g. with a $
  set_env DASHBOARD_PASSWORD "'$DASHBOARD_PASSWORD'"
fi

# create the folder for the images moved out of the watch folder, otherwise Docker creates
# it as root. An .env of an older version may not have it: then use the default of
# docker-compose.yml
PROCESSED_FOLDER=$(sed -n 's/^PROCESSED_FOLDER_HOST=//p' "$ENV_FILE" | tail -n 1)
# without quotes around the path
PROCESSED_FOLDER=${PROCESSED_FOLDER#[\"\']}
PROCESSED_FOLDER=${PROCESSED_FOLDER%[\"\']}
PROCESSED_FOLDER=${PROCESSED_FOLDER:-../processed-images}
mkdir -p "$PROCESSED_FOLDER"
echo "Processed folder: $(cd "$PROCESSED_FOLDER" && pwd -P) (change it with PROCESSED_FOLDER_HOST in .env)"

echo "-------"
echo "Setup complete. You can now run 'docker compose up --build' to start the SENTINEL-RAT application."
echo "-------"
