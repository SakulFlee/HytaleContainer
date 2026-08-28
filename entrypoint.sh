#!/usr/bin/env bash

set -u

DL=/opt/hytale-downloader/hytale-downloader-linux-amd64
CRED_PATH=/opt/hytale/.hytale-downloader-credentials.json
SECRET_CRED_PATH=/opt/hytale-downloader-secret/.hytale-downloader-credentials.json

# Print an error and exit with a non-zero status.
fail() {
  echo "ERROR: $*" >&2
  exit 1
}

# Fetch the latest hytale-downloader at runtime so the binary stays current
# regardless of how old the container image (or its build cache) is.
# Falls back to the baked-in binary if the fetch fails.
update_downloader() {
  echo "--- Ensuring hytale-downloader is up to date ---"
  local tmp=/tmp/hytale-downloader.zip
  if curl -fsSL https://downloader.hytale.com/hytale-downloader.zip -o "$tmp" 2>/tmp/dl_fetch.err; then
    if ( cd /opt/hytale-downloader && unzip -o -q "$tmp" && chmod +x hytale-downloader-linux-amd64 ); then
      rm -f "$tmp"
      local ver
      ver="$("$DL" -version 2>/dev/null || echo "unknown")"
      echo "hytale-downloader is current: $ver"
    else
      echo "WARN: failed to extract hytale-downloader; using the existing binary." >&2
      rm -f "$tmp"
    fi
  else
    echo "WARN: could not fetch the latest hytale-downloader; using the existing binary." >&2
  fi
}

# Run the downloader. Echoes captured stderr to the given file.
# Returns: 0 = success, 2 = authentication failure, 1 = other failure.
run_downloader() {
  local errfile="$1"
  cd /opt/hytale-downloader
  # stdout (incl. the device-auth URL) is left attached to the terminal so it
  # shows up in `kubectl logs`; only stderr is captured for error inspection.
  stdbuf -oL -eL "$DL" -credentials-path "$CRED_PATH" 2>"$errfile"
  local rc=$?
  if [ $rc -eq 0 ]; then
    return 0
  fi
  if grep -qiE 'invalid_grant|could not get signed URL|unauthorized|oauth2' "$errfile"; then
    return 2
  fi
  return 1
}

# Perform device re-authentication by removing the bad credentials and letting
# the downloader prompt a browser-based device login (URL/code shown in logs).
# The downloader then downloads the server files as part of the same run.
reauth_and_download() {
  echo "--- Credentials invalid or expired ---"
  echo "Starting device re-authentication. Watch the pod logs for the"
  echo "authorization URL and code, then authenticate in your browser."
  echo "The downloader will continue automatically once authenticated."

  if [ -f "$CRED_PATH" ]; then
    mv -f "$CRED_PATH" "${CRED_PATH}.bad.$(date +%s)"
  fi

  run_downloader /tmp/dl_reauth.err
  local rc=$?
  if [ $rc -eq 0 ]; then
    echo "Re-authentication complete and server files downloaded."
    return 0
  fi
  echo "--- Re-authentication or download failed ---" >&2
  if [ $rc -eq 2 ]; then
    echo "The device login could not be completed. Authenticate in a browser" >&2
    echo "and ensure the downloader can reach account-data.hytale.com, then retry." >&2
  else
    echo "See the logs above for details." >&2
  fi
  return 1
}

download_server() {
  run_downloader /tmp/dl.err
  local rc=$?
  if [ $rc -eq 0 ]; then
    return 0
  fi
  if [ $rc -eq 2 ]; then
    reauth_and_download
    return $?
  fi
  fail "Failed to download the Hytale server files (see logs above)."
}

echo "--- Hytale Server Launcher ---"
if [ -z "${JAVA_OPTIONS:-}" ]; then
  echo "Java Options: None"
else
  echo "Java Options: $JAVA_OPTIONS"
fi

if [ -z "${MODS:-}" ]; then
  echo "Mods: None"
else
  echo "Mods:"
  for mod in $MODS; do
    echo " - $mod"
  done
fi

