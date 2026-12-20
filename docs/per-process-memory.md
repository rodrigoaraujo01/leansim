# Why simulator processes carry dirty constant data

Measured 2026-12-16 on one headless iPhone 18 Pro pool slot, iOS 27.2 (24B8117),
Xcode 27.2 (27B52), macOS 27.2.1 (26B131), Apple silicon, 16 KiB pages.

**Keep the current boot settings.** I found no supported way to share the dirty pages
on this runtime. The size of a process's framework set alone is a poor predictor of its cost.
Use summed `phys_footprint` to compare profiles, and target expensive optional processes
where smoke and idle CPU tests allow it.

## What the slot paid

A [single footprint sample](../measurements/data-const-idle-ios-27.2.tsv) of the settled
slot before installing the test app covered all 49 processes. Their summed `phys_footprint`
was 1,314.6 MiB. The dirty `__DATA_CONST` category accounted for 850.6 MiB, about 65%.
Of that, 847.4 MiB was already compressed or swapped. These bytes count toward footprint
but do not represent 851 MiB of immediately reclaimable physical RAM.

| Process | Footprint (MiB) | Dirty `__DATA_CONST` (MiB) |
|---|---:|---:|
| SpringBoard | 185.3 | 115.1 |
| Spotlight | 122.5 | 96.0 |
| MercuryPosterExtension | 88.6 | 60.6 |
| InputUI | 71.5 | 54.9 |
| usernotificationsd | 60.7 | 50.3 |
| Median across the slot | 15.2 | 8.8 |

Only 24 of 49 processes exceeded 10 MiB in this category. The five above accounted
for 377 MiB. There is no uniform “tens of MB per process” saving. A screenshot of another
simulator manager does not reveal how it accounts for compressed memory or how it maps libraries.

## Mapping versus dirtying

The runtime ships `dyld_sim_shared_cache_arm64` and its `.01` subcache. With
`DYLD_PRINT_SEGMENTS=1`, simulator dyld reported private mappings for both files.
SpringBoard's libobjc `__DATA_CONST` address matched the runtime map at 0x221EF38F0.
`vmmap` reported copy-on-write mappings. A private mapping can still use clean file-backed
pages until the kernel needs a private copy.

Apple's published [dyld configuration](https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/dyld/DyldProcessConfig.cpp#L1348-L1363)
forces private mapping for the simulator. Its [cache loader](https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/dyld/SharedCacheRuntime.cpp#L704-L817)
uses zero slide and MAP_PRIVATE. The simulator skips the subsequent shared-cache
page-in linking and rebasing loop. A blanket rebase of every page is unlikely.

In a separate Settings launch with `DYLD_PRINT_BINDINGS=1` and `DYLD_PRINT_SEGMENTS=1`,
1,228 logged cache fixups (including GOT entries) touched 17 distinct 16 KiB pages.
Only 12 fell inside the two constant-data ranges dyld temporarily made writable.
That is 192 KiB against roughly 97 MiB dirty. The log covers dyld's reported cache
patches, not all writes by other code. A minimal UIKit executable loaded 504 images
yet incurred only 163 KiB of dirty constant data. Comparing its loaded constant sections
to the cache files found just 32 differing 64-bit words in the sections checked.

**Copy-on-read is a plausible contributor.** Apple’s [XNU fault handler](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_fault.c#L5042-L5088)
can give a platform process a private copy on a read under specific backing-object
conditions. That can charge pages without application writes. The
[platform process check](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/vm/vm_fault.c#L4215-L4223)
and the host counter provide a way to test the hypothesis indirectly.
The published XNU revision predates this host's 13432.41.4 kernel. We cannot establish
the backing object's kernel flags from these samples, and the counter covers the whole Mac.

## Launch controls

The [launch samples](../measurements/data-const-launches-ios-27.2.tsv) alternate Settings,
a test app and idle windows. In the four-second runs, all nine Settings launches had
101,624,432 dirty constant bytes (96.92 MiB, 1,252 regions). All three test-app launches
had 430,376 bytes (0.41 MiB, 969 regions). At one second both processes were still
starting, with only three or four regions. At two seconds Settings was still variable.
Use the four-second runs for comparison.

Across the nine four-second Settings windows the median host `vm.copied_on_read`
increase was 12,310 pages, versus 6,805 idle and 6,836 with the test app. The difference
from idle is about 86 MiB. This supports the copy-on-read hypothesis but does not
measure the contribution directly. Idle windows alone ranged from 3,212 to 7,164
pages. The two-second measurements overlapped. These apps also execute different code.

| Experiment | Observed result |
|---|---|
| Default, `DYLD_PAGEIN_LINKING=0`, `DYLD_PAGEIN_LINKING=2` | Identical Settings dirty bytes in three four-second launches per condition. [dyld gates these overrides on internal installs](https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/dyld/DyldProcessConfig.cpp#L523-L537), so the modes may have been ignored. |
| `DYLD_SHARED_REGION=avoid` | UIKit probe reported it unsupported and used the private cache. [Prebuilt simulator caches disallow avoid mode](https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/dyld/DyldProcessConfig.cpp#L1406-L1416). |
| `DYLD_SHARED_REGION=private` | Settings failed to launch. A separate UIKit probe aborted with “dyld private shared cache could not be found”. |

No host or runtime configuration was changed. The settings above were scoped to
individual launches. Revisit this result when the simulator runtime or host kernel changes.

## Reproduce the main measurements

Build the debug CLI and acquire one settled pool slot. Set `D` to its UDID and
`APP` to the simulator build of any app, and `BUNDLE` to its bundle id. The launch study terminates and relaunches
both apps. Run it on a disposable slot. It does not request Simulator.app.

```sh
python3 scripts/data-const-study.py "$D" > idle.tsv
.build/debug/leansim install "$D" "$APP"
# Warm both apps before collecting the repeated launches.
.build/debug/leansim launch "$D" "$BUNDLE"
.build/debug/leansim launch "$D" com.apple.Preferences
for seconds in 4 1 2; do
  python3 scripts/data-const-study.py "$D" --launches "$BUNDLE" \
    --seconds "$seconds" > "launch-$seconds.tsv"
done
.build/debug/leansim pool release "$D" --background
```

The idle mode obtains PIDs from leansim and takes a single multi-process
`footprint -f bytes --swapped -j` sample. It records the auxiliary physical footprint
and the dirty and swapped bytes from the `__DATA_CONST` category. Swapped is a subset
of dirty. In launch mode the clock starts just before `simctl launch`. Idle rows measure
only the host counter. Each window length has three trials, with the middle trial in
reverse order. The script reports elapsed milliseconds so delayed launches are visible.
