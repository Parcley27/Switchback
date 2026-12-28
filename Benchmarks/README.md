# Performance: results, proofs, and how to rerun

## Results

Median milliseconds. "Before" is commit `993a5bc`. Dummy drives only (300 scenarios, 222 h of driving).
The simulator runs at the speed of the Mac (M2 Pro), so its columns are only good as before/after
ratios. **They are not iPhone 12 Pro timings.**

| Operation | 18 Pro before | 18 Pro after | Ratio | 12 Pro sim before | 12 Pro sim after | Ratio |
|---|---:|---:|---:|---:|---:|---:|
| Launch draft recovery, 100 drives | 41.4 | 0.059 | 700x | 108.7 | 0.12 | 890x |
| Launch draft recovery, 300 drives | killed, out of memory | 0.058 | – | 804.8 | 0.13 | 6400x |
| All-time stats, 100 drives | 304.9 | 0.71 | 430x | 425.1 | 1.34 | 320x |
| All-time stats, 300 drives | killed (same run) | 2.21 | – | 3259 | 3.74 | 870x |
| All-time stats, 10,000 light drives | 628 | 54.1 | 12x | 805.8 | 108.0 | 7.5x |
| Map data, 100 drives | 565.6 | 0.68 | 830x | 852.7 | 1.27 | 670x |
| Map data, 300 drives | killed (same run) | 2.16 | – | 15,692 | 3.59 | 4400x |
| Map data, 10,000 light drives | 51,756 | 52.9 | 980x | 37,244 | 107.5 | 350x |
| Re-match named places, 100 drives | 101.6 | 1.81 | 56x | 201.9 | 2.22 | 91x |
| Recompute stats, 12 drives | 333.9 | 1.19 | 280x | 294.6 | 2.71 | 110x |
| Map zoom, routes for 12 drives | 12.8 | 0.21 | 62x | 23.2 | 0.57 | 41x |
| Scrubbing, main-thread work per movement | 11.5 | 0.37 | 31x | 15.9 | 1.34 | 12x |
| One live sensor strip redraw | 2.90 | 2.73 | about the same | 10.3 | 5.43 | 1.9x |
| Crash-safety snapshot of a 2 h drive | 317.3 | 1.65 | 190x | 510.6 | 2.59 | 200x |
| Open a drive, first frame | 37.6 | 37.6 | none | 101.5 | 108.1 | none |
| Split a drive | 0.09 | 0.13 | slower | 0.13 | 0.26 | slower |
| Search keystroke, 10,000 drives | not measured | 0.29 | – | not measured | 0.44 | – |

"Map data" is loading and decoding every line; MapKit's own drawing is not included. "Light" drives have
no recorded samples, because 10,000 full recordings would not fit on the test devices. The first
frame of a drive is dominated by MapKit and the first chart, which did not change.

**Rerun on the 18 Pro at `b7c32c7`** (after the bug fixes): every other row came out within normal variation.
The live strip did not keep its earlier 1.9x (2.75 → 1.45 ms). Over three runs its median was 2.6–2.8 ms
against 2.9 ms, with a better best case (1.7–2.0 against 2.6 ms) and a worse slowest redraw (18–20 against
8–12 ms). The original's scrubbing varied between 6.4 and 11.9 ms, so that ratio is 18x to 38x.

### Saving a drive, with every drive in one city

`suite=save100`, `save300`, and `citymap` run the app's real screens on the 18 Pro: the summary that opens after
Stop, with History open behind it, and the map. The library is 100 or 300 drives of 10 to 40 minutes, all
starting within about 6 km of downtown Vancouver. Medians of 5 saves (30 min drive) or 3 (2 h drive).