if [ "${CLEAR_MODS:-}" == "Enabled" ]; then
  echo "Clear mods: Enabled (all mod files will be removed!)"
else
  echo "Clear mods: Disabled"
fi

if [ ! -f /opt/hytale/.machine-id ]; then
  echo "No machine id found! Generating one ..."
  cat /proc/sys/kernel/random/uuid | tr -d '-' > /opt/hytale/.machine-id
fi

echo "Updating machine id ..."
cat /opt/hytale/.machine-id | tee /etc/machine-id

# Make sure we are running the latest downloader.
update_downloader

# Prepare credentials: only seed from the mounted secret the first time, so a
# previously re-authenticated (and refreshed) credentials file on the volume is
# never overwritten by a now-stale secret.
if [ -f "$SECRET_CRED_PATH" ] && [ ! -f "$CRED_PATH" ]; then
  echo "Kubernetes credentials found! Copying ..."
  cp -f "$SECRET_CRED_PATH" "$CRED_PATH"
fi

# Decide whether an update is required.
UPDATE_REQUIRED=0
if [ -f /opt/hytale/VERSION ]; then
  CURRENT_VERSION="$(cat /opt/hytale/VERSION)"
  echo "Current version: $CURRENT_VERSION"

  if [ -f "$CRED_PATH" ]; then
    LATEST_VERSION="$( "$DL" -credentials-path "$CRED_PATH" -print-version 2>/tmp/pv.err )"
    PV_RC=$?
    if [ $PV_RC -eq 0 ]; then
      echo "Latest version: $LATEST_VERSION"
      diff <(echo "$CURRENT_VERSION") <(echo "$LATEST_VERSION") >/dev/null 2>&1
      UPDATE_REQUIRED=$?
    elif grep -qiE 'invalid_grant|could not get signed URL|unauthorized|oauth2' /tmp/pv.err; then
      echo "Credentials are invalid/expired; an update check is not possible."
      UPDATE_REQUIRED=1
    else
      echo "Could not determine the latest version (network issue?). Keeping existing server files."
      UPDATE_REQUIRED=0
    fi
  else
    echo "No credentials available yet; assuming an update/download is required."
    UPDATE_REQUIRED=1
  fi
else
  echo "No version tag found! Assuming first run."
  UPDATE_REQUIRED=1
  mkdir -p /opt/hytale
fi

if [ $UPDATE_REQUIRED -eq 1 ]; then
  download_server || exit $?
else
  echo "Update not required!"
fi

# Extract the server zip if one was downloaded.
ZIP_FILE="$(find /opt/hytale-downloader -maxdepth 1 -type f -name '*.zip' -exec basename {} \;)"
if [ -n "$ZIP_FILE" ]; then
  echo "Extracting server files ..."
  unzip -d /opt/hytale -o "/opt/hytale-downloader/$ZIP_FILE" || fail "Failed to extract the server archive."
  echo "${ZIP_FILE%.zip}" > /opt/hytale/VERSION
  rm -f "/opt/hytale-downloader/$ZIP_FILE"
fi

if [ "${CLEAR_MODS:-}" == "Enabled" ]; then
  cd /opt/hytale/Server/mods
  echo "Clear mods is enabled ... all mod files will be removed!"
  rm -f *.jar *.zip
fi

if [ ! -z "${MODS:-}" ]; then
  cd /opt/hytale/Server/mods
  echo "Mods will be downloaded!"
  for mod in $MODS; do
    echo "Downloading '$mod' ..."
    if ! curl -LO "$mod"; then
      echo "WARN: something went wrong while downloading mod '$mod'. Continuing anyways ..."
    fi
  done
fi

if [ ! -f /opt/hytale/Server/HytaleServer.jar ]; then
  fail "The required server files were not found! Check the download/extraction step above."
fi

# Mark ready for probes
touch /tmp/.ready

# Run server
cd /opt/hytale/Server
exec java -XX:AOTCache=HytaleServer.aot $JAVA_OPTIONS -jar HytaleServer.jar --assets ../Assets.zip --accept-early-plugins
