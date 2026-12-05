/**
 * ae.sys.process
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

module ae.sys.process;

import std.process : Pid;
version (Windows) import ae.net.asockets : WindowsProcessExitWaiter;

version (Posix)
{
	import core.sys.posix.unistd : getlogin;
	import std.process : environment;
	import std.string : fromStringz;
}
version (Windows)
{
	import core.sys.windows.lmcons : UNLEN;
	import core.sys.windows.winbase : GetUserNameW;
	import core.sys.windows.windef : DWORD;
	import core.sys.windows.winnt : WCHAR;
	import ae.sys.windows.exception : wenforce;
	import ae.sys.windows.text : fromWString;
}

/// Get the name of the user that the current process is running under.
// Note: Windows does not have numeric user IDs, which is why this
// cross-platform function always returns a string.
string getCurrentUser()
{
	version (Posix)
		return environment.get("LOGNAME", cast(string)getlogin().fromStringz);
	version (Windows)
	{
		WCHAR[UNLEN + 1] buf;
		DWORD len = buf.length;
		GetUserNameW(buf.ptr, &len).wenforce("GetUserNameW");
		return buf[].fromWString();
	}
}

/// A reserved asynchronous wait, returned by `prepareAsyncWait`.
/// Must be consumed (by `asyncWaitPrepared`) or destroyed
/// on the thread which created it.
struct AsyncWaitReservation
{
	@disable this(this);
	version (Posix) private Reaper* owner;
	version (Windows) private WindowsProcessExitWaiter waiter;

	~this() nothrow
	{
		version (Posix)
		{
			if (owner)
			{
				assert(owner is &reaper);
				owner = null;
				reaper.release();
			}
		}
		else version (Windows)
			if (waiter)
			{
				auto w = waiter;
				waiter = null;
				w.cancel();
			}
	}
}

static assert(__traits(compiles, () nothrow { AsyncWaitReservation reservation; }));

/**
 * Perform fallible setup for an asynchronous wait before spawning a child.
 *
 * Must be called on the thread whose `ae.net.asockets` event loop
 * (`socketManager`) is to run the callback.
 *
 * On POSIX, a `SIGCHLD` handler is registered (via `ae.sys.signals`) only while
 * the thread has outstanding reservations or adopted children.
 * `SIGCHLD` must not be owned by a handler installed outside of
 * `ae.sys.signals` (such as by libev child watchers or a direct call to
 * `sigaction`), otherwise installation asserts.
 *
 * On Windows, the waiter is registered with the IOCP event loop during
 * preparation. The child's handle is duplicated when the wait is adopted.
 *
 * Example:
 * ---
 * auto reservation = prepareAsyncWait();
 * auto pid = spawnProcess(["true"]);
 * asyncWaitPrepared(reservation, pid, &onExit);
 * ---
 */
AsyncWaitReservation prepareAsyncWait()
{
	version (Posix)
	{
		reaper.prepare();
		return AsyncWaitReservation(&reaper);
	}
	else version (Windows)
		return AsyncWaitReservation(new WindowsProcessExitWaiter());
}

/**
 * Consume a reservation and call `dg` from this thread's event loop when
 * `pid` exits. Must be called on the thread which created the reservation.
 *
 * On POSIX, a child reaped behind the reaper's back (such that `tryWait` on `pid`
 * fails) cannot be reported: the registrations for it are dropped, and
 * the resulting `ProcessException` propagates out of the event loop
 * after the other children have been scanned.
 *
 * On Windows, `pid` must not have been waited on yet, so its handle is
 * still open. If this thread exits before the child's exit has been
 * dispatched, the wait is stopped and `dg` is never called.
 */
void asyncWaitPrepared(ref AsyncWaitReservation reservation, Pid pid, void delegate(int status) dg) nothrow
{
	version (Posix)
		reaper.adopt(reservation, pid, dg);
	else version (Windows)
	{
		assert(reservation.waiter, "reservation already consumed");
		auto waiter = reservation.waiter;
		reservation.waiter = null;
		waiter.start(pid.osHandle, dg);
	}
}

