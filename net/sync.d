/**
 * ae.net.sync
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

module ae.net.sync;

import core.atomic;
import core.sync.semaphore;
import core.thread;

import std.exception;
import std.socket;
import std.typecons : Flag, Yes;

import ae.net.asockets;

private void ping(socket_t fd) nothrow @nogc @trusted
{
	version (Posix)
	{
		import core.stdc.errno : errno, EINTR, EAGAIN, EWOULDBLOCK;
		import core.sys.posix.sys.socket;
	}
	else version (Windows)
		import core.sys.windows.winsock2 : send, WSAGetLastError, WSAEWOULDBLOCK;
	else
		static assert(0);

	version (Posix) auto savedErrno = errno;
	version (Posix) scope(exit) errno = savedErrno;

	static if (is(typeof(MSG_NOSIGNAL)))
		enum sendFlags = MSG_NOSIGNAL;
	else
		enum sendFlags = 0;

	static immutable ubyte[1] byteToSend;
	while (send(fd, byteToSend.ptr, 1, sendFlags) < 0)
	{
		// If the buffer is full, an unread ping already covers this submission.
		version (Posix)
		{
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				return;
		}
		else version (Windows)
			if (WSAGetLastError() == WSAEWOULDBLOCK)
				return;

		assert(false, "ThreadAnchor: ping failed");
	}
}

/**
	An object which allows calling a function in a different thread.
	Create ThreadAnchor in the main thread (the thread in which the
	code will run in), and then call runWait or runAsync from a
	different thread.

	The main thread must be running an unblocked ae.net.asockets
	event loop.

	Example:
	---
	void onConnect(TcpConnection socket)
	{
		auto mainThread = thisThread;
		new Thread({
			string s = readln();
			mainThread.runAsync({
				socket.send(s);
				socket.disconnect();
			});
		}).start();
	}
	---
**/

final class ThreadAnchor : TcpConnection
{
private:
	alias Dg = void delegate();

	static struct Command
	{
		Dg dg;
		Semaphore* semaphore;
	}

	enum queueSize = 1024;

	final static class AnchorSocket : TcpConnection
	{
		Socket pinger;

		// Ensure the GC can reach delegates
		// Must be preallocated - can't allocate in signal handlers
		static struct Slot
		{
			Command command;
			shared bool ready;
		}

		Slot[queueSize] queue;
		// Absolute indices wrap safely because queueSize is a power of two.
		shared size_t writeIndex;
		shared size_t readIndex;

		// Best-effort attempt at keeping `AnchorSocket` alive
		// (non-daemon) when there are in-flight submissions,
		// even when `daemon==true`.
		// For this to work reliably, the target thread's event loop
		// must have some reason to not exit (other than this
		// `ThreadAnchor`) up until `runAsync` (in the sender thread)
		// returns.
		shared size_t numPending;
		bool daemon;
		bool armed;
		size_t keepAliveWakes;
		Wake[] wakes;

		this(bool daemon)
		{
			auto pair = tcpSocketPair();
			pair[1].blocking = false;
			super(pair[0]);
			pinger = pair[1];
			this.handleReadData = &onReadData;
			this.daemon = daemon;
			updateDaemon();
		}

		void updateDaemon() nothrow @nogc
		{
			daemonRead = daemon && !armed && atomicLoad(numPending) == 0 && keepAliveWakes == 0;
		}

		bool drainScheduled;

		void onReadData(Data data)
		{
			scheduleDrain();
		}

		void scheduleDrain()
		{
			if (!drainScheduled)
			{
				drainScheduled = true;
				socketManager.onNextTick(&drainOne);
			}
		}

