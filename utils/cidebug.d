/// Scratch CI instrumentation (ci-debug-asyncwait branch only).
module ae.utils.cidebug;

import core.atomic;
import core.time : MonoTime;

struct Ev { MonoTime t; immutable(char)* what; long a, b; }
__gshared Ev[4096] evs;
shared size_t evn;
__gshared bool enabled;

void dlog(immutable(char)* what, long a = 0, long b = 0) nothrow @nogc @trusted
{
	if (!enabled)
		return;
	auto i = atomicOp!"+="(evn, 1) - 1;
	if (i < evs.length)
		evs[i] = Ev(MonoTime.currTime, what, a, b);
}

void dlogReset() nothrow @nogc @trusted
{
	atomicStore(evn, 0);
}

void dlogDump() @trusted
{
	import core.stdc.stdio : fprintf, stderr, fflush;
	auto n = atomicLoad(evn);
	if (n > evs.length) n = evs.length;
	if (!n) return;
	auto t0 = evs[0].t;
	foreach (ref e; evs[0 .. n])
		fprintf(stderr, "CIDEBUG %+9.3f ms %s %lld %lld\n",
			(e.t - t0).total!"usecs" / 1000.0, e.what, e.a, e.b);
	fflush(stderr);
}
