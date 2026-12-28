# Changelog

## 1.0.66

- A large text file previews its first 256 KB, with a note that the rest is not shown. Quick Look was laying the whole file out on the main thread and locking up.
- Space opens Quick Look from the file list and closes it while Quick Look is in front. A text field still takes Space. Holding Space does not open and close it again.
- With Quick Look open, Up and Down move through the file list and the preview follows the selected file. A folder keeps the last file on screen. Changing the version or the watched folder still closes the preview.
- Holding an arrow moves the highlight on every repeat and reads only the file you stop on.

## 1.0.65

- Preview a saved file with Space or Preview. Chronicle reads and verifies the selected file in the background and removes its temporary copy on dismissal.
- Cancel a preview while the file is being prepared. Closing the window also cancels it.
- Space still types a space in a text field, and it does not press the focused button.
- A preview that is cancelled does not report a failure.

## 1.0.64

- Put Back does not thin the history before copying the file.

## 1.0.63

- Versions older than 10 days are listed under their month.

## 1.0.62

- Put Back saves the current file before replacing it.

## 1.0.61

- A restore that did not finish is not backed up. The format lists the daily check. A version row is dropped when that version is gone.

## 1.0.60

- Thinning and deleting a version read each directory record once.

## 1.0.59

- Help in the menu bar says how Chronicle works.

## 1.0.58

- A snapshot that waits its turn keeps the label that was in the field when you asked for it.

## 1.0.57

- A snapshot that does not save a version keeps a chunk or directory record an older version still needs. The thinning list updates when a snapshot thins. A deleted version leaves the list. A folder that could not be read is not shown as empty. A failed snapshot does not make a long folder look quick.

## 1.0.56

- A version you delete is included in the thinning history.

## 1.0.55

- The thinning history file is compact JSON.

## 1.0.54

- Changing the folders in a history keeps a usual name you already chose to include. A snapshot does not put the old list back.

## 1.0.53

- The directories in a history can be added or left out. The history stays on the list.

## 1.0.52

- A history left on disk can be put back on the list.

## 1.0.51

- A watched folder can be added to an existing backup, or removed. Removing can leave the history on disk.

## 1.0.50

- A network share can hold snapshots when you choose it. An external drive stays the default.

## 1.0.49

- The command line will not replace a folder with a restored file. `restore-file` refuses a destination that is already a folder.

## 1.0.48

- Snapshots are kept on an external drive. A folder on this Mac is no longer a place for them.

## 1.0.47

- A folder with changed contents is marked before you open it.

## 1.0.46

- In the home folder, hidden folders and hidden files start left out. That default is only for the home folder itself.

## 1.0.45

- Add Folder lists the hidden files directly inside the folder, and they start left out. A checked file is only that top-level file.

## 1.0.44

- Add Folder can keep chunks at 8 / 32 / 128 KB, or use 16 / 64 / 256 KB. That choice is made when the folder is created and stays with it.

## 1.0.43

- The version list appears while a large history is being thinned. Opening another folder does not leave that list blank until the walk finishes.

## 1.0.42

- Add Folder can name the watched folder. Several folders can be added together, and each one is named. They share one place for their histories, and each keeps its own.

## 1.0.41

- A restore that cannot replace a folder leaves that folder beside the destination. The saved copy is on disk before it replaces the original. A file saved with no permissions comes back that way. A folder that was never readable is not stored as an empty folder. A stored-byte count already running starts again after the history changes. A job during the launch check no longer stops the later folders. A new destination inside the watched folder is still refused when its path is spelled with `/private`.

## 1.0.40

- The version row stays a count. It does not list the file names.

## 1.0.39

- A version that changes only a few paths names them. A larger change stays a count.

## 1.0.38

- Put Back writes one file back into the watched folder, and replaces it only after the saved copy is complete.

## 1.0.37

- A long folder waits until the smaller folders that are due have been checked. Its own interval still applies.

## 1.0.36

- A folder says when it was last checked and nothing had changed. Once a day that check reads every file, so a copy that keeps the old modification time is still saved.

## 1.0.35

- Chronicle opens at login and checks each automatic folder when its interval has passed, even when a change was missed.

## 1.0.34

- About names Tim-the-tinkerer and links to that GitHub profile.

## 1.0.33

- Reopening Chronicle reads each version header once. Launch maintenance reloads the version list only when it removed a version.

## 1.0.32

- The header shows the full-copy size as soon as the versions are listed. Stored and saved fill in when the count finishes, and opening a folder goes ahead of that count.