/// Asynchronously wait for a process to terminate.
/// Equivalent to `prepareAsyncWait` followed by `asyncWaitPrepared`,
/// and subject to the same requirements.
/// Prefer calling those separately, before and after spawning, so that
/// fallible setup is complete before the child is spawned.
void asyncWait(Pid pid, void delegate(int status) dg)
{
	auto reservation = prepareAsyncWait();
	asyncWaitPrepared(reservation, pid, dg);
}

/// Number of outstanding reservations and adopted waits not yet dispatched
/// on this thread. On POSIX, several adoptions of one child count once.
/// On Windows, dispatching the IOCP completion queues the callback separately.
size_t pendingAsyncWaits() nothrow @nogc
{
	version (Posix)
		return reaper.outstanding;
	else version (Windows)
		return WindowsProcessExitWaiter.pending();
}

debug(ae_unittest) static assert(is(typeof(&asyncWaitPrepared) ==
	void function(ref AsyncWaitReservation, Pid, void delegate(int)) nothrow));

version (Posix)
{
	import ae.net.asockets : onNextTick, socketManager;
	import ae.net.sync : ThreadAnchor, thisThread;
	import ae.sys.signals;
	import ae.utils.array : queuePop;

	import std.process;

	private struct Reaper
	{
		struct Ready
		{
			void delegate(int status) callback;
			int status;
		}

		ThreadAnchor.Wake wake;
		size_t reservations;
		void delegate(int status)[][Pid] adopted;
		Ready[] ready;
		debug(ae_unittest) size_t reapCount;

		size_t outstanding() nothrow @nogc
		{
			return reservations + adopted.length;
		}

		void prepare()
		{
			if (!wake)
				wake = thisThread.addWake(() nothrow { onNextTick(socketManager, { reaper.reap(); }); });
			if (!outstanding)
			{
				addSignalHandler(SIGCHLD, &wake.fire);
				wake.keepAlive = true;
			}
			reservations++;
		}

		void release() nothrow
		{
			reservations--;
			if (!outstanding)
				retire();
		}

		void retire() nothrow
		{
			wake.keepAlive = false;
			removeSignalHandler(SIGCHLD, &wake.fire);
		}

		void adopt(ref AsyncWaitReservation reservation, Pid pid, void delegate(int status) dg) nothrow
		{
			assert(reservation.owner is &this);
			reservation.owner = null;
			reservations--;
			adopted[pid] ~= dg;
			wake.fire();
		}

		void reap()
		{
			debug(ae_unittest) reapCount++;
			ProcessException firstFailure;
			foreach (pid; adopted.keys)
			{
				try
				{
					auto result = tryWait(pid);
					if (!result.terminated)
						continue;
					if (!ready.length)
						onNextTick(socketManager, { reaper.dispatchOne(); });
					foreach (callback; adopted[pid])
						ready ~= Ready(callback, result.status);
				}
				catch (ProcessException e)
				{
					if (!firstFailure)
						firstFailure = e;
				}
				adopted.remove(pid);
				if (!outstanding)
					retire();
			}
			if (firstFailure)
				throw firstFailure;
		}

		void dispatchOne()
		{
			auto item = ready[0];
			ready[0] = Ready.init;
			ready.queuePop();
			if (ready.length)
				onNextTick(socketManager, { reaper.dispatchOne(); });
			item.callback(item.status);
		}
	}

	private Reaper reaper;

	static ~this()
	{
		if (reaper.wake && reaper.outstanding)
			removeSignalHandler(SIGCHLD, &reaper.wake.fire);
		reaper.adopted = null;
	}

	debug(ae_unittest) import ae.sys.timing;
	debug(ae_unittest) import ae.net.asockets : isLibevEventLoop, loopWithWatchdog;

	debug(ae_unittest)
	{
		private auto sigchldDisposition()
		{
			sigaction_t action;
			assert(sigaction(SIGCHLD, null, &action) == 0);
			return action.sa_handler;
		}

		private enum checkAsyncWaitCleanup = q{
			auto originalSigchld = sigchldDisposition();
			scope(success)
			{
				assert(pendingAsyncWaits() == 0, "Asynchronous waits are still pending");
				assert(sigchldDisposition() == originalSigchld, "SIGCHLD disposition was not restored");
			}
		};

		// druntime declares Darwin's siginfo_t as 72 bytes, but XNU's is 104 on
		// LP64 and waitid writes all of it.
		// TODO: Remove once the minimum supported compiler includes the druntime fix.
		private void waitidChild(Pid pid, int options)
		{
			import core.sys.posix.sys.wait : waitid, idtype_t;

			static union Info { siginfo_t info; ubyte[104] xnu; }
			Info info;
			assert(waitid(idtype_t.P_PID, pid.processID, &info.info, options) == 0);
		}

		private void waitForExit(Pid pid)
		{
			import core.sys.posix.sys.wait : WEXITED, WNOWAIT;

			waitidChild(pid, WEXITED | WNOWAIT);
		}
	}

	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		string order;

		auto pid = spawnProcess(["sleep", "1"]);
		asyncWait(pid, (int status) { assert(status == 0); order ~= "b"; });
		setTimeout({ order ~= "a"; },  500.msecs);
		setTimeout({ order ~= "c"; }, 1500.msecs);
		loopWithWatchdog("Timed out waiting for the process exit callback");

		assert(order == "abc");
	}

	// The process exits before asyncWait is called.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto pid = spawnProcess(["true"]);

		// Wait for the process to exit, without reaping it.
		waitForExit(pid);

		bool called;
		asyncWait(pid, (int status) { assert(status == 0); called = true; });
		loopWithWatchdog("Timed out waiting for the process exit callback");

		assert(called);
	}

	// Each registration receives the same child's exit status.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto pid = spawnProcess(["sh", "-c", "exit 17"]);
		int firstCalls, secondCalls;
		asyncWait(pid, (int status) {
			assert(status == 17);
			firstCalls++;
		});
		asyncWait(pid, (int status) {
			assert(status == 17);
			secondCalls++;
		});
		assert(pendingAsyncWaits() == 1);
		loopWithWatchdog("Timed out waiting for duplicate registrations");
		assert(firstCalls == 1 && secondCalls == 1);
	}

	// The handler is installed during prepare and retired before dispatch.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto installed = (() {
			SignalHandler probe = () nothrow {};
			addSignalHandler(SIGCHLD, probe);
			scope(exit) removeSignalHandler(SIGCHLD, probe);
			return sigchldDisposition();
		})();
		assert(sigchldDisposition() == originalSigchld);
		auto reservation = prepareAsyncWait();
		assert(pendingAsyncWaits() == 1);
		assert(sigchldDisposition() == installed);

		auto pid = spawnProcess(["true"]);
		bool called;
		asyncWaitPrepared(reservation, pid, (int status) {
			assert(status == 0);
			assert(pendingAsyncWaits() == 0);
			assert(sigchldDisposition() == originalSigchld);
			called = true;
		});
		loopWithWatchdog("Timed out waiting for the prepared child");
		assert(called);
	}

	// A failed spawn releases the reservation as the exception unwinds.
	debug(ae_unittest) unittest
	{
		import std.exception : assertThrown;

		mixin(checkAsyncWaitCleanup);

		void spawnMissing()
		{
			auto reservation = prepareAsyncWait();
			spawnProcess(["/nonexistent/x"]);
		}

		assertThrown!ProcessException(spawnMissing());
		loopWithWatchdog("Spawn failure left the reaper keeping the loop alive");
	}

	// Preparing before spawning preserves the status when SIGCHLD was ignored.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		sigaction_t ignored, original;
		ignored.sa_handler = SIG_IGN;
		assert(sigemptyset(&ignored.sa_mask) == 0);
		assert(sigaction(SIGCHLD, &ignored, &original) == 0);
		scope(exit) assert(sigaction(SIGCHLD, &original, null) == 0);

		auto reservation = prepareAsyncWait();
		auto pid = spawnProcess(["sh", "-c", "exit 7"]);
		waitForExit(pid);
		int status = -1;
		asyncWaitPrepared(reservation, pid, (int result) { status = result; });
		loopWithWatchdog("Timed out waiting for a child with SIGCHLD initially ignored");
		assert(status == 7);
		assert(sigchldDisposition() == SIG_IGN);
	}

	// Children not adopted through asyncWait are never reaped by it.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto foreign = spawnProcess(["true"]);
		waitForExit(foreign);
		auto adoptedPid = spawnProcess(["true"]);
		bool done;
		asyncWait(adoptedPid, (int) { done = true; });
		loopWithWatchdog("Timed out waiting for the adopted child");
		assert(done);
		assert(wait(foreign) == 0); // still ours to reap: no ECHILD
	}

	// A wake queued before retirement remains harmless after retirement.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		{
			auto reservation = prepareAsyncWait();
			assert(raise(SIGCHLD) == 0);
		}
		// The retired wake is a daemon. Keep the loop alive to process it.
		setTimeout({}, 10.msecs);
		loopWithWatchdog("Timed out draining the stale process wake");
	}

	// Adoption wakes the reaper even when it already handled the exit wake.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto reservation = prepareAsyncWait();
		auto pid = spawnProcess(["true"]);
		waitForExit(pid);

		auto before = reaper.reapCount;
		assert(raise(SIGCHLD) == 0);
		int status = -1;
		TimerTask poll;
		poll = setInterval({
			if (reaper.reapCount == before)
				return;
			poll.cancel();
			asyncWaitPrepared(reservation, pid, (int result) { status = result; });
		}, 1.msecs);
		scope(exit) if (poll.isWaiting()) poll.cancel();
		loopWithWatchdog("Adoption did not wake the reaper");
		assert(status == 0);
	}

	// A throwing callback leaves every remaining registration ready to run.
	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto first = spawnProcess(["sh", "-c", "exit 17"]);
		auto second = spawnProcess(["sh", "-c", "exit 23"]);
		waitForExit(first);
		waitForExit(second);

		class Marker : Exception
		{
			this() { super("First process exit callback"); }
		}

		int firstCalls, duplicateCalls, secondCalls;
		void onExited()
		{
			if (firstCalls + duplicateCalls + secondCalls == 1)
				throw new Marker;
		}

		asyncWait(first, (int status) {
			assert(status == 17);
			firstCalls++;
			onExited();
		});
		asyncWait(first, (int status) {
			assert(status == 17);
			duplicateCalls++;
			onExited();
		});
		asyncWait(second, (int status) {
			assert(status == 23);
			secondCalls++;
			onExited();
		});

		try
		{
			loopWithWatchdog("Timed out waiting for the throwing callback");
			assert(false, "The first process exit callback did not throw");
		}
		catch (Marker)
		{
			assert(firstCalls + duplicateCalls + secondCalls == 1);
		}
		loopWithWatchdog("Timed out waiting for callbacks after a callback threw");
		assert(firstCalls == 1 && duplicateCalls == 1 && secondCalls == 1);
	}

	// All exited children are reaped before the first waiter can reenter the loop.
	debug(ae_unittest) static if (!isLibevEventLoop) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto first = spawnProcess(["sh", "-c", "exit 17"]);
		auto second = spawnProcess(["sh", "-c", "exit 23"]);
		waitForExit(first);
		waitForExit(second);

		int firstCalls, secondCalls;
		void runNestedLoop()
		{
			if (firstCalls + secondCalls == 1)
			{
				assert(pendingAsyncWaits() == 0);
				loopWithWatchdog("Timed out in the nested process event loop");
				assert(firstCalls == 1 && secondCalls == 1);
			}
		}

		asyncWait(first, (int status) {
			assert(status == 17);
			firstCalls++;
			runNestedLoop();
		});
		asyncWait(second, (int status) {
			assert(status == 23);
			secondCalls++;
			runNestedLoop();
		});
		loopWithWatchdog("Timed out in the event loop for two exited children");
		assert(firstCalls == 1 && secondCalls == 1);
	}

	// A failed wait leaves other callbacks queued and retires the handler.
	debug(ae_unittest) unittest
	{
		import core.sys.posix.sys.wait : WEXITED;
		import std.exception : assertThrown;

		mixin(checkAsyncWaitCleanup);

		Pid reapedExternally;
		Pid called;
		void adoptExitedChild()
		{
			auto pid = spawnProcess(["sh", "-c", "exit 23"]);
			waitForExit(pid);
			asyncWait(pid, (int status) {
				assert(pid !is reapedExternally, "Failed wait ran its callback");
				assert(!called && status == 23);
				called = pid;
			});
		}
		adoptExitedChild();
		adoptExitedChild();
		// Choose the first key the scan will visit. Reap it through waitid
		// so Phobos has no cached status and tryWait fails before the valid wait.
		auto scanOrder = reaper.adopted.keys;
		reapedExternally = scanOrder[0];
		waitidChild(reapedExternally, WEXITED);

		assertThrown!ProcessException(loopWithWatchdog("Timed out waiting for the failed wait"));
		assert(!called);
		assert(pendingAsyncWaits() == 0);
		assert(sigchldDisposition() == originalSigchld);
		loopWithWatchdog("Timed out dispatching the valid callback after a failed wait");
		assert(called is scanOrder[1]);
	}

	// Thread exit removes the handler even with a child still pending.
	debug(ae_unittest) static if (!isLibevEventLoop) unittest
	{
		import core.thread : Thread;

		mixin(checkAsyncWaitCleanup);

		Pid pid;
		scope(exit) if (pid)
		{
			kill(pid);
			wait(pid);
		}

		auto worker = new Thread({
			auto reservation = prepareAsyncWait();
			pid = spawnProcess(["sleep", "30"]);
			asyncWaitPrepared(reservation, pid, (int) { assert(false); });
			assert(pendingAsyncWaits() == 1);
			assert(sigchldDisposition() != originalSigchld);
		}).start();
		worker.join();
		assert(sigchldDisposition() == originalSigchld);
	}
}