| | Before | After |
|---|---:|---:|
| Store a 30 min drive | 105 ms | 25 ms |
| Store a 2 h drive | 334 ms | 22 ms |
| Longest freeze, 30 min drive into 100 / 300 | 377 / 718 ms | 21 / 29 ms |
| Longest freeze, 2 h drive into 100 / 300 | 517 / 800 ms | 29 / 29 ms |
| Worst freeze in any save into 300 | 1,243 ms | 145 ms |
| Totals include the drive, 30 min drive into 300 | 1,584 ms | 155 ms |
| Everything finished, 30 min drive into 100 / 300 | 1,131 / 1,584 ms | 434 / 440 ms |
| Peak memory while saving into 300 | 2.5 GB | 0.24 GB |
| Open the map, 300 drives | 2,634 ms (frozen for 2,564) | 55 ms |
| Longest freeze zooming the map | 317 ms | 31 ms |
| Longest freeze panning the map (median of 6) | 59 ms | 27 ms |
| Full street detail after zooming | 0.7–1.3 s | 0.6–1.1 s |

"Everything finished" includes place names and map pictures from Apple's servers, so it varies with the network.
The original read every drive in full on the main thread after each save to rebuild the totals, so the freeze grew
with the library. About one save in four still has a single 130–185 ms hitch; its cause was not found.
Freezes are gaps between main-thread frames; drawing done by MapKit on the GPU is not measured.

One-time costs on the 18 Pro, for 100 drives: 0.6 s schema migration at first launch, then 6.4 s of
background upgrade. The packed copies add about 20% to the store (140 MB next to 685 MB of
originals, for 300 long drives).

## Correctness

`expect` records what the original code computes for each dummy drive and `check` compares the new
code with it, doubles by bit pattern. All 2,998 comparisons are identical: recordings, untouched
original arrays, drive screens, splits, merges, recomputes under 3 settings, place matches,
searches, totals, and map routes. `library` runs 17 end-to-end checks (automatic upgrade, trips, rename,
merge, delete, duplicate copies from two devices, erase all).

Not covered: live motion processing has no automated test, since Core Motion data can't be
constructed. Its arithmetic is unchanged; only how often it publishes was changed. Sync between
two real devices was not tested.

## Proofs

These prove **growth rates**: that no algorithm can do asymptotically less work. No proof can show that a
program's running time is the fastest possible on real hardware; the table covers that part.
Notation: *n* drives, *m* samples in one drive, *d* drafts.

**The adversary argument** used below: if an algorithm skips some input value, change that value.
The algorithm gives the same answer as before, but the right answer changed, so it is wrong on one
of the two inputs. Any correct algorithm must therefore read every value its answer can depend on.

| Issue | Before | After | Lower bound | Optimal? |
|---|---|---|---|---|
| List or map every drive | Θ(all bytes ever recorded) | Θ(n) | Ω(n): every drive is in the output | yes |
| Draft recovery | Θ(all bytes ever recorded) | O(log n + d) before processing drafts | Ω(d), and Ω(log n) to search an ordered index | yes, for comparison-based search |
| All-time stats | Θ(all bytes), about 35 passes | Θ(n), one pass | Ω(n): adversary on any drive's distance | yes |
| Date sections | Θ(n) comparisons | O(log n) for 5 fixed cutoffs | Ω(log n): a boundary has n+1 possible positions and each comparison halves them at best | yes |
| Recompute one drive | Θ(m) with a stored-property read per sample | Θ(m) over arrays | Ω(m): any sample could be the new peak | yes |
| Surface events | same | Θ(m) | Ω(m): any sample could be an event | yes |
| Split or merge | Θ(m) | Θ(m) | Ω(m): the output has m samples | yes |
| Save a drive | Θ(m) + Θ(all bytes ever recorded), on the main thread | Θ(m) + O(log n) | Ω(m): any sample left out is lost | yes, in m |
| Work after a save | names, then pictures, then totals | all at once | the slowest single lookup | yes, given the lookups |
| Scrubbing | Θ(m) data, plus the whole chart | O(1) lookup, plus the marker | Ω(1) | yes |
| Drives of a trip | Θ(trip's recordings) | O(1) lookup, k drives shown | Ω(k) output | yes |
| Packed arrays | ~20 bytes per value | 8 per Double, 4 per Float | 64 (or 32) bits: there are 2^64 patterns to tell apart | worst case only |

Details:

- **Saving.** The stored drive must contain all m samples, so any correct save writes Ω(m); the new one does that
  once. O(log n) is adding the row to the date index. Nothing the user waits for depends on the other drives, which
  the 100 and 300 columns confirm.
- **After a save.** Two place names and two pictures come from the network, and none needs another's result (pictures
  only wait for a gap in the route to be filled). Any schedule takes at least as long as its longest chain of dependent
  steps, and running independent steps together achieves exactly that.