		void drainOne()
		{
			drainScheduled = false;

			auto index = atomicLoad!(MemoryOrder.raw)(readIndex);
			auto slot = &queue[index % queueSize];
			if (atomicLoad!(MemoryOrder.acq)(slot.ready))
			{
				auto command = slot.command;
				slot.command = Command.init;
				atomicStore!(MemoryOrder.raw)(slot.ready, false);
				atomicStore!(MemoryOrder.rel)(readIndex, index + 1);

				atomicOp!"-="(numPending, 1);
				armed = false;
				updateDaemon();
				scheduleDrain();
				scope(exit) if (command.semaphore) command.semaphore.notify();
				command.dg();
				return;
			}

			foreach (wake; wakes)
				if (atomicExchange(&wake.pending, false))
				{
					scheduleDrain();
					wake.callback();
					return;
				}
		}
	}

	AnchorSocket socket;

	size_t reserve() nothrow @nogc
	{
		auto index = atomicOp!"+="(socket.writeIndex, 1) - 1;
		if (index - atomicLoad!(MemoryOrder.acq)(socket.readIndex) >= queueSize)
			assert(false, "ThreadAnchor queue overrun");
		return index;
	}

	void publish(size_t index, Command command) nothrow @nogc
	{
		auto slot = &socket.queue[index % queueSize];
		slot.command = command;
		atomicOp!"+="(socket.numPending, 1);
		socket.daemonRead = false;
		atomicStore!(MemoryOrder.rel)(slot.ready, true);
		ping(socket.pinger.handle);
	}

	void runCommand(Command command) nothrow @nogc
	{
		assert(command.dg);
		publish(reserve(), command);
	}

public:
	/// Constructor.
	/// Params:
	///  daemon  = If `Yes.daemon` (the default), don't block the event
	///            loop from exiting until `close` is called.
	this(Flag!"daemon" daemon = Yes.daemon)
	{
		socket = new AnchorSocket(daemon);
	}

	/// Pre-signal that a pending operation will be submitted later
	/// via `runAsync`. Keeps the event loop alive (by temporarily
	/// making this a non-daemon socket) until the next command is dispatched
	/// or `disarmPending` is called.
	/// Must be called from the event loop thread.
	void armPending() nothrow @nogc
	{
		socket.armed = true;
		socket.updateDaemon();
	}

	/// Cancel a previous `armPending` call.
	/// Must be called from the event loop thread.
	void disarmPending() nothrow @nogc
	{
		socket.armed = false;
		socket.updateDaemon();
	}

	/// Run the specified delegate in the origin thread,
	/// without waiting for it to finish.
	void runAsync(Dg dg) nothrow @nogc
	{
		runCommand(Command(dg));
	}

	/// Run the specified delegate in the origin thread,
	/// and wait for it to finish.
	void runWait(Dg dg)
	{
		scope semaphore = new Semaphore();
		runCommand(Command(dg, &semaphore));
		semaphore.wait();
	}

	/// A coalescing wake-up registered with the owning thread's event loop.
	/// On Windows, fire() may be called from threads unknown to the D runtime,
	/// such as Win32 thread-pool callbacks or console control handlers.
	/// Keep the anchor open and the Wake reachable while any caller can run,
	/// including handlers still in flight after their registration is removed.
	/// thisThread satisfies this for the process lifetime.
	/// fire() never runs the callback inline.
	static final class Wake
	{
	private:
		shared bool pending;
		immutable socket_t fd;
		void delegate() nothrow callback;
		AnchorSocket socket;
		bool _keepAlive;

		this(AnchorSocket socket, void delegate() nothrow callback)
		{
			this.socket = socket;
			this.callback = callback;
			fd = socket.pinger.handle;
		}

	public:
		/// Request a callback from any thread, including from a signal handler.
		/// Must not race with or follow `close()` on the anchor.
		void fire() nothrow @nogc
		{
			// Exchange publishes the caller's writes even if already pending.
			if (!atomicExchange(&pending, true))
				ping(fd);
		}

		/// Keep the event loop alive while true. Set only from the owner thread.
		@property void keepAlive(bool value) nothrow @nogc
		{
			if (value == _keepAlive)
				return;
			_keepAlive = value;
			if (value)
				socket.keepAliveWakes++;
			else
				socket.keepAliveWakes--;
			socket.updateDaemon();
		}
	}