version (Windows)
{
	debug(ae_unittest) import std.process : ProcessException, spawnProcess;
	debug(ae_unittest) import ae.net.asockets : loopWithWatchdog;

	debug(ae_unittest)
	{
		private enum checkAsyncWaitCleanup = q{
			scope(success)
				assert(pendingAsyncWaits() == 0, "Asynchronous waits are still pending");
		};

		private void waitForExit(Pid pid)
		{
			import core.sys.windows.winbase : INFINITE, WAIT_OBJECT_0, WaitForSingleObject;

			assert(WaitForSingleObject(pid.osHandle, INFINITE) == WAIT_OBJECT_0);
		}
	}

	debug(ae_unittest) unittest
	{
		import core.sys.windows.winbase : GetCurrentThreadId;

		mixin(checkAsyncWaitCleanup);

		auto loopThread = GetCurrentThreadId();
		int  gotCode    = -1;
		uint cbThread;

		// "exit 42" as a single /c arg — D quotes each arg, so ["exit","42"]
		// becomes "exit" "42" which cmd ignores; the single-arg form is correct.
		auto pid = spawnProcess(["cmd", "/c", "exit 42"]);
		asyncWait(pid, (int code) {
			gotCode  = code;
			cbThread = GetCurrentThreadId();
		});
		loopWithWatchdog("Timed out waiting for the process exit callback");

		assert(gotCode == 42, "expected exit code 42");
		assert(cbThread == loopThread, "callback ran on wrong thread");
	}

	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto pid = spawnProcess(["cmd", "/c", "exit 5"]);
		waitForExit(pid);
		int status = -1;
		asyncWait(pid, (int result) { status = result; });
		loopWithWatchdog("Timed out waiting for an already exited child");
		assert(status == 5);
	}

	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		auto pid = spawnProcess(["cmd", "/c", "exit 17"]);
		int firstCalls, secondCalls;
		asyncWait(pid, (int status) {
			assert(status == 17);
			firstCalls++;
		});
		asyncWait(pid, (int status) {
			assert(status == 17);
			secondCalls++;
		});
		assert(pendingAsyncWaits() == 2);
		loopWithWatchdog("Timed out waiting for duplicate registrations");
		assert(firstCalls == 1 && secondCalls == 1);
	}

	debug(ae_unittest) unittest
	{
		mixin(checkAsyncWaitCleanup);

		bool called;
		{
			auto reservation = prepareAsyncWait();
			assert(pendingAsyncWaits() == 1);
			auto pid = spawnProcess(["cmd", "/c", "exit 0"]);
			asyncWaitPrepared(reservation, pid, (int status) {
				assert(status == 0);
				assert(pendingAsyncWaits() == 0);
				called = true;
			});
			assert(pendingAsyncWaits() == 1);
		}
		loopWithWatchdog("Timed out waiting for the prepared child");
		assert(called);
	}

	debug(ae_unittest) unittest
	{
		import std.exception : assertThrown;

		mixin(checkAsyncWaitCleanup);

		void spawnMissing()
		{
			auto reservation = prepareAsyncWait();
			assert(pendingAsyncWaits() == 1);
			spawnProcess([r"C:\nonexistent\x.exe"]);
		}

		assertThrown!ProcessException(spawnMissing());
		loopWithWatchdog("Spawn failure left a reservation keeping the loop alive");
	}

	debug(ae_unittest) unittest
	{
		import std.exception : assertThrown;

		mixin(checkAsyncWaitCleanup);

		auto first = spawnProcess(["cmd", "/c", "exit 17"]);
		auto second = spawnProcess(["cmd", "/c", "exit 23"]);
		waitForExit(first);
		waitForExit(second);

		class Marker : Exception
		{
			this() { super("First process exit callback"); }
		}

		int firstCalls, secondCalls;
		void onExited()
		{
			if (firstCalls + secondCalls == 1)
				throw new Marker;
		}

		asyncWait(first, (int status) {
			assert(status == 17);
			firstCalls++;
			onExited();
		});
		asyncWait(second, (int status) {
			assert(status == 23);
			secondCalls++;
			onExited();
		});

		assertThrown!Marker(loopWithWatchdog("Timed out waiting for the throwing callback"));
		assert(firstCalls + secondCalls == 1);
		loopWithWatchdog("Timed out waiting for the remaining callback");
		assert(firstCalls == 1 && secondCalls == 1);
	}

	// Thread exit stops a wait whose child is still running.
	debug(ae_unittest) unittest
	{
		import core.memory : GC;
		import core.sys.windows.basetsd : ULONG_PTR;
		import core.sys.windows.winbase : CloseHandle, GetLastError,
			GetQueuedCompletionStatus, LPOVERLAPPED;
		import core.sys.windows.windef : DWORD, HANDLE;
		import core.sys.windows.winerror : WAIT_TIMEOUT;
		import core.thread : Thread;
		import std.process : pipe;
		import ae.net.asockets : socketManager, WindowsProcessExitWaiter;

		mixin(checkAsyncWaitCleanup);

		auto input = pipe();
		Pid pid;
		HANDLE port;
		auto worker = new Thread({
			port = socketManager.getIocpPort();
			auto reservation = prepareAsyncWait();
			// Runs until its input is closed.
			pid = spawnProcess(["findstr", "^"], input.readEnd);
			asyncWaitPrepared(reservation, pid, (int) { assert(false); });
			// A reservation which is never started nor released.
			new WindowsProcessExitWaiter();
			assert(pendingAsyncWaits() == 2);
		}).start();
		worker.join();
		scope(exit) CloseHandle(port);

		GC.collect();
		input.writeEnd.close();
		waitForExit(pid);

		// A wait which is still registered posts to the worker's port.
		DWORD bytes;
		ULONG_PTR key;
		LPOVERLAPPED overlapped;
		assert(!GetQueuedCompletionStatus(port, &bytes, &key, &overlapped, 1000),
			"An exited thread's wait posted a completion");
		assert(GetLastError() == WAIT_TIMEOUT);
	}
}

debug(ae_unittest) unittest
{
	import ae.net.asockets : loopWithWatchdog;
	import ae.sys.timing : msecs, setTimeout;

	auto reservation = new AsyncWaitReservation;
	*reservation = prepareAsyncWait();
	bool fired;
	auto release = setTimeout({
		fired = true;
		destroy(*reservation);
	}, 50.msecs);
	release.daemon = true;

	loopWithWatchdog("Released reservation kept the loop alive");
	assert(fired);
	assert(pendingAsyncWaits() == 0);
}
