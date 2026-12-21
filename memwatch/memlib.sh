# Sourced by memwatch-events.sh and cmem.sh, so both use the same measure of memory in use.
#
# inuse <cgroup dir>: bytes the kernel can't simply drop under pressure:
#   memory.current - inactive_file - active_file - slab_reclaimable + file_mapped
# i.e. process memory (anon, shmem), kernel memory (stacks, page tables, unreclaimable slab, sockets)
# and the file pages that are mapped into processes (program code: evicting them is the 2026-10-02
# thrash, so they count as in use). Everything else is file cache and the dentry/inode cache, which the
# kernel frees on demand before it kills anything. Missing fields count as 0, which errs towards a
# higher figure (the old measure).
#
# Don't go back to subtracting only inactive_file: on 2026-11-19 a container that stat'ed ~1.7 million
# files had 5.4 GB of slab_reclaimable and 2 GB of active_file against 1.7 GB of anon, memwatch warned
# for hours, and memguard's near-cap gate stood open with ~2.6 GB really in use.
inuse() {
  local cur
  cur=$(cat "$1/memory.current" 2>/dev/null) || return 1
  awk -v cur="$cur" '
    $1=="inactive_file" || $1=="active_file" || $1=="slab_reclaimable" { drop += $2 }
    $1=="file_mapped" { mapped = $2 }
    END { v = cur - drop + mapped; if (v < 0) v = 0; if (v > cur) v = cur; printf "%.0f\n", v }  # not %d: mawk caps it at 2^31
  ' "$1/memory.stat" 2>/dev/null || echo "$cur"
}

# loop_images <path>: the filesystem images loop-mounted from files on <path>'s filesystem (2026-12-17: ~/l7r/diagram
# lives in a 300 GB image file on the laptop disk). One line each, tab-separated, sizes in MB:
#   <mountpoint> <backing file> <MB the file takes on <path>'s disk> <image size> <image used> <image free>
# cmem and cdisk-scan count each image as its own disk and take the file out of the laptop disk's figures, so the
# laptop disk shows only what else is on it. CMEM_SYS_BLOCK stands in for /sys/block in tests.
loop_images() {
  local dev want sys="${CMEM_SYS_BLOCK:-/sys/block}" d back ro mnt alloc
  want=$(stat -c %d -- "$1" 2>/dev/null) || return 0
  for d in "$sys"/loop*; do
    [ -r "$d/loop/backing_file" ] || continue
    # Builtin reads: ~30 snap loop devices made this two cat processes each, every cmem run (2026-12-21).
    back="" ro=""; { read -r back < "$d/loop/backing_file"; } 2>/dev/null; [ -n "$back" ] || continue
    { read -r ro < "$d/ro"; } 2>/dev/null
    [ "$ro" = 1 ] && continue  # snaps: read-only squashfs packages, ordinary files on the disk
    case "$back" in *"(deleted)") continue ;; esac
    [ "$(stat -c %d -- "$back" 2>/dev/null)" = "$want" ] || continue
    dev=/dev/${d##*/}
    mnt=$(findmnt -n -o TARGET --source "$dev" 2>/dev/null | head -1)
    [ -n "$mnt" ] || continue
    alloc=$(( $(stat -c '%b * %B' -- "$back") / 1048576 ))
    printf '%s\t%s\t%s\t%s\n' "$mnt" "$back" "$alloc" \
      "$(df --block-size=1M --output=size,used,avail "$mnt" | tail -1 | awk '{print $1 "\t" $2 "\t" $3}')"
  done
}