	/// Register a wake callback. Must be called from the event loop thread.
	Wake addWake(void delegate() nothrow callback)
	{
		auto wake = new Wake(socket, callback);
		socket.wakes ~= wake;
		return wake;
	}

	/// Close the connection to the main thread.
	void close()
	{
		socket.pinger.close();
	}
}

debug(ae_unittest) unittest
{
	// keep socketManager running -
	// ThreadAnchor sockets are daemon
	auto dummy = new TcpServer();
	dummy.listen(0, "localhost");
	dummy.handleAccept = (TcpConnection incoming) {};

	import ae.sys.timing;

	int n = 0;
	Thread t;

	// Queue to run this as soon as event loop starts
	setTimeout({
		auto anchor = new ThreadAnchor;
		t = new Thread({
			anchor.runWait({
				assert(n==0); n++;
			});
			anchor.runAsync(&dummy.close);
			assert(n==1); n++;
		}).start();
	}, Duration.zero);

	socketManager.loop();
	t.join();
	assert(n==2);
}

/// Return a `ThreadAnchor` for the current thread.
/// The current thread owns this instance for its lifetime. Never close it.
@property ThreadAnchor thisThread()
{
	static ThreadAnchor instance;
	if (!instance)
		instance = new ThreadAnchor();
	return instance;
}

/// A version of `std.socket.socketPair` which always creates TCP sockets, like on Windows.
/// Used to work around https://stackoverflow.com/q/10899814/21501,
/// i.e. AF_UNIX socket pairs' limit of not being able
/// to enqueue more than 278 packets without blocking.
private Socket[2] tcpSocketPair() @trusted
{
	Socket[2] result;

	auto listener = new TcpSocket();
	scope(exit) listener.close();
	listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
	listener.bind(new InternetAddress(INADDR_LOOPBACK, InternetAddress.PORT_ANY));
	auto addr = listener.localAddress;
	listener.listen(1);

	result[0] = new TcpSocket();
	scope(failure) result[0].close();
	result[0].blocking = false;
	result[0].connect(addr);

	// Check connect completion before accepting: on failure nothing will
	// arrive at the listener. Winsock reports failed connects in exceptSet.
	auto writeSet = new SocketSet(1);
	auto exceptSet = new SocketSet(1);
	do
	{
		writeSet.reset();
		exceptSet.reset();
		writeSet.add(result[0]);
		exceptSet.add(result[0]);
	}
	while (Socket.select(null, writeSet, exceptSet) == -1);

	int error;
	result[0].getOption(SocketOptionLevel.SOCKET, SocketOption.ERROR, error);
	if (error)
		throw new SocketOSException("Unable to connect socket", __FILE__, __LINE__, null, error);

	result[1] = acceptRetryInterrupted(listener);
	return result;
}

private Socket acceptRetryInterrupted(Socket listener) @safe
{
	version (Windows)
		import core.sys.windows.winsock2 : interrupted = WSAEINTR;
	else version (Posix)
		import core.stdc.errno : interrupted = EINTR;
	else
		static assert(0);

	while (true)
		try
			return listener.accept();
		catch (SocketAcceptException e)
		{
			if (e.errorCode != interrupted)
				throw e;
		}
}

debug(ae_unittest) unittest
{
	auto pair = tcpSocketPair();
	scope(exit) foreach (socket; pair) socket.close();
	assert(!pair[0].blocking);
	assert(pair[1].blocking);
}

