# Ideas

The schedule is doing what it was built to do. The next useful work is making that visible, and keeping Synology from crowding out the smaller folders.

## Show the last check on each folder

Shipped in 1.0.36.

Encryption, MIDI, the utility folders, and Synology looked frozen because their last version is old. Chronicle had checked them and found nothing new. A line like "Checked 11:15 AM · nothing new" next to "Saved yesterday 5:47 PM" would match what the schedule actually did.

## Let a long folder wait its turn

Shipped in 1.0.37.

One snapshot runs at a time, which is right for memory. Synology is a full walk of that tree, and while it runs nothing else is checked. Check the small folders first, and let Synology pick up when they are done. Its own 15 minutes still applies.

## Put a file back where it was

Shipped in 1.0.38.

Restore already writes a complete copy and only then replaces the destination. The window will not write into the watched folder. A "Put Back" for one file, with the same replace-after-success rule, is the thing a time machine is for. Leave whole-folder restore pointed somewhere else.

## Name the change when it is small

Removed in 1.0.40. The names cluttered the version row. Every change stays a count.

Downloads is often two or three files. The version row already has the counts. When a version is only a handful of paths, show those names. A Synology version with hundreds of files stays a count.

## A slower full read for the fast path's blind spot

Shipped in 1.0.36.

A file whose size and modification time are unchanged is not read again. A copy or a sync that restores the old time can hide new bytes. Re-read Every File already covers that by hand. A daily pass, separate from the 15-minute check, would catch it without reading Synology four times an hour.

The last-check line comes first. It is the difference between "this folder is stuck" and "this folder has not changed."