## 1.0.31

- A snapshot's files and folders show before Chronicle counts every stored file or thins the history. Opening another snapshot or folder goes ahead of that walk.

## 1.0.30

- A folder you check in Add Folder is only that top-level folder. A deeper folder with the same name, such as `Projects/Cache`, is still kept. The usual names are still left out wherever they appear.

## 1.0.29

- Opening a large version shows its top folder first. A folder inside it is read when you open it, and counting the stored size no longer holds that up.

## 1.0.28

- A version's files are shown as a folder tree. Open a folder to see what is inside it. The filter still finds a file by name.

## 1.0.27

- Add Folder lists the folders inside the one you picked, including a name like `.SynologyWorkingDirectory`, and leaves out the ones you check before the first snapshot starts.

## 1.0.26

- A snapshot walks one folder at a time and does not keep every file's chunk list in memory. Stop still drops an unfinished version.

## 1.0.25

- Stop ends a snapshot before the version is saved. The previous version stays, and chunks from the attempt are removed. A stop that arrives after the version is saved says so.

## 1.0.24

- Restore Folder opens a folder list, and only after that list closes does it ask where to write the folder. Choosing a place starts the restore. The button stays on its own row.

## 1.0.23

- Restore Folder asks where to write the folder only after the folder list has closed. Choosing a place now starts the restore, and the status line names the folder that was written.

## 1.0.22

- Restore Folder lists every folder in that version, including folders the file list hides because they did not change. Pick the folder, then where to write it.

## 1.0.21

- Restore Folder writes one folder from a version, and the files stored inside it, into a new folder. A file in the list restores the folder that contains it.

## 1.0.20

- Each folder keeps a thinning history. It records when a pass removed versions, which versions, and how much space that freed, and it shows a total since logging began. Earlier runs are not included.

## 1.0.19

- When Chronicle removes older versions, it names them and says how much space that freed. If the kept versions still use those bytes, it says so.

## 1.0.18

- Earlier days in the version list are collapsed. The newest day stays open. Open an older day to see those versions or restore one.

## 1.0.17

- Restoring over a file writes the copy beside it and replaces the original only after every chunk has been read. A damaged chunk leaves the file that was already there.

## 1.0.16

- A missing folder or an unplugged drive no longer keeps the schedule from saving the other folders. An automatic check that saves nothing waits out that folder's own interval before it runs again.
- A check that finds nothing while another folder is selected no longer leaves "Reading the folder…" on screen.
- Restore and Delete keep the version you confirmed if the list moves while the dialog is open.
- A folder watched inside another watched folder both notice a change inside the inner one.
- A snapshot that cannot store a chunk stops. The previous version stays, and the file is not saved as unreadable.
- A directory record larger than Chronicle allows is not published. The new chunks from that attempt are removed.
- A file kept because its folder could not be listed is shown as carried forward.
- A path repeated in a damaged version is listed once when that path is removed.

## 1.0.15

- Switching folders clears the version list immediately. Delete and Restore cannot apply one folder's version to another. A file list that was still loading for the previous folder is ignored.
- Remove, Delete, Restore, and Store Snapshots do not start if Chronicle began another job while the confirmation was open.
- A snapshot leaves the crash marker in place when opening the history could not finish cleanup. The next open retries that cleanup.
- Verify History can set a chunk aside when an older `.damaged` file is already there.
- A file whose only change is its permissions is shown as changed.

## 1.0.14

- The version list is not replaced by a refresh that started earlier. It updates after a snapshot, a delete, a cleanup, and the thinning that runs when Chronicle opens.
- A label typed for one folder is not applied when the menu snapshots a different folder.
- A version whose file list is empty keeps the chunks named by its directory record. Cleanup and Verify History use that record.
- A head file with no version file is left out of the list. Opening the history removes that head.
- A chunk file larger than Chronicle allows is treated as damaged and set aside without reading it.

## 1.0.13

- The version list uses the counts already saved with each version. It remeasures a row only when that version's parent file is missing, and it remembers that measurement.
- Verify History sets a chunk aside only when the bytes were read and the hash did not match, or the chunk would not decompress. A read that fails is reported and the file stays. Cleanup removes a `.damaged` file once a good copy of that chunk is stored again.
- Thinning reads a version's label and reason from its head file. A version whose head cannot be read is kept. The version body is not opened to decide.

## 1.0.12