version (linux) version (X86_64)
{
	debug(ae_unittest) shared int acceptSignalHandled;

	debug(ae_unittest) extern(C) void onAcceptTestSignal(int) nothrow @nogc
	{
		atomicStore(acceptSignalHandled, 1);
	}

	debug(ae_unittest) unittest
	{
		import core.sys.posix.pthread : pthread_self;
		import core.sys.posix.signal;
		import core.time : MonoTime, msecs, seconds;
		import std.file : readLink, readText;
		import std.string : startsWith;

		auto listener = new TcpSocket();
		scope(exit) listener.close();
		listener.bind(new InternetAddress(INADDR_LOOPBACK, InternetAddress.PORT_ANY));
		listener.listen(1);
		auto address = listener.localAddress;

		enum signum = SIGUSR2;
		sigaction_t action, original;
		action.sa_handler = &onAcceptTestSignal;
		action.sa_flags = 0;
		errnoEnforce(sigemptyset(&action.sa_mask) == 0, "sigemptyset");
		errnoEnforce(sigaction(signum, &action, &original) == 0, "sigaction");
		scope(exit) errnoEnforce(sigaction(signum, &original, null) == 0, "restore sigaction");
		atomicStore(acceptSignalHandled, 0);

		auto target = pthread_self();
		auto syscallPath = "/proc/" ~ readLink("/proc/thread-self") ~ "/syscall";
		auto sender = new Thread({
			// Always release the listener, even if procfs inspection fails.
			scope(exit)
			{
				auto client = new TcpSocket(address);
				client.close();
			}

			auto deadline = MonoTime.currTime + 30.seconds;
			while (true)
			{
				auto state = readText(syscallPath);
				if (state.startsWith("43 ", "288 ")) // accept / accept4 on Linux x86-64
					break;
				enforce(MonoTime.currTime < deadline, "test thread never blocked in accept");
				Thread.sleep(1.msecs);
			}
			enforce(pthread_kill(target, signum) == 0, "pthread_kill");
			// A connection can only arrive after the signal ran, by which
			// time the kernel has already interrupted the original accept.
			while (!atomicLoad(acceptSignalHandled))
			{
				enforce(MonoTime.currTime < deadline, "accept signal was not delivered");
				Thread.sleep(1.msecs);
			}
		}).start();
		{
			scope(exit) sender.join();
			auto accepted = acceptRetryInterrupted(listener);
			scope(exit) accepted.close();
			assert(accepted.remoteAddress !is null);
			assert(atomicLoad(acceptSignalHandled) == 1);
		}
	}
}

debug(ae_unittest) unittest
{
	import ae.sys.timing : msecs, setTimeout;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	string order;
	auto a = anchor.reserve();
	anchor.runAsync({ order ~= "B"; });
	setTimeout({
		assert(order == "", "B ran before the preceding slot was published");
		anchor.publish(a, ThreadAnchor.Command({ order ~= "A"; }));
	}, 10.msecs);

	loopWithWatchdog("commands behind an unpublished slot did not drain");
	assert(order == "AB", "command dispatch order was " ~ order);
}

debug(ae_unittest) version (Posix) unittest
{
	import core.stdc.errno : EDOM, errno;
	import core.time : MonoTime, msecs, seconds;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	auto pinger = anchor.socket.pinger;
	{
		auto wasBlocking = pinger.blocking;
		pinger.blocking = false;
		scope(exit) pinger.blocking = wasBlocking;

		// Fill in bulk, then byte by byte until a ping would still block
		// after a pause. Don't shrink the socket buffers to make this
		// quicker: Darwin honors a one-byte send buffer literally and does
		// not retract an already advertised receive window, so each byte
		// costs an ACK round trip.
		static immutable ubyte[0x10000] filler;
		const(ubyte)[] chunk = filler[];
		bool paused;
		auto deadline = MonoTime.currTime + 10.seconds;
		while (true)
		{
			assert(MonoTime.currTime < deadline, "filling the pinger took too long");
			auto sent = pinger.send(chunk);
			if (sent == Socket.ERROR)
			{
				assert(wouldHaveBlocked(), "filling the pinger failed before it was full");
				if (chunk.length > 1)
					chunk = filler[0 .. 1];
				else if (paused)
					break;
				else
				{
					// ACKs can free send-buffer space after a transient EAGAIN.
					// poll is no help here: POLLOUT needs more space than a ping.
					Thread.sleep(200.msecs);
					paused = true;
				}
				continue;
			}
			assert(sent > 0, "filling the pinger made no progress");
			chunk = filler[];
			paused = false;
		}
	}

	bool ran;
	int actualErrno;
	auto returned = new Semaphore;
	auto sender = new Thread({
		errno = EDOM;
		anchor.runAsync({ ran = true; });
		actualErrno = errno;
		returned.notify();
	});
	sender.isDaemon = true;
	sender.start();

	auto completed = returned.wait(5.seconds);
	assert(completed, "runAsync blocked on a full pinger");
	sender.join();
	assert(actualErrno == EDOM, "runAsync changed errno with a full pinger");

	loopWithWatchdog("command posted to a full pinger did not run");
	assert(ran);
}