- **Recompute.** The smoothing window is at most 10 samples, so the inner loop adds a constant factor
  and Θ(10m) = Θ(m). A running sum would remove the factor but accumulate rounding error, giving
  different stats from earlier versions.
- **Days driven.** Drives are sorted, so each day is one contiguous run and needs one calendar lookup.
- **Listing.** An index covers every light DriveSession column, so SQLite never opens a drive's row. The rest is
  in a separate table. SQLite reads a row's columns in order, so columns appended to an old row can
  only be reached through its original arrays (measured: 40 ms instead of 0.8 ms for 300 drives).

**Not provably optimal**, and left that way on purpose for up to 10,000 drives:

- **Refreshing the list after a save** re-reads the light columns of every drive, Θ(n), in the background: 2 ms for 300
  drives, 52 ms for 10,000. Adding just the new drive would be cheaper, but one full read also picks up iCloud changes.
- **Search** scans all label text. A trigram or suffix index is asymptotically faster, but a
  keystroke already takes 0.29 ms, against an 8.3 ms frame at 120 Hz.
- **Named places** compares each drive with each place. A spatial index would do less with many places.
- **Map zoom** decodes a full route to pick up to about 1,200 points. Stored levels of detail would avoid that.
- **Packed arrays** are uncompressed. Real GPS data would compress further, at a CPU cost.
- **Crash-safety snapshots** rewrite the whole recording every 5 minutes, which is quadratic over a
  very long drive. Appending chunks would be linear but complicates recovery, and one costs 1.65 ms at 2 h.

## Running

```
Benchmarks/build.sh <baseline|optimized> <sim|device> <work-dir>
```

This builds a separate app (`dev.PierceOxley.SwitchbackBench`) with its own data and no iCloud. Pass
`suite=whole100`, `whole300`, `light`, `single`, `scrub`, `look`, `expect`, `check`, `library`,
`upgrade`, `citysetup` (baseline only, run before the next three), `save100`, `save300`, or `citymap` as a launch argument. Run the baseline first: the optimized build starts from copies of its stores.

## Test drives in the real app

If `TestDrives.store` exists in the app's Application Support folder, Settings shows a **Show test
drives** switch. The drives stay in that separate file, which never syncs, and can't be added to trips.

1. Build the optimized benchmark app for a simulator and launch it with `suite=make-test-drives`.
2. Take `TestDrives.store*` and `.TestDrives_SUPPORT` from its Application Support folder and run
   `sqlite3 TestDrives.store "pragma wal_checkpoint(truncate)"`.
3. Copy both to the device with `xcrun devicectl device copy to --domain-type appDataContainer
   --domain-identifier dev.PierceOxley.Switchback --source … --destination "Library/Application Support/…"`.

`suite=test-drives` checks that the two stores stay separate.

To run on a device without an iCloud provisioning profile, remove the entitlements file from the
build and set `SWIFT_ACTIVE_COMPILATION_CONDITIONS=NO_ICLOUD_SYNC`. CloudKit crashes the app otherwise.

## Intended differences from the baseline

The equivalence check above was run before the later bug fixes. Rerun at `b7c32c7`, every difference has one of
these causes. With only the jerk change undone, 125 values still differ: 90 splits and 4 merges (drive
mode), 30 recomputes (connecting drives are never scored), and the average score.


- Recomputed net jerk leaves out vertical motion when bumps are suppressed, as live recording does, so some scores rise after a recompute.
- All-time score, peak g, RMS, and jerk averages leave out auto-generated connecting drives.
- Split halves and merged drives keep their drive mode, and merging with a drive that has no raw samples keeps its events.
- Drives recovered after a crash have stopped time and moving speed.
