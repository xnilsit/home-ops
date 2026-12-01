"""Bazarr post-processing hook: asks Silo to rescan the folder of a video that
just got a subtitle.

Posts a Sonarr-style Download event to Silo's arr-webhook autoscan receiver,
which rescans the file's directory (picking up the new sidecar) and rewrites
/media to Silo's /mnt/media. Exits 0 on failure so a Silo outage never marks
the subtitle download as failed.
"""

import json
import os
import sys
import urllib.request


def main() -> None:
    url = os.environ.get("SILO_WEBHOOK_URL")
    if not url or len(sys.argv) < 2:
        return
    body = json.dumps({"eventType": "Download", "episodeFile": {"path": sys.argv[1]}}).encode()
    request = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            print(f"Silo rescan requested ({response.status})")
    except Exception as error:  # noqa: BLE001
        print(f"Silo rescan request failed: {error}", file=sys.stderr)


main()