debug(ae_unittest) version (Posix) unittest
{
	import core.time : seconds;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	string order;
	auto first = new Exception("first command failed");
	auto second = new Exception("second command failed");
	anchor.runAsync({ order ~= "A"; throw first; });
	anchor.runAsync({ order ~= "B"; throw second; });
	anchor.runAsync({ order ~= "C"; });

	// Deliver all three real pings in one callback, regardless of TCP segmentation.
	socketManager.onNextTick({
		auto reader = anchor.socket.socket;
		ubyte[3] batch;
		auto readable = new SocketSet(1);
		for (auto remaining = batch[]; remaining.length; )
		{
			readable.reset();
			readable.add(reader);
			auto ready = Socket.select(readable, null, null, 5.seconds);
			assert(ready == 1, "command ping did not become readable");
			auto received = reader.receive(remaining);
			assert(received > 0, "could not read command ping");
			remaining = remaining[received .. $];
		}
		anchor.socket.onReadData(Data(batch[]));
	});

	assert(collectException(loopWithWatchdog("first throwing command was not dispatched")) is first,
		"the first command exception did not propagate");
	assert(order == "A", "delivery before the first exception was " ~ order);
	assert(collectException(loopWithWatchdog("second throwing command was not dispatched")) is second,
		"the second command exception did not propagate");
	assert(order == "AB", "delivery before the second exception was " ~ order);
	loopWithWatchdog("command queued behind both throws was not delivered");
	assert(order == "ABC", "delivery after both exceptions was " ~ order);

	anchor.runAsync({ order ~= "D"; });
	loopWithWatchdog("fresh command after both throws was not delivered");
	assert(order == "ABCD", "delivery after fresh input was " ~ order);
}

debug(ae_unittest) unittest
{
	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	string order;
	anchor.runAsync({
		order ~= "A";
		assumeWontThrow(loopWithWatchdog("nested loop did not finish dispatching command B"));
		order ~= "a";
	});
	anchor.runAsync({ order ~= "B"; });

	loopWithWatchdog("commands for the nested loop were not delivered");
	assert(order == "ABa", "nested command delivery order was " ~ order);
}

debug(ae_unittest) unittest
{
	import core.time : seconds;
	import std.typecons : No;

	auto anchor = new ThreadAnchor(No.daemon);
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	auto failure = new Exception("runWait callback failed");
	auto returned = new Semaphore;
	auto sender = new Thread({
		anchor.runWait({ throw failure; });
		returned.notify();
	});
	// A regression can leave the sender blocked inside runWait.
	sender.isDaemon = true;
	sender.start();

	auto caught = collectException(loopWithWatchdog("runWait callback was not dispatched"));
	assert(caught is failure, "the owner loop did not propagate the callback exception");
	auto completed = returned.wait(5.seconds);
	assert(completed, "runWait did not return after its callback threw");
	sender.join();
}

debug(ae_unittest) unittest
{
	import core.time : seconds;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	bool ran;
	anchor.armPending();
	auto returned = new Semaphore;
	auto sender = new Thread({
		anchor.runAsync({ ran = true; });
		returned.notify();
	});
	sender.isDaemon = true;
	sender.start();

	auto completed = returned.wait(5.seconds);
	assert(completed, "runAsync did not return before disarmPending");
	sender.join();
	anchor.disarmPending();

	assert(!anchor.socket.daemonRead, "disarmPending made the reader a daemon with a command pending");
	loopWithWatchdog("pending command did not drain after disarmPending");
	assert(ran);
}

