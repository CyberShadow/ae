/**
 * POSIX signal handlers.
 *
 * License:
 *   This Source Code Form is subject to the terms of
 *   the Mozilla Public License, v. 2.0. If a copy of
 *   the MPL was not distributed with this file, You
 *   can obtain one at http://mozilla.org/MPL/2.0/.
 *
 * Authors:
 *   Vladimir Panteleev <ae@cy.md>
 */

module ae.sys.signals;
version(Posix):

import core.atomic : MemoryOrder, atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;

import std.exception;

public import core.sys.posix.signal;

/// Handler callback type.
alias void delegate() nothrow @system SignalHandler;

// https://github.com/D-Programming-Language/druntime/pull/759
version(OSX) private
{
	enum SIG_BLOCK   = 1;
	enum SIG_UNBLOCK = 2;
	enum SIG_SETMASK = 3;
}

// https://github.com/D-Programming-Language/druntime/pull/1140
version(FreeBSD) private
{
	enum SIG_BLOCK   = 1;
	enum SIG_UNBLOCK = 2;
	enum SIG_SETMASK = 3;
}

/// Register a handler for a POSIX signal.
void addSignalHandler(int signum, SignalHandler fn)
{
	handlers[signum].add(fn);
}

/// Unregister a previously registered signal handler.
/// When the last handler for `signum` is removed, the disposition
/// that was in effect before the first `addSignalHandler` is restored.
/// Returns only after every invocation of the signal's handlers that could
/// still call `fn` has returned. A call from inside any `ae.sys.signals`
/// handler returns without waiting.
/// Must not be called while threads that may be running a handler for
/// `signum` are suspended.
void removeSignalHandler(int signum, SignalHandler fn) nothrow
{
	auto h = handlers[signum];
	h.remove(fn);
	waitForInFlight(h);
}

// ***************************************************************************

/// If the signal signum is raised during execution of code,
/// ignore it. Returns true if the signal was raised.
bool collectSignal(int signum, void delegate() code)
{
	sigset_t mask;
	sigemptyset(&mask);
	sigaddset(&mask, signum);
	errnoEnforce(pthread_sigmask(SIG_BLOCK, &mask, null) != -1);

	bool result;
	{
		scope(exit)
			errnoEnforce(pthread_sigmask(SIG_UNBLOCK, &mask, null) != -1);

		scope(exit)
		{
			static if (is(typeof(&sigpending)))
			{
				errnoEnforce(sigpending(&mask) == 0);
				auto m = sigismember(&mask, signum);
				errnoEnforce(m >= 0);
				result = m != 0;
				if (result)
				{
					int s;
					errnoEnforce(sigwait(&mask, &s) == 0);
					assert(s == signum);
				}
			}
			else
			{
				timespec zerotime;
				result = sigtimedwait(&mask, null, &zerotime) == 0;
			}
		}

		code();
	}

	return result;
}

private:

enum SIGMAX = 100;

/// A snapshot of the handlers registered for one signal.
/// Never modified after being published to `sighandle`.
struct HandlerList
{
	const(SignalHandler)[] fns;
}

immutable HandlerList noHandlers;

synchronized class HandlerSet
{
	alias T = SignalHandler;
	private immutable int signum;
	/// The handlers which `sighandle` calls. Replaced as a whole
	/// (by `publish`) and read with a single atomic load, so that
	/// `sighandle` never takes a lock or sees a partially-built list,
	/// even when it interrupts the thread which is updating it.
	/// Superseded lists are left to the GC.
	/// Invariant: `sighandle` is installed only while this is non-empty.
	/// To uphold it, `sighandle` is installed after publishing a
	/// non-empty list and uninstalled before publishing an empty one.
	/// A signal that interrupts the updating thread, or whose dispatch
	/// begins after the update, reaches a registered handler or the
	/// original disposition. A signal already in flight on another
	/// thread during last-handler removal or close may load the empty
	/// list and be dropped. Removal outside a handler and shutdown wait for
	/// dispatches using superseded lists after releasing the monitor.
	private const(HandlerList)* list = &noHandlers;
	private shared size_t inFlight;
	/// The disposition which was in effect before `sighandle` was installed.
	/// Valid while `sighandle` is installed.
	private sigaction_t original;
	/// Set during runtime shutdown, after which the set may no longer change.
	private bool closed;

	this(int signum) { this.signum = signum; }

	void add(T fn)
	{
		assert(!closed, "Signal handler registered after runtime shutdown");
		auto old = current;
		publish(new HandlerList(old.fns ~ fn));
		if (old.fns.length == 0)
		{
			scope(failure) publish(old);
			install();
		}
	}
	void remove(T fn) nothrow
	{
		assert(!closed, "Signal handler unregistered after runtime shutdown");
		auto fns = current.fns;
		foreach (i, lfn; fns)
			if (lfn is fn)
			{
				auto rest = new HandlerList(fns[0..i] ~ fns[i+1..$]);
				if (rest.fns.length == 0)
					uninstall();
				publish(rest);
				return;
			}
		assert(false, "Handler not found");
	}
	/// Restore the original disposition if `sighandle` is installed.
	/// Called during runtime shutdown, before the GC releases the
	/// storage referenced by `list` and the delegate contexts.
	void close()
	{
		if (current.fns.length)
			uninstall();
		publish(&noHandlers);
		closed = true;
	}

	/// Writers are serialized by the monitor, so they may read `list` directly.
	private const(HandlerList)* current() nothrow { return cast(const(HandlerList)*)list; }
	private void publish(const(HandlerList)* newList) nothrow { atomicStore!(MemoryOrder.seq)(list, cast(shared)newList); }

	private void install()
	{
		sigaction_t sa;
		sa.sa_handler = &sighandle;
		sigemptyset(&sa.sa_mask);
		sa.sa_flags = SA_RESTART; // Same semantics as BSD / glibc signal()
		sigaction_t old;
		errnoEnforce(sigaction(signum, &sa, &old) == 0, "sigaction");
		assert(old.sa_handler == SIG_DFL || old.sa_handler == SIG_IGN, "A signal handler was already set");
		original = cast(shared)old;
	}
	private void uninstall() nothrow
	{
		// `original` was returned by the kernel for this signal,
		// so restoring it can only fail due to a programming error.
		if (sigaction(signum, cast(sigaction_t*)&original, null) != 0)
			assert(false, "Failed to restore the original signal disposition");
	}
}