- A labeled version is kept, and so is a manual one. Thinning no longer deletes them because an older version from the same hour or day is the one that hour or day keeps.
- When a version's parent was removed, the file list compares it with the newest version that is still there. The new-byte count on that row uses the same version. The count stored in the version file is left as it was.
- Each new chunk and directory record is fsynced. One F_FULLFSYNC, on the version file, runs just before that file is renamed into place.
- Verify History renames a damaged chunk to `.damaged`. The next Re-read Every File writes a good copy.
- A symlink to a folder no longer hides the next folder.

## 1.0.11

- The chunker finds cut points by index and copies each chunk once. The boundaries are unchanged.
- A snapshot reuses a chunk file that is already stored without reading it back. Verify History still checks those bytes. A missing chunk file is written when the bytes are read.
- Opening a history, and the schedule's check every 20 seconds, read the drive off the main thread.
- A snapshot requested while one is running waits behind the requests already waiting.
- Deleting a version recognizes an unreadable version list by the error itself. `catchup` is a snapshot reason, the check Chronicle runs when it opens.

## 1.0.10

- New and replaced chunks and directory records are forced to the drive with F_FULLFSYNC before the version file is published. The version file is forced the same way. A saved version no longer names chunks that were still only in the drive cache.
- An automatic snapshot no longer saves a version when the only difference is the same unreadable folder or the same unreadable file. The first time a path cannot be read is still saved. A version saved for a real change still says how many files were carried forward.

## 1.0.9

- A version stores a directory record instead of a line for every file. An unchanged directory is kept once and shared, and each record is compressed with the same LZFSE header as a chunk. Older versions that still list every file still open.
- Versions older than 24 hours are thinned to one per hour for 30 days, then one per day. The newest version stays.

## 1.0.8

- A skipped file such as `.DS_Store` no longer hides the rest of its folder. A skipped directory such as `.git` or `node_modules` is still left out with everything inside it.

## 1.0.7

- Cleanup no longer deletes chunks when the version list or a version file cannot be read. A damaged newest version does not block the next snapshot.
- Storing bytes whose chunk is already on disk replaces that file when it is damaged. A broken version index is rebuilt from the version file.
- A repeated path in a version no longer crashes a snapshot or a comparison. The folder watch treats `/var` and `/private/var` as the same folder. Command-line diff includes files that were carried forward or could not be read.
- If a snapshot is already running when Chronicle opens, the launch check of the other automatic folders still runs after it.

## 1.0.6

- Verify History fails when the version list cannot be read, instead of treating that failure as an empty history.
- A move compares the version ids on the copy with the original and keeps the original when they differ.

## 1.0.5

- Moving a history copies it to the destination, checks every version there, saves the new location, and only then removes the old copy. An interrupted copy leaves the original in place.
- Verify History reads every version file. A damaged manifest with no index is reported instead of skipped.

## 1.0.4

- Closing the window leaves Chronicle in the menu bar. Watched folders keep their schedule. Show Chronicle opens the window. Quit is in that menu.

## 1.0.3

- A folder’s history can live in a folder you choose, or on another drive. On this Mac is still the default. Store Snapshots moves an existing history. The watched folder stays where it is.
- If that drive is unplugged, the folder stays in the list and Chronicle says the snapshots are unavailable.

## 1.0.2

- Opening Chronicle saves a version of each automatically watched folder when it changed while the app was closed. The check uses size and modification time.
- The version file is published by renaming a partial manifest into place. A failed publish leaves the previous version and does not show the failed one.
- A version says when files were carried forward or could not be read. Skip-list names are not part of that warning.
- Verify History checks every chunk and lists the versions a missing or damaged chunk affects.

## 1.0.1

- Opening the app compares each watched folder with the latest version, so an edit made while Chronicle was closed is picked up by the schedule.
- The version file is the commit. A failure after it is published keeps that version and its chunks.
- An automatic version is kept when a directory is added, removed, or its permissions change. A directory modification time alone is not a change.

## 1.0.0

- Watches a folder and keeps a version of it.
- Each version stores the chunks that changed. Unchanged files are a line in the manifest.
- A small edit inside a large file keeps the surrounding chunks.
- Identical copies, including repeated stretches of the same bytes, are stored once.
- New chunks are packed with LZFSE when that is smaller.
- Restore writes a new folder, or one file. The watched folder is left alone.
- Schedule is manual, every 15 minutes, hourly, or daily. An automatic version is kept when something changed.
- Command line: `snapshot`, `list`, `diff`, `stats`, `restore`, `restore-file`, `delete`, `gc`.