debug(ae_unittest) unittest
{
	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	int calls;
	ThreadAnchor.Wake wake;
	wake = anchor.addWake({
		calls++;
		wake.keepAlive = false;
	});

	wake.keepAlive = true;
	wake.fire();
	wake.fire();
	wake.fire();
	loopWithWatchdog("coalesced wake was not delivered");
	assert(calls == 1);

	wake.keepAlive = true;
	wake.fire();
	loopWithWatchdog("wake did not fire again after delivery");
	assert(calls == 2);
}

debug(ae_unittest) version (Posix) unittest
{
	import ae.sys.signals : addSignalHandler, removeSignalHandler, raise, SIGURG;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	bool ran;
	ThreadAnchor.Wake wake;
	wake = anchor.addWake({
		ran = true;
		wake.keepAlive = false;
	});
	wake.keepAlive = true;
	addSignalHandler(SIGURG, &wake.fire);
	scope(exit) removeSignalHandler(SIGURG, &wake.fire);

	auto result = raise(SIGURG);
	assert(result == 0);
	loopWithWatchdog("wake fired from a signal handler was not delivered");
	assert(ran);
}

debug(ae_unittest) unittest
{
	import ae.sys.timing : TimerTask, msecs, setTimeout;

	auto anchor = new ThreadAnchor;
	scope(exit)
	{
		anchor.close();
		anchor.socket.disconnect();
	}

	bool cmdRan, wakeRan;
	ThreadAnchor.Wake wake;
	wake = anchor.addWake({
		wakeRan = true;
		wake.keepAlive = false;
	});
	wake.keepAlive = true;

	TimerTask fireTimer;
	scope(exit) if (fireTimer && fireTimer.isWaiting()) fireTimer.cancel();
	anchor.runAsync({
		cmdRan = true;
		fireTimer = setTimeout(&wake.fire, 10.msecs);
		fireTimer.daemon = true;
	});

	loopWithWatchdog("wake did not arrive after command completion");
	assert(cmdRan);
	assert(wakeRan, "command completion clobbered the wake's keepAlive");
}

debug(ae_unittest) unittest
{
	import std.traits : FunctionAttribute, functionAttributes;

	enum attributes = functionAttributes!(ThreadAnchor.Wake.fire);
	enum required = FunctionAttribute.nothrow_ | FunctionAttribute.nogc;
	static assert((attributes & required) == required);
}

debug(ae_unittest) version (Windows) unittest
{
	import core.sys.windows.windows;
	import core.time : seconds;
	import ae.net.asockets : onNextTick;
	import ae.sys.timing : setTimeout;

	static extern(Windows) DWORD fireWake(void* context) nothrow @nogc
	{
		Sleep(50);
		(cast(ThreadAnchor.Wake)context).fire();
		return 0;
	}

	auto owner = GetCurrentThreadId();
	int calls;
	auto keepLoopAlive = setTimeout({
		assert(false, "loop keepalive expired before native wake");
	}, 30.seconds);
	scope(exit) if (keepLoopAlive.isWaiting()) keepLoopAlive.cancel();

	auto wake = thisThread.addWake({
		assert(GetCurrentThreadId() == owner, "native wake ran off the loop thread");
		calls++;
		onNextTick(socketManager, { keepLoopAlive.cancel(); });
	});
	auto thread = CreateThread(null, 0, &fireWake, cast(void*)wake, 0, null);
	assert(thread !is null, "could not start native wake thread");
	scope(exit)
	{
		assert(WaitForSingleObject(thread, 5_000) == WAIT_OBJECT_0);
		assert(CloseHandle(thread));
	}

	auto watchdog = setTimeout({
		assert(false, "wake from CreateThread did not reach the event loop");
	}, 10.seconds);
	watchdog.daemon = true;
	scope(exit) if (watchdog.isWaiting()) watchdog.cancel();
	socketManager.loop();
	assert(calls == 1, "expected exactly one native wake callback");
}