shared HandlerSet[SIGMAX] handlers;
private uint handlerDepth;

shared static this() { foreach (signum, ref h; handlers) h = new shared HandlerSet(cast(int)signum); }

// druntime runs module destructors before `gc_term`, so this uninstalls
// `sighandle` while the delegates it dereferences are still alive.
shared static ~this()
{
	foreach (h; handlers)
	{
		h.close();
		waitForInFlight(h);
	}
}

private void waitForInFlight(shared HandlerSet h) nothrow
{
	// Waiting from a handler can create wait cycles across threads and signals.
	if (handlerDepth)
		return;
	while (atomicLoad!(MemoryOrder.seq)(h.inFlight))
		Thread.yield();
}

// Must be async-signal-safe: no locks, no GC allocation.
// The loaded list stays alive while it is in use: the GC scans
// the interrupted thread's stack (including this frame and the
// kernel's signal frames) conservatively.
extern(C) void sighandle(int signum) nothrow @system
{
	auto h = handlers[signum];
	handlerDepth++;
	// Sequential consistency orders entry before publication of any list
	// that supersedes the one this dispatch reads.
	atomicOp!"+="(h.inFlight, 1);
	scope(exit)
	{
		atomicOp!"-="(h.inFlight, 1);
		handlerDepth--;
	}
	auto list = cast(const(HandlerList)*)atomicLoad!(MemoryOrder.seq)(h.list);
	foreach (fn; list.fns)
		fn();
}

// ***************************************************************************

debug(ae_unittest)
{
	import core.stdc.stdlib : atexit;
	import core.time : MonoTime, msecs, seconds;

	// The default action of SIGURG is to ignore it, and nothing else in ae uses it.
	enum testSignal = SIGURG;
	__gshared sigaction_t testOriginal;

	auto testSignalDisposition()
	{
		sigaction_t current;
		errnoEnforce(sigaction(testSignal, null, &current) == 0);
		return current.sa_handler;
	}

	void waitForSignalTest(scope bool delegate() ready, const(char)* failure)
	{
		import core.stdc.stdio : fprintf, stderr;
		import core.stdc.stdlib : abort;

		auto deadline = MonoTime.currTime + 5.seconds;
		while (!ready())
		{
			if (MonoTime.currTime >= deadline)
			{
				fprintf(stderr, "ae.sys.signals: %s\n", failure);
				abort();
			}
			Thread.yield();
		}
	}

	bool isOriginalDisposition() nothrow @nogc
	{
		sigaction_t current;
		sigaction(testSignal, null, &current);
		return current.sa_handler == testOriginal.sa_handler
			&& current.sa_flags == testOriginal.sa_flags
			&& sigismember(&current.sa_mask, SIGUSR2) == 1
			&& sigismember(&current.sa_mask, SIGUSR1) == 0;
	}

	// Runs after `rt_term`, i.e. after the GC has been torn down.
	extern(C) void checkDispositionAfterRuntime() nothrow @nogc
	{
		import core.stdc.stdio : fflush, fprintf, stderr;
		import core.sys.posix.unistd : _exit;

		if (!isOriginalDisposition())
		{
			fprintf(stderr, "ae.sys.signals: signal disposition was not restored at runtime shutdown\n");
			fflush(null);
			_exit(1);
		}
	}
}

// `sighandle` calls every registered handler.
debug(ae_unittest) unittest
{
	int calls1, calls2;
	SignalHandler fn1 = { calls1++; }, fn2 = { calls2++; };

	addSignalHandler(testSignal, fn1);
	addSignalHandler(testSignal, fn2);
	raise(testSignal);
	assert(calls1 == 1 && calls2 == 1);

	removeSignalHandler(testSignal, fn1);
	raise(testSignal);
	assert(calls1 == 1 && calls2 == 2);

	removeSignalHandler(testSignal, fn2);
}

