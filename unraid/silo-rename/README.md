# Silo rename

Puts provider IDs into the folder names of the Filme share (`/mnt/user/Filme`), which Silo mounts
read-only as a second root of its Movies and Shows libraries. A folder without an ID shows up under
Troubleshooting as `missing_folder_ids`, and Silo has to match it by title and year. The IDs come
from what Silo already matched:

- `Filme/`: every movie file moves into its own `Title (Year) [tmdbid-N]/` folder in the folder it
  is in, so `Horror/` and the other collections stay. Subtitles and nfo files with the same name go
  along; file names stay. A folder that holds only that movie is renamed instead.
- `Serien/`: each show folder keeps its name and gets ` (Year) [tvdbid-N]` appended.

- A collection folder named like one of its movies (`John Wick/John Wick (2014) [tmdbid-245891]/`)
  becomes `John Wick Collection/`. Silo otherwise takes it for a wrapper of that movie and makes it
  the movie's root, which carries no ID.

Anything unmatched, matched to several titles, or matched to a title whose year or words do not
appear in the name is skipped. Fix those in Silo's Metadata Matcher, then plan again; once the
remaining matches are checked by hand, `TRUST_MATCHES=1` drops the title and year check.

1. Plan, here:

   ```sh
   unraid/silo-rename/plan.sh > /tmp/plan.tsv
   grep '^skip' /tmp/plan.tsv    # what is left alone, and why
   ```

2. Copy `apply.sh` and `plan.tsv` to Unraid (e.g. `/mnt/user/Filme/`) and run, as root:

   ```sh
   bash apply.sh plan.tsv            # dry run
   bash apply.sh --apply plan.tsv    # writes undo-<time>-<pid>.tsv beside the plan
   ```

   `bash apply.sh --undo undo-<time>-<pid>.tsv --apply` moves everything back.

Silo picks the new paths up on its next scan of the library.
