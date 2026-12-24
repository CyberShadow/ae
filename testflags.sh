#!/usr/bin/env bash
set -eEuo pipefail

# Runs in CI.
# Test compilation with some flag combinations:
# - All version and debug names, extracted from the source code.
#   Guard against bit rot by ensuring things like debug code continue to compile.
# - Preview compiler features.
#   Detect problems early.

bad_flags=(
	# Built-in
	-version=AArch64
	-version=all
	-version=assert
	-version=ARM
	-version=BigEndian
	-version=CRuntime_Bionic
	-version=CRuntime_DigitalMars
	-version=CRuntime_Microsoft
	-version=Darwin
	-version=DigitalMars
	-version=D_LP64
	-version=D_TypeInfo
	-version=D_X32
	-version=FreeBSD
	-version=GNU
	-version=HPPA
	-version=HPPA64
	-version=iOS
	-version=LDC
	-version=linux
	-version=LittleEndian
	-version=LoongArch64
	-version=MIPS32
	-version=MIPS64
	-version=MIPS_N32
	-version=MIPS_N64
	-version=NetBSD
	-version=none
	-version=OpenBSD
	-version=OSX
	-version=Posix
	-version=PPC
	-version=PPC64
	-version=RISCV32
	-version=RISCV64
	-version=S390
	-version=SPARC
	-version=SPARC64
	-version=SystemZ
	-version=TVOS
	-version=unittest
	-version=WatchOS
	-version=Win64
	-version=Windows
	-version=Xtensa
	-version=X86
	-version=X86_64

	# Require special dependencies
	-version=LIBEV
	-version=IOCP
	-version=FsWatchInotify
	-version=FsWatchIocp

	# "no longer has any effect"
	-preview=dip25
	# Currently very buggy, segfaults a lot
	-preview=dip1021
	# Seems unfinished, see https://forum.dlang.org/post/t05jts$2j48$1@digitalmars.com
	-preview=nosharedaccess
	# Too strict
	-preview=safer
	# Experimental; fails inside Phobos (std/json.d) as of DMD 2.114
	-preview=fastdfa
	# Includes the above
	-preview=all
)

mapfile -t files < <(git ls-files)
mapfile -t all_flags < <(
	{
		printf -- '%s\n' '-debug'
		dmd -preview=h | awk '/^  (=[^ ]*) .*/ {print "-preview" $1}'
		cat "${files[@]}" |
			sed -n 's/.*\b\(debug\|version\) *( *\([^()~" ]*\) *).*/-\1=\2/p' |
			sort -u
	} | grep -vFf <(printf -- '%s\n' "${bad_flags[@]}")
)

find . -maxdepth 1 \( -name '*.ok' -o -name '*.out' \) -delete

# Runs `check` for each tested flag combination.
function check_all() {
	check 'no flags'

	for flag in "${all_flags[@]}" ; do
		check "$flag" "$flag"
	done

	check 'all flags' "${all_flags[@]}"
}

function check() {
	local name=$1
	local flags=("${@:2}")

	printf -- '%s > ./%q.out 2>&1 && touch ./%q.ok && echo "%s OK" >&2\n' \
		   "$(printf -- '%q ' \
				dmd -color=on -i -o- -I.. -de "${flags[@]}" all.d)" \
		   "$name" "$name" "$name"
}

# Free memory, in KiB: the system's, or what our cgroup or any of its ancestors
# still allows, if less.
free_ram=$(awk '/MemFree/ { print $2 }' /proc/meminfo)
# Find our cgroup by PID. The path in /proc/self/cgroup is relative to the cgroup
# namespace, which in a container may not match what is mounted at /sys/fs/cgroup.
cgroup=$(grep -rlsx --include=cgroup.procs "$$" /sys/fs/cgroup | head -n 1 || true)
while cgroup=${cgroup%/*} ; [[ $cgroup == /sys/fs/cgroup* ]] ; do
	# The root cgroup, and ones without the memory controller, have no memory.max.
	[[ -f $cgroup/memory.max ]] || continue
	read -r max < "$cgroup"/memory.max
	[[ $max != max ]] || continue
	current=$(grep -xE '[0-9]+' "$cgroup"/memory.current)
	# Page cache which the kernel reclaims before OOM-killing is not usage.
	inactive_file=$(grep '^inactive_file ' "$cgroup"/memory.stat)
	free=$(( (max - current + ${inactive_file#* }) / 1024 ))
	if (( free_ram > free )) ; then free_ram=$free ; fi
done

nproc=$(nproc)
# Allow 2 GiB per dmd process. The largest peak RSS seen with dmd 2.114.0 was
# 1.6 GiB (all flags except -preview=fastdfa); single flags take up to 1.45 GiB.
limit_ram=$(( free_ram / (2*1024*1024) ))
if (( nproc > limit_ram )) ; then nproc=$limit_ram ; fi
if (( nproc < 1 )) ; then nproc=1 ; fi
check_all | ( xargs -n 1 -d '\n' -P "$nproc" sh -c || true )

function check() {
	local name=$1

	if [[ ! -f ./"$name".ok ]] ; then
		printf -- '%s failed! Output:\n' "$name"
		cat ./"$name".out
		exit 1
	fi
}
check_all

# Check unittest blocks
if git grep '^\s*unittest' ; then
	printf 'All unittest blocks must have a debug(ae_unittest) guard!\n' >&2
	exit 1
fi