// Signals delivered to the thread which is changing the handler set
// must only ever observe a consistent set.
debug(ae_unittest) unittest
{
	import core.sys.posix.pthread : pthread_self;
	import core.thread : Thread;
	import core.time : MonoTime, msecs;

	auto target = pthread_self();
	auto end = MonoTime.currTime + 200.msecs;
	// The sender stops on its own deadline: it may signal faster
	// than the target can handle, in which case the target only
	// runs signal handlers and never gets to check any flag.
	auto sender = new Thread({
		while (MonoTime.currTime < end)
			pthread_kill(target, testSignal);
	}).start();
	scope(exit) sender.join();

	SignalHandler fn1 = {}, fn2 = {};
	while (MonoTime.currTime < end)
	{
		addSignalHandler(testSignal, fn1);
		addSignalHandler(testSignal, fn2);
		removeSignalHandler(testSignal, fn1);
		removeSignalHandler(testSignal, fn2);
	}
}

// External removal waits for a dispatch that already entered the handler.
debug(ae_unittest) unittest
{
	shared bool entered, release, exited, removed;
	bool exitedAtReturn;
	auto original = testSignalDisposition();
	SignalHandler fn = {
		atomicStore(entered, true);
		while (!atomicLoad(release))
			Thread.yield();
		atomicStore(exited, true);
	};
	addSignalHandler(testSignal, fn);

	auto sender = new Thread({ assert(raise(testSignal) == 0); }).start();
	waitForSignalTest(() => atomicLoad(entered), "handler did not enter");
	auto remover = new Thread({
		removeSignalHandler(testSignal, fn);
		exitedAtReturn = atomicLoad(exited);
		atomicStore(removed, true);
	}).start();

	// Observe removal of the last handler before giving an early return time
	// to record its result while the callback is still held.
	waitForSignalTest(() => testSignalDisposition() == original, "disposition was not restored during removal");
	Thread.sleep(100.msecs);
	atomicStore(release, true);
	waitForSignalTest(() => atomicLoad(removed), "removal did not return after handler release");
	sender.join();
	remover.join();
	assert(exitedAtReturn, "removeSignalHandler returned before the in-flight callback exited");
}

// A handler can remove itself while its dispatch is still in flight.
debug(ae_unittest) unittest
{
	shared bool returned;
	int calls;
	auto original = testSignalDisposition();
	SignalHandler fn;
	fn = {
		calls++;
		removeSignalHandler(testSignal, fn);
	};
	addSignalHandler(testSignal, fn);

	auto sender = new Thread({
		assert(raise(testSignal) == 0);
		atomicStore(returned, true);
	}).start();
	waitForSignalTest(() => atomicLoad(returned), "handler deadlocked during self-removal");
	sender.join();
	assert(calls == 1);
	assert(testSignalDisposition() == original);
}

// A handler can remove another handler while external removal waits for it.
debug(ae_unittest) unittest
{
	shared bool entered, go, done, removed;
	auto original = testSignalDisposition();
	SignalHandler other = {};
	SignalHandler fn = {
		atomicStore(entered, true);
		while (!atomicLoad(go))
			Thread.yield();
		removeSignalHandler(testSignal, other);
		atomicStore(done, true);
	};
	addSignalHandler(testSignal, other);
	addSignalHandler(testSignal, fn);

	auto sender = new Thread({ assert(raise(testSignal) == 0); }).start();
	waitForSignalTest(() => atomicLoad(entered), "handler did not enter");
	auto remover = new Thread({
		removeSignalHandler(testSignal, fn);
		atomicStore(removed, true);
	}).start();

	// Observe publication of the external removal before allowing the
	// callback to remove the remaining handler from the same set.
	waitForSignalTest(
		() => (cast(const(HandlerList)*)atomicLoad!(MemoryOrder.seq)(handlers[testSignal].list)).fns.length == 1,
		"external removal did not publish its handler list");
	atomicStore(go, true);
	waitForSignalTest(() => atomicLoad(done) && atomicLoad(removed),
		"in-handler removal deadlocked during external removal");
	sender.join();
	remover.join();
	assert(testSignalDisposition() == original);
}

debug(ae_unittest) unittest
{
	// Start from a known non-default disposition, so that restoring
	// the original is distinguishable from restoring SIG_DFL.
	sigaction_t sa;
	sa.sa_handler = SIG_IGN;
	sigemptyset(&sa.sa_mask);
	sigaddset(&sa.sa_mask, SIGUSR2);
	sa.sa_flags = 0;
	errnoEnforce(sigaction(testSignal, &sa, null) == 0);
	errnoEnforce(sigaction(testSignal, null, &testOriginal) == 0);

	SignalHandler fn = {};

	// Removing the last handler restores the original disposition.
	addSignalHandler(testSignal, fn);
	assert(!isOriginalDisposition());
	removeSignalHandler(testSignal, fn);
	assert(isOriginalDisposition());

	// Runtime shutdown restores the original disposition
	// of signals which still have handlers registered.
	addSignalHandler(testSignal, fn); // Intentionally never removed
	atexit(&checkDispositionAfterRuntime);
}
